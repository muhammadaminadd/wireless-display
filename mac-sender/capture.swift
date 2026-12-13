import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import VideoToolbox
import Darwin

// MARK: - CLI Config

struct CaptureConfig {
    var width: Int = 1920
    var height: Int = 1080
    var fps: Int = 60
    var bitrate: Int = 30_000_000
    var mirror: Bool = false

    static func parse() -> CaptureConfig {
        var cfg = CaptureConfig()
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--width", "-w":
                if i + 1 < args.count, let v = Int(args[i + 1]), v >= 640 && v <= 3840 { cfg.width = v; i += 1 }
            case "--height", "-h":
                if i + 1 < args.count, let v = Int(args[i + 1]), v >= 480 && v <= 2160 { cfg.height = v; i += 1 }
            case "--fps":
                if i + 1 < args.count, let v = Int(args[i + 1]), v >= 15 && v <= 120 { cfg.fps = v; i += 1 }
            case "--bitrate", "-b":
                if i + 1 < args.count, let v = Int(args[i + 1]), v >= 2_000_000 && v <= 60_000_000 { cfg.bitrate = v; i += 1 }
            case "--mirror":
                cfg.mirror = true
            default:
                break
            }
            i += 1
        }
        return cfg
    }
}

// MARK: - Monotonic Microsecond Clock

let monotonicStartNs: UInt64 = DispatchTime.now().uptimeNanoseconds

@inline(__always)
func monotonicNowUs() -> UInt64 {
    let now = DispatchTime.now().uptimeNanoseconds
    return (now >= monotonicStartNs) ? ((now - monotonicStartNs) / 1000) : 0
}

// MARK: - Single-Write Stdout Binary Pipe: [4B "H264"][1B flags][8B ts_us BE][4B len BE][Annex-B]

final class PipeWriter: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32 = STDOUT_FILENO
    private var packetBuf = Data(capacity: 1024 * 1024)

    func writeFrame(isKeyframe: Bool, timestampUs: UInt64, annexB: Data) {
        lock.lock()
        defer { lock.unlock() }

        packetBuf.removeAll(keepingCapacity: true)
        packetBuf.append(contentsOf: [0x48, 0x32, 0x36, 0x34]) // "H264"
        packetBuf.append(isKeyframe ? 1 : 0)
        var tsBE = timestampUs.bigEndian
        Swift.withUnsafeBytes(of: &tsBE) { packetBuf.append(contentsOf: $0) }
        var lenBE = UInt32(annexB.count).bigEndian
        Swift.withUnsafeBytes(of: &lenBE) { packetBuf.append(contentsOf: $0) }
        packetBuf.append(annexB)

        packetBuf.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    exit(0)
                }
                sent += n
            }
        }
    }
}

func logErr(_ msg: String) {
    fputs("\(msg)\n", stderr)
    fflush(stderr)
}

// MARK: - Virtual Display (1920x1080 @ 60Hz)

func createVirtualDisplay(width: Int, height: Int, fps: Int) -> CGVirtualDisplay? {
    let desc = CGVirtualDisplayDescriptor()
    desc.queue = DispatchQueue.main
    desc.name = "HP All-in-One Monitor"
    desc.maxPixelsWide = UInt32(width)
    desc.maxPixelsHigh = UInt32(height)
    desc.sizeInMillimeters = CGSize(width: 531, height: 299)
    desc.vendorID = 0x1E6D
    desc.productID = 0x5B11
    desc.serialNum = 0x0001
    desc.redPrimary = CGPoint(x: 0.64, y: 0.33)
    desc.greenPrimary = CGPoint(x: 0.30, y: 0.60)
    desc.bluePrimary = CGPoint(x: 0.15, y: 0.06)
    desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)

    guard let display = CGVirtualDisplay(descriptor: desc) else { return nil }
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 0
    settings.modes = [
        CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: CGFloat(fps)),
        CGVirtualDisplayMode(width: 1920, height: 1080, refreshRate: 60),
        CGVirtualDisplayMode(width: 1600, height: 900, refreshRate: 60),
        CGVirtualDisplayMode(width: 1280, height: 720, refreshRate: 60),
    ]
    guard display.apply(settings) else { return nil }
    return display
}

// MARK: - Ultra-Low-Latency WebRTC VideoToolbox H.264 High Profile CABAC Encoder

final class WebRTCH264Encoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private let writer: PipeWriter
    private let fps: Int
    private let encodeQueue = DispatchQueue(label: "hpmon.vt.encode", qos: .userInteractive)
    private let lock = NSLock()
    private var forceNextKF = true
    private var lastKFRequestTime: CFAbsoluteTime = 0
    private var activeClients: Bool = false
    private var lastPixelBuffer: CVPixelBuffer?
    private var annexBBuf = Data(capacity: 1024 * 1024)
    private var statsFrames: Int = 0
    private var statsBytes: Int = 0
    private var lastStats = CFAbsoluteTimeGetCurrent()

    init?(width: Int, height: Int, fps: Int, bitrate: Int, writer: PipeWriter) {
        self.fps = fps
        self.writer = writer

        var sess: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: false
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: webrtcH264Callback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sess
        )
        guard status == noErr, let s = sess else { return nil }
        self.session = s

        // High Profile + CABAC + RealTime + Zero B-Frames + BT.709 Full-Range
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowTemporalCompression, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 10))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 10.0))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: 0.90))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if #available(macOS 14.0, *) {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func setActive(_ active: Bool) {
        lock.lock()
        activeClients = active
        let cached = active ? lastPixelBuffer : nil
        if active {
            forceNextKF = true
        }
        lock.unlock()
        if let pb = cached {
            encode(pixelBuffer: pb)
        }
    }

    func requestKeyframe() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        var cached: CVPixelBuffer? = nil
        if now - lastKFRequestTime >= 0.15 {
            forceNextKF = true
            lastKFRequestTime = now
            if activeClients {
                cached = lastPixelBuffer
            }
        }
        lock.unlock()
        if let pb = cached {
            encode(pixelBuffer: pb)
        }
    }

    func encode(pixelBuffer: CVPixelBuffer) {
        let captureTsUs = monotonicNowUs()
        lock.lock()
        lastPixelBuffer = pixelBuffer
        if !activeClients {
            lock.unlock()
            return
        }
        let forceKF = forceNextKF
        forceNextKF = false
        lock.unlock()

        // Offload VideoToolbox submission off ScreenCaptureKit queue so capture never drops a 60Hz VSync!
        encodeQueue.async { [weak self] in
            guard let self = self, let s = self.session else { return }
            let pts = CMTime(value: CMTimeValue(captureTsUs), timescale: 1_000_000)
            var props: CFDictionary? = nil
            if forceKF {
                props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            }
            VTCompressionSessionEncodeFrame(
                s,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: props,
                sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: UInt(captureTsUs)),
                infoFlagsOut: nil
            )
        }
    }

    fileprivate func handleSample(_ sb: CMSampleBuffer, sourceRefCon: UnsafeMutableRawPointer?) {
        guard CMSampleBufferDataIsReady(sb) else { return }

        var isKeyframe = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = atts.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        annexBBuf.removeAll(keepingCapacity: true)

        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                   let p = ptr, size > 0 {
                    annexBBuf.append(contentsOf: startCode)
                    annexBBuf.append(p, count: size)
                }
            }
        }

        guard let blockBuf = CMSampleBufferGetDataBuffer(sb) else { return }
        var totalLen = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(blockBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let ptr = dataPtr, totalLen > 4 else { return }

        var offset = 0
        while offset + 4 <= totalLen {
            var nalLenBE: UInt32 = 0
            memcpy(&nalLenBE, ptr.advanced(by: offset), 4)
            let nalLen = Int(UInt32(bigEndian: nalLenBE))
            offset += 4
            guard nalLen > 0 && offset + nalLen <= totalLen else { break }
            annexBBuf.append(contentsOf: startCode)
            let u8Ptr = UnsafeRawPointer(ptr.advanced(by: offset)).assumingMemoryBound(to: UInt8.self)
            annexBBuf.append(u8Ptr, count: nalLen)
            offset += nalLen
        }

        guard !annexBBuf.isEmpty else { return }

        let tsUs: UInt64 = (sourceRefCon != nil) ? UInt64(UInt(bitPattern: sourceRefCon)) : monotonicNowUs()
        writer.writeFrame(isKeyframe: isKeyframe, timestampUs: tsUs, annexB: annexBBuf)

        statsFrames += 1
        statsBytes += annexBBuf.count
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastStats >= 5.0 {
            let dt = now - lastStats
            let realFps = Double(statsFrames) / dt
            let mbps = (Double(statsBytes) * 8.0 / dt) / 1_000_000.0
            let avgKB = statsFrames > 0 ? (statsBytes / statsFrames) / 1024 : 0
            logErr(String(format: "[~] Mac GPU H.264 High: %.1f FPS | %.1f Mbps | ~%d KB/kadr", realFps, mbps, avgKB))
            statsFrames = 0
            statsBytes = 0
            lastStats = now
        }
    }
}

private func webrtcH264Callback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard status == noErr, let sb = sampleBuffer, let ref = outputCallbackRefCon else { return }
    Unmanaged<WebRTCH264Encoder>.fromOpaque(ref).takeUnretainedValue().handleSample(sb, sourceRefCon: sourceFrameRefCon)
}

// MARK: - Locked-60FPS NV12 ScreenCaptureKit Engine

final class NV12CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let config: CaptureConfig
    private let encoder: WebRTCH264Encoder
    private let captureQueue = DispatchQueue(label: "hpmon.nv12.capture", qos: .userInteractive)
    private var stream: SCStream?

    init(config: CaptureConfig, encoder: WebRTCH264Encoder) {
        self.config = config
        self.encoder = encoder
    }

    func start(targetDisplayID: CGDirectDisplayID?) async throws {
        var chosen: SCDisplay?
        for attempt in 1...12 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let tid = targetDisplayID {
                if let match = content.displays.first(where: { $0.displayID == tid }) {
                    chosen = match
                    break
                }
                if attempt < 12 { try await Task.sleep(nanoseconds: 250_000_000) }
            } else {
                chosen = content.displays.first
                break
            }
        }
        guard let display = chosen else {
            throw NSError(domain: "Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Displey topilmadi (Screen Recording ruxsatini tekshiring)."])
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scCfg = SCStreamConfiguration()
        scCfg.width = config.width
        scCfg.height = config.height
        scCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps * 2))
        scCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        scCfg.colorSpaceName = CGColorSpace.sRGB
        scCfg.showsCursor = true
        scCfg.queueDepth = 3
        if #available(macOS 13.0, *) {
            scCfg.capturesAudio = false
        }

        let s = SCStream(filter: filter, configuration: scCfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await s.startCapture()
        self.stream = s
        logErr("[*] NV12 Full-Range Capture (60Hz VSync-locked, queueDepth=3) ishga tushdi: ID=\(display.displayID) (\(config.width)x\(config.height))")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = atts.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        encoder.encode(pixelBuffer: pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        logErr("[!] Capture to'xtadi: \(error.localizedDescription)")
    }
}

// MARK: - Main

signal(SIGPIPE, SIG_IGN)
setpriority(PRIO_PROCESS, 0, -5)

let cfg = CaptureConfig.parse()
let writer = PipeWriter()

var virtualDisplay: CGVirtualDisplay?
var targetID: CGDirectDisplayID? = nil
if !cfg.mirror {
    if let vd = createVirtualDisplay(width: cfg.width, height: cfg.height, fps: cfg.fps) {
        virtualDisplay = vd
        targetID = vd.displayID
        logErr("[+] Virtual monitor yaratildi: 'HP All-in-One Monitor' (ID=\(vd.displayID))")
    } else {
        logErr("[!] Virtual monitor yaratib bo'lmadi, asosiy ekran uzatiladi.")
    }
}

guard let encoder = WebRTCH264Encoder(width: cfg.width, height: cfg.height, fps: cfg.fps, bitrate: cfg.bitrate, writer: writer) else {
    logErr("[!] VideoToolbox H.264 encoder yaratib bo'lmadi.")
    exit(1)
}
encoder.setActive(false)
logErr("[+] VideoToolbox H.264 High CABAC Encoder tayyor (\(cfg.bitrate / 1_000_000) Mbps @ \(cfg.fps) FPS)")

DispatchQueue.global(qos: .userInteractive).async {
    var byte: UInt8 = 0
    while Darwin.read(STDIN_FILENO, &byte, 1) == 1 {
        switch byte {
        case UInt8(ascii: "A"):
            encoder.setActive(true)
        case UInt8(ascii: "I"):
            encoder.setActive(false)
        case UInt8(ascii: "K"):
            encoder.requestKeyframe()
        default:
            break
        }
    }
}

let engine = NV12CaptureEngine(config: cfg, encoder: encoder)
Task {
    do {
        try await engine.start(targetDisplayID: targetID)
    } catch {
        logErr("[!] Capture xatoligi: \(error.localizedDescription)")
        exit(1)
    }
}

let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
signal(SIGINT, SIG_IGN)
sigInt.setEventHandler { virtualDisplay = nil; exit(0) }
sigInt.resume()

let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
signal(SIGTERM, SIG_IGN)
sigTerm.setEventHandler { virtualDisplay = nil; exit(0) }
sigTerm.resume()

RunLoop.main.run()

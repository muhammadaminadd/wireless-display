import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import CommonCrypto

// MARK: - WebSocket (RFC 6455) Helpers

func webSocketAcceptKey(clientKey: String) -> String {
    let magic = clientKey.trimmingCharacters(in: .whitespacesAndNewlines) + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    let data = Data(magic.utf8)
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    data.withUnsafeBytes { raw in
        _ = CC_SHA1(raw.baseAddress, CC_LONG(data.count), &digest)
    }
    return Data(digest).base64EncodedString()
}

func wrapWebSocketBinary(_ payload: Data) -> Data {
    let len = payload.count
    var out = Data(capacity: 10 + len)
    out.append(0x82) // FIN=1, opcode=2 (binary)
    if len < 126 {
        out.append(UInt8(len))
    } else if len <= 65535 {
        out.append(126)
        var l16 = UInt16(len).bigEndian
        withUnsafeBytes(of: &l16) { out.append(contentsOf: $0) }
    } else {
        out.append(127)
        var l64 = UInt64(len).bigEndian
        withUnsafeBytes(of: &l64) { out.append(contentsOf: $0) }
    }
    out.append(payload)
    return out
}

// MARK: - Minimal ISO BMFF (fMP4) Muxer for MSE

private extension Data {
    mutating func appendBE(_ value: UInt16) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func appendBE(_ value: UInt32) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func appendBE(_ value: UInt64) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func appendBox(_ type: String, body: Data) {
        let size = UInt32(8 + body.count)
        appendBE(size)
        append(contentsOf: type.utf8.prefix(4))
        append(body)
    }
    mutating func appendFullBox(_ type: String, version: UInt8, flags: UInt32, body: Data) {
        var full = Data(capacity: 4 + body.count)
        full.append(version)
        full.append(UInt8((flags >> 16) & 0xFF))
        full.append(UInt8((flags >> 8) & 0xFF))
        full.append(UInt8(flags & 0xFF))
        full.append(body)
        appendBox(type, body: full)
    }
}

final class FMP4Muxer {
    let width: UInt16
    let height: UInt16
    let fps: Int
    let timescale: UInt32 = 90_000
    private var seqNum: UInt32 = 1
    private var decodeTime: UInt64 = 0

    init(width: Int, height: Int, fps: Int) {
        self.width = UInt16(width)
        self.height = UInt16(height)
        self.fps = max(1, fps)
    }

    func buildInitSegment(sps: Data, pps: Data) -> Data {
        var out = Data()

        // ftyp
        var ftyp = Data()
        ftyp.append(contentsOf: "isom".utf8)
        ftyp.appendBE(UInt32(0x200))
        ftyp.append(contentsOf: "isomiso5avc1mp41".utf8)
        out.appendBox("ftyp", body: ftyp)

        // mvhd
        var mvhd = Data()
        mvhd.appendBE(UInt32(0)) // creation
        mvhd.appendBE(UInt32(0)) // modification
        mvhd.appendBE(timescale)
        mvhd.appendBE(UInt32(0)) // duration
        mvhd.appendBE(UInt32(0x00010000)) // rate 1.0
        mvhd.appendBE(UInt16(0x0100)) // volume 1.0
        mvhd.append(Data(count: 10)) // reserved
        // unity matrix
        let matrix: [UInt32] = [0x00010000, 0, 0, 0, 0x00010000, 0, 0, 0, 0x40000000]
        for m in matrix { mvhd.appendBE(m) }
        mvhd.append(Data(count: 24)) // pre_defined
        mvhd.appendBE(UInt32(2)) // next_track_ID

        // tkhd
        var tkhd = Data()
        tkhd.appendBE(UInt32(0)) // creation
        tkhd.appendBE(UInt32(0)) // modification
        tkhd.appendBE(UInt32(1)) // track_ID
        tkhd.appendBE(UInt32(0)) // reserved
        tkhd.appendBE(UInt32(0)) // duration
        tkhd.append(Data(count: 8)) // reserved
        tkhd.appendBE(UInt16(0)) // layer
        tkhd.appendBE(UInt16(0)) // alternate_group
        tkhd.appendBE(UInt16(0)) // volume
        tkhd.appendBE(UInt16(0)) // reserved
        for m in matrix { tkhd.appendBE(m) }
        tkhd.appendBE(UInt32(width) << 16)
        tkhd.appendBE(UInt32(height) << 16)

        // mdhd
        var mdhd = Data()
        mdhd.appendBE(UInt32(0))
        mdhd.appendBE(UInt32(0))
        mdhd.appendBE(timescale)
        mdhd.appendBE(UInt32(0))
        mdhd.appendBE(UInt16(0x55C4)) // 'und'
        mdhd.appendBE(UInt16(0))

        // hdlr
        var hdlr = Data()
        hdlr.appendBE(UInt32(0))
        hdlr.append(contentsOf: "vide".utf8)
        hdlr.append(Data(count: 12))
        hdlr.append(contentsOf: "VideoHandler\0".utf8)

        // vmhd
        var vmhd = Data()
        vmhd.append(Data(count: 8))

        // dinf -> dref -> url
        var urlBox = Data()
        urlBox.appendFullBox("url ", version: 0, flags: 1, body: Data())
        var dref = Data()
        dref.appendBE(UInt32(1))
        dref.append(urlBox)
        var dinf = Data()
        dinf.appendFullBox("dref", version: 0, flags: 0, body: dref)

        // avcC
        let profile: UInt8 = sps.count > 1 ? sps[1] : 0x42
        let compat: UInt8  = sps.count > 2 ? sps[2] : 0x00
        let level: UInt8   = sps.count > 3 ? sps[3] : 0x2A
        var avcC = Data()
        avcC.append(1) // configurationVersion
        avcC.append(profile)
        avcC.append(compat)
        avcC.append(level)
        avcC.append(0xFF) // 4-byte NAL length size minus 1
        avcC.append(0xE1) // 1 SPS
        avcC.appendBE(UInt16(sps.count))
        avcC.append(sps)
        avcC.append(1) // 1 PPS
        avcC.appendBE(UInt16(pps.count))
        avcC.append(pps)

        // avc1
        var avc1 = Data()
        avc1.append(Data(count: 6)) // reserved
        avc1.appendBE(UInt16(1)) // data_reference_index
        avc1.append(Data(count: 16)) // pre_defined + reserved
        avc1.appendBE(width)
        avc1.appendBE(height)
        avc1.appendBE(UInt32(0x00480000)) // horizresolution 72 dpi
        avc1.appendBE(UInt32(0x00480000)) // vertresolution 72 dpi
        avc1.appendBE(UInt32(0)) // reserved
        avc1.appendBE(UInt16(1)) // frame_count
        avc1.append(Data(count: 32)) // compressorname
        avc1.appendBE(UInt16(0x0018)) // depth
        avc1.appendBE(UInt16(0xFFFF)) // pre_defined = -1
        avc1.appendBox("avcC", body: avcC)

        // stsd
        var stsd = Data()
        stsd.appendBE(UInt32(1))
        stsd.appendBox("avc1", body: avc1)

        // stbl
        var stbl = Data()
        stbl.appendFullBox("stsd", version: 0, flags: 0, body: stsd)
        var zeroCount = Data()
        zeroCount.appendBE(UInt32(0))
        stbl.appendFullBox("stts", version: 0, flags: 0, body: zeroCount)
        stbl.appendFullBox("stsc", version: 0, flags: 0, body: zeroCount)
        var stsz = Data()
        stsz.appendBE(UInt32(0))
        stsz.appendBE(UInt32(0))
        stbl.appendFullBox("stsz", version: 0, flags: 0, body: stsz)
        stbl.appendFullBox("stco", version: 0, flags: 0, body: zeroCount)

        // minf
        var minf = Data()
        minf.appendFullBox("vmhd", version: 0, flags: 1, body: vmhd)
        minf.appendBox("dinf", body: dinf)
        minf.appendBox("stbl", body: stbl)

        // mdia
        var mdia = Data()
        mdia.appendFullBox("mdhd", version: 0, flags: 0, body: mdhd)
        mdia.appendFullBox("hdlr", version: 0, flags: 0, body: hdlr)
        mdia.appendBox("minf", body: minf)

        // trak
        var trak = Data()
        trak.appendFullBox("tkhd", version: 0, flags: 3, body: tkhd)
        trak.appendBox("mdia", body: mdia)

        // mvex -> trex
        var trex = Data()
        trex.appendBE(UInt32(1)) // track_ID
        trex.appendBE(UInt32(1)) // default_sample_description_index
        trex.appendBE(UInt32(timescale / UInt32(fps))) // default_sample_duration
        trex.appendBE(UInt32(0)) // default_sample_size
        trex.appendBE(UInt32(0)) // default_sample_flags
        var mvex = Data()
        mvex.appendFullBox("trex", version: 0, flags: 0, body: trex)

        // moov
        var moov = Data()
        moov.appendFullBox("mvhd", version: 0, flags: 0, body: mvhd)
        moov.appendBox("trak", body: trak)
        moov.appendBox("mvex", body: mvex)
        out.appendBox("moov", body: moov)

        return out
    }

    func buildMediaSegment(avccData: Data, isKeyframe: Bool) -> Data {
        let sampleDuration = timescale / UInt32(fps)
        let currentSeq = seqNum
        seqNum += 1
        let baseDT = decodeTime
        decodeTime += UInt64(sampleDuration)

        // mfhd
        var mfhd = Data()
        mfhd.appendBE(currentSeq)
        var mfhdBox = Data()
        mfhdBox.appendFullBox("mfhd", version: 0, flags: 0, body: mfhd)

        // tfhd (flags = default-base-is-moof = 0x020000)
        var tfhd = Data()
        tfhd.appendBE(UInt32(1)) // track_ID
        var tfhdBox = Data()
        tfhdBox.appendFullBox("tfhd", version: 0, flags: 0x020000, body: tfhd)

        // tfdt (version 1, 64-bit baseMediaDecodeTime)
        var tfdt = Data()
        tfdt.appendBE(baseDT)
        var tfdtBox = Data()
        tfdtBox.appendFullBox("tfdt", version: 1, flags: 0, body: tfdt)

        // Calculate moof size to compute trun data_offset (moofSize + 8)
        // trun box size = 8 (box hdr) + 4 (ver/flags) + 4 (sample_count) + 4 (data_offset) + 12 (dur+size+flags) = 32
        let trunBoxSize = 32
        let trafBoxSize = 8 + tfhdBox.count + tfdtBox.count + trunBoxSize
        let moofBoxSize = 8 + mfhdBox.count + trafBoxSize
        let dataOffset = UInt32(moofBoxSize + 8)

        // trun (flags = 0x000701: data-offset | sample-duration | sample-size | sample-flags)
        var trun = Data()
        trun.appendBE(UInt32(1)) // sample_count
        trun.appendBE(dataOffset)
        trun.appendBE(sampleDuration)
        trun.appendBE(UInt32(avccData.count))
        trun.appendBE(isKeyframe ? UInt32(0x02000000) : UInt32(0x01010000))
        var trunBox = Data()
        trunBox.appendFullBox("trun", version: 0, flags: 0x000701, body: trun)

        var trafBody = Data(capacity: tfhdBox.count + tfdtBox.count + trunBox.count)
        trafBody.append(tfhdBox)
        trafBody.append(tfdtBox)
        trafBody.append(trunBox)
        var trafBox = Data()
        trafBox.appendBox("traf", body: trafBody)

        var moofBody = Data(capacity: mfhdBox.count + trafBox.count)
        moofBody.append(mfhdBox)
        moofBody.append(trafBox)

        var segment = Data(capacity: moofBoxSize + 8 + avccData.count)
        segment.appendBox("moof", body: moofBody)
        segment.appendBox("mdat", body: avccData)
        return segment
    }
}

// MARK: - VideoToolbox Hardware H.264 Encoder

final class H264HardwareEncoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private let muxer: FMP4Muxer
    private let width: Int
    private let height: Int
    private let fps: Int
    private let bitrate: Int

    private let lock = NSLock()
    private var initSegmentData: Data?
    private var forceNextKeyframe = true
    private var frameIndex: Int64 = 0

    var onSegment: ((Data, Bool, Data?) -> Void)? // (mediaSegment, isKeyframe, initSegment)

    var cachedInitSegment: Data? {
        lock.lock()
        defer { lock.unlock() }
        return initSegmentData
    }

    init?(width: Int, height: Int, fps: Int, bitrate: Int = 12_000_000) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.muxer = FMP4Muxer(width: width, height: height, fps: fps)

        var sess: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: h264OutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sess
        )
        guard status == noErr, let s = sess else {
            return nil
        }
        self.session = s

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        let byteLimit = bitrate / 8
        let limits: [NSNumber] = [NSNumber(value: byteLimit * 2), NSNumber(value: 1)]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func requestKeyframe() {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer) {
        guard let s = session else { return }

        lock.lock()
        let forceKF = forceNextKeyframe
        forceNextKeyframe = false
        let idx = frameIndex
        frameIndex += 1
        lock.unlock()

        let pts = CMTime(value: idx, timescale: CMTimeScale(fps))
        let dur = CMTime(value: 1, timescale: CMTimeScale(fps))
        var frameProps: CFDictionary? = nil
        if forceKF {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }

        VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: dur,
            frameProperties: frameProps,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
    }

    fileprivate func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        // Extract SPS/PPS on keyframes and build fMP4 init segment
        var currentInit: Data?
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsSize: Int = 0
            var ppsPtr: UnsafePointer<UInt8>?
            var ppsSize: Int = 0
            let s1 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            let s2 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            if s1 == noErr, s2 == noErr, let sp = spsPtr, let pp = ppsPtr {
                let sps = Data(bytes: sp, count: spsSize)
                let pps = Data(bytes: pp, count: ppsSize)
                let initSeg = muxer.buildInitSegment(sps: sps, pps: pps)
                lock.lock()
                initSegmentData = initSeg
                currentInit = initSeg
                lock.unlock()
            }
        } else {
            lock.lock()
            currentInit = initSegmentData
            lock.unlock()
        }

        guard let blockBuf = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLen: Int = 0
        var dataPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(blockBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
              let ptr = dataPtr, totalLen > 0 else {
            return
        }

        let avccData = Data(bytes: ptr, count: totalLen)
        let segment = muxer.buildMediaSegment(avccData: avccData, isKeyframe: isKeyframe)
        onSegment?(segment, isKeyframe, currentInit)
    }

    func stop() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }
}

private func h264OutputCallback(
    outputCallbackRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
) {
    guard status == noErr, let sb = sampleBuffer, let refCon = outputCallbackRefCon else { return }
    let encoder = Unmanaged<H264HardwareEncoder>.fromOpaque(refCon).takeUnretainedValue()
    encoder.handleEncodedSample(sb)
}

import Foundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import Darwin

// MARK: - CLI Configuration

struct Config {
    var width: Int = 1920
    var height: Int = 1080
    var fps: Int = 60
    var quality: Float = 0.78
    var tcpPort: UInt16 = 48901
    var httpPort: UInt16 = 48902
    var udpPort: UInt16 = 48900
    var mirror: Bool = false
    var hiDPI: Bool = false

    static func parse() -> Config {
        var cfg = Config()
        let args = CommandLine.arguments
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--width", "-w":
                if i + 1 < args.count, let v = Int(args[i + 1]), v >= 640 && v <= 3840 {
                    cfg.width = v; i += 1
                }
            case "--height", "-h":
                if i + 1 < args.count, let v = Int(args[i + 1]), v >= 480 && v <= 2160 {
                    cfg.height = v; i += 1
                }
            case "--fps":
                if i + 1 < args.count, let v = Int(args[i + 1]), v >= 10 && v <= 120 {
                    cfg.fps = v; i += 1
                }
            case "--quality", "-q":
                if i + 1 < args.count, let v = Float(args[i + 1]), v >= 0.1 && v <= 1.0 {
                    cfg.quality = v; i += 1
                }
            case "--port", "-p":
                if i + 1 < args.count, let v = UInt16(args[i + 1]) {
                    cfg.tcpPort = v; i += 1
                }
            case "--mirror":
                cfg.mirror = true
            case "--hidpi":
                cfg.hiDPI = true
            case "--help":
                print("""
                HP Monitor - MacBook Screen Sender
                Usage: mac-sender [options]
                  --width, -w <px>     Monitor width (default: 1920)
                  --height, -h <px>    Monitor height (default: 1080)
                  --fps <n>            Target FPS (default: 60)
                  --quality, -q <f>    JPEG quality 0.1-1.0 (default: 0.78)
                  --port, -p <port>    TCP stream port (default: 48901)
                  --mirror             Mirror main MacBook display instead of creating virtual monitor
                  --hidpi              Enable HiDPI mode for virtual monitor
                """)
                exit(0)
            default:
                break
            }
            i += 1
        }
        return cfg
    }
}

// MARK: - Network Helpers

func getLocalIPAddresses() -> [String] {
    var addresses: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return addresses }
    defer { freeifaddrs(ifaddr) }

    var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
    while let current = ptr {
        let flags = Int32(current.pointee.ifa_flags)
        let isUp = (flags & IFF_UP) != 0
        let isLoopback = (flags & IFF_LOOPBACK) != 0
        if isUp && !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: hostname)
                if !ip.hasPrefix("169.254.") {
                    addresses.append(ip)
                }
            }
        }
        ptr = current.pointee.ifa_next
    }
    return addresses
}

func sendAll(fd: Int32, data: Data) -> Bool {
    return data.withUnsafeBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return true }
        var totalSent = 0
        let count = rawBuf.count
        while totalSent < count {
            let n = Darwin.send(fd, base.advanced(by: totalSent), count - totalSent, 0)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            totalSent += n
        }
        return true
    }
}

// MARK: - Frame Packet

struct EncodedFrame {
    let packet: Data // 12-byte header + JPEG payload (for hp-monitor.exe)
    let mjpeg: Data  // multipart/x-mixed-replace chunk (for browser)
}

func buildFramePacket(jpegData: Data, width: UInt16, height: UInt16) -> Data {
    var packet = Data(capacity: 12 + jpegData.count)
    // Magic "HPMF"
    packet.append(contentsOf: [0x48, 0x50, 0x4D, 0x46])
    // Payload length (big-endian uint32)
    var lenBE = UInt32(jpegData.count).bigEndian
    withUnsafeBytes(of: &lenBE) { packet.append(contentsOf: $0) }
    // Width & Height (big-endian uint16)
    var wBE = width.bigEndian
    var hBE = height.bigEndian
    withUnsafeBytes(of: &wBE) { packet.append(contentsOf: $0) }
    withUnsafeBytes(of: &hBE) { packet.append(contentsOf: $0) }
    // JPEG bytes
    packet.append(jpegData)
    return packet
}

func buildMJPEGChunk(jpegData: Data) -> Data {
    let header = "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpegData.count)\r\n\r\n"
    var chunk = Data(capacity: header.utf8.count + jpegData.count + 2)
    chunk.append(contentsOf: header.utf8)
    chunk.append(jpegData)
    chunk.append(contentsOf: [0x0D, 0x0A])
    return chunk
}

// MARK: - TCP Client Session (Drop-Oldest Low-Latency Queue)

enum ClientMode {
    case binary
    case mjpeg
}

final class ClientSession: @unchecked Sendable {
    let id: Int
    let fd: Int32
    let peerAddr: String
    let mode: ClientMode

    private let lock = NSLock()
    private var pendingFrame: EncodedFrame?
    private var isSending = false
    private var closed = false
    private let sendQueue: DispatchQueue
    private let onDisconnect: (Int) -> Void

    init(id: Int, fd: Int32, peerAddr: String, mode: ClientMode = .binary, onDisconnect: @escaping (Int) -> Void) {
        self.id = id
        self.fd = fd
        self.peerAddr = peerAddr
        self.mode = mode
        self.onDisconnect = onDisconnect
        self.sendQueue = DispatchQueue(label: "hpmon.client.\(id)", qos: .userInteractive)

        var flag: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &flag, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var sndBuf: Int32 = 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
    }

    func enqueue(frame: EncodedFrame) {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        pendingFrame = frame
        if isSending {
            lock.unlock()
            return
        }
        isSending = true
        lock.unlock()

        sendQueue.async { [weak self] in
            self?.drainLoop()
        }
    }

    private func drainLoop() {
        while true {
            lock.lock()
            if closed {
                isSending = false
                lock.unlock()
                return
            }
            guard let frame = pendingFrame else {
                isSending = false
                lock.unlock()
                return
            }
            pendingFrame = nil
            lock.unlock()

            let payload = (mode == .mjpeg) ? frame.mjpeg : frame.packet
            if !sendAll(fd: fd, data: payload) {
                close()
                return
            }
        }
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        pendingFrame = nil
        lock.unlock()

        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        onDisconnect(id)
    }
}

// MARK: - WebSocket H.264 Client Session

final class WSClientSession: @unchecked Sendable {
    let id: Int
    let fd: Int32
    let peerAddr: String

    private let lock = NSLock()
    private var queue: [Data] = []
    private var isSending = false
    private var closed = false
    private var sentInit = false
    private var waitingForKeyframe = true
    private let sendQueue: DispatchQueue
    private let onDisconnect: (Int) -> Void
    private let onNeedKeyframe: () -> Void

    init(id: Int, fd: Int32, peerAddr: String, onDisconnect: @escaping (Int) -> Void, onNeedKeyframe: @escaping () -> Void) {
        self.id = id
        self.fd = fd
        self.peerAddr = peerAddr
        self.onDisconnect = onDisconnect
        self.onNeedKeyframe = onNeedKeyframe
        self.sendQueue = DispatchQueue(label: "hpmon.ws.\(id)", qos: .userInteractive)

        var flag: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &flag, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var sndBuf: Int32 = 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))
    }

    func enqueueSegment(segment: Data, isKeyframe: Bool, initSegment: Data?) {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }

        if !sentInit {
            guard let initSeg = initSegment, isKeyframe else {
                lock.unlock()
                return
            }
            sentInit = true
            waitingForKeyframe = false
            queue.append(wrapWebSocketBinary(initSeg))
            queue.append(wrapWebSocketBinary(segment))
        } else {
            if waitingForKeyframe {
                if !isKeyframe {
                    lock.unlock()
                    return
                }
                waitingForKeyframe = false
            }
            // If network backs up (>12 frames queued), drop backlog and wait for next keyframe
            if queue.count > 12 {
                queue.removeAll(keepingCapacity: true)
                waitingForKeyframe = true
                lock.unlock()
                onNeedKeyframe()
                return
            }
            queue.append(wrapWebSocketBinary(segment))
        }

        if isSending {
            lock.unlock()
            return
        }
        isSending = true
        lock.unlock()

        sendQueue.async { [weak self] in
            self?.drainLoop()
        }
    }

    private func drainLoop() {
        while true {
            lock.lock()
            if closed || queue.isEmpty {
                isSending = false
                lock.unlock()
                return
            }
            let payload = queue.removeFirst()
            lock.unlock()

            if !sendAll(fd: fd, data: payload) {
                close()
                return
            }
        }
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        queue.removeAll()
        lock.unlock()

        Darwin.shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
        onDisconnect(id)
    }
}

// MARK: - TCP + UDP Server Manager

final class StreamServer: @unchecked Sendable {
    private let config: Config
    private let lock = NSLock()
    private var clients: [Int: ClientSession] = [:]
    private var wsClients: [Int: WSClientSession] = [:]
    private var nextClientID = 1
    private var tcpFD: Int32 = -1
    private var httpFD: Int32 = -1
    private var udpFD: Int32 = -1
    private var running = true
    private var lastFrame: EncodedFrame?

    var onNeedKeyframe: (() -> Void)?

    var hasClients: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !clients.isEmpty || !wsClients.isEmpty
    }

    var hasJPEGClients: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !clients.isEmpty
    }

    var hasH264Clients: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !wsClients.isEmpty
    }

    init(config: Config) {
        self.config = config
    }

    func start() throws {
        try startTCPServer()
        try startHTTPServer()
        startUDPDiscovery()
    }

    private func startTCPServer() throws {
        tcpFD = socket(AF_INET, SOCK_STREAM, 0)
        guard tcpFD >= 0 else {
            throw NSError(domain: "StreamServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "TCP socket yaratib bo'lmadi"])
        }

        var reuse: Int32 = 1
        setsockopt(tcpFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = config.tcpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(tcpFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(tcpFD)
            throw NSError(domain: "StreamServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "TCP port \(config.tcpPort) band"])
        }

        guard Darwin.listen(tcpFD, 8) == 0 else {
            Darwin.close(tcpFD)
            throw NSError(domain: "StreamServer", code: 3, userInfo: [NSLocalizedDescriptionKey: "TCP listen xatoligi"])
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    private func acceptLoop() {
        while running {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(tcpFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                if errno == EINTR { continue }
                usleep(50_000)
                continue
            }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &clientAddr.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let ipStr = String(cString: ipBuf)

            lock.lock()
            let cid = nextClientID
            nextClientID += 1
            let cachedFrame = lastFrame
            let session = ClientSession(id: cid, fd: clientFD, peerAddr: ipStr) { [weak self] disconnectedID in
                self?.removeClient(id: disconnectedID, peer: ipStr)
            }
            clients[cid] = session
            let count = clients.count
            lock.unlock()

            print("[+] HP Monitor ulandi: \(ipStr) (jami: \(count))")
            if let f = cachedFrame {
                session.enqueue(frame: f)
            }
        }
    }

    private func removeClient(id: Int, peer: String) {
        lock.lock()
        let existed = clients.removeValue(forKey: id) != nil
        let count = clients.count
        lock.unlock()
        if existed {
            print("[-] HP Monitor uzildi: \(peer) (qolgan: \(count))")
        }
    }

    func broadcast(frame: EncodedFrame) {
        lock.lock()
        lastFrame = frame
        let activeClients = Array(clients.values)
        lock.unlock()

        for client in activeClients {
            client.enqueue(frame: frame)
        }
    }

    func broadcastH264(segment: Data, isKeyframe: Bool, initSegment: Data?) {
        lock.lock()
        let activeWS = Array(wsClients.values)
        lock.unlock()

        for ws in activeWS {
            ws.enqueueSegment(segment: segment, isKeyframe: isKeyframe, initSegment: initSegment)
        }
    }

    private func removeWSClient(id: Int, peer: String) {
        lock.lock()
        let existed = wsClients.removeValue(forKey: id) != nil
        let count = wsClients.count
        lock.unlock()
        if existed {
            print("[-] H.264 60FPS Monitor uzildi: \(peer) (qolgan: \(count))")
        }
    }

    private func startHTTPServer() throws {
        httpFD = socket(AF_INET, SOCK_STREAM, 0)
        guard httpFD >= 0 else { return }

        var reuse: Int32 = 1
        setsockopt(httpFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = config.httpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(httpFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(httpFD, 16) == 0 else {
            Darwin.close(httpFD)
            httpFD = -1
            return
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.httpAcceptLoop()
        }
    }

    private func httpAcceptLoop() {
        while running {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(httpFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                if errno == EINTR { continue }
                usleep(50_000)
                continue
            }

            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &clientAddr.sin_addr, &ipBuf, socklen_t(INET_ADDRSTRLEN))
            let ipStr = String(cString: ipBuf)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleHTTPClient(fd: clientFD, peerAddr: ipStr)
            }
        }
    }

    private func handleHTTPClient(fd: Int32, peerAddr: String) {
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        guard n > 0, let req = String(bytes: buf[0..<n], encoding: .utf8) else {
            Darwin.close(fd)
            return
        }

        let firstLine = req.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"

        if path.hasPrefix("/ws") {
            // Parse Sec-WebSocket-Key
            var wsKey: String?
            for line in req.components(separatedBy: "\r\n") {
                if line.lowercased().hasPrefix("sec-websocket-key:") {
                    wsKey = line.dropFirst("sec-websocket-key:".count).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            guard let key = wsKey else {
                Darwin.close(fd)
                return
            }
            let accept = webSocketAcceptKey(clientKey: key)
            let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            guard sendAll(fd: fd, data: Data(upgrade.utf8)) else {
                Darwin.close(fd)
                return
            }

            lock.lock()
            let cid = nextClientID
            nextClientID += 1
            let session = WSClientSession(
                id: cid,
                fd: fd,
                peerAddr: peerAddr,
                onDisconnect: { [weak self] disconnectedID in
                    self?.removeWSClient(id: disconnectedID, peer: peerAddr)
                },
                onNeedKeyframe: { [weak self] in
                    self?.onNeedKeyframe?()
                }
            )
            wsClients[cid] = session
            let count = wsClients.count
            lock.unlock()

            print("[+] H.264 60FPS Monitor ulandi: \(peerAddr) (jami: \(count))")
            onNeedKeyframe?()
            return
        }

        if path.hasPrefix("/stream") {
            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-cache, no-store, must-revalidate\r\nPragma: no-cache\r\nConnection: close\r\n\r\n"
            guard sendAll(fd: fd, data: Data(hdr.utf8)) else {
                Darwin.close(fd)
                return
            }

            lock.lock()
            let cid = nextClientID
            nextClientID += 1
            let cachedFrame = lastFrame
            let session = ClientSession(id: cid, fd: fd, peerAddr: peerAddr, mode: .mjpeg) { [weak self] disconnectedID in
                self?.removeClient(id: disconnectedID, peer: "\(peerAddr) (Web)")
            }
            clients[cid] = session
            let count = clients.count
            lock.unlock()

            print("[+] Web Monitor ulandi: \(peerAddr) (jami: \(count))")
            if let f = cachedFrame {
                session.enqueue(frame: f)
            }
            return
        }

        let html = """
        <!doctype html>
        <html lang="uz">
        <head>
          <meta charset="utf-8">
          <title>HP Monitor (60 FPS H.264)</title>
          <style>
            html, body { margin:0; padding:0; width:100%; height:100%; background:#000; overflow:hidden; font-family:system-ui,-apple-system,Segoe UI,sans-serif; }
            #video { width:100vw; height:100vh; object-fit:contain; display:block; background:#000; }
            #hint { position:fixed; top:16px; left:50%; transform:translateX(-50%); background:rgba(0,0,0,.78); color:#fff; padding:10px 20px; border-radius:999px; font-size:14px; border:1px solid rgba(255,255,255,.22); cursor:pointer; transition:opacity .4s; z-index:10; }
            .hide-cursor, .hide-cursor * { cursor:none !important; }
          </style>
        </head>
        <body>
          <div id="hint">H.264 60 FPS — To'liq ekran uchun bosing (yoki F11)</div>
          <video id="video" autoplay muted playsinline></video>
          <script>
            const hint = document.getElementById('hint');
            const video = document.getElementById('video');
            let hideTimer;

            function goFS() {
              if (!document.fullscreenElement) {
                document.documentElement.requestFullscreen?.().catch(()=>{});
              }
              video.play().catch(()=>{});
              hint.style.opacity = '0';
              setTimeout(() => hint.style.display = 'none', 400);
            }
            document.addEventListener('click', goFS);
            document.addEventListener('keydown', e => {
              if (e.key === 'f' || e.key === 'F') goFS();
            });
            document.addEventListener('mousemove', () => {
              document.body.classList.remove('hide-cursor');
              clearTimeout(hideTimer);
              hideTimer = setTimeout(() => document.body.classList.add('hide-cursor'), 2500);
            });
            setTimeout(() => { hint.style.opacity = '0'; }, 4500);

            function startH264() {
              const mime = 'video/mp4; codecs="avc1.4d002a"';
              if (!window.MediaSource || !MediaSource.isTypeSupported(mime)) {
                // Fallback to MJPEG if browser doesn't support MSE H.264
                const img = document.createElement('img');
                img.src = '/stream';
                img.style.cssText = 'width:100vw;height:100vh;object-fit:contain;display:block;';
                video.replaceWith(img);
                return;
              }

              const ms = new MediaSource();
              video.src = URL.createObjectURL(ms);

              ms.addEventListener('sourceopen', () => {
                const sb = ms.addSourceBuffer(mime);
                sb.mode = 'segments';
                const queue = [];
                let ws;

                function pump() {
                  if (sb.updating || queue.length === 0) return;
                  try {
                    sb.appendBuffer(queue.shift());
                  } catch (e) {
                    queue.length = 0;
                    ws?.close();
                  }
                }

                sb.addEventListener('updateend', () => {
                  if (video.buffered.length > 0) {
                    const end = video.buffered.end(video.buffered.length - 1);
                    const start = video.buffered.start(0);
                    const lag = end - video.currentTime;
                    if (video.currentTime < start || lag > 0.40) {
                      video.currentTime = Math.max(start, end - 0.04);
                      video.playbackRate = 1.0;
                    } else if (lag > 0.12) {
                      video.playbackRate = 1.25;
                    } else if (lag > 0.05) {
                      video.playbackRate = 1.08;
                    } else if (video.playbackRate !== 1.0) {
                      video.playbackRate = 1.0;
                    }
                    if (end - start > 8 && !sb.updating) {
                      try { sb.remove(start, end - 2); } catch (_) {}
                    }
                  }
                  if (video.paused) video.play().catch(()=>{});
                  pump();
                });

                const proto = location.protocol === 'https:' ? 'wss://' : 'ws://';
                ws = new WebSocket(proto + location.host + '/ws');
                ws.binaryType = 'arraybuffer';
                ws.onmessage = ev => {
                  queue.push(new Uint8Array(ev.data));
                  pump();
                };
                ws.onclose = () => {
                  setTimeout(startH264, 1000);
                };
              });
            }

            startH264();
          </script>
        </body>
        </html>
        """
        let body = Data(html.utf8)
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        _ = sendAll(fd: fd, data: Data(resp.utf8))
        _ = sendAll(fd: fd, data: body)
        Darwin.close(fd)
    }

    private func startUDPDiscovery() {
        udpFD = socket(AF_INET, SOCK_DGRAM, 0)
        guard udpFD >= 0 else { return }

        var reuse: Int32 = 1
        setsockopt(udpFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(udpFD, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var broadcastEnable: Int32 = 1
        setsockopt(udpFD, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, socklen_t(MemoryLayout<Int32>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = config.udpPort.bigEndian
        bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY)

        _ = withUnsafePointer(to: &bindAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(udpFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        let hostName = Host.current().localizedName ?? "MacBook"
        let payload = "HPMON_DISCOVER|\(config.tcpPort)|\(config.width)x\(config.height)|\(hostName)"
        let payloadData = Data(payload.utf8)

        // 1) Respond immediately to HPMON_FIND probes from Windows
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            var buf = [UInt8](repeating: 0, count: 256)
            while self.running {
                var senderAddr = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &senderAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.recvfrom(self.udpFD, &buf, buf.count, 0, $0, &senderLen)
                    }
                }
                if n <= 0 {
                    if !self.running { break }
                    continue
                }
                if let msg = String(bytes: buf[0..<n], encoding: .utf8), msg.hasPrefix("HPMON_FIND") {
                    payloadData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        withUnsafePointer(to: &senderAddr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                _ = Darwin.sendto(self.udpFD, base, raw.count, 0, $0, senderLen)
                            }
                        }
                    }
                }
            }
        }

        // 2) Periodic broadcast every 1s
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            var bcastAddr = sockaddr_in()
            bcastAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bcastAddr.sin_family = sa_family_t(AF_INET)
            bcastAddr.sin_port = self.config.udpPort.bigEndian
            bcastAddr.sin_addr = in_addr(s_addr: INADDR_BROADCAST)

            while self.running {
                payloadData.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    withUnsafePointer(to: &bcastAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            _ = Darwin.sendto(self.udpFD, base, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                sleep(1)
            }
        }
    }

    func stop() {
        running = false
        lock.lock()
        let active = Array(clients.values)
        clients.removeAll()
        let activeWS = Array(wsClients.values)
        wsClients.removeAll()
        lock.unlock()
        for c in active { c.close() }
        for ws in activeWS { ws.close() }
        if tcpFD >= 0 { Darwin.close(tcpFD); tcpFD = -1 }
        if httpFD >= 0 { Darwin.close(httpFD); httpFD = -1 }
        if udpFD >= 0 { Darwin.close(udpFD); udpFD = -1 }
    }
}

// MARK: - Virtual Display Factory

func createVirtualDisplay(width: Int, height: Int, fps: Int, hiDPI: Bool) -> CGVirtualDisplay? {
    let desc = CGVirtualDisplayDescriptor()
    desc.queue = DispatchQueue.main
    desc.name = "HP All-in-One Monitor"
    desc.maxPixelsWide = UInt32(hiDPI ? width * 2 : width)
    desc.maxPixelsHigh = UInt32(hiDPI ? height * 2 : height)
    // Approximate 24-inch 16:9 monitor physical size
    desc.sizeInMillimeters = CGSize(width: 531, height: 299)
    desc.vendorID = 0x1E6D
    desc.productID = 0x5B11
    desc.serialNum = 0x0001
    desc.redPrimary = CGPoint(x: 0.64, y: 0.33)
    desc.greenPrimary = CGPoint(x: 0.30, y: 0.60)
    desc.bluePrimary = CGPoint(x: 0.15, y: 0.06)
    desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)

    guard let display = CGVirtualDisplay(descriptor: desc) else {
        return nil
    }

    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = hiDPI ? 1 : 0
    settings.modes = [
        CGVirtualDisplayMode(width: UInt(width), height: UInt(height), refreshRate: CGFloat(fps)),
        CGVirtualDisplayMode(width: 1920, height: 1080, refreshRate: 60),
        CGVirtualDisplayMode(width: 1600, height: 900, refreshRate: 60),
        CGVirtualDisplayMode(width: 1280, height: 720, refreshRate: 60),
    ]

    guard display.apply(settings) else {
        return nil
    }
    return display
}

// MARK: - ScreenCaptureKit Capture Engine

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let config: Config
    private let server: StreamServer
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let captureQueue = DispatchQueue(label: "hpmon.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var h264Encoder: H264HardwareEncoder?
    private var frameCount: UInt64 = 0
    private var h264FrameCount: UInt64 = 0
    private var h264BytesTotal: Int = 0
    private var lastStatsTime = CFAbsoluteTimeGetCurrent()

    init(config: Config, server: StreamServer) {
        self.config = config
        self.server = server
        self.ciContext = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
        ])
        super.init()
        if let enc = H264HardwareEncoder(width: config.width, height: config.height, fps: config.fps, bitrate: 12_000_000) {
            enc.onSegment = { [weak self] seg, isKF, initSeg in
                guard let self = self else { return }
                self.server.broadcastH264(segment: seg, isKeyframe: isKF, initSegment: initSeg)
                self.h264FrameCount += 1
                self.h264BytesTotal += seg.count
                let now = CFAbsoluteTimeGetCurrent()
                if now - self.lastStatsTime >= 5.0 {
                    let dt = now - self.lastStatsTime
                    let fps = Double(self.h264FrameCount) / dt
                    let mbps = (Double(self.h264BytesTotal) * 8.0 / dt) / 1_000_000.0
                    let avgKB = self.h264FrameCount > 0 ? (self.h264BytesTotal / Int(self.h264FrameCount)) / 1024 : 0
                    print(String(format: "[~] H.264 GPU: %.1f FPS | %.1f Mbps | ~%d KB/kadr", fps, mbps, avgKB))
                    self.h264FrameCount = 0
                    self.h264BytesTotal = 0
                    self.lastStatsTime = now
                }
            }
            self.h264Encoder = enc
            self.server.onNeedKeyframe = { [weak enc] in
                enc?.requestKeyframe()
            }
            print("[+] VideoToolbox H.264 Hardware Encoder tayyor (12 Mbps @ \(config.fps) FPS)")
        }
    }

    func start(targetDisplayID: CGDirectDisplayID?) async throws {
        // Retry a few times while macOS registers the new virtual display
        var chosenDisplay: SCDisplay?
        for attempt in 1...10 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if let tid = targetDisplayID {
                if let match = content.displays.first(where: { $0.displayID == tid }) {
                    chosenDisplay = match
                    break
                }
                if attempt < 10 {
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
            } else {
                chosenDisplay = content.displays.first
                break
            }
        }

        guard let display = chosenDisplay else {
            throw NSError(domain: "Capture", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Displey topilmadi. System Settings -> Privacy & Security -> Screen Recording ruxsatini tekshiring."
            ])
        }

        print("[*] Displey ushlandi: ID=\(display.displayID) (\(display.width)x\(display.height))")

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let scConfig = SCStreamConfiguration()
        scConfig.width = config.width
        scConfig.height = config.height
        scConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        scConfig.pixelFormat = kCVPixelFormatType_32BGRA
        scConfig.showsCursor = true
        scConfig.queueDepth = 3

        let s = SCStream(filter: filter, configuration: scConfig, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await s.startCapture()
        self.stream = s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard server.hasClients else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Check frame status (skip idle/blank frames)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        // 1) Hardware H.264 path (for 60 FPS Web Monitor)
        if server.hasH264Clients, let enc = h264Encoder {
            enc.encode(pixelBuffer: pixelBuffer)
        }

        // 2) JPEG path (only if hp-monitor.exe or /stream MJPEG is connected)
        if server.hasJPEGClients {
            autoreleasepool {
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                let options: [CIImageRepresentationOption: Any] = [
                    kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: config.quality
                ]
                guard let jpegData = ciContext.jpegRepresentation(of: ciImage, colorSpace: colorSpace, options: options) else {
                    return
                }

                let w = UInt16(CVPixelBufferGetWidth(pixelBuffer))
                let h = UInt16(CVPixelBufferGetHeight(pixelBuffer))
                let packet = buildFramePacket(jpegData: jpegData, width: w, height: h)
                let mjpeg = buildMJPEGChunk(jpegData: jpegData)
                server.broadcast(frame: EncodedFrame(packet: packet, mjpeg: mjpeg))

                frameCount += 1
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastStatsTime >= 5.0 {
                    let fps = Double(frameCount) / (now - lastStatsTime)
                    let kb = jpegData.count / 1024
                    print(String(format: "[~] JPEG Stream: %.1f FPS | kadr: ~%d KB | %dx%d", fps, kb, w, h))
                    frameCount = 0
                    lastStatsTime = now
                }
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("[!] Stream to'xtadi: \(error.localizedDescription)")
    }

    func stop() async {
        if let s = stream {
            try? await s.stopCapture()
            stream = nil
        }
    }
}

// MARK: - Main Entry Point

signal(SIGPIPE, SIG_IGN)

let config = Config.parse()
let server = StreamServer(config: config)
var virtualDisplay: CGVirtualDisplay?
var captureEngine: ScreenCaptureEngine?

print("============================================")
print("  HP Monitor - MacBook Sender")
print("============================================")

let ips = getLocalIPAddresses()
if !ips.isEmpty {
    print("MacBook IP manzillari: \(ips.joined(separator: ", "))")
}
print("O'lcham: \(config.width)x\(config.height) @ \(config.fps) FPS | Port: \(config.tcpPort)")

var targetDisplayID: CGDirectDisplayID? = nil
if !config.mirror {
    if let vd = createVirtualDisplay(width: config.width, height: config.height, fps: config.fps, hiDPI: config.hiDPI) {
        virtualDisplay = vd
        targetDisplayID = vd.displayID
        print("[+] Virtual monitor yaratildi: 'HP All-in-One Monitor' (ID=\(vd.displayID))")
        print("    System Settings -> Displays da ikkinchi monitor sifatida joylashuvini sozlashingiz mumkin.")
    } else {
        print("[!] Virtual monitor yaratib bo'lmadi, asosiy ekran (Mirror) rejimiga o'tilmoqda...")
    }
} else {
    print("[*] Mirror rejimi: asosiy MacBook ekrani uzatiladi.")
}

do {
    try server.start()
    print("[+] Server ishga tushdi!")
    if let firstIP = ips.first {
        print("    HP All-in-One brauzerida (Edge/Chrome) oching: http://\(firstIP):\(config.httpPort)")
    }
    print("    Yoki hp-monitor.exe ni oching (port \(config.tcpPort)).")
    print("    To'xtatish uchun Ctrl+C bosing.")
} catch {
    fputs("Xatolik: \(error.localizedDescription)\n", stderr)
    exit(1)
}

let engine = ScreenCaptureEngine(config: config, server: server)
captureEngine = engine

Task {
    do {
        try await engine.start(targetDisplayID: targetDisplayID)
    } catch {
        fputs("Capture xatoligi: \(error.localizedDescription)\n", stderr)
        server.stop()
        exit(1)
    }
}

let sigSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
signal(SIGINT, SIG_IGN)
sigSource.setEventHandler {
    print("\n[*] To'xtatilmoqda...")
    server.stop()
    virtualDisplay = nil
    exit(0)
}
sigSource.resume()

let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
signal(SIGTERM, SIG_IGN)
termSource.setEventHandler {
    server.stop()
    virtualDisplay = nil
    exit(0)
}
termSource.resume()

RunLoop.main.run()

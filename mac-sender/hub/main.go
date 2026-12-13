package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/pion/interceptor"
	"github.com/pion/interceptor/pkg/nack"
	"github.com/pion/interceptor/pkg/report"
	"github.com/pion/rtcp"
	"github.com/pion/rtp"
	"github.com/pion/rtp/codecs"
	"github.com/pion/webrtc/v4"
)

const playoutDelayExtURI = "http://www.webrtc.org/experiments/rtp-hdrext/playout-delay"

func getLocalIPv4s() []string {
	var ips []string
	ifaces, err := net.Interfaces()
	if err != nil {
		return ips
	}
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			ipNet, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			ip4 := ipNet.IP.To4()
			if ip4 == nil || (ip4[0] == 169 && ip4[1] == 254) {
				continue
			}
			ips = append(ips, ip4.String())
		}
	}
	return ips
}

func parsePlayoutDelayExtID(sdpStr string) uint8 {
	for _, line := range strings.Split(sdpStr, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "a=extmap:") && strings.Contains(line, playoutDelayExtURI) {
			fields := strings.Fields(strings.TrimPrefix(line, "a=extmap:"))
			if len(fields) >= 1 {
				idPart := strings.SplitN(fields[0], "/", 2)[0]
				if id, err := strconv.Atoi(idPart); err == nil && id >= 1 && id <= 14 {
					return uint8(id)
				}
			}
		}
	}
	return 0
}

// injectVideoBitrate adds b=AS:<kbps> into the video media section of SDP
// so Chrome/Edge opens the full 30 Mbps pipe immediately.
func injectVideoBitrate(sdpStr string, kbps int) string {
	lines := strings.Split(sdpStr, "\r\n")
	out := make([]string, 0, len(lines)+2)
	inVideo := false
	inserted := false
	for _, line := range lines {
		if strings.HasPrefix(line, "m=video ") {
			inVideo = true
		} else if strings.HasPrefix(line, "m=") {
			inVideo = false
		}
		out = append(out, line)
		if inVideo && !inserted && strings.HasPrefix(line, "c=IN ") {
			out = append(out, fmt.Sprintf("b=AS:%d", kbps))
			inserted = true
		}
	}
	return strings.Join(out, "\r\n")
}

func renderWebRTCPlayerHTML() string {
	return `<!doctype html>
<html lang="uz">
<head>
  <meta charset="utf-8">
  <title>HP Monitor — WebRTC UDP 60 FPS (High Profile)</title>
  <style>
    html, body { margin:0; padding:0; width:100%; height:100%; background:#000; overflow:hidden; font-family:system-ui,-apple-system,Segoe UI,sans-serif; }
    #video { width:100vw; height:100vh; object-fit:contain; display:block; background:#000; }
    #hud {
      position:fixed; top:14px; right:14px;
      background:rgba(0,0,0,.78); color:#d8ffd8;
      padding:6px 12px; border-radius:8px; font-size:12px; font-family:ui-monospace,Consolas,monospace;
      border:1px solid rgba(255,255,255,.18); pointer-events:none; transition:opacity .35s; z-index:20;
    }
    #hint {
      position:fixed; top:16px; left:50%; transform:translateX(-50%);
      background:rgba(0,0,0,.82); color:#fff; padding:10px 20px; border-radius:999px;
      font-size:14px; border:1px solid rgba(255,255,255,.22); cursor:pointer; transition:opacity .4s; z-index:20;
    }
    .hide-cursor, .hide-cursor * { cursor:none !important; }
  </style>
</head>
<body>
  <div id="hint">WebRTC UDP 60 FPS High — To'liq ekran: bosing (F11) | Statistika: I | Yangilash: K</div>
  <div id="hud">UDP WebRTC ulanilmoqda...</div>
  <video id="video" autoplay muted playsinline disableRemotePlayback></video>
  <script>
    const video = document.getElementById('video');
    const hud = document.getElementById('hud');
    const hint = document.getElementById('hint');
    let hideCursorTimer;
    let showHud = true;
    let pc = null;
    let statsTimer = null;
    let wakeLock = null;

    async function keepAwake() {
      try {
        if ('wakeLock' in navigator && !wakeLock) {
          wakeLock = await navigator.wakeLock.request('screen');
          wakeLock.addEventListener('release', () => { wakeLock = null; });
        }
      } catch (_) {}
    }

    function goFS() {
      if (!document.fullscreenElement) {
        document.documentElement.requestFullscreen?.().catch(()=>{});
      }
      video.play().catch(()=>{});
      keepAwake();
      hint.style.opacity = '0';
      setTimeout(() => { hint.style.display = 'none'; }, 400);
    }

    document.addEventListener('click', goFS);
    document.addEventListener('keydown', e => {
      if (e.key === 'f' || e.key === 'F') goFS();
      if (e.key === 'i' || e.key === 'I') {
        showHud = !showHud;
        hud.style.opacity = showHud ? '1' : '0';
      }
      if (e.key === 'k' || e.key === 'K') {
        fetch('/keyframe', { method: 'POST' }).catch(()=>{});
      }
      if (e.key === 'r' || e.key === 'R') {
        startWebRTC();
      }
    });
    document.addEventListener('mousemove', () => {
      document.body.classList.remove('hide-cursor');
      clearTimeout(hideCursorTimer);
      hideCursorTimer = setTimeout(() => document.body.classList.add('hide-cursor'), 2200);
    });
    setTimeout(() => { hint.style.opacity = '0'; }, 4500);
    setTimeout(() => { if (showHud) hud.style.opacity = '0.35'; }, 9000);

    async function startWebRTC() {
      if (statsTimer) { clearInterval(statsTimer); statsTimer = null; }
      if (pc) { try { pc.close(); } catch (_) {} pc = null; }

      hud.textContent = 'WebRTC UDP ulanilmoqda...';
      pc = new RTCPeerConnection({ iceServers: [] });
      pc.addTransceiver('video', { direction: 'recvonly' });

      pc.ontrack = ev => {
        if (ev.receiver) {
          if ('playoutDelayHint' in ev.receiver) ev.receiver.playoutDelayHint = 0;
          if ('jitterBufferTarget' in ev.receiver) ev.receiver.jitterBufferTarget = 0;
        }
        const stream = (ev.streams && ev.streams[0]) ? ev.streams[0] : new MediaStream([ev.track]);
        video.srcObject = stream;
        video.play().catch(()=>{});
      };

      let reconnecting = false;
      const scheduleReconnect = () => {
        if (reconnecting) return;
        reconnecting = true;
        hud.style.opacity = '1';
        hud.textContent = 'Aloqa uzildi — qayta ulanilmoqda...';
        setTimeout(startWebRTC, 900);
      };

      pc.oniceconnectionstatechange = () => {
        const st = pc.iceConnectionState;
        if (st === 'failed' || st === 'closed' || st === 'disconnected') {
          scheduleReconnect();
        }
      };

      try {
        const offer = await pc.createOffer();
        await pc.setLocalDescription(offer);

        await new Promise(resolve => {
          if (pc.iceGatheringState === 'complete') return resolve();
          const timer = setTimeout(resolve, 400);
          pc.onicegatheringstatechange = () => {
            if (pc.iceGatheringState === 'complete') {
              clearTimeout(timer);
              resolve();
            }
          };
        });

        const resp = await fetch('/offer', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(pc.localDescription)
        });
        if (!resp.ok) throw new Error('HTTP ' + resp.status);
        const answer = await resp.json();
        await pc.setRemoteDescription(answer);
      } catch (err) {
        hud.textContent = 'Xatolik: ' + err.message + ' (qayta urinilmoqda...)';
        setTimeout(startWebRTC, 1200);
        return;
      }

      let prevBytes = 0, prevFrames = 0, prevTime = performance.now();
      let prevDecSum = 0, prevDecCnt = 0;
      let prevJbDelay = 0, prevJbCnt = 0;
      let prevProcSum = 0, prevProcCnt = 0;
      let tickCount = 0;

      statsTimer = setInterval(async () => {
        if (!pc) return;
        try {
          const stats = await pc.getStats();
          let fps = 0, mbps = 0, jbMs = 0, rttMs = 0, dropped = 0, decMs = 0, procMs = 0, nack = 0, pli = 0, impl = 'GPU';
          const now = performance.now();
          const dt = (now - prevTime) / 1000;

          stats.forEach(s => {
            if (s.type === 'inbound-rtp' && s.kind === 'video') {
              const frames = s.framesDecoded || 0;
              const bytes = s.bytesReceived || 0;
              if (dt > 0) {
                fps = s.framesPerSecond !== undefined ? s.framesPerSecond : ((frames - prevFrames) / dt);
                mbps = ((bytes - prevBytes) * 8) / dt / 1e6;
              }
              prevFrames = frames;
              prevBytes = bytes;
              dropped = s.framesDropped || 0;
              nack = s.nackCount || 0;
              pli = s.pliCount || 0;

              if (s.totalDecodeTime !== undefined && frames > prevDecCnt) {
                decMs = ((s.totalDecodeTime - prevDecSum) / (frames - prevDecCnt)) * 1000;
                prevDecSum = s.totalDecodeTime;
                prevDecCnt = frames;
              }
              if (s.jitterBufferDelay !== undefined && (s.jitterBufferEmittedCount || 0) > prevJbCnt) {
                jbMs = ((s.jitterBufferDelay - prevJbDelay) / (s.jitterBufferEmittedCount - prevJbCnt)) * 1000;
                prevJbDelay = s.jitterBufferDelay;
                prevJbCnt = s.jitterBufferEmittedCount;
              }
              if (s.totalProcessingDelay !== undefined && frames > prevProcCnt) {
                procMs = ((s.totalProcessingDelay - prevProcSum) / (frames - prevProcCnt)) * 1000;
                prevProcSum = s.totalProcessingDelay;
                prevProcCnt = frames;
              }
              if (s.decoderImplementation) impl = s.decoderImplementation;
            }
            if (s.type === 'candidate-pair' && s.state === 'succeeded' && s.currentRoundTripTime !== undefined) {
              rttMs = s.currentRoundTripTime * 1000;
            }
          });
          prevTime = now;

          const line =
            fps.toFixed(1) + ' FPS | ' +
            mbps.toFixed(1) + ' Mbps | RTT ' +
            rttMs.toFixed(1) + ' ms | JBuf ' +
            jbMs.toFixed(1) + ' ms | Dec ' +
            decMs.toFixed(1) + ' ms | Drop ' + dropped + ' | ' + impl;
          hud.textContent = line;

          tickCount++;
          if (tickCount % 3 === 0) {
            fetch('/stats', {
              method: 'POST',
              headers: { 'Content-Type': 'text/plain' },
              body: line + ' | Proc ' + procMs.toFixed(1) + 'ms | NACK ' + nack + ' | PLI ' + pli
            }).catch(()=>{});
          }
        } catch (_) {}
      }, 1000);
    }

    startWebRTC();
  </script>
</body>
</html>`
}

func main() {
	// Reduce Go GC stop-the-world frequency for ultra-consistent 60 FPS frame pacing
	debug.SetGCPercent(400)

	width := flag.Int("width", 1920, "Virtual monitor width")
	height := flag.Int("height", 1080, "Virtual monitor height")
	fps := flag.Int("fps", 60, "Target FPS")
	bitrate := flag.Int("bitrate", 30_000_000, "H.264 bitrate in bps (default 30 Mbps)")
	httpPort := flag.Int("http-port", 48902, "HTTP signaling & player port")
	mirror := flag.Bool("mirror", false, "Mirror main MacBook display instead of virtual monitor")
	flag.Parse()

	exePath, _ := os.Executable()
	captureBin := filepath.Join(filepath.Dir(exePath), "mac-capture")
	if _, err := os.Stat(captureBin); err != nil {
		fmt.Fprintf(os.Stderr, "Xatolik: %s topilmadi.\n", captureBin)
		os.Exit(1)
	}

	capArgs := []string{
		"--width", strconv.Itoa(*width),
		"--height", strconv.Itoa(*height),
		"--fps", strconv.Itoa(*fps),
		"--bitrate", strconv.Itoa(*bitrate),
	}
	if *mirror {
		capArgs = append(capArgs, "--mirror")
	}
	cmd := exec.Command(captureBin, capArgs...)
	cmd.Stderr = os.Stderr
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		fmt.Fprintf(os.Stderr, "stdout pipe xatoligi: %v\n", err)
		os.Exit(1)
	}
	stdinPipe, err := cmd.StdinPipe()
	if err != nil {
		fmt.Fprintf(os.Stderr, "stdin pipe xatoligi: %v\n", err)
		os.Exit(1)
	}
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "mac-capture ishga tushmadi: %v\n", err)
		os.Exit(1)
	}

	var stdinMu sync.Mutex
	sendCtrl := func(b byte) {
		stdinMu.Lock()
		_, _ = stdinPipe.Write([]byte{b})
		stdinMu.Unlock()
	}

	// Register H.264 High Profile (preferred) + Main + Constrained Baseline fallback
	mediaEngine := &webrtc.MediaEngine{}
	rtcpFB := []webrtc.RTCPFeedback{
		{Type: "ccm", Parameter: "fir"},
		{Type: "nack"},
		{Type: "nack", Parameter: "pli"},
	}
	codecSpecs := []struct {
		pt   webrtc.PayloadType
		fmtp string
	}{
		{102, "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c1f"},
		{104, "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=64001f"},
		{106, "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=4d001f"},
		{108, "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"},
	}
	for _, cs := range codecSpecs {
		if err := mediaEngine.RegisterCodec(webrtc.RTPCodecParameters{
			RTPCodecCapability: webrtc.RTPCodecCapability{
				MimeType:     webrtc.MimeTypeH264,
				ClockRate:    90000,
				SDPFmtpLine:  cs.fmtp,
				RTCPFeedback: rtcpFB,
			},
			PayloadType: cs.pt,
		}, webrtc.RTPCodecTypeVideo); err != nil {
			fmt.Fprintf(os.Stderr, "Codec registration error: %v\n", err)
			_ = cmd.Process.Kill()
			os.Exit(1)
		}
	}

	_ = mediaEngine.RegisterHeaderExtension(
		webrtc.RTPHeaderExtensionCapability{URI: playoutDelayExtURI},
		webrtc.RTPCodecTypeVideo,
	)

	// Custom high-capacity NACK responder (1024 packets) + RTCP reports without GCC throttling
	interceptorRegistry := &interceptor.Registry{}
	if nackResp, err := nack.NewResponderInterceptor(nack.ResponderSize(1024)); err == nil {
		interceptorRegistry.Add(nackResp)
	}
	if sr, err := report.NewSenderInterceptor(); err == nil {
		interceptorRegistry.Add(sr)
	}
	if rr, err := report.NewReceiverInterceptor(); err == nil {
		interceptorRegistry.Add(rr)
	}

	settingEngine := webrtc.SettingEngine{}
	settingEngine.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	settingEngine.SetReceiveMTU(1500)

	api := webrtc.NewAPI(
		webrtc.WithMediaEngine(mediaEngine),
		webrtc.WithInterceptorRegistry(interceptorRegistry),
		webrtc.WithSettingEngine(settingEngine),
	)

	// Match any negotiated H.264 profile (High 640c1f preferred, Main/Baseline fallback)
	rtpTrack, err := webrtc.NewTrackLocalStaticRTP(
		webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeH264, ClockRate: 90000},
		"video", "hp-monitor",
	)
	if err != nil {
		fmt.Fprintf(os.Stderr, "RTP track error: %v\n", err)
		_ = cmd.Process.Kill()
		os.Exit(1)
	}

	var playoutExtID atomic.Uint32
	var peersMu sync.Mutex
	peers := make(map[*webrtc.PeerConnection]struct{})
	addPeer := func(pc *webrtc.PeerConnection) int {
		peersMu.Lock()
		wasEmpty := len(peers) == 0
		peers[pc] = struct{}{}
		n := len(peers)
		peersMu.Unlock()
		if wasEmpty {
			sendCtrl('A')
		}
		return n
	}
	removePeer := func(pc *webrtc.PeerConnection) int {
		peersMu.Lock()
		_, existed := peers[pc]
		if existed {
			delete(peers, pc)
		}
		n := len(peers)
		peersMu.Unlock()
		if existed && n == 0 {
			sendCtrl('I')
		}
		return n
	}

	// Zero-allocation RTP packetizer loop: MTU 1380 + exact 90kHz wall-clock + playout-delay=0ms
	go func() {
		br := bufio.NewReaderSize(stdoutPipe, 1024*1024)
		var hdr [17]byte
		buf := make([]byte, 0, 1024*1024)
		payloader := &codecs.H264Payloader{}
		var seqNum uint16 = 1
		zeroPlayout := []byte{0x00, 0x00, 0x00}
		var pkt rtp.Packet

		for {
			if _, err := io.ReadFull(br, hdr[:]); err != nil {
				return
			}
			if string(hdr[0:4]) != "H264" {
				continue
			}
			tsUs := binary.BigEndian.Uint64(hdr[5:13])
			payloadLen := int(binary.BigEndian.Uint32(hdr[13:17]))
			if payloadLen <= 0 || payloadLen > 8*1024*1024 {
				continue
			}
			if cap(buf) < payloadLen {
				buf = make([]byte, payloadLen)
			} else {
				buf = buf[:payloadLen]
			}
			if _, err := io.ReadFull(br, buf); err != nil {
				return
			}

			rtpTS := uint32((tsUs * 90) / 1000)
			chunks := payloader.Payload(1380, buf)
			extID := uint8(playoutExtID.Load())
			lastIdx := len(chunks) - 1

			for i, chunk := range chunks {
				pkt = rtp.Packet{
					Header: rtp.Header{
						Version:        2,
						PayloadType:    102,
						SequenceNumber: seqNum,
						Timestamp:      rtpTS,
						Marker:         i == lastIdx,
					},
					Payload: chunk,
				}
				seqNum++
				if extID > 0 {
					_ = pkt.SetExtension(extID, zeroPlayout)
				}
				_ = rtpTrack.WriteRTP(&pkt)
			}
		}
	}()

	playerHTML := []byte(renderWebRTCPlayerHTML())
	bitrateKbps := *bitrate / 1000

	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		_, _ = w.Write(playerHTML)
	})

	mux.HandleFunc("/keyframe", func(w http.ResponseWriter, r *http.Request) {
		sendCtrl('K')
		w.WriteHeader(http.StatusNoContent)
	})

	mux.HandleFunc("/stats", func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(io.LimitReader(r.Body, 1024))
		if len(body) > 0 {
			fmt.Printf("[HP] %s\n", strings.TrimSpace(string(body)))
		}
		w.WriteHeader(http.StatusNoContent)
	})

	mux.HandleFunc("/offer", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, "Method not allowed", http.StatusMethodNotAllowed)
			return
		}
		var offer webrtc.SessionDescription
		if err := json.NewDecoder(r.Body).Decode(&offer); err != nil {
			http.Error(w, "Invalid SDP offer", http.StatusBadRequest)
			return
		}

		if id := parsePlayoutDelayExtID(offer.SDP); id > 0 {
			playoutExtID.Store(uint32(id))
			fmt.Printf("[*] Playout-Delay 0ms RTP Header Extension faol (ID=%d)\n", id)
		}

		pc, err := api.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		rtpSender, err := pc.AddTrack(rtpTrack)
		if err != nil {
			_ = pc.Close()
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		go func() {
			rtcpBuf := make([]byte, 1500)
			for {
				n, _, rtcpErr := rtpSender.Read(rtcpBuf)
				if rtcpErr != nil {
					return
				}
				pkts, parseErr := rtcp.Unmarshal(rtcpBuf[:n])
				if parseErr != nil {
					continue
				}
				for _, p := range pkts {
					switch p.(type) {
					case *rtcp.PictureLossIndication, *rtcp.FullIntraRequest:
						sendCtrl('K')
					}
				}
			}
		}()

		remoteAddr := r.RemoteAddr
		pc.OnICEConnectionStateChange(func(state webrtc.ICEConnectionState) {
			switch state {
			case webrtc.ICEConnectionStateConnected:
				n := addPeer(pc)
				fmt.Printf("[+] WebRTC UDP v5 High-Profile Monitor ulandi: %s (jami: %d)\n", remoteAddr, n)
				sendCtrl('K')
				time.AfterFunc(250*time.Millisecond, func() { sendCtrl('K') })
			case webrtc.ICEConnectionStateFailed, webrtc.ICEConnectionStateClosed, webrtc.ICEConnectionStateDisconnected:
				n := removePeer(pc)
				_ = pc.Close()
				fmt.Printf("[-] WebRTC Monitor uzildi: %s (qolgan: %d)\n", remoteAddr, n)
			}
		})

		if err := pc.SetRemoteDescription(offer); err != nil {
			fmt.Printf("[!] SetRemoteDescription xato: %v\n", err)
			_ = pc.Close()
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		answer, err := pc.CreateAnswer(nil)
		if err != nil {
			fmt.Printf("[!] CreateAnswer xato: %v\n", err)
			_ = pc.Close()
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}

		gatherComplete := webrtc.GatheringCompletePromise(pc)
		if err := pc.SetLocalDescription(answer); err != nil {
			fmt.Printf("[!] SetLocalDescription xato: %v\n", err)
			_ = pc.Close()
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		<-gatherComplete

		localDesc := *pc.LocalDescription()
		localDesc.SDP = injectVideoBitrate(localDesc.SDP, bitrateKbps)

		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(&localDesc)
	})

	ips := getLocalIPv4s()
	fmt.Println("==================================================================")
	fmt.Println("  HP Monitor — WebRTC UDP 60 FPS High-Profile CABAC Server (v5)")
	fmt.Println("==================================================================")
	if len(ips) > 0 {
		fmt.Printf("HP All-in-One Edge/Chrome da oching:\n")
		fmt.Printf("  >>>  http://%s:%d  <<<\n", ips[0], *httpPort)
	}
	fmt.Printf("O'lcham: %dx%d @ %d FPS | Bitrate: %d Mbps | MTU 1380 | NACK 1024 | Playout 0ms\n", *width, *height, *fps, *bitrate/1_000_000)
	fmt.Println("To'xtatish uchun Ctrl+C bosing.")

	srv := &http.Server{
		Addr:    fmt.Sprintf(":%d", *httpPort),
		Handler: mux,
	}
	go func() {
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			fmt.Fprintf(os.Stderr, "HTTP server xatoligi: %v\n", err)
			os.Exit(1)
		}
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh

	fmt.Println("\n[*] To'xtatilmoqda...")
	peersMu.Lock()
	for pc := range peers {
		_ = pc.Close()
	}
	peersMu.Unlock()
	_ = srv.Close()
	_ = cmd.Process.Signal(syscall.SIGTERM)
	_ = cmd.Wait()
}

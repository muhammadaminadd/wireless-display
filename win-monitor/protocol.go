package main

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"time"
)

const (
	DefaultUDPPort = 48900
	DefaultTCPPort = 48901
	FrameMagic     = "HPMF"
	MaxFrameBytes  = 16 * 1024 * 1024 // 16 MB safety cap
)

type DiscoveredServer struct {
	Host       string
	Port       int
	Resolution string
	Name       string
}

func (s DiscoveredServer) Address() string {
	return net.JoinHostPort(s.Host, strconv.Itoa(s.Port))
}

// DiscoverMacBook broadcasts an HPMON_FIND probe on UDP 48900 and listens for
// HPMON_DISCOVER responses or periodic beacons from mac-sender.
func DiscoverMacBook(timeout time.Duration) (*DiscoveredServer, error) {
	conn, err := net.ListenPacket("udp4", fmt.Sprintf(":%d", DefaultUDPPort))
	if err != nil {
		// Port might be busy; bind an ephemeral port and send probes instead.
		conn, err = net.ListenPacket("udp4", ":0")
		if err != nil {
			return nil, fmt.Errorf("UDP socket ochilmadi: %w", err)
		}
	}
	defer conn.Close()

	_ = conn.SetDeadline(time.Now().Add(timeout))

	probe := []byte("HPMON_FIND")
	sendProbes := func() {
		// Global broadcast
		bcast := &net.UDPAddr{IP: net.IPv4bcast, Port: DefaultUDPPort}
		_, _ = conn.WriteTo(probe, bcast)

		// Directed subnet broadcasts for every active IPv4 interface
		ifaces, err := net.Interfaces()
		if err != nil {
			return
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
				if ip4 == nil || len(ipNet.Mask) != 4 {
					continue
				}
				subBcast := make(net.IP, 4)
				for i := 0; i < 4; i++ {
					subBcast[i] = ip4[i] | ^ipNet.Mask[i]
				}
				_, _ = conn.WriteTo(probe, &net.UDPAddr{IP: subBcast, Port: DefaultUDPPort})
			}
		}
	}

	sendProbes()

	// Re-send probes every 700ms until found or timeout
	doneProbe := make(chan struct{})
	defer close(doneProbe)
	go func() {
		ticker := time.NewTicker(700 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-doneProbe:
				return
			case <-ticker.C:
				sendProbes()
			}
		}
	}()

	buf := make([]byte, 512)
	for {
		n, addr, err := conn.ReadFrom(buf)
		if err != nil {
			return nil, errors.New("tarmoqda MacBook topilmadi")
		}
		msg := strings.TrimSpace(string(buf[:n]))
		if !strings.HasPrefix(msg, "HPMON_DISCOVER|") {
			continue
		}
		parts := strings.Split(msg, "|")
		if len(parts) < 4 {
			continue
		}
		port, err := strconv.Atoi(parts[1])
		if err != nil || port <= 0 || port > 65535 {
			port = DefaultTCPPort
		}
		udpAddr, ok := addr.(*net.UDPAddr)
		if !ok {
			continue
		}
		return &DiscoveredServer{
			Host:       udpAddr.IP.String(),
			Port:       port,
			Resolution: parts[2],
			Name:       parts[3],
		}, nil
	}
}

type RawFrame struct {
	Width  int
	Height int
	JPEG   []byte
}

// ReadFrame reads a single HPMF binary frame packet from the TCP stream.
func ReadFrame(r *bufio.Reader) (RawFrame, error) {
	var hdr [12]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return RawFrame{}, err
	}
	if string(hdr[0:4]) != FrameMagic {
		return RawFrame{}, fmt.Errorf("noto'g'ri kadr sarlavhasi: %x", hdr[0:4])
	}
	payloadLen := binary.BigEndian.Uint32(hdr[4:8])
	if payloadLen == 0 || payloadLen > MaxFrameBytes {
		return RawFrame{}, fmt.Errorf("noto'g'ri kadr o'lchami: %d", payloadLen)
	}
	w := int(binary.BigEndian.Uint16(hdr[8:10]))
	h := int(binary.BigEndian.Uint16(hdr[10:12]))

	buf := make([]byte, payloadLen)
	if _, err := io.ReadFull(r, buf); err != nil {
		return RawFrame{}, err
	}
	return RawFrame{
		Width:  w,
		Height: h,
		JPEG:   buf,
	}, nil
}

// NormalizeAddress ensures host string has a TCP port (defaults to 48901).
func NormalizeAddress(input string) string {
	s := strings.TrimSpace(input)
	if s == "" {
		return ""
	}
	if _, _, err := net.SplitHostPort(s); err == nil {
		return s
	}
	return net.JoinHostPort(s, strconv.Itoa(DefaultTCPPort))
}

package main

import (
	"bufio"
	"context"
	"fmt"
	"net"
	"sync"
	"time"
)

type StreamClient struct {
	mu     sync.Mutex
	conn   net.Conn
	cancel context.CancelFunc
	closed bool
}

func ConnectStream(
	addr string,
	onFrame func(DecodedFrame),
	onDisconnect func(err error),
) (*StreamClient, error) {
	norm := NormalizeAddress(addr)
	if norm == "" {
		return nil, fmt.Errorf("IP manzil bo'sh")
	}

	conn, err := net.DialTimeout("tcp", norm, 2500*time.Millisecond)
	if err != nil {
		return nil, err
	}
	if tcp, ok := conn.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
		_ = tcp.SetReadBuffer(1024 * 1024)
		_ = tcp.SetKeepAlive(true)
		_ = tcp.SetKeepAlivePeriod(5 * time.Second)
	}

	ctx, cancel := context.WithCancel(context.Background())
	sc := &StreamClient{
		conn:   conn,
		cancel: cancel,
	}

	rawCh := make(chan RawFrame, 1)

	// Reader goroutine: reads framed JPEG packets and keeps only the freshest frame
	go func() {
		defer close(rawCh)
		br := bufio.NewReaderSize(conn, 256*1024)
		var readErr error
		for {
			select {
			case <-ctx.Done():
				return
			default:
			}
			_ = conn.SetReadDeadline(time.Now().Add(10 * time.Second))
			frame, err := ReadFrame(br)
			if err != nil {
				readErr = err
				break
			}
			// Drop stale frame if decoder hasn't picked it up yet
			select {
			case rawCh <- frame:
			default:
				select {
				case <-rawCh:
				default:
				}
				select {
				case rawCh <- frame:
				default:
				}
			}
		}

		sc.mu.Lock()
		wasClosed := sc.closed
		sc.mu.Unlock()
		if !wasClosed && onDisconnect != nil {
			onDisconnect(readErr)
		}
	}()

	// Decoder goroutine: double-buffered JPEG -> BGRA32
	go func() {
		var bufs [2][]byte
		idx := 0
		for raw := range rawCh {
			decoded, err := DecodeJPEGToBGRA(raw.JPEG, bufs[idx])
			if err != nil {
				continue
			}
			bufs[idx] = decoded.BGRA
			idx ^= 1
			if onFrame != nil {
				onFrame(decoded)
			}
		}
	}()

	return sc, nil
}

func (c *StreamClient) Close() {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	c.closed = true
	conn := c.conn
	cancel := c.cancel
	c.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
}

// FindServerAddress tries UDP discovery and (if available) the last saved IP in parallel.
func FindServerAddress(lastSaved string, timeout time.Duration) (string, string, error) {
	type result struct {
		addr string
		info string
		err  error
	}

	resCh := make(chan result, 2)
	workers := 1

	// 1. UDP Auto-Discovery
	go func() {
		srv, err := DiscoverMacBook(timeout)
		if err != nil {
			resCh <- result{err: err}
			return
		}
		resCh <- result{
			addr: srv.Address(),
			info: fmt.Sprintf("%s (%s)", srv.Name, srv.Resolution),
		}
	}()

	// 2. Fast probe to last saved host
	if last := NormalizeAddress(lastSaved); last != "" {
		workers++
		go func() {
			conn, err := net.DialTimeout("tcp", last, 1200*time.Millisecond)
			if err != nil {
				resCh <- result{err: err}
				return
			}
			_ = conn.Close()
			resCh <- result{
				addr: last,
				info: "Oxirgi saqlangan MacBook",
			}
		}()
	}

	var lastErr error
	for i := 0; i < workers; i++ {
		r := <-resCh
		if r.err == nil && r.addr != "" {
			return r.addr, r.info, nil
		}
		lastErr = r.err
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("MacBook topilmadi")
	}
	return "", "", lastErr
}

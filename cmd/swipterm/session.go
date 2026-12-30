//go:build darwin && cgo

package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"sync"
	"syscall"
	"time"
)

const (
	wireMagic          = "SWIPTERM"
	maxWireFrameLength = 16 * 1024 * 1024
	initialStdinWindow = 512 * 1024
	stdinChunkSize     = 32 * 1024

	frameStart            byte = 0x01
	frameStdin            byte = 0x02
	frameResize           byte = 0x03
	frameRawTerminalReply byte = 0x04
	frameCancel           byte = 0x05

	frameStdout            byte = 0x81
	frameStderr            byte = 0x82
	frameEnableRawTerminal byte = 0x83
	frameExit              byte = 0x84
	frameStdinWindowAdjust byte = 0x85
)

type invocationStartPayload struct {
	Arguments        []string          `json:"arguments"`
	Environment      map[string]string `json:"environment"`
	WorkingDirectory string            `json:"workingDirectory"`
	StdinIsTTY       bool              `json:"stdinIsTTY"`
	StdoutIsTTY      bool              `json:"stdoutIsTTY"`
	StderrIsTTY      bool              `json:"stderrIsTTY"`
	Columns          uint16            `json:"columns"`
	Rows             uint16            `json:"rows"`
}

type wireWriter struct {
	conn net.Conn
	mu   sync.Mutex
}

func (w *wireWriter) writeMagic() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	_, err := io.WriteString(w.conn, wireMagic)
	return err
}

func (w *wireWriter) sendFrame(kind byte, payload []byte) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	var header [5]byte
	header[0] = kind
	binary.BigEndian.PutUint32(header[1:5], uint32(len(payload)))
	if _, err := w.conn.Write(header[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if _, err := w.conn.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

func (w *wireWriter) sendResize(cols, rows uint16) error {
	var buf [4]byte
	binary.BigEndian.PutUint16(buf[0:2], cols)
	binary.BigEndian.PutUint16(buf[2:4], rows)
	return w.sendFrame(frameResize, buf[:])
}

func (w *wireWriter) sendRawReply(enabled bool, cols, rows uint16) error {
	var buf [5]byte
	if enabled {
		buf[0] = 1
	}
	binary.BigEndian.PutUint16(buf[1:3], cols)
	binary.BigEndian.PutUint16(buf[3:5], rows)
	return w.sendFrame(frameRawTerminalReply, buf[:])
}

func dialEndpoints(ctx context.Context, endpoints []netip.AddrPort) (net.Conn, error) {
	if len(endpoints) == 0 {
		return nil, errors.New("device has no reachable network addresses")
	}
	dialCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	type dialResult struct {
		conn net.Conn
		err  error
	}
	results := make(chan dialResult, len(endpoints))
	var wg sync.WaitGroup

	for i, ep := range endpoints {
		delay := time.Duration(i) * 200 * time.Millisecond
		address := ep.String()
		wg.Go(func() {
			if delay > 0 {
				timer := time.NewTimer(delay)
				select {
				case <-dialCtx.Done():
					timer.Stop()
					results <- dialResult{err: dialCtx.Err()}
					return
				case <-timer.C:
				}
			}
			perAttemptCtx, attemptCancel := context.WithTimeout(dialCtx, 2500*time.Millisecond)
			defer attemptCancel()
			var dialer net.Dialer
			conn, err := dialer.DialContext(perAttemptCtx, "tcp", address)
			if err == nil {
				if tcp, ok := conn.(*net.TCPConn); ok {
					_ = tcp.SetNoDelay(true)
					_ = tcp.SetKeepAlive(true)
					_ = tcp.SetKeepAlivePeriod(15 * time.Second)
				}
			}
			results <- dialResult{conn: conn, err: err}
		})
	}

	var firstErr error
	var winner net.Conn
	for range endpoints {
		res := <-results
		if res.conn != nil {
			if winner == nil {
				winner = res.conn
				cancel()
			} else {
				_ = res.conn.Close()
			}
			continue
		}
		if firstErr == nil && res.err != nil {
			firstErr = res.err
		}
	}
	wg.Wait()
	if winner != nil {
		return winner, nil
	}
	if firstErr != nil {
		return nil, firstErr
	}
	return nil, errors.New("connection failed")
}

func dialHostPort(ctx context.Context, hostPort string) (net.Conn, error) {
	dialCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	var dialer net.Dialer
	conn, err := dialer.DialContext(dialCtx, "tcp", hostPort)
	if err != nil {
		return nil, err
	}
	if tcp, ok := conn.(*net.TCPConn); ok {
		_ = tcp.SetNoDelay(true)
		_ = tcp.SetKeepAlive(true)
		_ = tcp.SetKeepAlivePeriod(15 * time.Second)
	}
	return conn, nil
}

func runRemoteInvocation(conn net.Conn, arguments []string) (int, error) {
	defer conn.Close()

	stdinIsTTY := isTerminal(os.Stdin)
	stdoutIsTTY := isTerminal(os.Stdout)
	stderrIsTTY := isTerminal(os.Stderr)
	cols, rows := currentTerminalSize()
	termGuard := newTerminalGuard(stdinIsTTY, stdoutIsTTY)
	defer termGuard.restore()

	cwd, err := os.Getwd()
	if err != nil {
		cwd = "/"
	}
	envMap := make(map[string]string)
	for _, entry := range os.Environ() {
		for i := 0; i < len(entry); i++ {
			if entry[i] == '=' {
				if entry[:i] != "" {
					envMap[entry[:i]] = entry[i+1:]
				}
				break
			}
		}
	}

	startPayload, err := json.Marshal(invocationStartPayload{
		Arguments:        arguments,
		Environment:      envMap,
		WorkingDirectory: cwd,
		StdinIsTTY:       stdinIsTTY,
		StdoutIsTTY:      stdoutIsTTY,
		StderrIsTTY:      stderrIsTTY,
		Columns:          cols,
		Rows:             rows,
	})
	if err != nil {
		return 1, err
	}

	writer := &wireWriter{conn: conn}
	if err := writer.writeMagic(); err != nil {
		return 1, err
	}
	if err := writer.sendFrame(frameStart, startPayload); err != nil {
		return 1, err
	}

	var wakePipe [2]int
	syscall.ForkLock.RLock()
	pipeErr := syscall.Pipe(wakePipe[:])
	if pipeErr == nil {
		syscall.CloseOnExec(wakePipe[0])
		syscall.CloseOnExec(wakePipe[1])
	}
	syscall.ForkLock.RUnlock()
	if pipeErr != nil {
		return 1, fmt.Errorf("pipe: %w", pipeErr)
	}
	var closeWakeOnce sync.Once
	closeWake := func() {
		closeWakeOnce.Do(func() {
			_ = syscall.Close(wakePipe[1])
		})
	}
	defer func() {
		closeWake()
		_ = syscall.Close(wakePipe[0])
	}()

	var windowMu sync.Mutex
	windowCond := sync.NewCond(&windowMu)
	stdinWindow := initialStdinWindow
	sessionDone := false
	stopSession := func() {
		windowMu.Lock()
		sessionDone = true
		windowCond.Broadcast()
		windowMu.Unlock()
		closeWake()
	}
	defer stopSession()

	sigTermCh := make(chan os.Signal, 2)
	signal.Notify(sigTermCh, syscall.SIGHUP, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(sigTermCh)

	sigStop := make(chan struct{})
	defer close(sigStop)
	go func() {
		select {
		case sig := <-sigTermCh:
			_ = conn.SetWriteDeadline(time.Now().Add(200 * time.Millisecond))
			_ = writer.sendFrame(frameCancel, nil)
			_ = conn.Close()
			stopSession()
			termGuard.restore()
			code := 1
			if num, ok := sig.(syscall.Signal); ok {
				code = 128 + int(num)
			}
			os.Exit(code)
		case <-sigStop:
		}
	}()

	var winchCh chan os.Signal
	if stdinIsTTY || stdoutIsTTY || stderrIsTTY {
		winchCh = make(chan os.Signal, 1)
		signal.Notify(winchCh, syscall.SIGWINCH)
		defer signal.Stop(winchCh)
		go func() {
			for {
				select {
				case <-winchCh:
					c, r := currentTerminalSize()
					if c > 0 && r > 0 {
						_ = writer.sendResize(c, r)
					}
				case <-sigStop:
					return
				}
			}
		}()
	}

	stdinFD := int(os.Stdin.Fd())
	var stdinDone sync.WaitGroup
	stdinDone.Go(func() {
		buf := make([]byte, stdinChunkSize)
		for {
			readable, woken := pollReadable(stdinFD, wakePipe[0])
			if woken && !readable {
				return
			}
			if !readable {
				continue
			}
			n, readErr := syscall.Read(stdinFD, buf)
			if errors.Is(readErr, syscall.EINTR) {
				continue
			}
			if n > 0 {
				chunk := buf[:n]
				for len(chunk) > 0 {
					windowMu.Lock()
					for stdinWindow == 0 && !sessionDone {
						windowCond.Wait()
					}
					if sessionDone {
						windowMu.Unlock()
						return
					}
					take := min(len(chunk), stdinWindow)
					stdinWindow -= take
					windowMu.Unlock()

					if err := writer.sendFrame(frameStdin, chunk[:take]); err != nil {
						return
					}
					chunk = chunk[take:]
				}
			}
			if n == 0 || readErr != nil {
				_ = writer.sendFrame(frameStdin, nil)
				return
			}
		}
	})

	var header [5]byte
	for {
		if _, err := io.ReadFull(conn, header[:]); err != nil {
			stopSession()
			stdinDone.Wait()
			return 1, fmt.Errorf("connection lost: %w", err)
		}
		kind := header[0]
		length := binary.BigEndian.Uint32(header[1:5])
		if length > maxWireFrameLength {
			stopSession()
			stdinDone.Wait()
			return 1, fmt.Errorf("protocol error: frame size %d exceeds limit", length)
		}
		var payload []byte
		if length > 0 {
			payload = make([]byte, length)
			if _, err := io.ReadFull(conn, payload); err != nil {
				stopSession()
				stdinDone.Wait()
				return 1, fmt.Errorf("connection lost: %w", err)
			}
		}

		switch kind {
		case frameStdout:
			if len(payload) > 0 {
				_, _ = os.Stdout.Write(payload)
			}
		case frameStderr:
			if len(payload) > 0 {
				_, _ = os.Stderr.Write(payload)
			}
		case frameEnableRawTerminal:
			rawCols, rawRows, ok := termGuard.enableRaw()
			if err := writer.sendRawReply(ok, rawCols, rawRows); err != nil {
				stopSession()
				stdinDone.Wait()
				return 1, fmt.Errorf("connection lost: %w", err)
			}
		case frameStdinWindowAdjust:
			if len(payload) == 4 {
				delta := int(binary.BigEndian.Uint32(payload))
				if delta > 0 {
					windowMu.Lock()
					stdinWindow += delta
					windowCond.Broadcast()
					windowMu.Unlock()
				}
			}
		case frameExit:
			if len(payload) != 4 {
				stopSession()
				stdinDone.Wait()
				return 1, errors.New("protocol error: invalid exit frame")
			}
			status := int(int32(binary.BigEndian.Uint32(payload)))
			stopSession()
			stdinDone.Wait()
			return status, nil
		}
	}
}

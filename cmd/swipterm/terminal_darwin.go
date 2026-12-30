//go:build darwin && cgo

package main

/*
#include "bonjour_darwin.h"
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>

static int swipterm_enable_raw(int fd, struct termios *saved) {
    if (tcgetattr(fd, saved) != 0) {
        return -1;
    }
    struct termios raw = *saved;
    cfmakeraw(&raw);
    if (tcsetattr(fd, TCSANOW, &raw) != 0) {
        return -1;
    }
    return 0;
}

static int swipterm_restore_termios(int fd, const struct termios *saved) {
    void (*prev)(int) = signal(SIGTTOU, SIG_IGN);
    int rc = tcsetattr(fd, TCSANOW, saved);
    if (prev != SIG_ERR) {
        signal(SIGTTOU, prev);
    }
    return rc;
}

static int swipterm_winsize(int fd, unsigned short *cols, unsigned short *rows) {
    struct winsize ws;
    if (ioctl(fd, TIOCGWINSZ, &ws) != 0) {
        return -1;
    }
    *cols = ws.ws_col;
    *rows = ws.ws_row;
    return 0;
}
*/
import "C"

import (
	"os"
	"sync"
)

func isTerminal(f *os.File) bool {
	return C.isatty(C.int(f.Fd())) != 0
}

func currentTerminalSize() (cols, rows uint16) {
	for _, f := range []*os.File{os.Stdin, os.Stdout, os.Stderr} {
		var c, r C.ushort
		if C.swipterm_winsize(C.int(f.Fd()), &c, &r) == 0 && c > 0 && r > 0 {
			return uint16(c), uint16(r)
		}
	}
	return 0, 0
}

type terminalGuard struct {
	mu      sync.Mutex
	allows  bool
	enabled bool
	saved   C.struct_termios
}

func newTerminalGuard(stdinIsTTY, stdoutIsTTY bool) *terminalGuard {
	return &terminalGuard{allows: stdinIsTTY && stdoutIsTTY}
}

func (g *terminalGuard) enableRaw() (cols, rows uint16, ok bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.allows {
		return 0, 0, false
	}
	if !g.enabled {
		if C.swipterm_enable_raw(C.int(os.Stdin.Fd()), &g.saved) != 0 {
			return 0, 0, false
		}
		g.enabled = true
	}
	cols, rows = currentTerminalSize()
	if cols == 0 || rows == 0 {
		cols, rows = 80, 24
	}
	return cols, rows, true
}

func (g *terminalGuard) restore() {
	g.mu.Lock()
	defer g.mu.Unlock()
	if !g.enabled {
		return
	}
	C.swipterm_restore_termios(C.int(os.Stdin.Fd()), &g.saved)
	g.enabled = false
}

func pollReadable(fd int, wakeFD int) (readable bool, woken bool) {
	var fdReady, wakeReady C.int
	rc := C.swipterm_poll_two(C.int(fd), C.int(wakeFD), -1, &fdReady, &wakeReady)
	if rc <= 0 {
		return false, true
	}
	if wakeReady != 0 && fdReady == 0 {
		return false, true
	}
	return fdReady != 0, wakeReady != 0
}

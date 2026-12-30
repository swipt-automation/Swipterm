//go:build darwin && cgo

package main

/*
#include <stdlib.h>
#include "bonjour_darwin.h"
*/
import "C"

import (
	"context"
	"fmt"
	"net"
	"net/netip"
	"runtime/cgo"
	"slices"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const bonjourServiceType = "_swipterm._tcp"

type discoveredDevice struct {
	Instance  string
	Name      string
	UDID      string
	BundleID  string
	Host      string
	Port      uint16
	Endpoints []netip.AddrPort
}

func (d discoveredDevice) displayName() string {
	if d.Name != "" {
		return d.Name
	}
	return d.Instance
}

func (d discoveredDevice) primaryAddress() string {
	if len(d.Endpoints) > 0 {
		return d.Endpoints[0].String()
	}
	if d.Host != "" && d.Port != 0 {
		return fmt.Sprintf("%s:%d", d.Host, d.Port)
	}
	return ""
}

type resolveTarget struct {
	browser  *bonjourBrowser
	iface    uint32
	instance string
}

type addrTarget struct {
	browser  *bonjourBrowser
	instance string
	host     string
	port     uint16
	txt      map[string]string
}

type bonjourBrowser struct {
	connection C.DNSServiceRef
	handles    []cgo.Handle
	subRefs    []C.DNSServiceRef
	resolving  map[string]bool
	devices    map[string]*discoveredDevice
	order      []string
	updated    bool
}

func (b *bonjourBrowser) trackHandle(value any) C.uintptr_t {
	h := cgo.NewHandle(value)
	b.handles = append(b.handles, h)
	return C.uintptr_t(h)
}

func (b *bonjourBrowser) close() {
	if b.connection != nil {
		C.DNSServiceRefDeallocate(b.connection)
		b.connection = nil
	}
	b.subRefs = nil
	for _, h := range b.handles {
		h.Delete()
	}
	b.handles = nil
}

func (b *bonjourBrowser) snapshot() []discoveredDevice {
	out := make([]discoveredDevice, 0, len(b.order))
	for _, key := range b.order {
		dev := b.devices[key]
		if dev != nil && len(dev.Endpoints) > 0 {
			cp := *dev
			cp.Endpoints = slices.Clone(dev.Endpoints)
			out = append(out, cp)
		}
	}
	return out
}

func (b *bonjourBrowser) recordEndpoint(target *addrTarget, addr netip.Addr) {
	udid := target.txt["udid"]
	name := target.txt["name"]
	if name == "" {
		name = target.instance
	}
	bundleID := target.txt["bundle"]
	cleanHost := strings.TrimSuffix(target.host, ".")

	var key string
	if udid != "" {
		key = "udid:" + strings.ToLower(udid)
	} else {
		key = "inst:" + strings.ToLower(target.instance) + "|" + strings.ToLower(cleanHost)
	}

	dev := b.devices[key]
	if dev == nil {
		dev = &discoveredDevice{
			Instance: target.instance,
			Name:     name,
			UDID:     udid,
			BundleID: bundleID,
			Host:     cleanHost,
			Port:     target.port,
		}
		b.devices[key] = dev
		b.order = append(b.order, key)
	} else {
		if dev.UDID == "" && udid != "" {
			dev.UDID = udid
		}
		if dev.BundleID == "" && bundleID != "" {
			dev.BundleID = bundleID
		}
		if name != "" {
			dev.Name = name
		}
		if cleanHost != "" {
			dev.Host = cleanHost
		}
		if target.port != 0 {
			dev.Port = target.port
		}
	}

	endpoint := netip.AddrPortFrom(addr, target.port)
	if !slices.Contains(dev.Endpoints, endpoint) {
		dev.Endpoints = append(dev.Endpoints, endpoint)
		slices.SortStableFunc(dev.Endpoints, compareEndpoints)
		b.updated = true
	}
}

func compareEndpoints(a, b netip.AddrPort) int {
	return endpointPriority(a.Addr()) - endpointPriority(b.Addr())
}

func endpointPriority(addr netip.Addr) int {
	switch {
	case addr.IsLoopback():
		return 0
	case addr.Is4():
		return 1
	case addr.IsLinkLocalUnicast() && addr.Zone() != "":
		return 2
	default:
		return 3
	}
}

//export swiptermBrowseCallback
func swiptermBrowseCallback(
	flags C.uint32_t,
	interfaceIndex C.uint32_t,
	errorCode C.int32_t,
	serviceName *C.char,
	regtype *C.char,
	replyDomain *C.char,
	handle C.uintptr_t,
) {
	if errorCode != C.kDNSServiceErr_NoError || (flags&C.kDNSServiceFlagsAdd) == 0 {
		return
	}
	b := cgo.Handle(handle).Value().(*bonjourBrowser)
	if b.connection == nil {
		return
	}
	instance := C.GoString(serviceName)
	domain := C.GoString(replyDomain)
	resolveKey := fmt.Sprintf("%d|%s|%s", uint32(interfaceIndex), instance, domain)
	if b.resolving[resolveKey] {
		return
	}
	b.resolving[resolveKey] = true

	targetHandle := b.trackHandle(&resolveTarget{
		browser:  b,
		iface:    uint32(interfaceIndex),
		instance: instance,
	})
	var ref C.DNSServiceRef
	if C.swipterm_dnssd_resolve(b.connection, &ref, interfaceIndex, serviceName, regtype, replyDomain, targetHandle) == C.kDNSServiceErr_NoError {
		b.subRefs = append(b.subRefs, ref)
	}
}

//export swiptermResolveCallback
func swiptermResolveCallback(
	sdRef C.DNSServiceRef,
	flags C.uint32_t,
	interfaceIndex C.uint32_t,
	errorCode C.int32_t,
	fullname *C.char,
	hosttarget *C.char,
	port C.uint16_t,
	txtLen C.uint16_t,
	txtRecord unsafe.Pointer,
	handle C.uintptr_t,
) {
	_ = flags
	_ = fullname
	t := cgo.Handle(handle).Value().(*resolveTarget)
	b := t.browser
	if idx := slices.Index(b.subRefs, sdRef); idx >= 0 {
		C.DNSServiceRefDeallocate(sdRef)
		b.subRefs = slices.Delete(b.subRefs, idx, idx+1)
	}
	if errorCode != C.kDNSServiceErr_NoError || b.connection == nil || hosttarget == nil || port == 0 {
		return
	}

	var rawTXT []byte
	if txtLen > 0 && txtRecord != nil {
		rawTXT = C.GoBytes(txtRecord, C.int(txtLen))
	}
	txt := parseTXTRecord(rawTXT)
	host := C.GoString(hosttarget)

	addrHandle := b.trackHandle(&addrTarget{
		browser:  b,
		instance: t.instance,
		host:     host,
		port:     uint16(port),
		txt:      txt,
	})
	var addrRef C.DNSServiceRef
	if C.swipterm_dnssd_getaddrinfo(b.connection, &addrRef, interfaceIndex, hosttarget, addrHandle) == C.kDNSServiceErr_NoError {
		b.subRefs = append(b.subRefs, addrRef)
	}
}

//export swiptermAddrCallback
func swiptermAddrCallback(
	flags C.uint32_t,
	interfaceIndex C.uint32_t,
	errorCode C.int32_t,
	hostname *C.char,
	family C.int,
	addrBytes unsafe.Pointer,
	scopeID C.uint32_t,
	handle C.uintptr_t,
) {
	_ = hostname
	if errorCode != C.kDNSServiceErr_NoError || (flags&C.kDNSServiceFlagsAdd) == 0 || addrBytes == nil {
		return
	}
	t := cgo.Handle(handle).Value().(*addrTarget)
	var addr netip.Addr
	switch family {
	case C.AF_INET:
		var raw [4]byte
		copy(raw[:], unsafe.Slice((*byte)(addrBytes), 4))
		addr = netip.AddrFrom4(raw)
	case C.AF_INET6:
		var raw [16]byte
		copy(raw[:], unsafe.Slice((*byte)(addrBytes), 16))
		addr = netip.AddrFrom16(raw)
		if addr.IsLinkLocalUnicast() {
			scope := uint32(scopeID)
			if scope == 0 {
				scope = uint32(interfaceIndex)
			}
			if scope == 0 {
				return
			}
			iface, err := net.InterfaceByIndex(int(scope))
			if err != nil || iface.Name == "" {
				return
			}
			addr = addr.WithZone(iface.Name)
		}
	default:
		return
	}
	if !addr.IsValid() || addr.IsUnspecified() {
		return
	}
	t.browser.recordEndpoint(t, addr)
}

func parseTXTRecord(raw []byte) map[string]string {
	txt := make(map[string]string)
	for len(raw) > 0 {
		n := int(raw[0])
		raw = raw[1:]
		if n > len(raw) {
			break
		}
		entry := string(raw[:n])
		raw = raw[n:]
		if key, val, ok := strings.Cut(entry, "="); ok && key != "" {
			txt[strings.ToLower(key)] = val
		}
	}
	return txt
}

func browseBonjour(
	ctx context.Context,
	maxWait time.Duration,
	settle time.Duration,
	stopWhen func([]discoveredDevice) bool,
) ([]discoveredDevice, error) {
	var wake [2]int
	syscall.ForkLock.RLock()
	err := syscall.Pipe(wake[:])
	if err == nil {
		syscall.CloseOnExec(wake[0])
		syscall.CloseOnExec(wake[1])
	}
	syscall.ForkLock.RUnlock()
	if err != nil {
		return nil, fmt.Errorf("pipe: %w", err)
	}
	defer syscall.Close(wake[0])

	browseCtx, cancel := context.WithTimeout(ctx, maxWait)
	defer cancel()
	stopWake := context.AfterFunc(browseCtx, func() {
		_ = syscall.Close(wake[1])
	})
	defer func() {
		if stopWake() {
			_ = syscall.Close(wake[1])
		}
	}()

	b := &bonjourBrowser{
		resolving: make(map[string]bool),
		devices:   make(map[string]*discoveredDevice),
	}
	defer b.close()

	if code := C.DNSServiceCreateConnection(&b.connection); code != C.kDNSServiceErr_NoError {
		return nil, fmt.Errorf("DNSServiceCreateConnection: error %d", int(code))
	}
	cType := C.CString(bonjourServiceType)
	defer C.free(unsafe.Pointer(cType))
	var browseRef C.DNSServiceRef
	code := C.swipterm_dnssd_browse(b.connection, &browseRef, cType, b.trackHandle(b))
	if code != C.kDNSServiceErr_NoError {
		return nil, fmt.Errorf("DNSServiceBrowse: error %d", int(code))
	}
	b.subRefs = append(b.subRefs, browseRef)

	fd := C.int(C.DNSServiceRefSockFD(b.connection))
	var settleDeadline time.Time

	for {
		timeoutMS := -1
		if !settleDeadline.IsZero() {
			remaining := time.Until(settleDeadline)
			if remaining <= 0 {
				break
			}
			timeoutMS = max(int(remaining.Milliseconds()), 1)
		}
		var fdReady, wakeReady C.int
		rc := C.swipterm_poll_two(fd, C.int(wake[0]), C.int(timeoutMS), &fdReady, &wakeReady)
		if rc < 0 {
			return nil, fmt.Errorf("poll(dnssd): %d", int(rc))
		}
		if rc == 0 {
			break
		}
		if fdReady != 0 {
			b.updated = false
			if procCode := C.DNSServiceProcessResult(b.connection); procCode != C.kDNSServiceErr_NoError {
				return b.snapshot(), fmt.Errorf("DNSServiceProcessResult: error %d", int(procCode))
			}
			for {
				var moreFD, moreWake C.int
				if C.swipterm_poll_two(fd, C.int(wake[0]), 0, &moreFD, &moreWake) <= 0 || moreFD == 0 {
					break
				}
				if C.DNSServiceProcessResult(b.connection) != C.kDNSServiceErr_NoError {
					break
				}
			}
			snap := b.snapshot()
			if stopWhen != nil && stopWhen(snap) {
				var drainFD, drainWake C.int
				for C.swipterm_poll_two(fd, C.int(wake[0]), 15, &drainFD, &drainWake) > 0 && drainFD != 0 {
					if C.DNSServiceProcessResult(b.connection) != C.kDNSServiceErr_NoError {
						break
					}
				}
				return b.snapshot(), nil
			}
			if len(snap) > 0 && settle > 0 && (settleDeadline.IsZero() || b.updated) {
				settleDeadline = time.Now().Add(settle)
			}
		}
		if wakeReady != 0 {
			break
		}
	}

	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return b.snapshot(), nil
}

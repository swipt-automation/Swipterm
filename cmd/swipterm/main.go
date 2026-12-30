//go:build darwin && cgo

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	initialBrowseTimeout = 1200 * time.Millisecond
	browseSettleWindow   = 150 * time.Millisecond
	completionTimeout    = 400 * time.Millisecond
	launchConnectTimeout = 15 * time.Second
)

const cliUsage = `usage: swipterm [-d <device>] <command> [options]
       swipterm -l [-a] [--json]

options:
  -d, --device <udid|name|host:port>  Target device
  -l, --list                          List discovered devices
  -a, --all                           Include offline paired devices with --list
  -h, --help                          Show help
`

type cliOptions struct {
	device   string
	listMode bool
	listAll  bool
	listJSON bool
	showHelp bool
	command  []string
}

func main() {
	opts, err := parseCLI(os.Args[1:])
	if err != nil {
		fmt.Fprintf(os.Stderr, "swipterm: %v\n%s", err, cliUsage)
		os.Exit(2)
	}
	if opts.device == "" {
		opts.device = os.Getenv("SWIPTERM_DEVICE")
	}

	ctx := context.Background()

	if opts.listMode {
		if err := runListDevices(ctx, opts.listAll, opts.listJSON); err != nil {
			fmt.Fprintf(os.Stderr, "swipterm: %v\n", err)
			os.Exit(1)
		}
		return
	}

	if opts.showHelp {
		fmt.Print(cliUsage)
		if conn, err := connectOnlineOnly(ctx, opts.device, initialBrowseTimeout); err == nil {
			fmt.Println()
			_, _ = runRemoteInvocation(conn, []string{"--help"})
		}
		return
	}

	if len(opts.command) == 0 {
		fmt.Fprint(os.Stderr, cliUsage)
		os.Exit(2)
	}

	if opts.command[0] == "__complete" {
		runCompletion(ctx, opts.device, opts.command[1:])
		return
	}

	conn, err := connectOrLaunch(ctx, opts.device)
	if err != nil {
		fmt.Fprintf(os.Stderr, "swipterm: %v\n", err)
		os.Exit(1)
	}
	status, err := runRemoteInvocation(conn, opts.command)
	if err != nil {
		fmt.Fprintf(os.Stderr, "swipterm: %v\n", err)
		os.Exit(1)
	}
	os.Exit(status)
}

func parseCLI(args []string) (cliOptions, error) {
	var opts cliOptions
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			opts.command = args[i+1:]
			break
		}
		if !strings.HasPrefix(arg, "-") || arg == "-" {
			opts.command = args[i:]
			break
		}
		switch {
		case arg == "-d" || arg == "--device":
			if i+1 >= len(args) {
				return opts, fmt.Errorf("missing value for %s", arg)
			}
			i++
			opts.device = args[i]
		case strings.HasPrefix(arg, "-d="):
			opts.device = strings.TrimPrefix(arg, "-d=")
		case strings.HasPrefix(arg, "--device="):
			opts.device = strings.TrimPrefix(arg, "--device=")
		case arg == "-l" || arg == "--list" || arg == "--devices":
			opts.listMode = true
		case arg == "-a" || arg == "--all":
			opts.listAll = true
		case arg == "--json":
			opts.listJSON = true
		case arg == "-h" || arg == "--help":
			opts.showHelp = true
		default:
			return opts, fmt.Errorf("unknown option: %s", arg)
		}
	}
	if len(opts.command) > 0 && opts.listMode {
		return opts, fmt.Errorf("unexpected argument with --list: %s", opts.command[0])
	}
	if opts.listJSON && !opts.listMode {
		opts.command = append([]string{"--json"}, opts.command...)
	}
	return opts, nil
}

func isDirectHostPort(selector string) bool {
	if selector == "" || !strings.Contains(selector, ":") {
		return false
	}
	host, portText, err := net.SplitHostPort(selector)
	if err != nil || host == "" {
		return false
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	return err == nil && port > 0
}

func connectOnlineOnly(ctx context.Context, selector string, timeout time.Duration) (net.Conn, error) {
	if isDirectHostPort(selector) {
		return dialHostPort(ctx, selector)
	}
	var stopWhen func([]discoveredDevice) bool
	if selector != "" {
		stopWhen = func(list []discoveredDevice) bool {
			return slices.ContainsFunc(list, func(d discoveredDevice) bool {
				return matchesDiscovered(d, selector)
			})
		}
	}
	found, err := browseBonjour(ctx, timeout, browseSettleWindow, stopWhen)
	if err != nil {
		return nil, err
	}
	target, err := selectDiscovered(found, nil, selector)
	if err != nil {
		return nil, err
	}
	return dialEndpoints(ctx, target.Endpoints)
}

func connectOrLaunch(ctx context.Context, selector string) (net.Conn, error) {
	if isDirectHostPort(selector) {
		return dialHostPort(ctx, selector)
	}

	var stopWhen func([]discoveredDevice) bool
	if selector != "" {
		stopWhen = func(list []discoveredDevice) bool {
			return slices.ContainsFunc(list, func(d discoveredDevice) bool {
				return matchesDiscovered(d, selector)
			})
		}
	}
	found, err := browseBonjour(ctx, initialBrowseTimeout, browseSettleWindow, stopWhen)
	if err != nil && ctx.Err() != nil {
		return nil, err
	}

	if len(found) > 0 {
		if target, selErr := selectDiscovered(found, nil, selector); selErr == nil {
			if conn, dialErr := dialEndpoints(ctx, target.Endpoints); dialErr == nil {
				return conn, nil
			}
		} else if selector == "" && len(found) > 1 {
			return nil, selErr
		}
	}

	paired, pairedErr := listPairedDevices(ctx)
	if len(found) > 0 && selector != "" && len(paired) > 0 {
		if target, selErr := selectDiscovered(found, paired, selector); selErr == nil {
			if conn, dialErr := dialEndpoints(ctx, target.Endpoints); dialErr == nil {
				return conn, nil
			}
		}
	}

	launchTarget, bundleHint, resolveErr := selectLaunchTarget(found, paired, selector, pairedErr)
	if resolveErr != nil {
		return nil, resolveErr
	}

	if err := launchSwiptermApp(ctx, launchTarget.targetIdentifier(), launchTarget.UDID, launchTarget.Name, bundleHint); err != nil {
		return nil, err
	}

	effectiveSelector := selector
	if effectiveSelector == "" {
		effectiveSelector = firstNonEmpty(launchTarget.UDID, launchTarget.Name)
	}

	deadline := time.Now().Add(launchConnectTimeout)
	for time.Now().Before(deadline) {
		remaining := time.Until(deadline)
		wait := min(remaining, 2*time.Second)
		retryFound, browseErr := browseBonjour(ctx, wait, 0, func(list []discoveredDevice) bool {
			return slices.ContainsFunc(list, func(d discoveredDevice) bool {
				return matchesDiscovered(d, effectiveSelector) || samePhysicalDevice(d, launchTarget)
			})
		})
		if browseErr != nil && ctx.Err() != nil {
			return nil, browseErr
		}
		for i := range retryFound {
			if matchesDiscovered(retryFound[i], effectiveSelector) || samePhysicalDevice(retryFound[i], launchTarget) {
				if conn, dialErr := dialEndpoints(ctx, retryFound[i].Endpoints); dialErr == nil {
					return conn, nil
				}
			}
		}
		time.Sleep(150 * time.Millisecond)
	}
	return nil, fmt.Errorf("Swipterm launched on %s but did not become reachable on the network (check Local Network permission)", firstNonEmpty(launchTarget.Name, launchTarget.targetIdentifier()))
}

func selectDiscovered(found []discoveredDevice, paired []pairedDevice, selector string) (*discoveredDevice, error) {
	if selector == "" {
		if len(found) == 0 {
			return nil, errors.New("no Swipterm devices found on the network")
		}
		if len(found) > 1 {
			names := make([]string, 0, len(found))
			for _, d := range found {
				names = append(names, formatDeviceChoice(d.displayName(), d.UDID))
			}
			return nil, fmt.Errorf("multiple devices found (%s); specify one with -d <device>", strings.Join(names, ", "))
		}
		return &found[0], nil
	}

	var matched []discoveredDevice
	for _, d := range found {
		if matchesDiscovered(d, selector) {
			matched = append(matched, d)
		}
	}
	if len(matched) == 0 && len(paired) > 0 {
		for _, p := range paired {
			if !matchesPaired(p, selector) {
				continue
			}
			for _, d := range found {
				if samePhysicalDevice(d, p) {
					matched = append(matched, d)
				}
			}
		}
	}
	if len(matched) == 0 {
		return nil, fmt.Errorf("device %q not found", selector)
	}
	if len(matched) > 1 {
		names := make([]string, 0, len(matched))
		for _, d := range matched {
			names = append(names, formatDeviceChoice(d.displayName(), d.UDID))
		}
		return nil, fmt.Errorf("device %q matches multiple devices (%s)", selector, strings.Join(names, ", "))
	}
	return &matched[0], nil
}

func selectLaunchTarget(
	found []discoveredDevice,
	paired []pairedDevice,
	selector string,
	pairedErr error,
) (pairedDevice, string, error) {
	var bundleHint string
	for _, d := range found {
		if selector == "" || matchesDiscovered(d, selector) {
			if d.BundleID != "" {
				bundleHint = d.BundleID
				break
			}
		}
	}

	if selector != "" {
		var matches []pairedDevice
		for _, p := range paired {
			if matchesPaired(p, selector) {
				matches = append(matches, p)
			}
		}
		if len(matches) == 1 {
			return matches[0], bundleHint, nil
		}
		if len(matches) > 1 {
			var available []pairedDevice
			for _, p := range matches {
				if p.isAvailable() {
					available = append(available, p)
				}
			}
			if len(available) == 1 {
				return available[0], bundleHint, nil
			}
			names := make([]string, 0, len(matches))
			for _, p := range matches {
				names = append(names, formatDeviceChoice(p.Name, p.UDID))
			}
			return pairedDevice{}, "", fmt.Errorf("device %q is ambiguous (%s)", selector, strings.Join(names, ", "))
		}
		if pairedErr != nil {
			return pairedDevice{}, "", pairedErr
		}
		return pairedDevice{CoreDeviceID: selector, Name: selector}, bundleHint, nil
	}

	var available []pairedDevice
	var wired []pairedDevice
	for _, p := range paired {
		if p.isAvailable() {
			available = append(available, p)
			if p.TransportType == "wired" {
				wired = append(wired, p)
			}
		}
	}
	if len(available) == 1 {
		return available[0], bundleHint, nil
	}
	if len(wired) == 1 {
		return wired[0], bundleHint, nil
	}
	if len(available) > 1 {
		names := make([]string, 0, len(available))
		for _, p := range available {
			names = append(names, formatDeviceChoice(p.Name, p.UDID))
		}
		return pairedDevice{}, "", fmt.Errorf("multiple paired devices available (%s); specify one with -d <device>", strings.Join(names, ", "))
	}
	if pairedErr != nil && len(found) == 0 {
		return pairedDevice{}, "", fmt.Errorf("no Swipterm devices found on the network (%v)", pairedErr)
	}
	return pairedDevice{}, "", errors.New("no Swipterm devices found")
}

func formatDeviceChoice(name, udid string) string {
	switch {
	case name != "" && udid != "":
		return fmt.Sprintf("%s [%s]", name, udid)
	case name != "":
		return name
	default:
		return udid
	}
}

type listedDeviceEntry struct {
	Name    string `json:"name"`
	UDID    string `json:"udid,omitempty"`
	Address string `json:"address,omitempty"`
	Bundle  string `json:"bundle,omitempty"`
	State   string `json:"state"`
}

func runListDevices(ctx context.Context, includeAll bool, asJSON bool) error {
	var (
		found  []discoveredDevice
		paired []pairedDevice
		bErr   error
		wg     sync.WaitGroup
	)
	wg.Go(func() {
		found, bErr = browseBonjour(ctx, initialBrowseTimeout, 250*time.Millisecond, nil)
	})
	wg.Go(func() {
		paired, _ = listPairedDevices(ctx)
	})
	wg.Wait()
	if bErr != nil {
		return bErr
	}

	var entries []listedDeviceEntry
	matchedPaired := make([]bool, len(paired))
	for _, d := range found {
		udid := d.UDID
		for idx, p := range paired {
			if samePhysicalDevice(d, p) {
				matchedPaired[idx] = true
				if udid == "" {
					udid = p.UDID
				}
				break
			}
		}
		entries = append(entries, listedDeviceEntry{
			Name:    d.displayName(),
			UDID:    udid,
			Address: d.primaryAddress(),
			Bundle:  d.BundleID,
			State:   "online",
		})
	}

	if includeAll {
		for idx, p := range paired {
			if matchedPaired[idx] {
				continue
			}
			state := "offline"
			if p.isAvailable() {
				state = "paired (" + p.TransportType + ")"
			}
			entries = append(entries, listedDeviceEntry{
				Name:  p.Name,
				UDID:  p.UDID,
				State: state,
			})
		}
	}

	slices.SortFunc(entries, func(a, b listedDeviceEntry) int {
		return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})

	if asJSON {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		return enc.Encode(entries)
	}

	if len(entries) == 0 {
		if includeAll {
			fmt.Fprintln(os.Stderr, "No devices found.")
		} else {
			fmt.Fprintln(os.Stderr, "No online Swipterm devices found (use -a to include offline paired devices).")
		}
		return nil
	}

	rows := make([][]string, 0, len(entries))
	for _, e := range entries {
		row := []string{
			e.Name,
			valueOrDash(e.UDID),
			valueOrDash(e.Address),
			e.State,
		}
		rows = append(rows, row)
	}
	fmt.Print(formatTable(rows))
	return nil
}

func valueOrDash(s string) string {
	if s == "" {
		return "-"
	}
	return s
}

func formatTable(rows [][]string) string {
	if len(rows) == 0 {
		return ""
	}
	widths := make([]int, len(rows[0]))
	for _, row := range rows {
		for col, cell := range row {
			if len(cell) > widths[col] {
				widths[col] = len(cell)
			}
		}
	}
	var out strings.Builder
	for _, row := range rows {
		var line strings.Builder
		for col, cell := range row {
			if col > 0 {
				line.WriteString("  ")
			}
			line.WriteString(cell)
			if col < len(row)-1 {
				for pad := len(cell); pad < widths[col]; pad++ {
					line.WriteByte(' ')
				}
			}
		}
		out.WriteString(strings.TrimRight(line.String(), " "))
		out.WriteByte('\n')
	}
	return out.String()
}

func runCompletion(ctx context.Context, cliDevice string, rest []string) {
	descriptions := false
	sepIdx := -1
	for i, arg := range rest {
		if arg == "--" {
			sepIdx = i
			break
		}
		if arg == "--descriptions" {
			descriptions = true
		}
	}
	var prefixArgs []string
	var words []string
	if sepIdx >= 0 {
		prefixArgs = rest[:sepIdx+1]
		words = rest[sepIdx+1:]
	} else {
		words = rest
	}
	if len(words) == 0 {
		words = []string{""}
	}

	targetDevice := cliDevice
	stripped := words
	for len(stripped) > 1 {
		token := stripped[0]
		if token == "-d" || token == "--device" {
			if len(stripped) == 2 {
				completeDeviceNames(ctx, stripped[1], "", descriptions)
				return
			}
			targetDevice = stripped[1]
			stripped = stripped[2:]
			continue
		}
		if after, ok := strings.CutPrefix(token, "-d="); ok {
			targetDevice = after
			stripped = stripped[1:]
			continue
		}
		if after, ok := strings.CutPrefix(token, "--device="); ok {
			targetDevice = after
			stripped = stripped[1:]
			continue
		}
		if token == "-a" || token == "--all" {
			stripped = stripped[1:]
			continue
		}
		break
	}

	if len(stripped) == 1 {
		cur := stripped[0]
		if after, ok := strings.CutPrefix(cur, "-d="); ok {
			completeDeviceNames(ctx, after, "-d=", descriptions)
			return
		}
		if after, ok := strings.CutPrefix(cur, "--device="); ok {
			completeDeviceNames(ctx, after, "--device=", descriptions)
			return
		}
		if strings.HasPrefix(cur, "-") {
			localFlags := [][2]string{
				{"-d", "Target device"},
				{"--device", "Target device"},
				{"-l", "List discovered devices"},
				{"--list", "List discovered devices"},
				{"-h", "Show help"},
				{"--help", "Show help"},
			}
			for _, f := range localFlags {
				if strings.HasPrefix(f[0], cur) {
					emitCompletion(f[0], f[1], descriptions)
				}
			}
			return
		}
	}

	conn, err := connectOnlineOnly(ctx, targetDevice, completionTimeout)
	if err != nil {
		return
	}
	forward := append([]string{"__complete"}, prefixArgs...)
	forward = append(forward, stripped...)
	_, _ = runRemoteInvocation(conn, forward)
}

func completeDeviceNames(ctx context.Context, prefix string, flagPrefix string, descriptions bool) {
	var (
		found  []discoveredDevice
		paired []pairedDevice
		wg     sync.WaitGroup
	)
	wg.Go(func() {
		found, _ = browseBonjour(ctx, completionTimeout, 100*time.Millisecond, nil)
	})
	wg.Go(func() {
		paired, _ = listPairedDevices(ctx)
	})
	wg.Wait()

	seen := make(map[string]bool)
	addCandidate := func(val, desc string) {
		if val == "" || !strings.HasPrefix(strings.ToLower(val), strings.ToLower(prefix)) {
			return
		}
		key := strings.ToLower(val)
		if seen[key] {
			return
		}
		seen[key] = true
		emitCompletion(flagPrefix+val, desc, descriptions)
	}

	for _, d := range found {
		slug := labelName(d.displayName())
		desc := "online"
		if d.UDID != "" {
			desc = d.UDID + " (online)"
		}
		addCandidate(slug, desc)
		if d.UDID != "" {
			addCandidate(d.UDID, d.displayName()+" (online)")
		}
	}
	for _, p := range paired {
		if !p.isAvailable() {
			continue
		}
		slug := labelName(p.Name)
		addCandidate(slug, p.UDID)
		if p.UDID != "" {
			addCandidate(p.UDID, p.Name)
		}
	}
}

func emitCompletion(value, description string, withDescriptions bool) {
	if withDescriptions && description != "" {
		fmt.Printf("%s\t%s\n", value, description)
	} else {
		fmt.Println(value)
	}
}

//go:build darwin

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"slices"
	"strings"
)

const defaultBundleID = "io.nekohasekai.swipterm"

var swiptermBundlePattern = regexp.MustCompile(`^io\.nekohasekai\.swipterm(?:\.[A-Za-z0-9_-]+)?$`)

type pairedDevice struct {
	CoreDeviceID       string
	UDID               string
	Name               string
	PairingState       string
	TransportType      string
	ConnectionState    string
	PotentialHostnames []string
}

func (d pairedDevice) targetIdentifier() string {
	if d.UDID != "" {
		return d.UDID
	}
	return d.CoreDeviceID
}

func (d pairedDevice) isAvailable() bool {
	return d.PairingState == "paired" && d.ConnectionState != "unavailable" && d.TransportType != ""
}

func labelName(name string) string {
	cleaned := strings.NewReplacer("'", "", "’", "").Replace(name)
	var buf strings.Builder
	for _, r := range cleaned {
		if r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
			buf.WriteRune(r)
		} else {
			buf.WriteByte('-')
		}
	}
	var parts []string
	for part := range strings.SplitSeq(buf.String(), "-") {
		if part != "" {
			parts = append(parts, part)
		}
	}
	slug := strings.Join(parts, "-")
	if slug == "" {
		return name
	}
	return slug
}

func matchesDiscovered(dev discoveredDevice, selector string) bool {
	if selector == "" {
		return true
	}
	if dev.UDID != "" && strings.EqualFold(dev.UDID, selector) {
		return true
	}
	for _, candidate := range []string{dev.Name, dev.Instance} {
		if candidate == "" {
			continue
		}
		if strings.EqualFold(candidate, selector) || strings.EqualFold(labelName(candidate), labelName(selector)) {
			return true
		}
	}
	if dev.Host != "" {
		cleanHost := strings.TrimSuffix(strings.ToLower(dev.Host), ".local")
		cleanSel := strings.TrimSuffix(strings.ToLower(selector), ".local")
		if cleanHost == cleanSel {
			return true
		}
	}
	return false
}

func matchesPaired(dev pairedDevice, selector string) bool {
	if selector == "" {
		return true
	}
	if dev.UDID != "" && strings.EqualFold(dev.UDID, selector) {
		return true
	}
	if dev.CoreDeviceID != "" && strings.EqualFold(dev.CoreDeviceID, selector) {
		return true
	}
	if dev.Name != "" && (strings.EqualFold(dev.Name, selector) || strings.EqualFold(labelName(dev.Name), labelName(selector))) {
		return true
	}
	cleanSel := strings.TrimSuffix(strings.TrimSuffix(strings.ToLower(selector), ".local"), ".coredevice")
	for _, host := range dev.PotentialHostnames {
		cleanHost := strings.TrimSuffix(strings.TrimSuffix(strings.ToLower(host), ".local"), ".coredevice")
		if cleanHost == cleanSel {
			return true
		}
	}
	return false
}

func samePhysicalDevice(discovered discoveredDevice, paired pairedDevice) bool {
	if discovered.UDID != "" && paired.UDID != "" {
		return strings.EqualFold(discovered.UDID, paired.UDID)
	}
	if paired.Name != "" {
		for _, candidate := range []string{discovered.Name, discovered.Instance} {
			if candidate != "" && (strings.EqualFold(candidate, paired.Name) || strings.EqualFold(labelName(candidate), labelName(paired.Name))) {
				return true
			}
		}
	}
	if discovered.Host != "" {
		discHost := strings.TrimSuffix(strings.ToLower(discovered.Host), ".local")
		if discHost == strings.ToLower(labelName(paired.Name)) {
			return true
		}
	}
	return false
}

func listPairedDevices(ctx context.Context) ([]pairedDevice, error) {
	cmd := exec.CommandContext(ctx, "xcrun", "devicectl", "list", "devices", "--json-output", "-")
	output, err := cmd.Output()
	if err != nil {
		return nil, devicectlError("list devices", err)
	}
	var payload struct {
		Result struct {
			Devices []struct {
				Identifier string `json:"identifier"`
				Properties struct {
					Connection struct {
						PairingState  string `json:"pairingState"`
						State         string `json:"state"`
						TransportType string `json:"transportType"`
					} `json:"connection"`
					Hardware struct {
						Fidelity   string `json:"fidelity"`
						OSPlatform string `json:"osPlatform"`
						UDID       string `json:"udid"`
					} `json:"hardware"`
					State struct {
						Name string `json:"name"`
					} `json:"state"`
				} `json:"properties"`
				ConnectionProperties struct {
					PairingState       string   `json:"pairingState"`
					TransportType      string   `json:"transportType"`
					TunnelState        string   `json:"tunnelState"`
					PotentialHostnames []string `json:"potentialHostnames"`
				} `json:"connectionProperties"`
				DeviceProperties struct {
					Name string `json:"name"`
				} `json:"deviceProperties"`
				HardwareProperties struct {
					Platform string `json:"platform"`
					Reality  string `json:"reality"`
					UDID     string `json:"udid"`
				} `json:"hardwareProperties"`
			} `json:"devices"`
		} `json:"result"`
	}
	if err := json.Unmarshal(output, &payload); err != nil {
		return nil, fmt.Errorf("decode devicectl list devices: %w", err)
	}

	var list []pairedDevice
	for _, item := range payload.Result.Devices {
		fidelity := firstNonEmpty(item.Properties.Hardware.Fidelity, item.HardwareProperties.Reality)
		if fidelity != "physical" {
			continue
		}
		platform := firstNonEmpty(item.Properties.Hardware.OSPlatform, item.HardwareProperties.Platform)
		if platform != "iOS" && platform != "iPadOS" {
			continue
		}
		list = append(list, pairedDevice{
			CoreDeviceID:       item.Identifier,
			UDID:               firstNonEmpty(item.Properties.Hardware.UDID, item.HardwareProperties.UDID),
			Name:               firstNonEmpty(item.Properties.State.Name, item.DeviceProperties.Name),
			PairingState:       firstNonEmpty(item.Properties.Connection.PairingState, item.ConnectionProperties.PairingState),
			TransportType:      firstNonEmpty(item.Properties.Connection.TransportType, item.ConnectionProperties.TransportType),
			ConnectionState:    firstNonEmpty(item.Properties.Connection.State, item.ConnectionProperties.TunnelState),
			PotentialHostnames: item.ConnectionProperties.PotentialHostnames,
		})
	}
	return list, nil
}

func launchSwiptermApp(ctx context.Context, deviceIdentifier string, udid string, deviceName string, bundleID string) error {
	if bundleID == "" {
		bundleID = defaultBundleID
	}
	env := make(map[string]string)
	if udid != "" {
		env["SWIPTERM_DEVICE_UDID"] = udid
	}
	if deviceName != "" {
		env["SWIPTERM_DEVICE_NAME"] = deviceName
	}

	tryLaunch := func(bundle string) error {
		args := []string{"devicectl", "device", "process", "launch", "--quiet", "--device", deviceIdentifier}
		if len(env) > 0 {
			encoded, err := json.Marshal(env)
			if err == nil {
				args = append(args, "-e", string(encoded))
			}
		}
		args = append(args, bundle)
		cmd := exec.CommandContext(ctx, "xcrun", args...)
		if _, err := cmd.Output(); err != nil {
			return devicectlError("device process launch", err)
		}
		return nil
	}

	firstErr := tryLaunch(bundleID)
	if firstErr == nil {
		return nil
	}
	if installed, err := findInstalledSwiptermBundle(ctx, deviceIdentifier); err == nil && installed != "" && installed != bundleID {
		if retryErr := tryLaunch(installed); retryErr == nil {
			return nil
		}
	}
	return firstErr
}

func findInstalledSwiptermBundle(ctx context.Context, deviceIdentifier string) (string, error) {
	cmd := exec.CommandContext(ctx, "xcrun", "devicectl", "device", "info", "apps", "--device", deviceIdentifier, "--json-output", "-")
	output, err := cmd.Output()
	if err != nil {
		return "", err
	}
	var payload struct {
		Result struct {
			Apps []struct {
				BundleIdentifier string `json:"bundleIdentifier"`
			} `json:"apps"`
		} `json:"result"`
	}
	if err := json.Unmarshal(output, &payload); err != nil {
		return "", err
	}
	var candidates []string
	for _, app := range payload.Result.Apps {
		id := app.BundleIdentifier
		if !swiptermBundlePattern.MatchString(id) {
			continue
		}
		if strings.HasSuffix(id, ".darwin-worker") || strings.HasSuffix(id, ".screenshots") {
			continue
		}
		candidates = append(candidates, id)
	}
	if slices.Contains(candidates, defaultBundleID) {
		return defaultBundleID, nil
	}
	if len(candidates) > 0 {
		slices.Sort(candidates)
		return candidates[0], nil
	}
	return "", nil
}

func devicectlError(subcommand string, err error) error {
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) && len(exitErr.Stderr) > 0 {
		msg := strings.TrimSpace(string(exitErr.Stderr))
		if msg != "" {
			return fmt.Errorf("devicectl %s: %s", subcommand, msg)
		}
	}
	return fmt.Errorf("devicectl %s: %w", subcommand, err)
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}

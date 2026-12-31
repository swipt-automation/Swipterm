package main

import (
	"context"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

const (
	remotePackage = "/var/tmp/Swipterm.deb"
	replaceScript = `pids=$(ps -A -o pid=,comm= | grep -F /Applications/Swipterm.app/ | while read -r pid _; do echo "$pid"; done)
[ -z "$pids" ] || kill $pids
dpkg -i ` + remotePackage + `
status=$?
rm -f ` + remotePackage + `
exit $status`
)

type jailbrokenDevice struct {
	destination  string
	architecture string
	swiptURL     string
}

func connectJailbroken(ctx context.Context, destination string) (target, error) {
	device := &jailbrokenDevice{destination: destination}
	answer, err := device.shell(ctx, "", "uname -n && dpkg --print-architecture")
	if err != nil {
		return nil, err
	}
	hostname, architecture, _ := strings.Cut(answer, "\n")
	device.architecture = architecture
	if err := device.sudo(ctx, "true"); err != nil {
		return nil, fmt.Errorf("%w\nSet SUDO_PASSWORD to the password of %s", err, destination)
	}
	devices, err := output(ctx, "", "swipt", "device", "list")
	if err != nil {
		return nil, err
	}
	for line := range strings.Lines(devices) {
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		address, err := url.Parse(fields[1])
		if err == nil && strings.EqualFold(address.Hostname(), hostname+".local") {
			device.swiptURL = fields[1]
			return device, nil
		}
	}
	return nil, fmt.Errorf("swipt device list has no Swipt at %s.local", hostname)
}

func (d *jailbrokenDevice) swiptDevice() string {
	return d.swiptURL
}

func (d *jailbrokenDevice) command() []string {
	return []string{"ssh", d.destination, "swipterm"}
}

func (d *jailbrokenDevice) install(ctx context.Context, productsDir string) error {
	path := filepath.Join(productsDir, "Swipterm-"+d.architecture+".deb")
	copied, err := exec.CommandContext(ctx, "scp", "-q", path, d.destination+":"+remotePackage).CombinedOutput()
	if err != nil {
		return fmt.Errorf("scp %s: %w: %s", path, err, copied)
	}
	return d.sudo(ctx, replaceScript)
}

func (d *jailbrokenDevice) launch(ctx context.Context) error {
	_, err := swiptEvaluate(ctx, d, fmt.Sprintf("await device.launchApplication(%q)", bundleID))
	return err
}

func (d *jailbrokenDevice) sudo(ctx context.Context, script string) error {
	_, err := d.shell(ctx, os.Getenv("SUDO_PASSWORD")+"\n", "sudo -S -p '' sh -c '"+script+"'")
	return err
}

func (d *jailbrokenDevice) shell(ctx context.Context, input, command string) (string, error) {
	return output(ctx, input, "ssh", d.destination, command)
}

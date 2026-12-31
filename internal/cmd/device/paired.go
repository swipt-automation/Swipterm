package main

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
)

type pairedDevice struct {
	name string
	udid string
}

func connectPaired(ctx context.Context, name string) (target, error) {
	content, err := output(ctx, "", "xcrun", "devicectl", "device", "info", "details", "--quiet", "--device", name, "--json-output", "-")
	if err != nil {
		return nil, err
	}
	var details struct {
		Result struct {
			Properties struct {
				Hardware struct {
					UDID string `json:"udid"`
				} `json:"hardware"`
				State struct {
					Name string `json:"name"`
				} `json:"state"`
			} `json:"properties"`
		} `json:"result"`
	}
	if err := json.Unmarshal([]byte(content), &details); err != nil {
		return nil, fmt.Errorf("decode devicectl device info details: %w", err)
	}
	properties := details.Result.Properties
	return &pairedDevice{name: properties.State.Name, udid: properties.Hardware.UDID}, nil
}

func (d *pairedDevice) swiptDevice() string {
	return d.name
}

func (d *pairedDevice) command() []string {
	return []string{"build/swipterm", "-d", d.udid}
}

func (d *pairedDevice) install(ctx context.Context, productsDir string) error {
	_, err := output(ctx, "", "xcrun", "devicectl", "device", "install", "app", "--quiet", "--device", d.udid, filepath.Join(productsDir, "Swipterm.app"))
	return err
}

func (d *pairedDevice) launch(ctx context.Context) error {
	environment, err := json.Marshal(map[string]string{
		"SWIPTERM_DEVICE_UDID": d.udid,
		"SWIPTERM_DEVICE_NAME": d.name,
	})
	if err != nil {
		return err
	}
	_, err = output(ctx, "", "xcrun", "devicectl", "device", "process", "launch", "--quiet", "--terminate-existing",
		"--device", d.udid, "--environment-variables", string(environment), bundleID)
	return err
}

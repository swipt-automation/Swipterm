package main

import (
	"context"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
)

const (
	bundleID = "io.nekohasekai.swipterm"
	usage    = "usage: device check <name | udid | user@host> | run <name | udid | user@host> <products>"
)

type target interface {
	install(ctx context.Context, productsDir string) error
	launch(ctx context.Context) error
	swiptDevice() string
	command() []string
}

func main() {
	log.SetFlags(0)
	if len(os.Args) < 3 || os.Args[2] == "" {
		log.Fatal(usage)
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	device, err := connect(ctx, os.Args[2])
	if err != nil {
		log.Fatal(err)
	}
	switch {
	case os.Args[1] == "check" && len(os.Args) == 3:
	case os.Args[1] == "run" && len(os.Args) == 4:
		if err := run(ctx, device, os.Args[3]); err != nil {
			log.Fatal(err)
		}
	default:
		log.Fatal(usage)
	}
}

func connect(ctx context.Context, name string) (target, error) {
	var (
		device target
		err    error
	)
	if strings.Contains(name, "@") {
		device, err = connectJailbroken(ctx, name)
	} else {
		device, err = connectPaired(ctx, name)
	}
	if err != nil {
		return nil, err
	}
	if _, err := swiptEvaluate(ctx, device, "await device.locked.get()"); err != nil {
		return nil, err
	}
	return device, nil
}

func run(ctx context.Context, device target, productsDir string) error {
	log.Print("Installing Swipterm")
	if err := device.install(ctx, productsDir); err != nil {
		return err
	}
	log.Print("Unlocking the device")
	if _, err := swiptEvaluate(ctx, device, "await device.unlock()"); err != nil {
		return err
	}
	log.Print("Launching Swipterm")
	if err := device.launch(ctx); err != nil {
		return err
	}
	command := device.command()
	containers, err := output(ctx, "", append(command, "container", "list")...)
	if err != nil {
		return err
	}
	log.Printf("Swipterm is ready: %s\n%s", strings.Join(command, " "), containers)
	return nil
}

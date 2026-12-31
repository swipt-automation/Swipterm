package main

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

func output(ctx context.Context, input string, arguments ...string) (string, error) {
	command := exec.CommandContext(ctx, arguments[0], arguments[1:]...)
	command.Stdin = strings.NewReader(input)
	content, err := command.Output()
	if err != nil {
		name := strings.Join(arguments[:min(len(arguments), 3)], " ")
		if exitErr, isExit := errors.AsType[*exec.ExitError](err); isExit {
			return "", fmt.Errorf("%s: %w: %s", name, err, exitErr.Stderr)
		}
		return "", fmt.Errorf("%s: %w", name, err)
	}
	return strings.TrimSpace(string(content)), nil
}

func swiptEvaluate(ctx context.Context, device target, code string) (string, error) {
	return output(ctx, "", "swipt", "repl", "run", "-d", device.swiptDevice(), code)
}

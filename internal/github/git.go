package github

import (
	"context"
	"os/exec"
	"strings"
)

type gitError struct {
	arguments []string
	output    string
	cause     error
}

func (e *gitError) Error() string {
	return "git " + strings.Join(e.arguments, " ") + ": " + e.cause.Error() + ": " + e.output
}

func (e *gitError) Unwrap() error {
	return e.cause
}

func Git(ctx context.Context, arguments ...string) (string, error) {
	return retry(ctx, func() (string, error) {
		var stderr strings.Builder
		command := exec.CommandContext(ctx, "git", arguments...)
		command.Stderr = &stderr
		output, err := command.Output()
		if err != nil {
			return "", &gitError{arguments, strings.TrimSpace(stderr.String()), err}
		}
		return strings.TrimSpace(string(output)), nil
	})
}

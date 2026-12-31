package github

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
)

func accessToken() (string, error) {
	token := os.Getenv("GITHUB_TOKEN")
	if token != "" {
		return token, nil
	}
	command := exec.Command("git", "credential", "fill")
	command.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	command.Stdin = strings.NewReader("protocol=https\nhost=github.com\n\n")
	command.Stderr = os.Stderr
	credential, err := command.Output()
	if err != nil {
		return "", fmt.Errorf("no GITHUB_TOKEN and no git credential for github.com: %w", err)
	}
	for line := range strings.Lines(string(credential)) {
		password, found := strings.CutPrefix(line, "password=")
		if found {
			return strings.TrimSpace(password), nil
		}
	}
	return "", errors.New("no GITHUB_TOKEN and no git credential for github.com")
}

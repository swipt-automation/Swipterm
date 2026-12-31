package github

import (
	"context"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"regexp"
	"time"

	"github.com/google/go-github/v91/github"
)

const (
	retryInterval = 10 * time.Second
	retryAttempts = 30
)

var gitServerFailure = regexp.MustCompile(`returned error: 5[0-9]{2}|Internal Server Error|fatal error in commit_refs`)

func retry[T any](ctx context.Context, operation func() (T, error)) (T, error) {
	for attempt := 1; ; attempt++ {
		result, err := operation()
		if err == nil || attempt == retryAttempts || !temporary(err) {
			return result, err
		}
		log.Print(err, ", retrying")
		select {
		case <-ctx.Done():
			return result, ctx.Err()
		case <-time.After(retryInterval):
		}
	}
}

func temporary(err error) bool {
	if failure, ok := errors.AsType[*github.ErrorResponse](err); ok {
		// The upload host answers 404 for a release it does not know yet.
		return failure.Response.StatusCode >= http.StatusInternalServerError ||
			failure.Response.StatusCode == http.StatusNotFound && failure.Response.Request.URL.Host == "uploads.github.com"
	}
	if failure, ok := errors.AsType[*gitError](err); ok {
		return gitServerFailure.MatchString(failure.output)
	}
	_, failed := errors.AsType[net.Error](err)
	return failed || errors.Is(err, io.ErrUnexpectedEOF)
}

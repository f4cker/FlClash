package tun

import (
	"errors"
	"fmt"
	"io"
	"os"
	"syscall"
	"testing"
)

func TestReadWatch(t *testing.T) {
	for _, terminal := range []error{syscall.EIO, syscall.ENODEV, io.EOF, os.ErrClosed, io.ErrClosedPipe, syscall.ECONNRESET} {
		var failures []error
		watch := ReadWatch{Failed: func(err error) { failures = append(failures, err) }}
		for _, temporary := range []error{syscall.EAGAIN, syscall.EINTR, syscall.ENOBUFS} {
			if watch.readError(temporary) != temporary || len(failures) != 0 {
				t.Fatalf("transient error stopped the run: %v", temporary)
			}
		}
		for i := 0; i < 2; i++ {
			if !errors.Is(watch.readError(fmt.Errorf("tun: %w", terminal)), os.ErrClosed) {
				t.Fatalf("read loop continued after %v", terminal)
			}
		}
		if len(failures) != 1 || !errors.Is(failures[0], terminal) {
			t.Fatalf("%v: got failures %v", terminal, failures)
		}
	}
}

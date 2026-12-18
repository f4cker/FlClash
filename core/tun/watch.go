package tun

import (
	"errors"
	"os"
	"sync"
	"syscall"

	E "github.com/metacubex/sing/common/exceptions"
)

type ReadWatch struct {
	Failed func(error)
	Wait   func()
	once   sync.Once
}

func (w *ReadWatch) readError(err error) error {
	if E.IsClosed(err) ||
		errors.Is(err, syscall.EBADF) || errors.Is(err, syscall.ENODEV) ||
		errors.Is(err, syscall.ENXIO) || errors.Is(err, syscall.EIO) {
		w.once.Do(func() { w.Failed(err) })
		return os.ErrClosed
	}
	return err
}

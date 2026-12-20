//go:build !linux && !darwin

// Package replace rejects atomic exchanges on platforms without a supported implementation.
package replace

import "errors"

func exchangeNative(int, string, int, string) error {
	return errors.New("atomic file exchange is unsupported on this operating system")
}

//go:build !windows

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
)

// killTree ends the runner's process alone: the processes it started live on. Off Windows
// the scaler runs its runners as containers, which Docker ends whole, so the process
// backend, and this, run here only in its tests.
func killTree(p *os.Process) error {
	if err := p.Kill(); err != nil && !errors.Is(err, os.ErrProcessDone) {
		return fmt.Errorf("kill: %w", err)
	}
	return nil
}

// socketGroup is the group that owns a Unix socket, which may use it.
func socketGroup(path string) (int, error) {
	info, err := os.Stat(path)
	if err != nil {
		return 0, fmt.Errorf("read Docker's socket: %w", err)
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return 0, fmt.Errorf("read the group of %s", path)
	}
	return int(stat.Gid), nil
}

// linkDir makes link, which must not exist, a symbolic link to the folder target. Removing
// the link leaves target as it is.
func linkDir(target, link string) error {
	abs, err := filepath.Abs(target)
	if err != nil {
		return fmt.Errorf("place %s: %w", target, err)
	}
	if err := os.Symlink(abs, link); err != nil {
		return fmt.Errorf("link %s to %s: %w", link, abs, err)
	}
	return nil
}

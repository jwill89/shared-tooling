package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

// killTree ends a process and every process it started, as a runner's worker and the
// job's own processes are.
func killTree(p *os.Process) error {
	//nolint:gosec // G204: taskkill with a process id
	if out, err := exec.CommandContext(context.Background(), "taskkill", "/T", "/F", "/PID", strconv.Itoa(p.Pid)).CombinedOutput(); err != nil {
		return fmt.Errorf("taskkill: %w: %s", err, out)
	}
	return nil
}

// socketGroup is a Unix socket's group; Windows has none.
func socketGroup(string) (int, error) {
	return 0, errors.New("a job's Docker access needs the scaler on Linux")
}

// linkDir makes link, which must not exist, a junction to the folder target: unlike a
// symbolic link, a junction needs no privilege. Removing the junction leaves target as it is.
func linkDir(target, link string) error {
	abs, err := filepath.Abs(target)
	if err != nil {
		return fmt.Errorf("place %s: %w", target, err)
	}
	if err := os.Mkdir(link, 0o750); err != nil {
		return fmt.Errorf("make %s: %w", link, err)
	}
	name, err := windows.UTF16PtrFromString(link)
	if err != nil {
		return errors.Join(fmt.Errorf("name %s: %w", link, err), os.Remove(link))
	}
	handle, err := windows.CreateFile(name, windows.GENERIC_WRITE, 0, nil, windows.OPEN_EXISTING,
		windows.FILE_FLAG_OPEN_REPARSE_POINT|windows.FILE_FLAG_BACKUP_SEMANTICS, 0)
	if err != nil {
		return errors.Join(fmt.Errorf("open %s: %w", link, err), os.Remove(link))
	}
	data := winio.EncodeReparsePoint(&winio.ReparsePoint{Target: abs, IsMountPoint: true})
	size := len(data)
	if size > windows.MAXIMUM_REPARSE_DATA_BUFFER_SIZE {
		return errors.Join(fmt.Errorf("link %s to %s: the path is too long for a junction", link, abs), windows.CloseHandle(handle), os.Remove(link))
	}
	var returned uint32
	err = windows.DeviceIoControl(handle, windows.FSCTL_SET_REPARSE_POINT, &data[0], uint32(size), nil, 0, &returned, nil)
	if closeErr := windows.CloseHandle(handle); err == nil {
		err = closeErr
	}
	if err != nil {
		return errors.Join(fmt.Errorf("link %s to %s: %w", link, abs, err), os.Remove(link))
	}
	return nil
}

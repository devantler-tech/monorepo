// Command portal-view reads the viewer credential from a private file.
package main

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

const maxCredentialBytes = 4096

// readCredential reads the viewer client's secret from a private file. The
// file may be a link, as Kubernetes projects secrets, but what it resolves to
// must be a regular file owned by this user or root, writable only by its
// owner, readable by no other user and by no group but this user's own. The secret is never printed, and no error
// here quotes the file's content.
func readCredential(path string) ([]byte, error) {
	if path == "" {
		return nil, errors.New("no credential file; set PORTAL_VIEW_CREDENTIAL_FILE or pass --credential-file")
	}
	resolvedPath, err := filepath.EvalSymlinks(path)
	if err != nil {
		return nil, errors.New("cannot open the credential file")
	}
	// Open without blocking, so a FIFO with no writer is refused below instead
	// of hanging the run.
	f, err := os.OpenFile(resolvedPath, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, errors.New("cannot open the credential file")
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return nil, errors.New("the credential file is not a regular file")
	}
	if info.Mode().Perm()&0o027 != 0 {
		return nil, errors.New("the credential file must not be writable by its group or readable by others")
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || (int(st.Uid) != os.Getuid() && st.Uid != 0) {
		return nil, errors.New("the credential file must be owned by this user or root")
	}
	if info.Mode().Perm()&0o040 != 0 && int(st.Gid) != os.Getgid() {
		return nil, errors.New("a group-readable credential file must belong to this user's own group")
	}
	data, err := io.ReadAll(io.LimitReader(f, maxCredentialBytes+1))
	if err != nil {
		return nil, errors.New("cannot read the credential file")
	}
	if len(data) > maxCredentialBytes {
		return nil, errors.New("the credential file is too large")
	}
	secret := bytes.TrimRight(data, "\r\n")
	if len(secret) == 0 {
		return nil, errors.New("the credential file is empty")
	}
	for _, b := range secret {
		if b < 0x21 || b == 0x7f {
			return nil, errors.New("the credential must be a single line with no spaces or control characters")
		}
	}
	return secret, nil
}

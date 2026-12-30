package main

import (
	"crypto/rand"
	"crypto/sha256"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"go.yaml.in/yaml/v3"
	"golang.org/x/sys/unix"
)

// The application creates this private directory. A managed core may open
// existing user directories but never creates or follows a path supplied by YAML.
type providerCache struct{ dir, name string }

func validCacheDir(dir string) bool {
	return filepath.IsAbs(dir) && filepath.Clean(dir) == dir && filepath.Base(dir) == "ProviderCache" &&
		singleTargetID.MatchString(filepath.Base(filepath.Dir(dir)))
}

func cacheFor(dir, address string, options map[string]any) providerCache {
	if dir == "" {
		return providerCache{}
	}
	// Cache the response, not a group's filtered view. Never expose URL credentials
	// in a pathname or reuse another request's authorization headers.
	identity := []any{address, options["header"], options["size-limit"]}
	key, err := yaml.Marshal(identity)
	if err != nil {
		return providerCache{}
	}
	return providerCache{dir, fmt.Sprintf("%x", sha256.Sum256(key))}
}

func cacheOwner() uint32 {
	if supervised != nil {
		return supervised.uid
	}
	return uint32(os.Getuid())
}

func (c providerCache) directory() (int, error) {
	if !validCacheDir(c.dir) {
		return -1, errProvider
	}
	fd, err := unix.Open(c.dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW_ANY|unix.O_CLOEXEC, 0)
	if err != nil {
		return -1, errProvider
	}
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Uid != cacheOwner() || st.Mode&0777 != 0700 {
		unix.Close(fd)
		return -1, errProvider
	}
	return fd, nil
}

func (c providerCache) open(limit int) (*os.File, os.FileInfo, error) {
	dir, err := c.directory()
	if err != nil {
		return nil, nil, err
	}
	defer unix.Close(dir)
	fd, err := unix.Openat(dir, c.name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, errProvider
	}
	f := os.NewFile(uintptr(fd), c.name)
	info, err := f.Stat()
	var st unix.Stat_t
	if err != nil || unix.Fstat(fd, &st) != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 ||
		st.Uid != cacheOwner() || st.Nlink != 1 || info.Size() <= 0 || info.Size() > int64(limit) {
		f.Close()
		return nil, nil, errProvider
	}
	return f, info, nil
}

// Fetcher opens Path directly. Give it only a private, bounded copy with
// the original timestamp, never a path a supervised user's process can swap.
func (c providerCache) stage(path string, limit int) {
	f, info, err := c.open(limit)
	if err != nil {
		return
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, info.Size()+1))
	if err == nil && int64(len(data)) == info.Size() {
		if os.WriteFile(path, data, 0600) != nil || os.Chtimes(path, info.ModTime(), info.ModTime()) != nil {
			_ = os.Remove(path)
		}
	}
}

func (c providerCache) touch(limit int) {
	f, _, err := c.open(limit)
	if err != nil {
		return
	}
	defer f.Close()
	now := unix.NsecToTimeval(time.Now().UnixNano())
	_ = unix.Futimes(int(f.Fd()), []unix.Timeval{now, now})
}

// Publish only after Fetcher has accepted the payload. Neither a crash nor a
// reader in another process can observe a truncated replacement.
func (c providerCache) write(data []byte) error {
	dir, err := c.directory()
	if err != nil {
		return err
	}
	defer unix.Close(dir)
	var nonce [16]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return errProvider
	}
	name := fmt.Sprintf(".%x", nonce)
	fd, err := unix.Openat(dir, name, unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_CLOEXEC, 0600)
	if err != nil {
		return errProvider
	}
	defer unix.Unlinkat(dir, name, 0)
	f := os.NewFile(uintptr(fd), name)
	_, err = f.Write(data)
	if err == nil && supervised != nil {
		err = f.Chown(int(supervised.uid), -1)
	}
	if closeErr := f.Close(); err != nil || closeErr != nil || unix.Renameat(dir, name, dir, c.name) != nil {
		return errProvider
	}
	return nil
}

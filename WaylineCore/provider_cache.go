package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"github.com/metacubex/mihomo/component/profile/cachefile"
	"github.com/metacubex/mihomo/component/resource"
	"go.yaml.in/yaml/v3"
	"golang.org/x/sys/unix"
)

// The application creates this private directory. A managed core may open
// existing user directories but never creates or follows a path supplied by YAML.
type providerCache struct {
	dir, name string
	etagURL   string // Empty when the native URL key cannot identify one cache.
	current   os.FileInfo
}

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
	if options["behavior"] != nil {
		identity = append(identity, "rule", options["behavior"], options["format"], options["proxy"], options["path"])
	}
	key, err := yaml.Marshal(identity)
	if err != nil {
		return providerCache{}
	}
	return providerCache{dir: dir, name: fmt.Sprintf("%x", sha256.Sum256(key)), etagURL: address}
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

// Empty bodies can be valid rule sets. The native parser decides.
func (c providerCache) open(limit int) (*os.File, os.FileInfo, error) {
	dir, err := c.directory()
	if err != nil {
		return nil, nil, err
	}
	defer unix.Close(dir)
	fd, err := unix.Openat(dir, c.name, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err == unix.ENOENT {
		return nil, nil, os.ErrNotExist
	}
	if err != nil {
		return nil, nil, errProvider
	}
	f := os.NewFile(uintptr(fd), c.name)
	info, err := f.Stat()
	var st unix.Stat_t
	if err != nil || unix.Fstat(fd, &st) != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 ||
		st.Uid != cacheOwner() || st.Nlink != 1 || info.Size() > int64(limit) {
		f.Close()
		return nil, nil, errProvider
	}
	return f, info, nil
}

// Each Core has a fresh cache.db. Carry the native validator with the
// response inode across restarts. HTTPVehicle still checks the content hash.
// Missing or unsupported xattrs only cost an unconditional request.
// Ignore legacy unscoped attributes, which may contain another feed's ETag.
func (c providerCache) etagKey() string {
	return fmt.Sprintf("org.wayline.provider.etag.%x", sha256.Sum256([]byte(filepath.Join(c.dir, c.name))))
}

func (c providerCache) saveETag(fd int) {
	if !resource.ETag() {
		return
	}
	var entry cachefile.EtagWithHash
	if c.etagURL != "" {
		entry = cachefile.Cache().GetETagWithHash(c.etagURL)
	}
	if entry.ETag == "" {
		_ = unix.Fremovexattr(fd, c.etagKey())
	} else if data, err := json.Marshal(entry); err == nil {
		_ = unix.Fsetxattr(fd, c.etagKey(), data, 0)
	}
}

// Fetcher opens Path directly. Give it only a private, bounded copy with
// the original timestamp, never a path a supervised user's process can swap.
func (c *providerCache) stage(path string, limit int) (missing bool) {
	f, info, err := c.open(limit)
	if err != nil {
		return err == os.ErrNotExist
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, info.Size()+1))
	if err == nil && int64(len(data)) == info.Size() {
		if os.WriteFile(path, data, 0600) != nil || os.Chtimes(path, info.ModTime(), info.ModTime()) != nil {
			_ = os.Remove(path)
			return
		}
		c.current = info
		if c.etagURL != "" && resource.ETag() {
			var entry cachefile.EtagWithHash
			var data [64 << 10]byte
			if n, err := unix.Fgetxattr(int(f.Fd()), c.etagKey(), data[:]); err == nil && json.Unmarshal(data[:n], &entry) == nil {
				cachefile.Cache().SetETagWithHash(c.etagURL, entry)
			}
		}
	}
	return false
}

func (c providerCache) touch(limit int) {
	f, info, err := c.open(limit)
	if err != nil {
		return
	}
	defer f.Close()
	// A parallel preview may already have published a newer response.
	if c.current == nil || !os.SameFile(c.current, info) {
		return
	}
	c.saveETag(int(f.Fd()))
	now := unix.NsecToTimeval(time.Now().UnixNano())
	_ = unix.Futimes(int(f.Fd()), []unix.Timeval{now, now})
}

// Publish only after Fetcher has accepted the payload. Neither a crash nor a
// reader in another process can observe a truncated replacement.
func (c *providerCache) write(data []byte) error {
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
	c.saveETag(fd)
	if err == nil && supervised != nil {
		err = f.Chown(int(supervised.uid), -1)
	}
	info, _ := f.Stat()
	if closeErr := f.Close(); err != nil || closeErr != nil || unix.Renameat(dir, name, dir, c.name) != nil {
		return errProvider
	}
	c.current = info
	return nil
}

package main

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/component/resource"
	P "github.com/metacubex/mihomo/constant/provider"
	"go.yaml.in/yaml/v3"
	"golang.org/x/sys/unix"
)

var errProvider = errors.New("provider unavailable")
var nativePool = regexp.MustCompile("^wl_pd_[a-f0-9]{32}$")

const providerLimit = 10 << 20

// Keep file and cache ownership scoped to the subscription.
type scopedVehicle struct {
	P.Vehicle
	owner          context.Context
	events         *eventLog
	alias          string
	rule           *ruleObservation
	source         string
	firstRead      atomic.Bool
	filtered       bool
	cache          providerCache
	limit          int
	interval       time.Duration
	refresh        time.Time
	policy         map[string][]string
	fingerprint    string
	dialer         string
	payloadDialers map[string]bool
}

func externalVehicle(n *yaml.Node, options map[string]any, rule bool) (*scopedVehicle, error) {
	dir := field(n, "wayline-directory").Value
	if !filepath.IsAbs(dir) || filepath.Clean(dir) != dir || !singleTargetID.MatchString(filepath.Base(filepath.Dir(dir))) {
		return nil, errProvider
	}
	v := &scopedVehicle{limit: providerLimit}
	for _, key := range []string{"filter", "exclude-filter", "exclude-type"} {
		v.filtered = v.filtered || field(n, key).Value != ""
	}
	switch field(n, "type").Value {
	case "file":
		rel := field(n, "path").Value
		if filepath.Base(dir) != "Providers" || !filepath.IsLocal(rel) || rel == "." {
			return nil, errProvider
		}
		v.source = filepath.Join(dir, rel)
	case "http":
		address := field(n, "url").Value
		if !validCacheDir(dir) {
			return nil, errProvider
		}
		v.cache = cacheFor(dir, address, options)
		for _, key := range []string{"size-limit", "interval"} {
			if val := field(n, key); val.Kind != 0 {
				x, e := strconv.ParseUint(val.Value, 10, 63)
				if e != nil {
					return nil, errProvider
				}
				if key == "interval" {
					if x > uint64((1<<63-1)/time.Second) {
						return nil, errProvider
					}
					v.interval = time.Duration(x) * time.Second
				} else if x > 0 && x < uint64(v.limit) {
					v.limit = int(x)
				}
			}
		}
		// HTTPVehicle limits the reader. Read one extra byte so a valid
		// prefix cannot replace the last complete response.
		options["size-limit"] = int64(v.limit + 1)
	default:
		return nil, errProvider
	}
	if rule {
		return v, nil
	}
	if v.source == "" && v.interval == 0 && field(n, "wayline-refresh").Kind != 0 {
		ms, err := strconv.ParseInt(field(n, "wayline-refresh").Value, 10, 64)
		if err != nil {
			return nil, errProvider
		}
		v.refresh = time.UnixMilli(ms)
	}
	if policy := field(n, "wayline-node-policy"); policy.Kind != 0 && policy.Decode(&v.policy) != nil {
		return nil, errProvider
	}
	v.fingerprint = field(n, "wayline-fingerprint").Value
	// Only the compiler can resolve a named transport into this source's namespace.
	v.dialer = field(n, "dialer-proxy").Value
	if override := field(field(n, "override"), "dialer-proxy"); override.Kind != 0 {
		v.dialer = override.Value
	}
	if refs := field(n, "wayline-payload-dialers"); len(refs.Content) != 0 {
		v.payloadDialers = make(map[string]bool, len(refs.Content))
		for _, ref := range refs.Content {
			v.payloadDialers[ref.Value] = true
		}
	}
	over, _ := options["override"].(map[string]any)
	if over == nil {
		over = make(map[string]any)
		options["override"] = over
	}
	over["wayline-member"] = provider.WaylineMember(v.prepareMember)
	return v, nil
}

// Initial() probes Path before it calls Read. Expose the file only to
// the subsequent native directory watcher, never to os.ReadFile.
func (v *scopedVehicle) Path() string {
	if v.source == "" {
		return v.Vehicle.Path()
	}
	if !v.firstRead.Load() {
		return ""
	}
	return v.source
}

func (v *scopedVehicle) readFile() (io.ReadCloser, error) {
	v.firstRead.Store(true)
	fd, err := unix.Open(v.source, unix.O_RDONLY|unix.O_NOFOLLOW_ANY|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, errProvider
	}
	var st unix.Stat_t
	if unix.Fstat(fd, &st) != nil || st.Mode&unix.S_IFMT != unix.S_IFREG || st.Uid != cacheOwner() || st.Nlink != 1 || st.Size > int64(v.limit) {
		unix.Close(fd)
		return nil, errProvider
	}
	return os.NewFile(uintptr(fd), v.source), nil
}

// Keep raw errors, response text and subscription URLs out of the event stream.
func (v *scopedVehicle) observeProvider(detail string) {
	if v.alias == "" {
		return
	}
	v.events.provider(v.alias, detail)
}

func (v *scopedVehicle) reportFailure(reason string) {
	v.observeProvider("failed " + reason)
}

func providerReason(err error) string {
	var dns *net.DNSError
	switch {
	case err == nil:
		return "size_limit"
	case errors.Is(err, context.DeadlineExceeded), os.IsTimeout(err):
		return "timeout"
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return "EOF"
	case errors.Is(err, syscall.ECONNREFUSED):
		return "connection_refused"
	case errors.Is(err, syscall.ECONNRESET):
		return "connection_reset"
	case errors.Is(err, syscall.ENETUNREACH):
		return "network_unreachable"
	case errors.Is(err, syscall.EHOSTUNREACH):
		return "host_unreachable"
	case errors.As(err, &dns):
		return "dns"
	}
	// HTTPVehicle returns errors.New(resp.Status) on HTTP failure. Its single
	// SetInRead hook belongs to Mihomo's subscription-userinfo processing.
	code, _, _ := strings.Cut(err.Error(), " ")
	if len(code) == 3 {
		if status, parseErr := strconv.Atoi(code); parseErr == nil && status >= 300 && status <= 599 {
			return "HTTP " + strconv.Itoa(status)
		}
	}
	return "download"
}

func (v *scopedVehicle) Read(ctx context.Context, old utils.HashType) ([]byte, utils.HashType, error) {
	if v.source == "" {
		// With no attributable validator, request the full response. Fetcher
		// still compares its actual previous hash and keeps unchanged members.
		previous := old
		if v.cache.etagURL == "" {
			previous = utils.HashType{}
		}
		v.firstRead.Store(true)
		if v.rule != nil {
			v.rule.status.Store(0)
		}
		if v.alias != "" {
			route := "named"
			switch v.Vehicle.Proxy() {
			case "":
				route = "default"
			case "DIRECT":
				route = "direct"
			}
			v.observeProvider("download_started configured_proxy " + route)
		}
		buf, hash, err := v.Vehicle.Read(ctx, previous)
		if err != nil || len(buf) > v.limit {
			if v.rule != nil {
				if errors.Is(err, context.DeadlineExceeded) {
					return nil, old, v.rule.failure("timeout")
				}
				return nil, old, v.rule.failure(ruleIssue(strconv.Itoa(int(v.rule.status.Load()))))
			}
			v.reportFailure(providerReason(err))
			return nil, old, errProvider
		}
		v.observeProvider("download_ok")
		if old.Equal(hash) {
			v.cache.touch(v.limit)
		}
		return buf, hash, nil
	}
	v.observeProvider("file_read_started")
	body, err := v.readFile()
	if err != nil {
		v.reportFailure("file_read")
		return nil, old, v.rule.failure("0")
	}
	defer body.Close()
	buf, err := io.ReadAll(io.LimitReader(body, int64(v.limit)+1))
	if err != nil || len(buf) > v.limit {
		v.reportFailure("file_read")
		return nil, old, v.rule.failure("0")
	}
	v.observeProvider("file_read_ok")
	return buf, utils.MakeHash(buf), nil
}

func (v *scopedVehicle) Write(buf []byte) error {
	if v.source != "" {
		return nil
	}
	if v.owner != nil && v.owner.Err() != nil {
		return errProvider
	}
	if err := v.cache.write(buf); err != nil {
		v.reportFailure("cache_write")
		if v.rule != nil {
			return v.rule.failure("0")
		}
		return err
	}
	return nil
}

// Match the same exact, single-label and suffix policies as static nodes.
// A transport dialer owns its own DNS, even when the dialer is DIRECT.
func (v *scopedVehicle) nodeServers(host string) []string {
	if len(v.policy) == 0 || len(host) > 253 || net.ParseIP(host) != nil {
		return nil
	}
	domain := strings.ToLower(host)
	for _, key := range []string{domain, "+." + domain} {
		if servers, ok := v.policy[key]; ok {
			return servers
		}
	}
	for rest := domain; rest != ""; {
		_, suffix, ok := strings.Cut(rest, ".")
		if !ok {
			break
		}
		if rest == domain {
			if servers, ok := v.policy["*."+suffix]; ok {
				return servers
			}
		}
		for _, key := range []string{"." + suffix, "+." + suffix} {
			if servers, ok := v.policy[key]; ok {
				return servers
			}
		}
		rest = suffix
	}
	return nil
}

// Mihomo calls this for each selected mapping after override.Apply, including
// fallback payloads. Later filter segments can revisit the same renamed row.
func (v *scopedVehicle) prepareMember(row map[string]any) error {
	if v.events != nil {
		v.events.protect(row)
	}
	if !proxyResources(row) {
		return errProvider
	}
	dialer, ok := row["dialer-proxy"].(string)
	if !ok && row["dialer-proxy"] != nil || dialer != "" && dialer != "DIRECT" && dialer != v.dialer && !v.payloadDialers[dialer] {
		return errProvider
	}
	delete(row, "wayline-node-dns")
	if host, ok := proxyOption(row, "server").(string); ok && dialer == "" {
		if servers := v.nodeServers(host); len(servers) != 0 {
			row["wayline-node-dns"] = map[string]any{"host": host, "servers": servers}
		}
	}
	if v.fingerprint != "" {
		if proxyOption(row, "client-fingerprint") != nil {
			return nil
		}
		switch row["type"] {
		case "vmess", "vless":
			// The proxy decoder accepts booleans and nonzero YAML integers.
			switch proxyOption(row, "tls") {
			case nil, false, 0, int64(0), uint64(0):
				return nil
			}
			fallthrough
		case "trojan", "anytls":
			row["client-fingerprint"] = v.fingerprint
		}
	}
	return nil
}

// Bind once before any provider starts. The fallback has already been parsed
// with its private dialer references. All external bytes use the same parser.
func (v *scopedVehicle) attach(p *provider.ProxySetProvider) {
	v.payloadDialers = nil
	bindVehicle(v, p.Fetcher)
}

func bindVehicle[T any](v *scopedVehicle, p *resource.Fetcher[T]) {
	v.Vehicle = p.Vehicle()
	if v.source == "" {
		// For HTTP, Fetcher.Close only cancels its context. File watchers
		// remain exclusively owned by closeProviders after Initial returns.
		if v.owner != nil {
			context.AfterFunc(v.owner, func() { _ = p.Close() })
		}
		if v.cache.stage(v.Path(), v.limit) {
			v.observeProvider("cache_missing")
		}
	}
	p.WaylineBind(v, func(parse resource.Parser[T]) resource.Parser[T] {
		return func(buf []byte) (out T, err error) {
			// Keep parser diagnostics containing subscription data out of logs.
			defer func() {
				if recover() != nil || err != nil {
					var empty T
					if v.source == "" && !v.firstRead.Load() {
						v.reportFailure("cache_content")
					} else {
						v.reportFailure("content")
					}
					out, err = empty, v.rule.failure("content")
				}
			}()
			return parse(buf)
		}
	})
}

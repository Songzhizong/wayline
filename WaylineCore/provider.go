package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/metacubex/http"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/component/dialer"
	mihomoHttp "github.com/metacubex/mihomo/component/http"
	"github.com/metacubex/mihomo/component/resource"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"go.yaml.in/yaml/v3"
	"golang.org/x/sys/unix"
)

var errProvider = errors.New("provider unavailable")
var nativePool = regexp.MustCompile("^wl_pd_[a-f0-9]{32}$")

const providerLimit = 10 << 20

// Keep native HTTP reads and Fetcher scheduling. Scope file access, network
// authorization and cache ownership to the subscription.
type scopedVehicle struct {
	P.Vehicle
	events      *eventLog
	source      string
	firstRead   atomic.Bool
	cache       providerCache
	limit       int
	header      http.Header
	interval    time.Duration
	refresh     time.Time
	policy      map[string][]string
	fingerprint string
	dialer      *string
}

func providerAddress(ip netip.Addr) bool {
	ip = ip.Unmap()
	return ip.IsGlobalUnicast() && !ip.IsPrivate() && !netip.MustParsePrefix("100.64.0.0/10").Contains(ip)
}

func providerURL(u *url.URL) bool {
	if !validServiceURL(u) {
		return false
	}
	h := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	if ip, e := netip.ParseAddr(h); e == nil {
		return providerAddress(ip)
	}
	return strings.Contains(h, ".") && !strings.HasSuffix(h, ".local") && !strings.HasSuffix(h, ".localhost")
}

func loopbackHost(host string) bool {
	ip, _ := netip.ParseAddr(host)
	return strings.EqualFold(host, "localhost") || ip.Unmap().IsLoopback()
}

// A local subscription service may publish its feeds on other loopback
// ports. It cannot grant access to other machines on the LAN.
func localProviderOrigin(u *url.URL, origin string) bool {
	if origin == "" {
		return false
	}
	base, err := url.Parse(origin)
	if err != nil || !validServiceURL(base) {
		return false
	}
	if loopbackHost(base.Hostname()) && loopbackHost(u.Hostname()) {
		return true
	}
	host := strings.ToLower(u.Hostname())
	ip, _ := netip.ParseAddr(host)
	return sameProviderOrigin(base, u) && (ip.Unmap().IsPrivate() || strings.HasSuffix(host, ".local"))
}

func providerPort(u *url.URL) string {
	if p := u.Port(); p != "" {
		return p
	}
	if u.Scheme == "https" {
		return "443"
	}
	return "80"
}

func sameProviderOrigin(a, b *url.URL) bool {
	return a.Scheme == b.Scheme && strings.EqualFold(a.Hostname(), b.Hostname()) && providerPort(a) == providerPort(b)
}

func externalVehicle(n *yaml.Node, options map[string]any) (*scopedVehicle, error) {
	dir := field(n, "wayline-directory").Value
	if !filepath.IsAbs(dir) || filepath.Clean(dir) != dir || !singleTargetID.MatchString(filepath.Base(filepath.Dir(dir))) {
		return nil, errProvider
	}
	v := &scopedVehicle{limit: providerLimit}
	switch field(n, "type").Value {
	case "file":
		rel := field(n, "path").Value
		if filepath.Base(dir) != "Providers" || !filepath.IsLocal(rel) || rel == "." {
			return nil, errProvider
		}
		v.source = filepath.Join(dir, rel)
	case "http":
		address := field(n, "url").Value
		u, err := url.Parse(address)
		if err != nil || !validServiceURL(u) || !validCacheDir(dir) {
			return nil, errProvider
		}
		if field(n, "wayline-user-provider").Value != "true" && !providerURL(u) && !localProviderOrigin(u, field(n, "wayline-origin").Value) {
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
		header := make(http.Header)
		hasAgent := false
		if h := field(n, "header"); h.Kind != 0 {
			if h.Decode(&header) != nil || header == nil {
				return nil, errProvider
			}
			for k := range header {
				switch strings.ToLower(k) {
				case "user-agent":
					hasAgent = true
				case "host", "connection", "content-length", "transfer-encoding", "proxy-authorization", "upgrade":
					return nil, errProvider
				}
			}
		}
		if !hasAgent {
			header.Set("User-Agent", "clash.meta/"+moduleVersion())
		}
		v.header = header
	default:
		return nil, errProvider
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
	if override := field(field(n, "override"), "dialer-proxy"); override.Kind != 0 {
		if override.ShortTag() != "!!str" {
			return nil, errProvider
		}
		v.dialer = &override.Value
	} else if base := field(n, "dialer-proxy"); base.Value != "" {
		v.dialer = &base.Value
	}
	if payload := field(n, "payload"); payload.Kind != 0 {
		var rows []map[string]any
		if payload.Decode(&rows) != nil || v.applyDefaults(rows) != nil {
			return nil, errProvider
		}
		options["payload"] = rows
	}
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

func (v *scopedVehicle) open(ctx context.Context) (io.ReadCloser, error) {
	if v.source != "" {
		return v.readFile()
	}
	resp, err := mihomoHttp.HttpRequest(ctx, v.Url(), http.MethodGet, v.header, nil, mihomoHttp.WithDialer(dialer.NewDialer()))
	if err != nil {
		return nil, errProvider
	}
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		return nil, errProvider
	}
	return resp.Body, nil
}

func (v *scopedVehicle) Read(ctx context.Context, old utils.HashType) ([]byte, utils.HashType, error) {
	ctx, cancel := context.WithTimeout(ctx, resource.DefaultHttpTimeout)
	defer cancel()
	body, err := v.open(ctx)
	if err != nil {
		return nil, old, errProvider
	}
	defer body.Close()
	// Reject a truncated but otherwise valid YAML prefix for both sources.
	buf, err := io.ReadAll(io.LimitReader(body, int64(v.limit)+1))
	if err != nil || len(buf) == 0 || len(buf) > v.limit {
		return nil, old, errProvider
	}
	hash := utils.MakeHash(buf)
	if v.source == "" && old.Equal(hash) {
		v.cache.touch(v.limit)
	}
	return buf, hash, nil
}

func (v *scopedVehicle) Write(buf []byte) error {
	if v.source == "" {
		return v.cache.write(buf)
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

func (v *scopedVehicle) applyDefaults(rows []map[string]any) error {
	for _, row := range rows {
		if _, injected := row["wayline-node-dns"]; injected {
			return errProvider
		}
		dialer, ok := row["dialer-proxy"].(string)
		if v.dialer != nil {
			dialer = *v.dialer
		} else if !ok && row["dialer-proxy"] != nil || dialer != "" && dialer != "DIRECT" {
			return errProvider
		}
		if host, ok := row["server"].(string); ok && dialer == "" {
			if servers := v.nodeServers(host); len(servers) != 0 {
				row["wayline-node-dns"] = map[string]any{"host": host, "servers": servers}
			}
		}
		if _, set := row["client-fingerprint"]; !set && v.fingerprint != "" {
			switch row["type"] {
			case "vmess", "vless":
				if row["tls"] != true && row["tls"] != "true" {
					continue
				}
				fallthrough
			case "trojan", "anytls":
				row["client-fingerprint"] = v.fingerprint
			}
		}
	}
	return nil
}

// Decode YAML merges with the same schema and decoder as NewProxiesParser.
// The outer Fetcher still hashes and caches the unmodified response.
func (v *scopedVehicle) checkedPayload(buf []byte) ([]byte, error) {
	var content provider.ProxySchema
	if yaml.Unmarshal(buf, &content) != nil || len(content.Proxies) == 0 {
		return nil, errProvider
	}
	var rows yaml.Node
	if rows.Encode(content.Proxies) != nil || !safeProxies(&rows) {
		return nil, errProvider
	}
	for _, row := range rows.Content {
		if field(row, "name").ShortTag() != "!!str" || field(row, "type").ShortTag() != "!!str" {
			return nil, errProvider
		}
	}
	if v.events != nil {
		v.events.protect(&rows)
	}
	if err := v.applyDefaults(content.Proxies); err != nil {
		return nil, err
	}
	if len(v.policy) != 0 || v.fingerprint != "" {
		return yaml.Marshal(content)
	}
	return buf, nil
}

// SideUpdate is the public entry to the parser and update callback already
// wired by ParseProxyProvider, including group health tasks. Its file is
// private scratch. Only the outer Fetcher is initialized and owns a timer.
func (v *scopedVehicle) attach(p *provider.ProxySetProvider, preview bool) {
	inner := p.Fetcher
	v.Vehicle = inner.Vehicle()
	if v.source == "" {
		v.cache.stage(v.Path(), v.limit)
	}
	parse := func(buf []byte) (out []C.Proxy, err error) {
		defer func() {
			if recover() != nil {
				err = errProvider
			}
		}()
		if buf, err = v.checkedPayload(buf); err != nil {
			return nil, errProvider
		}
		defer os.Remove(v.Vehicle.Path())
		out, _, err = inner.SideUpdate(buf)
		if err != nil {
			return nil, errProvider
		}
		return out, nil
	}
	interval := v.interval
	if preview {
		interval = 0
	}
	p.Fetcher = resource.NewFetcher(p.Name(), interval, v, nil, parse, nil)
}

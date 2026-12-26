package main

import (
	"crypto/sha256"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"

	C "github.com/metacubex/mihomo/constant"
)

// The countries command runs in its own process and only reads the staged
// snapshot. It must work even when no writable MMDB directory is available.
func TestCountryLookupReadOnly(t *testing.T) {
	if os.Getenv("WAYLINE_TEST_LOOKUP") == "" {
		dir := t.TempDir()
		data := countryFixture()
		if err := os.WriteFile(dir+"/country.snapshot", data, 0600); err != nil {
			t.Fatal(err)
		}
		cmd := exec.Command(os.Args[0], "-test.run=^TestCountryLookupReadOnly$")
		cmd.Dir = dir
		cmd.Env = append(os.Environ(), "WAYLINE_TEST_LOOKUP=1", "TMPDIR="+dir+"/missing",
			fmt.Sprintf("WAYLINE_COUNTRY_SHA256=%x", sha256.Sum256(data)))
		cmd.Stdin = strings.NewReader(`["1.1.1.1","203.0.113.3","2001:db8::1"]`)
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, output)
		}
		return
	}
	os.Args = []string{os.Args[0], "countries"}
	C.SetHomeDir(".")
	var response result
	if failure := run(&response); failure != nil || !slices.Equal(response.Countries, []string{"CN", "US", "CN"}) {
		t.Fatalf("lookup failed: %v", failure)
	}
	if _, err := os.Lstat("geoip.metadb"); !os.IsNotExist(err) {
		t.Fatal("unexpected MMDB copy")
	}
}

// Use a fresh process: mihomo binds its first IP database once per process.
func TestBundledCountry(t *testing.T) {
	if os.Getenv("WAYLINE_TEST_BUNDLED") == "" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestBundledCountry$")
		cmd.Env = append(os.Environ(), "WAYLINE_TEST_BUNDLED=1")
		if output, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, output)
		}
		return
	}
	data, err := os.ReadFile("../Configuration/GeoIP/Country.mmdb")
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprintf("%x", sha256.Sum256(data)) != validatedCountrySHA256 || validateCountry(data) != nil {
		t.Fatal("bundled database must pass full validation and match the Core pin")
	}
	t.Chdir(t.TempDir())
	C.SetHomeDir(t.TempDir())
	if err := os.WriteFile("country.snapshot", data, 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("WAYLINE_COUNTRY_SHA256", fmt.Sprintf("%x", sha256.Sum256(data)))
	plan, _, failure := runtimeConfig([]byte("mode: rule\nmixed-port: 7890\nrules: ['GEOIP,CN,REJECT,no-resolve','MATCH,DIRECT']"))
	if failure != "" {
		t.Fatal(failure)
	}
	for ip, want := range map[string]bool{"223.5.5.5": true, "2400:3200::1": true, "8.8.8.8": false, "2001:4860:4860::8888": false} {
		m := &C.Metadata{DstIP: netip.MustParseAddr(ip)}
		if ok, _ := plan.Rules[0].Match(m, C.RuleMatchHelper{}); ok != want {
			t.Errorf("unexpected match for %s", ip)
		}
	}
}

// A tiny IPv6 MMDB with an IPv4 subtree. Both families have CN and non-CN records.
func countryFixture() []byte {
	var b []byte
	node := func(left, right int) { b = append(b, 0, 0, byte(left), 0, 0, byte(right)) }
	const count = 97
	const cn = count + 16
	const other = cn + 3
	for i := 0; i < 96; i++ {
		right := count
		if i == 0 {
			right = other
		}
		if i == 2 {
			right = cn
		}
		node(i+1, right)
	}
	node(cn, other)
	b = append(b, make([]byte, 16)...)
	b = append(b, 0x42, 'c', 'n', 0x42, 'u', 's', 0xab, 0xcd, 0xef)
	b = append(b, "MaxMind.com"...)
	b = append(b, 0xe8)
	text := func(s string) { b = append(b, 0x40+byte(len(s))); b = append(b, s...) }
	text("binary_format_major_version")
	b = append(b, 0xa1, 2)
	text("binary_format_minor_version")
	b = append(b, 0xa0)
	text("ip_version")
	b = append(b, 0xa1, 6)
	text("record_size")
	b = append(b, 0xa1, 24)
	text("node_count")
	b = append(b, 0xc1, count)
	text("database_type")
	text("Meta-geoip0")
	text("description")
	b = append(b, 0xe0)
	text("build_epoch")
	b = append(b, 1, 2, 1)
	return b
}

func TestUnrecognizedCountryNeedsValidation(t *testing.T) {
	t.Chdir(t.TempDir())
	data := countryFixture()[:100]
	if err := os.WriteFile("country.snapshot", data, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := readCountry(fmt.Sprintf("%x", sha256.Sum256(data))); err == nil {
		t.Fatal("a matching caller digest cannot authorize a malformed database")
	}
}

func TestCountry(t *testing.T) {
	t.Chdir(t.TempDir())
	C.SetHomeDir(t.TempDir())
	data := countryFixture()
	if err := validateCountry(data); err != nil {
		t.Fatal(err)
	}
	if validateCountry(data[:100]) == nil {
		t.Fatal("truncated")
	}
	if err := os.WriteFile("country.snapshot", data, 0600); err != nil {
		t.Fatal(err)
	}
	rule := []byte("mode: rule\nmixed-port: 7890\nrules: ['GEOIP,CN,REJECT','MATCH,DIRECT']")
	for _, line := range []string{"GEOIP,US,DIRECT", "GEOIP,CN,DIRECT,src", "SRC-GEOIP,CN,DIRECT", "AND,((GEOIP,CN),(NETWORK,TCP)),DIRECT"} {
		if check([]byte("mode: rule\nrules: ['"+line+"','MATCH,DIRECT']")) == nil {
			t.Fatal(line)
		}
	}
	t.Setenv("WAYLINE_COUNTRY_SHA256", fmt.Sprintf("%x", sha256.Sum256(nil)))
	if check(rule) == nil {
		t.Fatal("wrong digest")
	}
	t.Setenv("WAYLINE_COUNTRY_SHA256", fmt.Sprintf("%x", sha256.Sum256(data)))
	plan, _, failure := runtimeConfig(rule)
	if failure != "" {
		t.Fatal(failure)
	}
	if plan.General.GeoXUrl.Mmdb != "" || !plan.country {
		t.Fatal("unsafe settings")
	}
	for ip, want := range map[string]bool{"10.0.0.1": true, "192.0.2.1": false, "2001:db8::1": true, "8000::1": false} {
		m := &C.Metadata{DstIP: netip.MustParseAddr(ip)}
		if ok, _ := plan.Rules[0].Match(m, C.RuleMatchHelper{}); ok != want {
			t.Error(ip)
		}
	}
	if path := os.Getenv("WAYLINE_SYNTHETIC_DB"); path != "" {
		f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		if _, err := f.Write(data); err != nil {
			t.Fatal(err)
		}
	}
}

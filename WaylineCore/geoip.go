package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"syscall"

	"github.com/metacubex/mihomo/component/mmdb"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	maxmind "github.com/oschwald/maxminddb-golang"
	"go.yaml.in/yaml/v3"
)

var otherDatabase = regexp.MustCompile(`(?i)(^|[(,])[[:space:]]*(SRC-)?(GEOSITE|IP-ASN)[[:space:]]*[:,]`)
var invalidDatabase = errors.New("invalid country database")

// Only the host can supply a snapshot. Neither the path nor the digest comes from YAML.
func countryRules(n *yaml.Node) (required, valid bool) {
	if n.Kind != yaml.SequenceNode {
		return false, false
	}
	for _, row := range n.Content {
		if row.Kind != yaml.ScalarNode {
			return false, false
		}
		if geo.MatchString(row.Value) {
			if otherDatabase.MatchString(row.Value) {
				return false, false
			}
			required = true
		}
	}
	return required, true
}

func validateCountry(data []byte) error {
	db, err := maxmind.FromBytes(data)
	if err != nil {
		return invalidDatabase
	}
	defer db.Close()
	// MaxMind's optional Verify also demands a description and a one-to-one
	// relation between data offsets and top-level records. MetaCubeX omits
	// descriptions and shares values inside arrays. Check the actual format
	// and decode every reachable record instead.
	m := db.Metadata
	dbip := m.DatabaseType == "DBIP-Country-Lite"
	if (!dbip && m.DatabaseType != "Meta-geoip0") || m.IPVersion != 6 ||
		m.BinaryFormatMajorVersion != 2 || m.BinaryFormatMinorVersion != 0 ||
		m.NodeCount == 0 || m.BuildEpoch == 0 ||
		(m.RecordSize != 24 && m.RecordSize != 28 && m.RecordSize != 32) {
		return invalidDatabase
	}
	tree := uint64(m.NodeCount) * uint64(m.RecordSize) / 4
	if tree+16 >= uint64(len(data)) || [16]byte(data[tree:tree+16]) != [16]byte{} {
		return invalidDatabase
	}
	// Match the two formats read by mihomo: DB-IP's country.iso_code
	// and the Meta database's lowercase labels.
	networks := db.Networks(maxmind.SkipAliasedNetworks)
	var v4, v6, foreign bool
	for networks.Next() {
		if dbip {
			var record struct {
				Country struct {
					ISO string `maxminddb:"iso_code"`
				} `maxminddb:"country"`
			}
			network, err := networks.Network(&record)
			if err != nil || len(record.Country.ISO) != 2 {
				return invalidDatabase
			}
			if record.Country.ISO != "CN" {
				foreign = true
			} else if network.IP.To4() != nil {
				v4 = true
			} else {
				v6 = true
			}
			continue
		}
		var value any
		network, err := networks.Network(&value)
		if err != nil {
			return invalidDatabase
		}
		cn := false
		switch codes := value.(type) {
		case string:
			if codes == "" {
				return invalidDatabase
			}
			cn = codes == "cn"
		case []any:
			if len(codes) == 0 {
				return invalidDatabase
			}
			for _, code := range codes {
				s, ok := code.(string)
				if !ok || s == "" {
					return invalidDatabase
				}
				cn = cn || s == "cn"
			}
		default:
			return invalidDatabase
		}
		if !cn {
			foreign = true
		} else if network.IP.To4() != nil {
			v4 = true
		} else {
			v6 = true
		}
	}
	if networks.Err() != nil || !v4 || !v6 || !foreign {
		return invalidDatabase
	}
	return nil
}

// TestBundledCountry checks the complete database against this pin. It lives
// in the signed Core, independent of the supplied digest and user files.
// Any other release (including downloaded updates) needs full validation.
const validatedCountrySHA256 = "83d74f5ddede7aa8a842e4025318f5428e06db969593a9210b92c80b17c09c1d"

func readCountry(digest string) ([]byte, error) {
	hash, err := hex.DecodeString(digest)
	if err != nil || len(hash) != sha256.Size {
		return nil, invalidDatabase
	}
	f, err := os.OpenFile("country.snapshot", os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, invalidDatabase
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > 32<<20 {
		return nil, invalidDatabase
	}
	data := make([]byte, info.Size()+1)
	n, err := io.ReadFull(f, data)
	if err != io.ErrUnexpectedEOF || int64(n) != info.Size() {
		return nil, invalidDatabase
	}
	data = data[:n]
	sum := sha256.Sum256(data)
	if !slices.Equal(hash, sum[:]) || (digest != validatedCountrySHA256 && validateCountry(data) != nil) {
		return nil, invalidDatabase
	}
	return data, nil
}

// Only rule compilation calls Mihomo's InitGeoIP, which requires an MMDB file.
func prepareCountry(digest string) error {
	data, err := readCountry(digest)
	if err != nil {
		return err
	}
	path := filepath.Join(C.Path.HomeDir(), "geoip.metadb")
	if C.Path.MMDB() != path {
		return invalidDatabase
	}
	out, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return invalidDatabase
	}
	_, err = out.Write(data)
	if out.Close() != nil || err != nil {
		return invalidDatabase
	}
	// InitGeoIP still requires a file. Bind all match lookups to the verified bytes.
	mmdb.LoadFromBytes(data)
	return nil
}

func parseOffline(data []byte) (*config.Config, error) {
	raw, err := config.UnmarshalRawConfig(data)
	if err != nil {
		return nil, err
	}
	return parseOfflineRaw(raw)
}

func parseOfflineRaw(raw *config.RawConfig) (*config.Config, error) {
	// InitGeoIP otherwise downloads even with auto-update off.
	raw.GeoXUrl = config.RawGeoXUrl{}
	raw.GeodataMode = false
	raw.GeoAutoUpdate = false
	return config.ParseRawConfig(raw)
}

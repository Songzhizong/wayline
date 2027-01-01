package main

import (
	"encoding/json"
	"net/http"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/gofrs/uuid/v5"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

// One native manager per core process. A detached observer can only write
// to its own window, even when a reset races with Leave.
type trafficWindow struct {
	observe func(*statistic.TrackerInfo)
	token   string
	mu      sync.Mutex
	cursor  uint64
	ring    [4096]*closedFlow
}

type closedFlow struct {
	ID          uuid.UUID  `json:"id"`
	Start       time.Time  `json:"start"`
	Ended       time.Time  `json:"ended"`
	Upload      int64      `json:"upload"`
	Download    int64      `json:"download"`
	Chains      C.Chain    `json:"chains"`
	Rule        string     `json:"rule"`
	RulePayload string     `json:"rulePayload"`
	Metadata    C.Metadata `json:"metadata"`
}

func (t *trafficWindow) close(info *statistic.TrackerInfo) {
	m := info.Metadata
	if m == nil || m.Type == C.INNER {
		return
	}
	// Copy only attribution evidence. Never retain a socket, inbound user,
	// or a peer port that might already belong to another process.
	row := &closedFlow{ID: info.UUID, Start: info.Start, Ended: time.Now(),
		Upload: info.UploadTotal.Load(), Download: info.DownloadTotal.Load(),
		Chains: slices.Clone(info.Chain), Rule: info.Rule, RulePayload: info.RulePayload,
		Metadata: C.Metadata{NetWork: m.NetWork, Type: m.Type, SrcIP: m.SrcIP, InPort: m.InPort,
			DstIP: m.DstIP, DstPort: m.DstPort,
			Host: m.Host, SniffHost: m.SniffHost, Process: m.Process, ProcessPath: m.ProcessPath,
			SpecialRules: m.SpecialRules, RematchName: m.RematchName}}
	t.mu.Lock()
	t.ring[t.cursor%uint64(len(t.ring))] = row
	t.cursor++
	t.mu.Unlock()
}

func (rt *localRuntime) clearTraffic() {
	if rt.traffic != nil {
		statistic.WaylineObserver.CompareAndSwap(&rt.traffic.observe, nil)
	}
	rt.traffic = nil
}

// Caller holds the controller gate exclusively.
func (rt *localRuntime) resetTraffic(w http.ResponseWriter, token string) {
	if token == "" {
		rt.clearTraffic()
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if _, err := uuid.FromString(token); err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	rt.traffic = &trafficWindow{token: token}
	rt.traffic.observe = rt.traffic.close
	statistic.WaylineObserver.Store(&rt.traffic.observe)
	w.WriteHeader(http.StatusNoContent)
}

func (t *trafficWindow) readTraffic(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	after, err := strconv.ParseUint(q.Get("after"), 10, 64)
	if t == nil || q.Get("token") != t.token {
		w.WriteHeader(http.StatusConflict)
		return
	}
	t.mu.Lock()
	end := t.cursor
	if err != nil || after > end {
		t.mu.Unlock()
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	count := min(end-after, uint64(len(t.ring)))
	rows := make([]*closedFlow, count)
	for i := range rows {
		rows[i] = t.ring[(end-count+uint64(i))%uint64(len(t.ring))]
	}
	t.mu.Unlock()
	_ = json.NewEncoder(w).Encode(struct {
		Cursor uint64        `json:"cursor"`
		Rows   []*closedFlow `json:"rows"`
	}{end, rows})
}

package main

import (
	"fmt"
	"slices"
	"testing"
	"time"

	"github.com/miekg/dns"
)

// Run explicitly with -v to collect per-query percentiles. No timing
// threshold: the assertions check samples, upstream traffic and cache hits.
func TestDNSLoopbackLatency(t *testing.T) {
	e, calls := dnsFixture(t)
	const count = 200
	var cold, warm []time.Duration
	for i := range count {
		q := new(dns.Msg).SetQuestion(fmt.Sprintf("sample-%d.example.org.", i), dns.TypeA)
		for _, timings := range []*[]time.Duration{&cold, &warm} {
			q.Id++
			start := time.Now()
			r := e.answer(q, "system")
			*timings = append(*timings, time.Since(start))
			if !validReply(q, r) || len(answerIPs(r)) != 1 {
				t.Fatal("invalid sample", i)
			}
		}
	}
	if calls.Load() != count || e.hits != count {
		t.Fatal("unexpected cache traffic", calls.Load(), e.hits)
	}
	for name, timings := range map[string][]time.Duration{"cold": cold, "warm": warm} {
		slices.Sort(timings)
		t.Logf("%s n=%d P50=%s P95=%s P99=%s", name, count, timings[count/2-1], timings[count*95/100-1], timings[count*99/100-1])
	}
}

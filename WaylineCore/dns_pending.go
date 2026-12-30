package main

import (
	"context"
	"slices"

	"github.com/miekg/dns"
)

// Queries under one cache/configuration snapshot. A caller leaving the
// private link must not cancel the lookup of another live caller.
type dnsBatch struct {
	context.Context
	cancel context.CancelFunc
	shared map[string]*dnsLookup
}
type dnsLookup struct {
	done   chan struct{}
	cancel context.CancelFunc
	users  int
	reply  *dns.Msg
	meta   dnsEntry
}

func newDNSBatch() *dnsBatch {
	ctx, cancel := context.WithCancel(context.Background())
	return &dnsBatch{ctx, cancel, make(map[string]*dnsLookup)}
}

// Caller holds e.mu. Never let post-clear requests join a pre-clear lookup.
func (e *dnsEngine) clearLocked() {
	e.pending.cancel()
	e.pending = newDNSBatch()
	clear(e.cache)
}

// Recording is independent of the resolver and its cache. An in-flight
// lookup that started before a change must not cross the privacy boundary.
func (e *dnsEngine) recordLocked(enabled bool) {
	if e.recording != enabled {
		e.recording = enabled
		e.recordEpoch++
		e.entries = nil
	}
}

func (e *dnsEngine) install(c *dnsConfig) {
	// A replaced policy can still be in use by outstanding lookups.
	if len(c.Rules) > 0 {
		next := *c
		next.Rules = slices.Clone(c.Rules)
		for i, rule := range next.Rules {
			next.Rules[i].keys = words(rule.Domains)
		}
		c = &next
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.clearLocked()
	if e.cfg != nil && e.cfg.pool != nil {
		e.cfg.pool.close()
	}
	e.cfg = c
	e.canary = c.Canary
	e.recordLocked(c.Record)
}

// Called with the engine lock held. Release it before any I/O.
func (e *dnsEngine) lookupLocked(caller context.Context, c *dnsConfig, key string, query *dns.Msg, role string, entry dnsEntry) (*dns.Msg, dnsEntry) {
	b := e.pending
	task := b.shared[key]
	if task == nil {
		ctx, cancel := context.WithTimeout(b, dnsQueryBudget)
		task = &dnsLookup{done: make(chan struct{}), cancel: cancel, meta: entry}
		if key != "" {
			b.shared[key] = task
		}
		// Only forward the question and DNSSEC flags, never a client ECS option.
		q := query.Question[0]
		m := new(dns.Msg).SetQuestion(q.Name, q.Qtype)
		m.CheckingDisabled = query.CheckingDisabled
		m.SetEdns0(1232, query.IsEdns0() != nil && query.IsEdns0().Do())
		go func() {
			defer close(task.done)
			defer cancel()
			r := c.resolve(ctx, m, entry.Name, role, &task.meta)
			if ctx.Err() == nil {
				task.reply = r
			}
		}()
	}
	task.users++
	e.mu.Unlock()
	defer func() {
		e.mu.Lock()
		defer e.mu.Unlock()
		task.users--
		if task.users == 0 {
			task.cancel()
			delete(b.shared, key)
		}
	}()
	select {
	case <-task.done:
		if task.reply != nil {
			r := task.reply.Copy()
			r.Question[0] = query.Question[0]
			return r, task.meta
		}
		return nil, task.meta
	case <-caller.Done():
	case <-b.Done():
	}
	return nil, entry
}

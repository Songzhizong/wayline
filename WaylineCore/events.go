package main

import (
	"sync"

	"github.com/metacubex/mihomo/log"
)

type coreEvent struct {
	ID   uint64 `json:"id"`
	Code string `json:"code"`
}

type eventLog struct {
	mu       sync.Mutex
	sequence uint64
	entries  [64]coreEvent
}

func (l *eventLog) record(code string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	index := l.sequence % uint64(len(l.entries))
	l.sequence++
	l.entries[index] = coreEvent{l.sequence, code}
}

func (l *eventLog) snapshot() []coreEvent {
	l.mu.Lock()
	defer l.mu.Unlock()
	capacity := uint64(len(l.entries))
	count := min(l.sequence, capacity)
	result := make([]coreEvent, 0, count)
	for i := l.sequence - count; i < l.sequence; i++ {
		result = append(result, l.entries[i%capacity])
	}
	return result
}

// Upstream messages may contain complete rules and credentials. Discard
// Payload immediately, including when the event did not originate in traffic.
func (l *eventLog) observe(level log.LogLevel) {
	switch level {
	case log.WARNING:
		l.record("warning")
	case log.ERROR:
		l.record("error")
	}
}

func (l *eventLog) subscribe() func() {
	sub := log.Subscribe()
	go func() {
		for event := range sub {
			l.observe(event.LogLevel)
		}
	}()
	return func() { log.UnSubscribe(sub) }
}

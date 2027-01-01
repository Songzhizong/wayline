package main

import (
	"fmt"
	"regexp"
	"slices"
	"strings"
	"sync"

	"github.com/metacubex/mihomo/log"
	"go.yaml.in/yaml/v3"
)

type coreEvent struct {
	Dial    *dialIssue `json:"dial,omitempty"`
	ID      uint64     `json:"id"`
	Code    string     `json:"code"`
	Message string     `json:"message,omitempty"`
}

type eventLog struct {
	pending  sync.Map // *C.Metadata -> *dialTrace, only while forwarding TCP
	mu       sync.Mutex
	sequence uint64
	// Verbose traffic must not evict warnings or lifecycle markers.
	entries     [4][64]coreEvent
	next        [4]int
	providers   [3][]coreEvent
	resources   int
	secrets     map[string]bool
	mask        *strings.Replacer
	secretBytes int
}

// Aliases are local to this process, including across configuration reloads.
func (l *eventLog) alias(prefix string) string {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.resources++
	return fmt.Sprintf("%s%d", prefix, l.resources)
}

// Reserve separate slots so high fan-out groups cannot evict the failure
// or the preceding cache and download observations before the first poll.
func (l *eventLog) provider(alias, detail string) {
	const (
		failure = iota
		context
		summary
	)
	bucket, level := context, "info"
	switch {
	case strings.HasPrefix(detail, "failed "):
		bucket, level = failure, "warning"
	case strings.HasPrefix(detail, "members "):
		bucket = summary
	}
	limit := [...]int{failure: 16, context: 24, summary: 24}[bucket]
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sequence++
	rows := l.providers[bucket]
	if len(rows) == limit {
		rows = slices.Delete(rows, 0, 1)
	}
	l.providers[bucket] = append(rows, coreEvent{ID: l.sequence, Code: level, Message: "[Provider] " + alias + " " + detail})
}

// Only generated ASCII provider labels can enter the 4096-byte failure frame.
// Spend the budget in priority order, then restore chronological order.
func (l *eventLog) startupEvidence() []string {
	l.mu.Lock()
	defer l.mu.Unlock()
	var selected []coreEvent
	budget := 3000
	for _, rows := range l.providers {
		for i := len(rows) - 1; i >= 0; i-- {
			cost := len(rows[i].Message) + 3
			if cost <= budget {
				selected = append(selected, rows[i])
				budget -= cost
			}
		}
	}
	slices.SortFunc(selected, func(a, b coreEvent) int { return int(a.ID - b.ID) })
	lines := make([]string, len(selected))
	for i, e := range selected {
		lines[i] = e.Message
	}
	return lines
}

func (l *eventLog) record(code string) { l.append(0, code, "") }

func (l *eventLog) append(bucket int, code, message string) {
	l.add(bucket, coreEvent{Code: code, Message: message})
}
func (l *eventLog) add(bucket int, e coreEvent) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sequence++
	index := l.next[bucket]
	e.ID = l.sequence
	l.entries[bucket][index] = e
	l.next[bucket] = (index + 1) % len(l.entries[bucket])
}

func (l *eventLog) snapshot(after uint64) []coreEvent {
	l.mu.Lock()
	defer l.mu.Unlock()
	result := []coreEvent{}
	if after >= l.sequence {
		return result
	}
	for i := range l.entries {
		for _, e := range l.entries[i] {
			if e.ID > after {
				result = append(result, e)
			}
		}
	}
	for _, rows := range l.providers {
		for _, e := range rows {
			if e.ID > after {
				result = append(result, e)
			}
		}
	}
	slices.SortFunc(result, func(a, b coreEvent) int { return int(a.ID - b.ID) })
	return result
}

var credentialKey = regexp.MustCompile(`(?i)pass(word|wd|phrase)|^pass$|^pwd$|token|secret|authorization|auth(-?str|entication)?$|cookie|private[-_ ]?key|pre[-_ ]?shared[-_ ]?key|api[-_ ]?key|uuid|credential|^psk$|^headers$`)

// RuntimeNames uses a public, fixed-format identifier for each compiled resource.
var runtimeName = regexp.MustCompile(`\bwl_(?:n|c|g|p|sr|rp)_[a-f0-9]{32}\b`)
var sensitiveLog = regexp.MustCompile(`(?i)pass(word|wd|phrase)|token|secret|authorization|authentication|cookie|private[-_ ]?key|pre[-_ ]?shared[-_ ]?key|api[-_ ]?key|credential|bearer\s|basic\s|-----BEGIN|://|@|[?&][^ ]+=|\b(auth|psk|uuid|pwd|pass|key)\b|[a-z0-9_+/=-]{32,}|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}|[[:cntrl:]]|密码|令牌|私钥`)

// Old connections may still log after reload. Keep matching previous values,
// and fail closed if repeated replacements exhaust the credential budget.
const maxSecretBytes = 4 << 20

func (l *eventLog) protect(root any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.secrets == nil {
		l.secrets = make(map[string]bool)
	}

	remember := func(value string) {
		if value != "" && !l.secrets[value] {
			l.secrets[value] = true
			l.mask = nil
			l.secretBytes += len(value) + 32
		}
	}
	var visit func(any, bool)
	visit = func(value any, sensitive bool) {
		if l.secretBytes > maxSecretBytes {
			return
		}
		switch n := value.(type) {
		case *yaml.Node:
			switch n.Kind {
			case yaml.MappingNode:
				for i := 0; i < len(n.Content); i += 2 {
					visit(n.Content[i+1], sensitive || credentialKey.MatchString(n.Content[i].Value))
				}
			case yaml.ScalarNode:
				visit(n.Value, sensitive)
			default:
				for _, child := range n.Content {
					visit(child, sensitive)
				}
			}
		case map[string]any:
			for key, child := range n {
				visit(child, sensitive || credentialKey.MatchString(key))
			}
		case map[any]any:
			for key, child := range n {
				visit(child, sensitive || credentialKey.MatchString(fmt.Sprint(key)))
			}
		case []string:
			for _, child := range n {
				visit(child, sensitive)
			}
		case []any:
			for _, child := range n {
				visit(child, sensitive)
			}
		default:
			if sensitive && value != nil {
				text := fmt.Sprint(value)
				remember(text)
				if _, password, ok := strings.Cut(text, ":"); ok {
					remember(password)
				}
			}
		}
	}
	visit(root, false)
}

// Build once on demand instead of rebuilding for every selected member.
func (l *eventLog) credentials() (*strings.Replacer, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.mask != nil || len(l.secrets) == 0 || l.secretBytes > maxSecretBytes {
		return l.mask, l.secretBytes > maxSecretBytes
	}
	pairs := make([]string, 0, 2*len(l.secrets))
	for value := range l.secrets {
		pairs = append(pairs, value, "\x00")
	}
	l.mask = strings.NewReplacer(pairs...)
	return l.mask, false
}

func (l *eventLog) observe(event log.Event) {
	var code string
	bucket := 0
	switch event.LogLevel {
	case log.DEBUG:
		code = "debug"
		bucket = 2
	case log.INFO:
		code = "info"
		bucket = 1
	case log.WARNING:
		code = "warning"
	case log.ERROR:
		code = "error"
	default:
		return
	}
	message := event.Payload
	// SSH errors may include the untrusted server key or a remote message.
	// Retain only the failure stage, without attributing it to a particular hop.
	if strings.Contains(message, "ssh:") {
		switch {
		case strings.Contains(message, "ssh: handshake failed: host key mismatch"):
			message = "[TCP] SSH host mismatch"
		case strings.Contains(message, "ssh: handshake failed: ssh: unable to authenticate"):
			message = "[TCP] SSH login failed"
		case strings.Contains(message, "ssh: rejected:"):
			message = "[TCP] SSH channel rejected"
		}
	}
	mask, overflow := l.credentials()
	if overflow || len(message) > 4096 || sensitiveLog.MatchString(runtimeName.ReplaceAllString(message, " ")) || (mask != nil && mask.Replace(message) != message) {
		message = "[redacted]"
	}
	l.append(bucket, code, message)
}

func (l *eventLog) subscribe() func() {
	sub := log.Subscribe()
	go func() {
		for event := range sub {
			l.observe(event)
		}
	}()
	return func() { log.UnSubscribe(sub) }
}

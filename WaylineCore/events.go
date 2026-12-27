package main

import (
	"regexp"
	"slices"
	"strings"
	"sync"

	"github.com/metacubex/mihomo/log"
	"go.yaml.in/yaml/v3"
)

type coreEvent struct {
	ID      uint64 `json:"id"`
	Code    string `json:"code"`
	Message string `json:"message,omitempty"`
}

type eventLog struct {
	mu       sync.Mutex
	sequence uint64
	// Verbose traffic must not evict warnings or lifecycle markers.
	entries     [3][64]coreEvent
	next        [3]int
	secrets     map[string]bool
	mask        *strings.Replacer
	secretBytes int
}

func (l *eventLog) record(code string) { l.append(0, code, "") }

func (l *eventLog) append(bucket int, code, message string) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.sequence++
	index := l.next[bucket]
	l.entries[bucket][index] = coreEvent{l.sequence, code, message}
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

func (l *eventLog) protect(root *yaml.Node) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.secrets == nil {
		l.secrets = make(map[string]bool)
	}
	before := l.secretBytes
	remember := func(value string) {
		if value != "" && !l.secrets[value] {
			l.secrets[value] = true
			l.secretBytes += len(value) + 32
		}
	}
	var visit func(*yaml.Node, bool)
	visit = func(n *yaml.Node, sensitive bool) {
		if l.secretBytes > maxSecretBytes {
			return
		}
		switch n.Kind {
		case yaml.MappingNode:
			for i := 0; i < len(n.Content); i += 2 {
				visit(n.Content[i+1], sensitive || credentialKey.MatchString(n.Content[i].Value))
			}
		case yaml.ScalarNode:
			if sensitive {
				remember(n.Value)
				if _, password, ok := strings.Cut(n.Value, ":"); ok {
					remember(password)
				}
			}
		default:
			for _, child := range n.Content {
				visit(child, sensitive)
			}
		}
	}
	visit(root, false)
	if before == l.secretBytes || l.secretBytes > maxSecretBytes {
		return
	}
	pairs := make([]string, 0, 2*len(l.secrets))
	for value := range l.secrets {
		pairs = append(pairs, value, "\x00")
	}
	l.mask = strings.NewReplacer(pairs...)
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
	l.mu.Lock()
	mask, overflow := l.mask, l.secretBytes > maxSecretBytes
	l.mu.Unlock()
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

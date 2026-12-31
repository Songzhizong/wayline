package main

import (
	"regexp"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/rules"
	"github.com/metacubex/mihomo/rules/provider"
	"go.yaml.in/yaml/v3"
)

// v1.19.36 wraps parse failures with these prefixes. Never search for a
// position inside an arbitrary error, or forward the captured text.
var ruleLocation = regexp.MustCompile(`^(rules|sub-rules\[([a-zA-Z0-9_-]+)\])\[([0-9]+)\] \[`)
var proxyLocation = regexp.MustCompile(`^proxy(\[| )([0-9]+)(\]|:)`)

// Only ordinal positions cross the process boundary. Compiler-generated
// names are ASCII, ordered by UTF-8 in both the checker and Swift.
func ruleGroup(groups *yaml.Node, name string) *int {
	ordinal := 0
	for i := 0; i < len(groups.Content); i += 2 {
		if groups.Content[i].Value < name {
			ordinal++
		}
	}
	return &ordinal
}

func parserFailure(root *yaml.Node, err error) *diagnostic {
	message := err.Error()
	if strings.HasPrefix(message, "parse proxy provider ") {
		return &diagnostic{Code: "invalid_provider", Section: "proxy-providers"}
	}
	if strings.HasPrefix(message, "proxy group[") {
		return &diagnostic{Code: "invalid_group", Section: "proxy-groups"}
	}
	if strings.HasPrefix(message, "sub-rule error: circular references [") {
		return &diagnostic{Code: "subrule_cycle", Section: "sub-rules"}
	}
	var failure *diagnostic
	if strings.HasPrefix(message, "sub-rules[") {
		failure = &diagnostic{Code: "invalid_rule", Section: "sub-rules"}
	} else if strings.HasPrefix(message, "rules[") {
		failure = &diagnostic{Code: "invalid_rule", Section: "rules"}
	} else if match := proxyLocation.FindStringSubmatch(message); match != nil {
		if index, e := strconv.Atoi(match[2]); e == nil && index < len(field(root, "proxies").Content) {
			return &diagnostic{Code: "invalid_proxy", Section: "proxies", Index: &index}
		}
	}
	if failure == nil {
		return &diagnostic{Code: "invalid_configuration"}
	}
	match := ruleLocation.FindStringSubmatch(message)
	if match == nil {
		return failure
	}
	rows := field(root, failure.Section)
	if name := match[2]; name != "" {
		// An arbitrary YAML key containing ']' can spoof a shorter key.
		for i := 0; i < len(rows.Content); i += 2 {
			if strings.Contains(rows.Content[i].Value, "]") {
				return failure
			}
		}
		entries := field(rows, name)
		if entries.Kind != yaml.SequenceNode {
			return failure
		}
		failure.Group = ruleGroup(rows, name)
		rows = entries
	}
	if index, e := strconv.Atoi(match[3]); e == nil && index < len(rows.Content) &&
		strings.HasPrefix(message[len(match[0]):], rows.Content[index].Value+"] error: ") {
		failure.Index = &index
	}
	return failure
}

func droppedRule(groups *yaml.Node, name string, group *yaml.Node, parsed bool) *diagnostic {
	failure := &diagnostic{Code: "provider_content", Section: "rule-providers", Group: ruleGroup(groups, name)}
	if !parsed || field(group, "behavior").Value != "classical" {
		return failure
	}
	// The native inline strategy silently drops bad rows. Only on a count
	// mismatch, ask the same strategy for the first entry it cannot retain.
	strategy := provider.NewClassicalStrategy(rules.ParseRule)
	for i, row := range field(group, "payload").Content {
		if row.ShortTag() != "!!str" {
			return failure
		}
		strategy.Reset()
		if row.Value != "" {
			strategy.Insert(row.Value)
		}
		if strategy.Count() != 1 {
			failure.Index = &i
			break
		}
	}
	return failure
}

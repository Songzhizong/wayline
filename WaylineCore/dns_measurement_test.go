package main

import "testing"

func TestDNSMeasurementOnlyUsesChosenRoute(t *testing.T) {
	engine, calls := dnsFixture(t)
	server := engine.cfg.Servers[0]
	server.ID = "policy"
	server.Route = "missing"
	cmd := dnsCommand{Op: "measure", Domain: "example.com", Kind: "A", Config: *engine.cfg, Tests: []dnsServer{server}}
	result := cmd.measure()
	if !result.OK || len(result.Records) != 1 || result.Records[0].Route != "missing" || result.Records[0].Probe.Attempts[0].Failure != "route" || calls.Load() != 0 {
		t.Fatal("unavailable route must never reach the default DNS server")
	}
	cmd.Tests[0].Route = "direct"
	result = cmd.measure()
	if !result.OK || len(result.Records) != 1 || result.Records[0].Status != "NOERROR" || calls.Load() != 1 {
		t.Fatal("explicit direct probe did not use the test server")
	}
	cmd.Config.Protected = "example.com"
	if cmd.measure().OK || calls.Load() != 1 {
		t.Fatal("protected name was queried")
	}
	cmd.Config.Protected = ""
	cmd.Tests = append(cmd.Tests, server)
	if cmd.measure().OK || calls.Load() != 1 {
		t.Fatal("worker accepted extra targets")
	}
}

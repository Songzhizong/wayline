package main

import (
	"net/url"
	"testing"
)

func TestExitLookupBoundaries(t *testing.T) {
	for address, allowed := range map[string]bool{"https://api.ip.sb/geoip": true, "http://api.ip.sb/geoip": false, "https://api.ip.sb.invalid/": false, "https://localhost/": false} {
		u, _ := url.Parse(address)
		if validExitLookup(u, serviceRequest{Method: "GET"}) != allowed || validExitLookup(u, serviceRequest{Method: "GET", Follow: true}) {
			t.Fatal(address)
		}
	}
}

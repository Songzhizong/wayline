//go:build !wayline_loopback

package main

func groupURLAllowed(_ string, address string, _ string) bool {
	switch address {
	case "", "https://www.gstatic.com/generate_204", "https://cp.cloudflare.com/generate_204":
		return true
	}
	return false
}

package core

import (
	"syscall"
	"testing"

	"golang.org/x/net/route"
)

func defaultRoute(index, flags int) *route.RouteMessage {
	addrs := make([]route.Addr, syscall.RTAX_NETMASK+1)
	addrs[syscall.RTAX_DST] = &route.Inet4Addr{}
	addrs[syscall.RTAX_GATEWAY] = &route.Inet4Addr{IP: [4]byte{192, 168, 1, 1}}
	return &route.RouteMessage{Index: index, Flags: syscall.RTF_UP | syscall.RTF_GATEWAY | flags, Addrs: addrs}
}

func TestPrimaryRouteSkipsTunnelsAndPrefersTheUnscopedDefault(t *testing.T) {
	names := map[int]string{4: "en0", 9: "en7", 26: "utun6"}
	nameOf := func(index int) string { return names[index] }
	subnet := defaultRoute(9, 0)
	subnet.Addrs[syscall.RTAX_DST] = &route.Inet4Addr{IP: [4]byte{10, 0, 0, 0}}
	subnet.Addrs[syscall.RTAX_NETMASK] = &route.Inet4Addr{IP: [4]byte{255, 0, 0, 0}}

	for _, test := range []struct {
		name     string
		messages []route.Message
		want     int
	}{
		{"Flash TUN beside Wi-Fi", []route.Message{defaultRoute(26, syscall.RTF_IFSCOPE), defaultRoute(4, 0)}, 4},
		{"another VPN holds the default", []route.Message{defaultRoute(26, 0), defaultRoute(4, syscall.RTF_IFSCOPE)}, 4},
		{"Ethernet over a scoped Wi-Fi", []route.Message{defaultRoute(4, syscall.RTF_IFSCOPE), subnet, defaultRoute(9, 0)}, 9},
		{"offline", []route.Message{subnet}, 0},
	} {
		if got := primaryRouteIndex(test.messages, nameOf); got != test.want {
			t.Errorf("%s: index = %d, want %d", test.name, got, test.want)
		}
	}
}

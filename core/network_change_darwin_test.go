package core

import (
	"strings"
	"syscall"
	"testing"

	"golang.org/x/net/route"
)

func defaultRoute(index, flags int) *route.RouteMessage {
	addrs := make([]route.Addr, syscall.RTAX_NETMASK+1)
	addrs[syscall.RTAX_DST] = &route.Inet4Addr{}
	addrs[syscall.RTAX_GATEWAY] = &route.Inet4Addr{IP: [4]byte{192, 168, 1, 1}}
	addrs[syscall.RTAX_NETMASK] = &route.Inet4Addr{}
	return &route.RouteMessage{Index: index, Flags: syscall.RTF_UP | syscall.RTF_GATEWAY | flags, Addrs: addrs}
}

func defaultRoute6(index, flags int) *route.RouteMessage {
	addrs := make([]route.Addr, syscall.RTAX_NETMASK+1)
	addrs[syscall.RTAX_DST] = &route.Inet6Addr{}
	addrs[syscall.RTAX_GATEWAY] = &route.Inet6Addr{IP: [16]byte{0xfe, 0x80, 15: 1}}
	addrs[syscall.RTAX_NETMASK] = &route.Inet6Addr{}
	return &route.RouteMessage{Index: index, Flags: syscall.RTF_UP | syscall.RTF_GATEWAY | flags, Addrs: addrs}
}

func arpRoute(index int, ip [4]byte, mac []byte) *route.RouteMessage {
	addrs := make([]route.Addr, syscall.RTAX_NETMASK+1)
	addrs[syscall.RTAX_DST] = &route.Inet4Addr{IP: ip}
	addrs[syscall.RTAX_GATEWAY] = &route.LinkAddr{Index: index, Addr: mac}
	return &route.RouteMessage{Index: index, Flags: syscall.RTF_UP | syscall.RTF_HOST | syscall.RTF_LLINFO, Addrs: addrs}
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
		{"only scoped defaults pick the same one every time", []route.Message{defaultRoute(9, syscall.RTF_IFSCOPE), defaultRoute(4, syscall.RTF_IFSCOPE)}, 4},
		{"IPv6 default", []route.Message{defaultRoute6(26, syscall.RTF_IFSCOPE), defaultRoute6(4, 0)}, 4},
		{"offline", []route.Message{subnet}, 0},
	} {
		got := 0
		if primary := primaryRoute(test.messages, nameOf); primary != nil {
			got = primary.Index
		}
		if got != test.want {
			t.Errorf("%s: index = %d, want %d", test.name, got, test.want)
		}
	}
}

func TestGatewayReadsTheRoutersAddressAndARPEntry(t *testing.T) {
	router := [4]byte{192, 168, 1, 1}
	primary := defaultRoute(4, 0)
	v4 := []route.Message{
		primary,
		arpRoute(9, router, []byte{1, 1, 1, 1, 1, 1}),
		arpRoute(4, [4]byte{192, 168, 1, 7}, []byte{2, 2, 2, 2, 2, 2}),
		arpRoute(4, router, nil),
		arpRoute(4, router, []byte{0x58, 0xd8, 0x12, 0x04, 0xec, 0x60}),
	}
	if gateway, mac := gatewayOf(primary, v4); gateway != "192.168.1.1" || mac != "58:d8:12:04:ec:60" {
		t.Errorf("gateway = %q %q, want 192.168.1.1 and its MAC", gateway, mac)
	}
	if gateway, mac := gatewayOf(primary, v4[:1]); gateway != "192.168.1.1" || mac != "" {
		t.Errorf("without an ARP entry: gateway = %q %q, want the address alone", gateway, mac)
	}
	if gateway, _ := gatewayOf(defaultRoute6(4, 0), nil); gateway != "fe80::1" {
		t.Errorf("IPv6 gateway = %q, want fe80::1", gateway)
	}
}

func TestCurrentNetworkIsAPhysicalInterfaceWhenOnline(t *testing.T) {
	identity, ok := currentNetworkIdentity()
	if !ok {
		t.Fatal("the routing table could not be read")
	}
	if !identity.v4.present() && !identity.v6.present() {
		t.Skip("offline")
	}
	for _, family := range []familyIdentity{identity.v4, identity.v6} {
		if family.present() && (family.iface == "" || isTunnelInterface(family.iface) || family.gateway == "") {
			t.Errorf("identity = %+v, want a physical interface with a router", identity)
		}
	}
	// NET_RT_DUMP carries the ARP cache, and an Ethernet or Wi-Fi router in
	// use has an entry.
	if v4 := identity.v4; v4.present() && strings.HasPrefix(v4.iface, "en") && v4.gatewayMAC == "" {
		t.Errorf("identity = %+v, want the router's MAC from the ARP entry", identity)
	}
}

//go:build darwin

package core

import (
	"net"
	"net/netip"
	"strings"
	"syscall"

	"golang.org/x/net/route"
)

func currentNetworkIdentity() (networkIdentity, bool) {
	v4, err := readRoutes(syscall.AF_INET)
	if err != nil {
		return networkIdentity{}, false
	}
	v6, err := readRoutes(syscall.AF_INET6)
	if err != nil {
		return networkIdentity{}, false
	}
	var identity networkIdentity
	for _, family := range []struct {
		identity *familyIdentity
		routes   []route.Message
		v6       bool
	}{{&identity.v4, v4, false}, {&identity.v6, v6, true}} {
		primary := primaryRoute(family.routes, interfaceName)
		if primary == nil {
			continue
		}
		ifc, err := net.InterfaceByIndex(primary.Index)
		if err != nil {
			return networkIdentity{}, false
		}
		addrs, err := ifc.Addrs()
		if err != nil {
			return networkIdentity{}, false
		}
		gateway, mac := gatewayOf(primary, v4)
		*family.identity = familyIdentity{iface: ifc.Name, addrs: familyAddrs(addrs, family.v6), gateway: gateway, gatewayMAC: mac}
	}
	return identity, true
}

func readRoutes(family int) ([]route.Message, error) {
	rib, err := route.FetchRIB(family, route.RIBTypeRoute, 0)
	if err != nil {
		return nil, err
	}
	return route.ParseRIB(route.RIBTypeRoute, rib)
}

func interfaceName(index int) string {
	if ifc, err := net.InterfaceByIndex(index); err == nil {
		return ifc.Name
	}
	return ""
}

func isTunnelInterface(name string) bool {
	for _, prefix := range []string{"utun", "tun", "ipsec", "wg", "tailscale"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

// Flash's TUN adds a scoped default beside the physical one; another VPN may
// take the unscoped default and leave the physical ones scoped.
func primaryRoute(messages []route.Message, nameOf func(int) string) *route.RouteMessage {
	var scoped *route.RouteMessage
	for _, message := range messages {
		rm, ok := message.(*route.RouteMessage)
		if !ok || rm.Flags&syscall.RTF_UP == 0 || !isDefaultRoute(rm) || isTunnelInterface(nameOf(rm.Index)) {
			continue
		}
		if rm.Flags&syscall.RTF_IFSCOPE == 0 {
			return rm
		}
		if scoped == nil || rm.Index < scoped.Index {
			scoped = rm
		}
	}
	return scoped
}

func isDefaultRoute(rm *route.RouteMessage) bool {
	if len(rm.Addrs) <= syscall.RTAX_DST || !isZeroAddr(rm.Addrs[syscall.RTAX_DST]) {
		return false
	}
	return len(rm.Addrs) <= syscall.RTAX_NETMASK || rm.Addrs[syscall.RTAX_NETMASK] == nil ||
		isZeroAddr(rm.Addrs[syscall.RTAX_NETMASK])
}

func isZeroAddr(addr route.Addr) bool {
	switch addr := addr.(type) {
	case *route.Inet4Addr:
		return addr.IP == [4]byte{}
	case *route.Inet6Addr:
		return addr.IP == [16]byte{}
	}
	return false
}

func gatewayOf(primary *route.RouteMessage, v4 []route.Message) (gateway, mac string) {
	if len(primary.Addrs) <= syscall.RTAX_GATEWAY {
		return "", ""
	}
	switch addr := primary.Addrs[syscall.RTAX_GATEWAY].(type) {
	case *route.Inet4Addr:
		return netip.AddrFrom4(addr.IP).String(), arpEntry(v4, addr.IP, primary.Index)
	case *route.Inet6Addr:
		return netip.AddrFrom16(addr.IP).String(), ""
	}
	return "", ""
}

func arpEntry(messages []route.Message, ip [4]byte, index int) string {
	for _, message := range messages {
		rm, ok := message.(*route.RouteMessage)
		if !ok || rm.Index != index || rm.Flags&syscall.RTF_LLINFO == 0 || len(rm.Addrs) <= syscall.RTAX_GATEWAY {
			continue
		}
		dst, ok := rm.Addrs[syscall.RTAX_DST].(*route.Inet4Addr)
		link, isLink := rm.Addrs[syscall.RTAX_GATEWAY].(*route.LinkAddr)
		if ok && isLink && dst.IP == ip && len(link.Addr) > 0 {
			return net.HardwareAddr(link.Addr).String()
		}
	}
	return ""
}

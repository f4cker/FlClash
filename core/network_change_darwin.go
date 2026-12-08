//go:build darwin

package core

import (
	"net"
	"syscall"

	"golang.org/x/net/route"
)

func currentNetworkIdentity() (networkIdentity, bool) {
	rib, err := route.FetchRIB(syscall.AF_INET, route.RIBTypeRoute, 0)
	if err != nil {
		return addressSetIdentity()
	}
	messages, err := route.ParseRIB(route.RIBTypeRoute, rib)
	if err != nil {
		return addressSetIdentity()
	}
	index := primaryRouteIndex(messages, func(index int) string {
		if ifc, err := net.InterfaceByIndex(index); err == nil {
			return ifc.Name
		}
		return ""
	})
	if index == 0 {
		return networkIdentity{}, true
	}
	ifc, err := net.InterfaceByIndex(index)
	if err != nil {
		return networkIdentity{}, false
	}
	addrs, err := ifc.Addrs()
	if err != nil {
		return networkIdentity{}, false
	}
	return identityOf(ifc.Name, addrs), true
}

// Flash's TUN adds a scoped default beside the physical one; another VPN may
// take the unscoped default and leave the physical one scoped.
func primaryRouteIndex(messages []route.Message, nameOf func(int) string) int {
	scoped := 0
	for _, message := range messages {
		rm, ok := message.(*route.RouteMessage)
		if !ok || rm.Flags&syscall.RTF_UP == 0 || !isDefaultRoute(rm) || isTunnelInterface(nameOf(rm.Index)) {
			continue
		}
		if rm.Flags&syscall.RTF_IFSCOPE == 0 {
			return rm.Index
		}
		if scoped == 0 {
			scoped = rm.Index
		}
	}
	return scoped
}

func isDefaultRoute(rm *route.RouteMessage) bool {
	if len(rm.Addrs) <= syscall.RTAX_DST {
		return false
	}
	dst, ok := rm.Addrs[syscall.RTAX_DST].(*route.Inet4Addr)
	if !ok || dst.IP != [4]byte{} {
		return false
	}
	if len(rm.Addrs) <= syscall.RTAX_NETMASK || rm.Addrs[syscall.RTAX_NETMASK] == nil {
		return true
	}
	mask, ok := rm.Addrs[syscall.RTAX_NETMASK].(*route.Inet4Addr)
	return ok && mask.IP == [4]byte{}
}

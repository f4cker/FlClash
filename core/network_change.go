package core

import (
	"net"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/log"
)

type NetworkChangedParams struct {
	Wake    bool  `json:"wake,omitempty"`
	SleptMs int64 `json:"slept-ms,omitempty"`
}

// Hysteria2 and TUIC drop a QUIC connection idle for 30 s; resetting one
// that survived a shorter nap would cut every stream it carries.
const wakeResetAfter = 30 * time.Second

func (p NetworkChangedParams) transportsStale() bool {
	return p.Wake && (p.SleptMs <= 0 || time.Duration(p.SleptMs)*time.Millisecond >= wakeResetAfter)
}

// The host reports DHCP renewals and Wi-Fi flaps too; only a new primary
// interface or address strands the connections made on the old one.
type networkIdentity struct {
	iface string
	addrs string
}

var readNetworkIdentity = currentNetworkIdentity

var lastNetwork struct {
	sync.Mutex
	known bool
	seen  networkIdentity
}

func observeNetwork() (moved bool) {
	now, ok := readNetworkIdentity()
	// Offline is no network: a Wi-Fi that drops and returns keeps everything.
	if !ok || now.addrs == "" {
		return false
	}
	lastNetwork.Lock()
	defer lastNetwork.Unlock()
	moved = lastNetwork.known && now != lastNetwork.seen
	lastNetwork.seen, lastNetwork.known = now, true
	return moved
}

func handleNetworkChanged(params NetworkChangedParams) {
	switch {
	case observeNetwork():
		log.Infoln("[Network] primary network moved, resetting connections and outbounds")
		handleResetNetwork()
	case params.transportsStale():
		log.Infoln("[Network] woke after %dms on the same network, resetting outbounds", params.SleptMs)
		resetOutbounds()
		forgetNetwork()
	default:
		forgetNetwork()
	}
}

func identityOf(name string, addrs []net.Addr) networkIdentity {
	var v4, v6 []string
	for _, addr := range addrs {
		prefix, ok := addr.(*net.IPNet)
		if !ok || prefix.IP.IsLoopback() || prefix.IP.IsLinkLocalUnicast() {
			continue
		}
		if ip := prefix.IP.To4(); ip != nil {
			v4 = append(v4, ip.String())
		} else if prefix.IP.IsGlobalUnicast() {
			v6 = append(v6, prefix.IP.String())
		}
	}
	picked := v4
	if len(picked) == 0 {
		picked = v6
	}
	slices.Sort(picked)
	return networkIdentity{iface: name, addrs: strings.Join(picked, ",")}
}

func isTunnelInterface(name string) bool {
	for _, prefix := range []string{"utun", "tun", "ipsec", "wg", "tailscale"} {
		if strings.HasPrefix(name, prefix) {
			return true
		}
	}
	return false
}

func addressSetIdentity() (networkIdentity, bool) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return networkIdentity{}, false
	}
	var all []net.Addr
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&(net.FlagLoopback|net.FlagPointToPoint) != 0 || isTunnelInterface(ifc.Name) {
			continue
		}
		addrs, err := ifc.Addrs()
		if err != nil {
			continue
		}
		all = append(all, addrs...)
	}
	return identityOf("", all), true
}

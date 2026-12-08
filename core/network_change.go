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
	iface      string
	addrs      string
	gateway    string
	gatewayMAC string
}

func (seen networkIdentity) movedTo(now networkIdentity) bool {
	if seen.iface != now.iface || seen.addrs != now.addrs || seen.gateway != now.gateway {
		return true
	}
	arpPending := seen.gatewayMAC == "" || now.gatewayMAC == ""
	return !arpPending && seen.gatewayMAC != now.gatewayMAC
}

var readNetworkIdentity = currentNetworkIdentity

var lastNetwork struct {
	sync.Mutex
	known bool
	seen  networkIdentity
}

var networkChangeMu sync.Mutex

func observeNetwork() (moved bool) {
	lastNetwork.Lock()
	defer lastNetwork.Unlock()
	now, ok := readNetworkIdentity()
	// Offline is no network: a Wi-Fi that drops and returns keeps everything.
	if !ok || now.addrs == "" {
		return false
	}
	moved = lastNetwork.known && lastNetwork.seen.movedTo(now)
	if !moved && now.gatewayMAC == "" {
		now.gatewayMAC = lastNetwork.seen.gatewayMAC
	}
	lastNetwork.seen, lastNetwork.known = now, true
	return moved
}

func handleNetworkChanged(params NetworkChangedParams) {
	networkChangeMu.Lock()
	defer networkChangeMu.Unlock()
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
			// The prefix, as macOS rotates its temporary addresses within it.
			v6 = append(v6, (&net.IPNet{IP: prefix.IP.Mask(prefix.Mask), Mask: prefix.Mask}).String())
		}
	}
	picked := v4
	if len(picked) == 0 {
		picked = slices.Compact(slices.Sorted(slices.Values(v6)))
	}
	slices.Sort(picked)
	return networkIdentity{iface: name, addrs: strings.Join(picked, ",")}
}

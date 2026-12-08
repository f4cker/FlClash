package core

import (
	"net"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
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
type familyIdentity struct {
	iface      string
	addrs      string
	gateway    string
	gatewayMAC string
}

func (f familyIdentity) present() bool { return f.addrs != "" }

func (seen familyIdentity) movedTo(now familyIdentity) bool {
	if seen.iface != now.iface || seen.addrs != now.addrs || seen.gateway != now.gateway {
		return true
	}
	arpPending := seen.gatewayMAC == "" || now.gatewayMAC == ""
	return !arpPending && seen.gatewayMAC != now.gatewayMAC
}

// A dual-stack network often brings one family back before the other, so
// only a family seen in both readings can tell that the network moved.
type networkIdentity struct {
	v4 familyIdentity
	v6 familyIdentity
}

func (seen networkIdentity) movedTo(now networkIdentity) bool {
	changed := func(seen, now familyIdentity) bool {
		return seen.present() && now.present() && seen.movedTo(now)
	}
	return changed(seen.v4, now.v4) || changed(seen.v6, now.v6)
}

func (seen networkIdentity) updatedBy(now networkIdentity) networkIdentity {
	update := func(seen, now familyIdentity) familyIdentity {
		if !now.present() {
			return seen
		}
		if now.gatewayMAC == "" {
			now.gatewayMAC = seen.gatewayMAC
		}
		return now
	}
	return networkIdentity{v4: update(seen.v4, now.v4), v6: update(seen.v6, now.v6)}
}

var readNetworkIdentity = currentNetworkIdentity

var lastNetwork struct {
	sync.Mutex
	known bool
	seen  networkIdentity
}

var networkChangeMu sync.Mutex

// Failures seen on another network, or before a long sleep, say nothing
// about the nodes now.
var resetNodeHealth = outboundgroup.ResetHealth

func observeNetwork() (moved bool) {
	lastNetwork.Lock()
	defer lastNetwork.Unlock()
	now, ok := readNetworkIdentity()
	// Offline is no network: a Wi-Fi that drops and returns keeps everything.
	if !ok || !now.v4.present() && !now.v6.present() {
		return false
	}
	moved = lastNetwork.known && lastNetwork.seen.movedTo(now)
	if lastNetwork.known && !moved {
		now = lastNetwork.seen.updatedBy(now)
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
		resetNodeHealth()
	case params.transportsStale():
		log.Infoln("[Network] woke after %dms on the same network, resetting outbounds", params.SleptMs)
		resetOutbounds()
		resetNodeHealth()
		forgetNetwork()
	default:
		forgetNetwork()
	}
}

func familyAddrs(addrs []net.Addr, v6 bool) string {
	var picked []string
	for _, addr := range addrs {
		prefix, ok := addr.(*net.IPNet)
		if !ok || prefix.IP.IsLoopback() || prefix.IP.IsLinkLocalUnicast() {
			continue
		}
		if ip := prefix.IP.To4(); ip != nil && !v6 {
			picked = append(picked, ip.String())
		} else if ip == nil && v6 && prefix.IP.IsGlobalUnicast() {
			// The prefix, as macOS rotates its temporary addresses within it.
			picked = append(picked, (&net.IPNet{IP: prefix.IP.Mask(prefix.Mask), Mask: prefix.Mask}).String())
		}
	}
	slices.Sort(picked)
	return strings.Join(slices.Compact(picked), ",")
}

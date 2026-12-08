package core

import (
	"encoding/json"
	"io"
	"net"
	"testing"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

func stubNetwork(t *testing.T, initial networkIdentity) *networkIdentity {
	t.Helper()
	current := initial
	previous := readNetworkIdentity
	readNetworkIdentity = func() (networkIdentity, bool) { return current, true }
	lastNetwork.Lock()
	lastNetwork.known, lastNetwork.seen = true, initial
	lastNetwork.Unlock()
	t.Cleanup(func() {
		readNetworkIdentity = previous
		lastNetwork.Lock()
		lastNetwork.known, lastNetwork.seen = false, networkIdentity{}
		lastNetwork.Unlock()
	})
	return &current
}

type networkFixture struct {
	quic  *resettableOutbound
	track statistic.Tracker
}

func newNetworkFixture(t *testing.T) networkFixture {
	t.Helper()
	recordRoutes(t)
	quic := &resettableOutbound{ProxyAdapter: outbound.NewRejectWithOption(outbound.RejectOption{Name: "HY2"})}
	tunnel.UpdateProxies(map[string]constant.Proxy{"HY2": adapter.NewProxy(quic)}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	local, remote := net.Pipe()
	go func() { _, _ = io.Copy(io.Discard, remote) }()
	track := statistic.NewTCPTracker(outbound.NewConn(local, quic), statistic.DefaultManager, &constant.Metadata{}, nil, 0, 0, true)
	t.Cleanup(func() {
		_ = track.Close()
		_ = remote.Close()
	})
	return networkFixture{quic: quic, track: track}
}

func (f networkFixture) open() bool {
	return statistic.DefaultManager.Get(f.track.ID()) != nil
}

var homeWifi = networkIdentity{iface: "en0", addrs: "192.168.1.20"}

func TestNetworkChangeOnTheSameNetworkKeepsConnectionsAndTransports(t *testing.T) {
	fixture := newNetworkFixture(t)
	stubNetwork(t, homeWifi)
	before := routeState().CoreEpoch

	handleNetworkChanged(NetworkChangedParams{})

	if !fixture.open() || fixture.quic.resets != 0 {
		t.Errorf("open = %v, resets = %d; want the connection kept and no reset", fixture.open(), fixture.quic.resets)
	}
	if got := routeState().CoreEpoch; got != before+1 {
		t.Errorf("epoch = %d, want %d: DNS and probes still start over", got, before+1)
	}
}

func TestNetworkChangeToANewAddressResetsConnectionsAndTransports(t *testing.T) {
	for name, next := range map[string]networkIdentity{
		"new interface": {iface: "en5", addrs: "172.20.10.2"},
		"new address":   {iface: "en0", addrs: "10.0.0.7"},
	} {
		t.Run(name, func(t *testing.T) {
			fixture := newNetworkFixture(t)
			current := stubNetwork(t, homeWifi)
			*current = next

			handleNetworkChanged(NetworkChangedParams{})

			if fixture.open() || fixture.quic.resets != 1 {
				t.Errorf("open = %v, resets = %d; want the connection closed and one reset", fixture.open(), fixture.quic.resets)
			}
		})
	}
}

func TestNetworkChangeWhileOfflineWaitsForTheNextNetwork(t *testing.T) {
	fixture := newNetworkFixture(t)
	current := stubNetwork(t, homeWifi)

	*current = networkIdentity{}
	handleNetworkChanged(NetworkChangedParams{})
	*current = homeWifi
	handleNetworkChanged(NetworkChangedParams{})

	if !fixture.open() || fixture.quic.resets != 0 {
		t.Fatalf("after a flap: open = %v, resets = %d; want nothing reset", fixture.open(), fixture.quic.resets)
	}

	*current = networkIdentity{}
	handleNetworkChanged(NetworkChangedParams{})
	*current = networkIdentity{iface: "en0", addrs: "10.0.0.7"}
	handleNetworkChanged(NetworkChangedParams{})

	if fixture.open() || fixture.quic.resets != 1 {
		t.Errorf("after joining another network: open = %v, resets = %d; want closed and one reset", fixture.open(), fixture.quic.resets)
	}
}

func TestWakeOnTheSameNetworkResetsTransportsOnlyAfterALongSleep(t *testing.T) {
	for _, test := range []struct {
		name   string
		params NetworkChangedParams
		resets int
	}{
		{"short nap", NetworkChangedParams{Wake: true, SleptMs: 5_000}, 0},
		{"long sleep", NetworkChangedParams{Wake: true, SleptMs: 30 * 60_000}, 1},
		{"unknown length", NetworkChangedParams{Wake: true}, 1},
	} {
		t.Run(test.name, func(t *testing.T) {
			fixture := newNetworkFixture(t)
			stubNetwork(t, homeWifi)

			handleNetworkChanged(test.params)

			if !fixture.open() || fixture.quic.resets != test.resets {
				t.Errorf("open = %v, resets = %d; want the connection kept and %d resets", fixture.open(), fixture.quic.resets, test.resets)
			}
		})
	}
}

func TestNetworkChangedMethodTakesAWakeOrNothing(t *testing.T) {
	for arguments, wantResets := range map[string]int{``: 0, `null`: 0, `{}`: 0, `{"wake":true,"slept-ms":1800000}`: 1} {
		t.Run(arguments, func(t *testing.T) {
			fixture := newNetworkFixture(t)
			stubNetwork(t, homeWifi)

			frame := handleMethodCall(&MethodCall{ID: "1", Method: networkChangedMethod, Arguments: json.RawMessage(arguments)})

			var envelope MethodResponse
			if err := json.Unmarshal(frame, &envelope); err != nil || envelope.Error != nil {
				t.Fatalf("error = %v %+v", err, envelope.Error)
			}
			if fixture.quic.resets != wantResets {
				t.Errorf("resets = %d, want %d", fixture.quic.resets, wantResets)
			}
		})
	}
}

func TestIdentityKeepsIPv4AndIgnoresLinkLocal(t *testing.T) {
	addr := func(cidr string) net.Addr {
		ip, prefix, _ := net.ParseCIDR(cidr)
		prefix.IP = ip
		return prefix
	}
	got := identityOf("en0", []net.Addr{
		addr("192.168.1.20/24"), addr("169.254.3.4/16"), addr("fe80::1/64"), addr("2001:db8::5/64"), addr("10.0.0.2/8"),
	})
	if want := (networkIdentity{iface: "en0", addrs: "10.0.0.2,192.168.1.20"}); got != want {
		t.Errorf("identity = %+v, want %+v", got, want)
	}
	if got := identityOf("en0", []net.Addr{addr("fe80::1/64"), addr("2001:db8::5/64")}); got.addrs != "2001:db8::5" {
		t.Errorf("IPv6-only identity = %+v, want its global address", got)
	}
}

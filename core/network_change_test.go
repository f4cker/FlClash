package core

import (
	"encoding/json"
	"io"
	"net"
	"sync"
	"testing"
	"time"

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

func ipv4Network(iface, addrs, gateway string) networkIdentity {
	return networkIdentity{v4: familyIdentity{iface: iface, addrs: addrs, gateway: gateway}}
}

var homeWifi = networkIdentity{v4: familyIdentity{iface: "en0", addrs: "192.168.1.20", gateway: "192.168.1.1", gatewayMAC: "58:d8:12:04:ec:60"}}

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
		"new interface": ipv4Network("en5", "172.20.10.2", "172.20.10.1"),
		"new address":   ipv4Network("en0", "10.0.0.7", "192.168.1.1"),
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
	*current = ipv4Network("en0", "10.0.0.7", "192.168.1.1")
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

func TestNodeHealthIsForgottenOnlyWhenTheNetworkMovesOrAfterALongSleep(t *testing.T) {
	for _, test := range []struct {
		name   string
		next   networkIdentity
		params NetworkChangedParams
		resets int
	}{
		{"same network", homeWifi, NetworkChangedParams{}, 0},
		{"offline", networkIdentity{}, NetworkChangedParams{}, 0},
		{"short nap", homeWifi, NetworkChangedParams{Wake: true, SleptMs: 5_000}, 0},
		{"new network", ipv4Network("en5", "172.20.10.2", "172.20.10.1"), NetworkChangedParams{}, 1},
		{"long sleep", homeWifi, NetworkChangedParams{Wake: true, SleptMs: 30_000}, 1},
		{"unknown sleep", homeWifi, NetworkChangedParams{Wake: true}, 1},
		{"long sleep onto a new network", ipv4Network("en0", "10.0.0.7", "10.0.0.1"), NetworkChangedParams{Wake: true, SleptMs: 30 * 60_000}, 1},
	} {
		t.Run(test.name, func(t *testing.T) {
			newNetworkFixture(t)
			current := stubNetwork(t, homeWifi)
			*current = test.next
			resets := 0
			previous := resetNodeHealth
			resetNodeHealth = func() { resets++ }
			t.Cleanup(func() { resetNodeHealth = previous })

			handleNetworkChanged(test.params)

			if resets != test.resets {
				t.Errorf("node health resets = %d, want %d", resets, test.resets)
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

func TestFamilyAddressesIgnoreLinkLocalAndKeepIPv6Prefixes(t *testing.T) {
	addr := func(cidr string) net.Addr {
		ip, prefix, _ := net.ParseCIDR(cidr)
		prefix.IP = ip
		return prefix
	}
	addrs := []net.Addr{
		addr("192.168.1.20/24"), addr("169.254.3.4/16"), addr("fe80::1/64"),
		addr("2001:db8::5/64"), addr("2001:db8::77/64"), addr("10.0.0.2/8"),
	}
	if got := familyAddrs(addrs, false); got != "10.0.0.2,192.168.1.20" {
		t.Errorf("IPv4 = %q, want both addresses without link-local", got)
	}
	if got := familyAddrs(addrs, true); got != "2001:db8::/64" {
		t.Errorf("IPv6 = %q, want the prefix, which temporary addresses keep", got)
	}
}

func TestOneFamilyComingBackFirstIsNoMove(t *testing.T) {
	ipv6 := familyIdentity{iface: "en0", addrs: "2001:db8::/64", gateway: "fe80::1"}
	dualStack := homeWifi
	dualStack.v6 = ipv6
	current := stubNetwork(t, dualStack)

	for i, step := range []struct {
		now   networkIdentity
		moved bool
	}{
		{networkIdentity{v6: ipv6}, false},
		{homeWifi, false},
		{dualStack, false},
		{networkIdentity{v6: ipv6}, false},
		{ipv4Network("en0", "10.0.0.7", "10.0.0.1"), true},
	} {
		*current = step.now
		if got := observeNetwork(); got != step.moved {
			t.Errorf("step %d: moved = %v, want %v", i, got, step.moved)
		}
	}
	lastNetwork.Lock()
	defer lastNetwork.Unlock()
	if lastNetwork.seen.v6.present() {
		t.Errorf("baseline = %+v, want the old network's IPv6 dropped after a move", lastNetwork.seen)
	}
}

func TestTheSameAddressBehindAnotherRouterIsANewNetwork(t *testing.T) {
	otherHotspot := homeWifi
	otherHotspot.v4.gatewayMAC = "aa:bb:cc:dd:ee:ff"
	otherRouter := homeWifi
	otherRouter.v4.gateway = "192.168.1.254"
	arpPending := homeWifi
	arpPending.v4.gatewayMAC = ""

	for _, test := range []struct {
		name  string
		steps []networkIdentity
		want  []bool
	}{
		{"another router address", []networkIdentity{otherRouter}, []bool{true}},
		{"another router MAC", []networkIdentity{otherHotspot}, []bool{true}},
		{"ARP entry not back yet", []networkIdentity{arpPending, homeWifi}, []bool{false, false}},
		{"ARP entry back on another router", []networkIdentity{arpPending, otherHotspot}, []bool{false, true}},
	} {
		t.Run(test.name, func(t *testing.T) {
			current := stubNetwork(t, homeWifi)
			for i, step := range test.steps {
				*current = step
				if got := observeNetwork(); got != test.want[i] {
					t.Errorf("step %d: moved = %v, want %v", i, got, test.want[i])
				}
			}
		})
	}
}

func TestNetworkReadsAreSerialized(t *testing.T) {
	stubNetwork(t, homeWifi)
	var mu sync.Mutex
	reads := 0
	release := make(chan struct{})
	readNetworkIdentity = func() (networkIdentity, bool) {
		mu.Lock()
		reads++
		first := reads == 1
		mu.Unlock()
		if first {
			<-release
			return homeWifi, true
		}
		return ipv4Network("en5", "172.20.10.2", "172.20.10.1"), true
	}

	var wg sync.WaitGroup
	results := make([]bool, 2)
	wg.Add(1)
	go func() { defer wg.Done(); results[0] = observeNetwork() }()
	for {
		mu.Lock()
		started := reads == 1
		mu.Unlock()
		if started {
			break
		}
		time.Sleep(time.Millisecond)
	}
	wg.Add(1)
	go func() { defer wg.Done(); results[1] = observeNetwork() }()
	time.Sleep(50 * time.Millisecond)
	mu.Lock()
	overlapped := reads > 1
	mu.Unlock()
	close(release)
	wg.Wait()

	if overlapped {
		t.Fatal("a second read ran while the first was still in flight")
	}
	if results[0] || !results[1] {
		t.Errorf("moved = %v, want the older read first and the newer one as the move", results)
	}
	lastNetwork.Lock()
	defer lastNetwork.Unlock()
	if lastNetwork.seen.v4.iface != "en5" {
		t.Errorf("baseline = %+v, want the newest network", lastNetwork.seen)
	}
}

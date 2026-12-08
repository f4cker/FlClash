//go:build with_gvisor && !no_tailscale

package core

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/tailscale/health"
	"github.com/metacubex/tailscale/ipn"
	"github.com/metacubex/tailscale/ipn/ipnstate"
	"github.com/metacubex/tailscale/tailcfg"
	"github.com/metacubex/tailscale/types/key"
)

func TestTailscalePeerCarriesItsConnection(t *testing.T) {
	handshake := time.Date(2026, 12, 7, 10, 0, 0, 0, time.UTC)
	seen := time.Date(2026, 12, 6, 9, 0, 0, 0, time.UTC)
	base := ipnstate.PeerStatus{
		ID:           "n1",
		TailscaleIPs: []netip.Addr{netip.MustParseAddr("100.64.0.2")},
		Online:       true,
		Relay:        "fra",
		RxBytes:      2048,
		TxBytes:      1024,
	}
	cases := []struct {
		name string
		edit func(*ipnstate.PeerStatus)
		path string
	}{
		{"direct", func(p *ipnstate.PeerStatus) { p.Active, p.CurAddr = true, "203.0.113.7:41641" }, tailscalePathDirect},
		{"relay", func(p *ipnstate.PeerStatus) { p.Active = true }, tailscalePathRelay},
		{"peer relay", func(p *ipnstate.PeerStatus) { p.Active, p.PeerRelay = true, "198.51.100.4:7777:vni:3" }, tailscalePathPeerRelay},
		// A home relay region alone is no evidence of the path.
		{"idle", func(p *ipnstate.PeerStatus) {}, ""},
		{"idle with an old endpoint", func(p *ipnstate.PeerStatus) { p.CurAddr = "203.0.113.7:41641" }, ""},
		{"active without a relay", func(p *ipnstate.PeerStatus) { p.Active, p.Relay = true, "" }, ""},
	}
	for _, c := range cases {
		peer := base
		c.edit(&peer)
		got := tailscalePeer(&peer)
		if got.Path != c.path {
			t.Errorf("%s: path = %q, want %q", c.name, got.Path, c.path)
		}
		if got.Relay != "fra" && c.name != "active without a relay" {
			t.Errorf("%s: relay = %q", c.name, got.Relay)
		}
		if got.RxBytes != 2048 || got.TxBytes != 1024 {
			t.Errorf("%s: rx/tx = %d/%d", c.name, got.RxBytes, got.TxBytes)
		}
	}

	never := tailscalePeer(&base)
	if never.LastHandshake != nil || never.LastSeen != nil {
		t.Fatalf("a peer never connected has times %v %v", never.LastHandshake, never.LastSeen)
	}
	buf, _ := json.Marshal(never)
	var fields map[string]any
	_ = json.Unmarshal(buf, &fields)
	for _, absent := range []string{"path", "cur-addr", "last-handshake", "last-seen"} {
		if _, ok := fields[absent]; ok {
			t.Errorf("a peer never connected writes %s", absent)
		}
	}

	offline := base
	offline.Online, offline.LastSeen, offline.LastHandshake = false, seen, handshake
	got := tailscalePeer(&offline)
	if got.LastSeen == nil || !got.LastSeen.Equal(seen) || got.LastHandshake == nil || !got.LastHandshake.Equal(handshake) {
		t.Fatalf("offline peer times = %v %v", got.LastSeen, got.LastHandshake)
	}
	online := base
	online.LastSeen = seen
	if tailscalePeer(&online).LastSeen != nil {
		t.Fatal("an online peer reports a last-seen time")
	}
}

func TestTailscaleHealthWarnings(t *testing.T) {
	if got := tailscaleHealthWarnings(nil); got == nil || len(got) != 0 {
		t.Fatalf("no state = %v", got)
	}
	if got := tailscaleHealthWarnings(&health.State{}); len(got) != 0 {
		t.Fatalf("healthy = %v", got)
	}
	since := time.Date(2026, 12, 7, 9, 0, 0, 0, time.UTC)
	state := &health.State{Warnings: map[health.WarnableCode]health.UnhealthyState{
		"dns-forward-failing": {Severity: health.SeverityMedium, Title: "DNS unavailable", Text: "Tailscale can't reach the configured DNS servers."},
		"no-derp-home": {
			Severity: health.SeverityMedium, Title: "No home relay server",
			Text: "Tailscale could not connect to any relay server. See https://tailscale.com/s/derp for help.", ImpactsConnectivity: true,
			BrokenSince: &since,
		},
		"control-health.x": {Severity: health.SeverityHigh, Title: "Message from admin", Text: "Your device needs attention"},
		// Waits for no-derp-home, as Tailscale's clients do.
		"derp-timed-out":   {Severity: health.SeverityMedium, Title: "Relay server timed out", DependsOn: []health.WarnableCode{"no-derp-home"}},
		"login-state":      {Severity: health.SeverityMedium, Title: "Logged out"},
		"warming-up":       {Severity: health.SeverityLow, Title: "Tailscale is starting"},
		"update-available": {Severity: health.SeverityLow, Title: "Update available"},
	}}
	got := tailscaleHealthWarnings(state)
	var codes []string
	for _, warning := range got {
		codes = append(codes, warning.Code)
	}
	want := []string{"control-health.x", "dns-forward-failing", "no-derp-home"}
	if len(codes) != len(want) {
		t.Fatalf("codes = %v, want %v", codes, want)
	}
	for i := range want {
		if codes[i] != want[i] {
			t.Fatalf("codes = %v, want %v", codes, want)
		}
	}
	derp := got[2]
	if derp.Text != "Tailscale could not connect to any relay server." {
		t.Fatalf("a link reached the text: %q", derp.Text)
	}
	if !derp.ImpactsConnectivity || derp.BrokenSince == nil || derp.Severity != "medium" {
		t.Fatalf("no-derp-home = %+v", derp)
	}
}

func TestTailscaleHealthTextDropsLinks(t *testing.T) {
	for in, want := range map[string]string{
		"Plain text.":                         "Plain text.",
		"Broken. See https://a.test/x.":       "Broken.",
		"Visit http://a.test/x to fix. Later": "Later",
		"https://a.test only":                 "",
		"Two  spaces\nand a line.":            "Two spaces and a line.",
	} {
		if got := tailscaleHealthText(in); got != want {
			t.Errorf("%q = %q, want %q", in, got, want)
		}
	}
}

func TestTailscaleHealthOfANode(t *testing.T) {
	resetTailscaleSetup(t)
	node := newGatedTailscale(t, "health")
	described := describeTailscale(node, nil)
	if described.HealthKnown || described.HealthWarnings == nil || len(described.HealthWarnings) != 0 {
		t.Fatalf("a node that never ran = %v %v", described.HealthKnown, described.HealthWarnings)
	}
	buf, _ := json.Marshal(described)
	var fields map[string]any
	_ = json.Unmarshal(buf, &fields)
	if list, ok := fields["health-warnings"].([]any); !ok || len(list) != 0 {
		t.Fatalf("health-warnings = %v", fields["health-warnings"])
	}

	onTailscaleHealth(node, &health.State{Warnings: map[health.WarnableCode]health.UnhealthyState{
		"no-derp-home": {Severity: health.SeverityMedium, Title: "No home relay server"},
	}})
	tailscaleHealthMu.Lock()
	logged := tailscaleHealthLogged[node]
	tailscaleHealthMu.Unlock()
	if _, ok := logged["no-derp-home"]; !ok {
		t.Fatalf("logged = %v", logged)
	}
	onTailscaleHealth(node, &health.State{})
	tailscaleHealthMu.Lock()
	logged = tailscaleHealthLogged[node]
	tailscaleHealthMu.Unlock()
	if len(logged) != 0 {
		t.Fatalf("a cleared warning is still kept: %v", logged)
	}
	forgetTailscaleHealth(node)
	tailscaleHealthMu.Lock()
	_, kept := tailscaleHealthLogged[node]
	tailscaleHealthMu.Unlock()
	if kept {
		t.Fatal("a forgotten node is still kept")
	}
}

func TestTailscaleHealthSweepsClosedNodes(t *testing.T) {
	resetTailscaleSetup(t)
	closed := newGatedTailscale(t, "health-closed")
	live := newGatedTailscale(t, "health-live")
	warning := &health.State{Warnings: map[health.WarnableCode]health.UnhealthyState{
		"no-derp-home": {Severity: health.SeverityMedium, Title: "No home relay server"},
	}}
	onTailscaleHealth(closed, warning)
	_ = closed.Close()
	onTailscaleHealth(live, warning)
	tailscaleHealthMu.Lock()
	_, leaked := tailscaleHealthLogged[closed]
	_, kept := tailscaleHealthLogged[live]
	tailscaleHealthMu.Unlock()
	if leaked || !kept {
		t.Fatalf("closed kept = %v, live kept = %v", leaked, kept)
	}
	forgetTailscaleHealth(live)
}

func TestTailscaleAutoExit(t *testing.T) {
	st := &ipnstate.Status{Peer: map[key.NodePublic]*ipnstate.PeerStatus{
		key.NewNode().Public(): {ID: "exit-sg", HostName: "nas-sg", DNSName: "nas-sg.example.ts.net.", Online: true, ExitNodeOption: true},
	}}
	if got := tailscaleAutoExitOf(&ipn.Prefs{ExitNodeID: "exit-sg"}, st); got != nil {
		t.Fatalf("a chosen exit node reads as auto: %+v", got)
	}
	if got := tailscaleAutoExitOf(nil, st); got != nil {
		t.Fatalf("no prefs = %+v", got)
	}
	picked := tailscaleAutoExitOf(&ipn.Prefs{AutoExitNode: ipn.AnyExitNode, ExitNodeID: "exit-sg"}, st)
	if picked == nil || picked.Expression != "any" || picked.PeerID != "exit-sg" || picked.HostName != "nas-sg" || !picked.Online {
		t.Fatalf("picked = %+v", picked)
	}
	for _, id := range []tailcfg.StableNodeID{"", "auto:any", "gone"} {
		looking := tailscaleAutoExitOf(&ipn.Prefs{AutoExitNode: ipn.AnyExitNode, ExitNodeID: id}, st)
		if looking == nil || looking.PeerID != "" || looking.HostName != "" {
			t.Fatalf("%q = %+v", id, looking)
		}
	}
	prefs := tailscalePrefsOf(&ipn.Prefs{AutoExitNode: ipn.AnyExitNode, ExitNodeID: "auto:any"}, st)
	if prefs.AutoExitNode != "any" || prefs.ExitNodeIP != "" {
		t.Fatalf("unresolved prefs = %+v", prefs)
	}
}

// The panel's auto choice goes the way a device does: saved as the exit
// node, applied as AutoExitNode and confirmed by the read-back.
func TestTailscaleAutoExitIsSetThroughThePrefs(t *testing.T) {
	auto := "auto:any"
	mp, err := tailscaleMaskedPrefs(&auto, nil, &ipnstate.Status{})
	if err != nil || mp == nil {
		t.Fatalf("masked prefs = %v, %v", mp, err)
	}
	if !mp.AutoExitNodeSet || mp.AutoExitNode != ipn.AnyExitNode || !mp.ExitNodeIDSet || !mp.ExitNodeIPSet || mp.ExitNodeIP.IsValid() || !mp.ExitNodeID.IsZero() {
		t.Fatalf("masked prefs = %+v", mp)
	}
	if !tailscalePrefsMatch(mp, &TailscalePrefs{AutoExitNode: "any", ExitNodeID: "auto:any"}) {
		t.Fatal("an auto exit node still looking does not confirm")
	}
	if tailscalePrefsMatch(mp, &TailscalePrefs{ExitNodeID: "exit-sg", ExitNodeIP: "100.64.0.9"}) {
		t.Fatal("a manual exit node confirms auto")
	}
	none := ""
	mp, _ = tailscaleMaskedPrefs(&none, nil, &ipnstate.Status{})
	if !mp.AutoExitNodeSet || mp.AutoExitNode != "" {
		t.Fatalf("turning the exit node off keeps auto: %+v", mp)
	}

	resetTailscaleSetup(t)
	setTailscaleSetup(&TailscaleSetup{ProfileID: 1})
	ref := tailscaleRef{name: "auto"}
	pinTailscale(ref, func(pin *tailscalePin) { pin.exitNode = &auto })
	node, _ := tailscaleEffectiveNode(ref)
	settings := tailscaleSettingsOver(node, tailscaleConfiguredValues{}, tailscaleSourceProfile)
	if settings.ExitNode.Value != auto || settings.ExitNode.Source != tailscaleSourceOverride {
		t.Fatalf("settings = %+v", settings.ExitNode)
	}
}

func TestTailscalePingResult(t *testing.T) {
	ip := netip.MustParseAddr("100.64.0.2")
	direct := tailscalePingResultOf("n1", ip, &ipnstate.PingResult{LatencySeconds: 0.018, Endpoint: "203.0.113.7:41641"}, nil, nil)
	if direct.Outcome != tailscalePingOK || direct.LatencyMs != 18 || direct.Path != tailscalePathDirect || direct.IP != "100.64.0.2" {
		t.Fatalf("direct = %+v", direct)
	}
	relayed := tailscalePingResultOf("n1", ip, &ipnstate.PingResult{LatencySeconds: 0.064, DERPRegionID: 4, DERPRegionCode: "fra"}, nil, nil)
	if relayed.Path != tailscalePathRelay || relayed.DERPRegion != "fra" {
		t.Fatalf("relayed = %+v", relayed)
	}
	peerRelay := tailscalePingResultOf("n1", ip, &ipnstate.PingResult{LatencySeconds: 0.03, PeerRelay: "198.51.100.4:7777:vni:3"}, nil, nil)
	if peerRelay.Path != tailscalePathPeerRelay {
		t.Fatalf("peer relay = %+v", peerRelay)
	}
	timedOut := tailscalePingResultOf("n1", ip, nil, errors.New("error context deadline exceeded"), context.DeadlineExceeded)
	if timedOut.Outcome != tailscalePingTimeout || timedOut.LatencyMs != 0 || timedOut.Path != "" {
		t.Fatalf("timed out = %+v", timedOut)
	}
	failed := tailscalePingResultOf("n1", ip, nil, errors.New("connection refused"), nil)
	if failed.Outcome != tailscalePingFailed || failed.Path != "" {
		t.Fatalf("failed = %+v", failed)
	}
	late := tailscalePingResultOf("n1", ip, &ipnstate.PingResult{LatencySeconds: 0.02, Endpoint: "203.0.113.7:41641"}, nil, context.DeadlineExceeded)
	if late.Outcome != tailscalePingOK || late.Path != tailscalePathDirect {
		t.Fatalf("a reply as the deadline passed = %+v", late)
	}
	lateFailure := tailscalePingResultOf("n1", ip, &ipnstate.PingResult{Err: "no reply"}, nil, context.DeadlineExceeded)
	if lateFailure.Outcome != tailscalePingTimeout {
		t.Fatalf("no reply by the deadline = %+v", lateFailure)
	}
	refused := tailscalePingResultOf("n1", ip, &ipnstate.PingResult{Err: "no matching peer"}, nil, nil)
	if refused.Outcome != tailscalePingFailed {
		t.Fatalf("refused = %+v", refused)
	}
	if got := tailscalePingAddr([]netip.Addr{netip.MustParseAddr("fd7a:115c:a1e0::2"), ip}); got != ip {
		t.Fatalf("ping address = %v", got)
	}
}

func TestTailscalePingNeedsARunningNode(t *testing.T) {
	resetTailscaleSetup(t)
	node := newGatedTailscale(t, "ping")
	params := TailscalePingParams{Name: "ping", Generation: node.Generation(), PeerID: "n1"}
	if _, err := handleTailscalePing(params); !errors.Is(err, errTailscaleNotRunning) {
		t.Fatalf("ping through a stopped node = %v", err)
	}
	if node.Started() {
		t.Fatal("a ping started the node")
	}
	tailscalePinging.Store(tailscaleGroupKey(node), struct{}{})
	if _, err := handleTailscalePing(params); !errors.Is(err, errTailscalePingBusy) {
		t.Fatalf("a second ping = %v", err)
	}
	tailscalePinging.Delete(tailscaleGroupKey(node))
	if _, err := handleTailscaleSuggestExitNode(TailscaleNodeParams{Name: "ping", Generation: node.Generation()}); !errors.Is(err, errTailscaleNotRunning) {
		t.Fatalf("suggest through a stopped node = %v", err)
	}
}

func TestTailscaleSuggestion(t *testing.T) {
	outcome := func(id tailcfg.StableNodeID, name string, location tailcfg.LocationView, err error) *TailscaleExitSuggestion {
		t.Helper()
		got, failed := tailscaleSuggestionOf(id, name, location, err)
		if failed != nil {
			t.Fatalf("suggestion failed: %v", failed)
		}
		return got
	}
	ok := outcome("exit-sg", "nas-sg.example.ts.net.", tailcfg.LocationView{}, nil)
	if ok.Outcome != "ok" || ok.PeerID != "exit-sg" || ok.Name != "nas-sg.example.ts.net" {
		t.Fatalf("ok = %+v", ok)
	}
	if got := outcome("", "", tailcfg.LocationView{}, nil); got.Outcome != "none" {
		t.Fatalf("no candidate = %+v", got)
	}
	if got := outcome("", "", tailcfg.LocationView{}, errors.New("error 500: no preferred DERP, try again later")); got.Outcome != "not-ready" {
		t.Fatalf("not ready = %+v", got)
	}
	if got := outcome("", "", tailcfg.LocationView{}, errors.New("error 500: feature not included in this build")); got.Outcome != "unsupported" {
		t.Fatalf("unsupported = %+v", got)
	}
	if got, err := tailscaleSuggestionOf("", "", tailcfg.LocationView{}, context.DeadlineExceeded); got != nil || err == nil {
		t.Fatalf("a failed read = %+v, %v; want the error", got, err)
	}
	located := outcome("exit-sg", "nas-sg", (&tailcfg.Location{Country: "Singapore", City: "Singapore"}).View(), nil)
	if located.Country != "Singapore" || located.City != "Singapore" {
		t.Fatalf("located = %+v", located)
	}
}

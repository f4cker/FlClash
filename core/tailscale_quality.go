//go:build with_gvisor && !no_tailscale

package core

import (
	"cmp"
	"context"
	"errors"
	"net/netip"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/tailscale/health"
	"github.com/metacubex/tailscale/ipn"
	"github.com/metacubex/tailscale/ipn/ipnstate"
	"github.com/metacubex/tailscale/tailcfg"
)

func init() {
	outbound.TailscaleHealthHook = onTailscaleHealth
}

// How a peer's traffic is carried now. Only a peer with recent traffic has
// one: its preferred relay region alone says nothing about the path.
const (
	tailscalePathDirect    = "direct"
	tailscalePathRelay     = "relay"
	tailscalePathPeerRelay = "peer-relay"
)

func tailscalePathOf(peer *ipnstate.PeerStatus) string {
	switch {
	case !peer.Active:
		return ""
	case peer.CurAddr != "":
		return tailscalePathDirect
	case peer.PeerRelay != "":
		return tailscalePathPeerRelay
	case peer.Relay != "":
		return tailscalePathRelay
	}
	return ""
}

func optionalTime(at time.Time) *time.Time {
	if at.IsZero() {
		return nil
	}
	return &at
}

// The warnings the panel shows elsewhere or that do not apply to an embedded
// node: the login card, the app's own start and stop, and client updates.
var tailscaleHiddenWarnings = map[health.WarnableCode]bool{
	"warming-up":                true,
	"login-state":               true,
	"wantrunning-false":         true,
	"update-available":          true,
	"security-update-available": true,
	"is-using-unstable-version": true,
	"test-warnable":             true,
}

type TailscaleHealthWarning struct {
	Code                string     `json:"code"`
	Severity            string     `json:"severity"`
	Title               string     `json:"title"`
	Text                string     `json:"text"`
	ImpactsConnectivity bool       `json:"impacts-connectivity"`
	BrokenSince         *time.Time `json:"broken-since,omitempty"`
}

var tailscaleHealthURL = regexp.MustCompile(`(?i)\b[a-z][a-z0-9+.-]*://\S+`)

// Drops every sentence that carries a link: the panel shows no links.
func tailscaleHealthText(text string) string {
	for {
		loc := tailscaleHealthURL.FindStringIndex(text)
		if loc == nil {
			break
		}
		start := 0
		if i := strings.LastIndexAny(text[:loc[0]], ".!?"); i >= 0 {
			start = i + 1
		}
		end := len(text)
		if i := strings.IndexAny(text[loc[1]:], ".!?"); i >= 0 {
			end = loc[1] + i + 1
		}
		if strings.ContainsAny(text[loc[1]-1:loc[1]], ".!?") {
			end = loc[1]
		}
		text = text[:start] + text[end:]
	}
	return strings.Join(strings.Fields(text), " ")
}

func tailscaleSeverityRank(severity health.Severity) int {
	switch severity {
	case health.SeverityHigh:
		return 0
	case health.SeverityMedium:
		return 1
	}
	return 2
}

// The warnings to show, most severe first. One that depends on another
// warning in the same state waits for it, as Tailscale's own clients do.
func tailscaleHealthWarnings(state *health.State) []TailscaleHealthWarning {
	warnings := []TailscaleHealthWarning{}
	if state == nil {
		return warnings
	}
	type entry struct {
		rank    int
		warning TailscaleHealthWarning
	}
	var entries []entry
	for code, warning := range state.Warnings {
		if tailscaleHiddenWarnings[code] {
			continue
		}
		if slices.ContainsFunc(warning.DependsOn, func(dependency health.WarnableCode) bool {
			_, unhealthy := state.Warnings[dependency]
			return unhealthy
		}) {
			continue
		}
		entries = append(entries, entry{
			rank: tailscaleSeverityRank(warning.Severity),
			warning: TailscaleHealthWarning{
				Code:                string(code),
				Severity:            string(warning.Severity),
				Title:               tailscaleHealthText(warning.Title),
				Text:                tailscaleHealthText(warning.Text),
				ImpactsConnectivity: warning.ImpactsConnectivity,
				BrokenSince:         warning.BrokenSince,
			},
		})
	}
	slices.SortFunc(entries, func(a, b entry) int {
		return cmp.Or(cmp.Compare(a.rank, b.rank), strings.Compare(a.warning.Code, b.warning.Code))
	})
	for _, entry := range entries {
		warnings = append(warnings, entry.warning)
	}
	return warnings
}

var (
	tailscaleHealthMu     sync.Mutex
	tailscaleHealthLogged = map[*outbound.Tailscale]map[string]string{}
)

func onTailscaleHealth(t *outbound.Tailscale, state *health.State) {
	if strings.Contains(t.Name(), validationNameSuffix) {
		return
	}
	current := map[string]string{}
	warnings := tailscaleHealthWarnings(state)
	for _, warning := range warnings {
		current[warning.Code] = warning.Severity + "\x00" + warning.Text
	}
	tailscaleHealthMu.Lock()
	previous := tailscaleHealthLogged[t]
	// Some closes never pass forgetTailscaleHealth, the GC of a reloaded
	// instance among them; every report sweeps those out.
	for logged := range tailscaleHealthLogged {
		if logged.Closed() {
			delete(tailscaleHealthLogged, logged)
		}
	}
	if !t.Closed() {
		tailscaleHealthLogged[t] = current
	}
	tailscaleHealthMu.Unlock()
	for _, warning := range warnings {
		if previous[warning.Code] == current[warning.Code] {
			continue
		}
		log.Warnln("[Tailscale](%s) health %s (%s): %s", t.Name(), warning.Code, warning.Severity,
			cmp.Or(warning.Text, warning.Title))
	}
	for code := range previous {
		if _, ok := current[code]; !ok {
			log.Infoln("[Tailscale](%s) health %s: ok", t.Name(), code)
		}
	}
}

func forgetTailscaleHealth(t *outbound.Tailscale) {
	tailscaleHealthMu.Lock()
	delete(tailscaleHealthLogged, t)
	tailscaleHealthMu.Unlock()
}

// What auto picked: the peer its prefs resolved to, none while it looks.
type TailscaleAutoExit struct {
	Expression string `json:"expression"`
	// The peer in use, empty while no node qualifies or none was picked yet.
	PeerID   string `json:"peer-id,omitempty"`
	HostName string `json:"host-name,omitempty"`
	DNSName  string `json:"dns-name,omitempty"`
	Online   bool   `json:"online"`
}

// auto:any stands in the prefs until a node is picked.
const tailscaleUnresolvedExit = tailcfg.StableNodeID("auto:any")

func tailscaleAutoExitOf(prefs *ipn.Prefs, st *ipnstate.Status) *TailscaleAutoExit {
	if prefs == nil || !prefs.AutoExitNode.IsSet() {
		return nil
	}
	auto := &TailscaleAutoExit{Expression: string(prefs.AutoExitNode)}
	if prefs.ExitNodeID.IsZero() || prefs.ExitNodeID == tailscaleUnresolvedExit || st == nil {
		return auto
	}
	for _, peer := range st.Peer {
		if peer != nil && peer.ID == prefs.ExitNodeID {
			auto.PeerID, auto.HostName, auto.DNSName, auto.Online = string(peer.ID), peer.HostName, peer.DNSName, peer.Online
			break
		}
	}
	return auto
}

const (
	tailscalePingOK       = "ok"
	tailscalePingTimeout  = "timeout"
	tailscalePingFailed   = "failed"
	tailscalePingDeadline = 10 * time.Second
)

// One disco ping: the round trip to the device over the path it uses now.
type TailscalePingResult struct {
	PeerID    string  `json:"peer-id"`
	IP        string  `json:"ip"`
	Outcome   string  `json:"outcome"`
	LatencyMs float64 `json:"latency-ms,omitempty"`
	// The path the answer came back on; empty unless the ping said so.
	Path       string    `json:"path,omitempty"`
	Endpoint   string    `json:"endpoint,omitempty"`
	DERPRegion string    `json:"derp-region,omitempty"`
	At         time.Time `json:"at"`
}

var (
	errTailscalePingBusy = &MethodError{
		Code:    "tailscale_ping_busy",
		Message: "a latency test of this node is running",
	}
	errTailscaleNotRunning = &MethodError{
		Code:    "tailscale_not_running",
		Message: "tailscale node is not connected",
	}
	errTailscalePeerNotFound = &MethodError{
		Code:    "tailscale_peer_not_found",
		Message: "the device is not in the node's network map",
	}
	errTailscalePeerOffline = &MethodError{
		Code:    "tailscale_peer_offline",
		Message: "the device is offline",
	}
)

var tailscalePinging sync.Map

// Only the user asks for one, a device at a time per node.
func handleTailscalePing(params TailscalePingParams) (*TailscalePingResult, error) {
	t, err := boundTailscale(params.Name, params.ManagedID, params.Generation)
	if err != nil {
		return nil, err
	}
	key := tailscaleGroupKey(t)
	if _, busy := tailscalePinging.LoadOrStore(key, struct{}{}); busy {
		return nil, errTailscalePingBusy
	}
	defer tailscalePinging.Delete(key)
	if !t.Started() || t.BackendState() != ipn.Running.String() {
		return nil, errTailscaleNotRunning
	}
	lc, err := t.LocalClient()
	if err != nil {
		return nil, errTailscaleNotRunning
	}
	ctx, cancel := context.WithTimeout(context.Background(), tailscalePingDeadline)
	defer cancel()
	st, err := lc.Status(ctx)
	if err != nil {
		return nil, err
	}
	var peer *ipnstate.PeerStatus
	for _, candidate := range st.Peer {
		if candidate != nil && string(candidate.ID) == params.PeerID {
			peer = candidate
			break
		}
	}
	if peer == nil || len(peer.TailscaleIPs) == 0 {
		return nil, errTailscalePeerNotFound
	}
	if !peer.Online {
		return nil, errTailscalePeerOffline
	}
	ip := tailscalePingAddr(peer.TailscaleIPs)
	result, err := lc.Ping(ctx, ip, tailcfg.PingDisco)
	return tailscalePingResultOf(params.PeerID, ip, result, err, ctx.Err()), nil
}

func tailscalePingAddr(addrs []netip.Addr) netip.Addr {
	for _, addr := range addrs {
		if addr.Is4() {
			return addr
		}
	}
	return addrs[0]
}

// A reply that came is taken even when the deadline passed right after.
func tailscalePingResultOf(peerID string, ip netip.Addr, result *ipnstate.PingResult, err, ctxErr error) *TailscalePingResult {
	out := &TailscalePingResult{PeerID: peerID, IP: ip.String(), Outcome: tailscalePingFailed, At: time.Now()}
	switch {
	case err == nil && result != nil && result.Err == "":
	case errors.Is(ctxErr, context.DeadlineExceeded), errors.Is(err, context.DeadlineExceeded):
		out.Outcome = tailscalePingTimeout
		return out
	case err != nil || result == nil:
		return out
	case result.Err != "":
		if strings.Contains(strings.ToLower(result.Err), "timeout") || strings.Contains(strings.ToLower(result.Err), "timed out") {
			out.Outcome = tailscalePingTimeout
		}
		return out
	}
	out.Outcome = tailscalePingOK
	out.LatencyMs = result.LatencySeconds * 1000
	switch {
	case result.Endpoint != "":
		out.Path, out.Endpoint = tailscalePathDirect, result.Endpoint
	case result.PeerRelay != "":
		out.Path = tailscalePathPeerRelay
	case result.DERPRegionID != 0:
		out.Path, out.DERPRegion = tailscalePathRelay, result.DERPRegionCode
	}
	return out
}

// What auto would pick now, asked only when the user opens the choice.
type TailscaleExitSuggestion struct {
	// ok, none (no device qualifies), not-ready (no network map or relay
	// measurement yet) or unsupported.
	Outcome string `json:"outcome"`
	PeerID  string `json:"peer-id,omitempty"`
	Name    string `json:"name,omitempty"`
	Country string `json:"country,omitempty"`
	City    string `json:"city,omitempty"`
}

func handleTailscaleSuggestExitNode(params TailscaleNodeParams) (*TailscaleExitSuggestion, error) {
	t, err := boundTailscale(params.Name, params.ManagedID, params.Generation)
	if err != nil {
		return nil, err
	}
	if !t.Started() || t.BackendState() != ipn.Running.String() {
		return nil, errTailscaleNotRunning
	}
	lc, err := t.LocalClient()
	if err != nil {
		return nil, errTailscaleNotRunning
	}
	ctx, cancel := context.WithTimeout(context.Background(), tailscaleActionTimeout)
	defer cancel()
	response, err := lc.SuggestExitNode(ctx)
	return tailscaleSuggestionOf(response.ID, response.Name, response.Location, err)
}

// A failed read stays an error: it does not mean no device qualifies.
func tailscaleSuggestionOf(id tailcfg.StableNodeID, name string, location tailcfg.LocationView, err error) (*TailscaleExitSuggestion, error) {
	if err != nil {
		message := strings.ToLower(err.Error())
		switch {
		case strings.Contains(message, "try again later"):
			return &TailscaleExitSuggestion{Outcome: "not-ready"}, nil
		case strings.Contains(message, "not included in this build"), strings.Contains(message, "not implemented"):
			return &TailscaleExitSuggestion{Outcome: "unsupported"}, nil
		}
		return nil, err
	}
	if id.IsZero() {
		return &TailscaleExitSuggestion{Outcome: "none"}, nil
	}
	suggestion := &TailscaleExitSuggestion{Outcome: "ok", PeerID: string(id), Name: strings.TrimSuffix(name, ".")}
	if location.Valid() {
		suggestion.Country, suggestion.City = location.Country(), location.City()
	}
	return suggestion, nil
}

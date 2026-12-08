package core

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

const rulesProfile = `proxies:
  - {name: a, type: ss, server: a.example.test, port: 1, cipher: aes-128-gcm, password: p}
  - {name: b, type: ss, server: b.example.test, port: 2, cipher: aes-128-gcm, password: p}
proxy-groups:
  - {name: Proxy, type: select, proxies: [a, b, DIRECT]}
sub-rules:
  inner:
    - DOMAIN-SUFFIX,inner.example.test,a
    - RULE-SET,base-set,b
    - MATCH,DIRECT
rules:
  # the profile's own
  - RULE-SET,base-set,Proxy
  - SUB-RULE,(DOMAIN-KEYWORD,sub),inner
  - AND,((DOMAIN-SUFFIX,and.example.test),(NETWORK,tcp)),a
  - OR,((DOMAIN,or1.example.test),(DOMAIN,or2.example.test)),b
  - NOT,((DOMAIN-SUFFIX,example.test)),DIRECT
  - MATCH,Proxy
`

type rulesWorld struct {
	home    string
	base    string
	sets    map[string]string
	mounts  *MountSetup
	profile string
}

func newRulesWorld(t *testing.T, profile string, mounted bool) *rulesWorld {
	t.Helper()
	home := withMountHome(t)
	withCurrentConfig(t, nil)
	keepTunnel(t)
	isInit.Store(true)
	t.Cleanup(func() {
		waitRuleSetLoads(t)
		isInit.Store(false)
		installMountGate(nil, nil)
		setMountState(nil, false, false)
		runningRules = nil
	})
	w := &rulesWorld{home: home, sets: map[string]string{}, profile: profile}
	w.base = filepath.Join(home, "profile.yaml")
	if err := os.WriteFile(w.base, []byte(profile), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"base-set", "added-set", "other-set"} {
		path := filepath.Join(home, name+".txt")
		content := fmt.Sprintf("+.%s.example.test\n", name)
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		w.sets[name] = path
	}
	if mounted {
		w.mounts = &MountSetup{Target: 1, Revision: "r1"}
		for m := 0; m < 2; m++ {
			var src strings.Builder
			src.WriteString("proxies:\n")
			for i := 0; i < 20; i++ {
				fmt.Fprintf(&src, "  - {name: 'm%d-%02d', type: trojan, server: m%d.example.test, port: 443, password: p}\n", m, i, m)
			}
			path := filepath.Join(home, fmt.Sprintf("mount%d.yaml", m))
			if err := os.WriteFile(path, []byte(src.String()), 0o600); err != nil {
				t.Fatal(err)
			}
			w.mounts.Sources = append(w.mounts.Sources, MountSource{ID: int64(10 + m), Label: fmt.Sprintf("S%d", m), Path: path})
		}
	}
	return w
}

// The overlay as the host writes it: settings, rule sets and the added rules.
func (w *rulesWorld) overlay(sets []string, rules ...string) string {
	var b strings.Builder
	b.WriteString("mixed-port: 0\nmode: rule\ngeo-auto-update: false\nrule-providers:\n")
	for _, name := range sets {
		fmt.Fprintf(&b, "  %s:\n    type: file\n    behavior: domain\n    format: text\n    path: %s\n", name, w.sets[name])
	}
	if len(sets) == 0 {
		b.Reset()
		b.WriteString("mixed-port: 0\nmode: rule\ngeo-auto-update: false\nrule-providers: {}\n")
	}
	b.WriteString("rules:")
	if len(rules) == 0 {
		b.WriteString(" []\n")
	} else {
		b.WriteString("\n")
	}
	for _, rule := range rules {
		fmt.Fprintf(&b, "  - %s\n", rule)
	}
	b.WriteString("dns: {enable: false}\n")
	return b.String()
}

func (w *rulesWorld) params(overlay string) *SetupParams {
	return &SetupParams{
		mitmManaged: true,
		Base:        &SetupBase{Path: w.base, Overlay: overlay},
		Mounts:      w.mounts,
		SelectedMap: map[string]string{},
	}
}

func (w *rulesWorld) apply(t *testing.T, overlay string) bool {
	t.Helper()
	params := w.params(overlay)
	if err := applyConfig(params); err != nil {
		t.Fatalf("apply: %v", err)
	}
	return params.rulesOnly
}

// waitRuleSetLoads waits out a rule set the patch left loading.
func waitRuleSetLoads(t *testing.T) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	stack := make([]byte, 1<<20)
	for {
		n := runtime.Stack(stack, true)
		if n == len(stack) {
			stack = make([]byte, 2*len(stack))
			continue
		}
		if !bytes.Contains(stack[:n], []byte("core.loadRuleProviders.func")) {
			waitProviderLoads(t)
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("rule sets still loading after 10s")
		}
		time.Sleep(5 * time.Millisecond)
	}
}

type runningRulesView struct {
	rules     []RuleView
	providers []string
	subRules  map[string][]string
	file      []byte
}

func (w *rulesWorld) running(t *testing.T) runningRulesView {
	t.Helper()
	waitRuleSetLoads(t)
	list, err := handleListRules(RuleListParams{})
	if err != nil {
		t.Fatal(err)
	}
	view := runningRulesView{rules: list.Rules, subRules: map[string][]string{}}
	state := tunnel.RulesSnapshot()
	for name := range state.RuleProviders {
		view.providers = append(view.providers, name)
	}
	for name, rules := range state.SubRules {
		for _, rule := range rules {
			view.subRules[name] = append(view.subRules[name], ruleText(rule)+","+rule.Adapter())
		}
	}
	if view.file, err = os.ReadFile(runningConfigPath()); err != nil {
		t.Fatal(err)
	}
	// Each full apply copies the mounted nodes under a fresh name.
	view.file = mountCopy.ReplaceAll(view.file, []byte("source-N.yaml"))
	return view
}

var mountCopy = regexp.MustCompile(`source-[0-9]+\.yaml`)

func routes(t *testing.T, hosts []string) []string {
	t.Helper()
	var out []string
	for _, host := range hosts {
		proxy, index := realRoute(t, host)
		out = append(out, fmt.Sprintf("%s->%s#%d", host, proxy, index))
	}
	return out
}

var routedHosts = []string{
	"x.base-set.example.test", "x.added-set.example.test", "x.other-set.example.test",
	"sub.inner.example.test", "sub.base-set.example.test", "sub.elsewhere.test",
	"x.and.example.test", "or1.example.test", "or2.example.test",
	"new.example.test", "plain.example.test", "elsewhere.test",
}

func sortedStrings(values []string) []string {
	out := append([]string(nil), values...)
	for i := range out {
		for j := i + 1; j < len(out); j++ {
			if out[j] < out[i] {
				out[i], out[j] = out[j], out[i]
			}
		}
	}
	return out
}

// Each step's incremental result is what a full apply of the same setup
// makes: the rules in order, the rule sets, the sub-rules, where each host
// goes, and config.yaml byte for byte.
func TestRulesPatchMatchesAFullApply(t *testing.T) {
	for _, mounted := range []bool{false, true} {
		t.Run(fmt.Sprintf("mounted=%v", mounted), func(t *testing.T) {
			w := newRulesWorld(t, rulesProfile, mounted)
			steps := []struct {
				name    string
				overlay string
			}{
				{"add a rule", w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,REJECT")},
				{"add a rule set", w.overlay([]string{"added-set", "base-set"}, "RULE-SET,added-set,a", "DOMAIN,new.example.test,REJECT")},
				{"add logic and sub-rule", w.overlay([]string{"added-set", "base-set"},
					"RULE-SET,added-set,a", "AND,((DOMAIN-SUFFIX,plain.example.test),(NOT,((NETWORK,udp)))),b",
					"SUB-RULE,(DOMAIN-SUFFIX,elsewhere.test),inner", "DOMAIN,new.example.test,REJECT")},
				{"edit a rule", w.overlay([]string{"added-set", "base-set"},
					"RULE-SET,added-set,a", "DOMAIN,new.example.test,DIRECT")},
				{"redefine a rule set", w.overlay([]string{"added-set", "base-set"},
					"RULE-SET,added-set,b", "DOMAIN,new.example.test,DIRECT")},
				{"remove the rule set", w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,DIRECT")},
				{"remove every rule", w.overlay([]string{"base-set"})},
			}
			if !mounted {
				w.apply(t, w.overlay([]string{"base-set"}))
			} else {
				w.apply(t, w.overlay([]string{"base-set"}))
			}
			for i, step := range steps {
				if strings.Contains(step.name, "redefine") {
					// A redefined set reads another file.
					other := w.sets["other-set"]
					step.overlay = strings.Replace(step.overlay, w.sets["added-set"], other, 1)
				}
				if !w.apply(t, step.overlay) {
					t.Fatalf("step %d %s: full apply, want rules only", i, step.name)
				}
				patched := w.running(t)
				patchedRoutes := routes(t, routedHosts)
				runningRules = nil
				if w.apply(t, step.overlay) {
					t.Fatalf("step %d %s: the full apply took the rules path", i, step.name)
				}
				full := w.running(t)
				fullRoutes := routes(t, routedHosts)
				if !reflect.DeepEqual(patched.rules, full.rules) {
					t.Errorf("step %d %s: rules\npatched %+v\nfull    %+v", i, step.name, patched.rules, full.rules)
				}
				if !reflect.DeepEqual(sortedStrings(patched.providers), sortedStrings(full.providers)) {
					t.Errorf("step %d %s: rule sets %v, full %v", i, step.name, patched.providers, full.providers)
				}
				if !reflect.DeepEqual(patched.subRules, full.subRules) {
					t.Errorf("step %d %s: sub-rules %v, full %v", i, step.name, patched.subRules, full.subRules)
				}
				if !reflect.DeepEqual(patchedRoutes, fullRoutes) {
					t.Errorf("step %d %s: routes\npatched %v\nfull    %v", i, step.name, patchedRoutes, fullRoutes)
				}
				if !bytes.Equal(patched.file, full.file) {
					t.Errorf("step %d %s: config.yaml differs\npatched:\n%s\nfull:\n%s", i, step.name, patched.file, full.file)
				}
			}
		})
	}
}

// A profile past the encoder's slice length writes its rules at the margin;
// the patched file must still read as the full apply writes it.
func TestRulesPatchKeepsALongRuleListAsWritten(t *testing.T) {
	var b strings.Builder
	b.WriteString(rulesProfile[:strings.Index(rulesProfile, "\nrules:\n")+1])
	b.WriteString("rules:\n")
	for i := 0; i < encodeSliceLength+50; i++ {
		fmt.Fprintf(&b, "  - DOMAIN,h%05d.example.test,%s\n", i, []string{"a", "b", "Proxy"}[i%3])
	}
	b.WriteString("  - MATCH,DIRECT\n")
	w := newRulesWorld(t, b.String(), false)
	w.apply(t, w.overlay([]string{"base-set"}, "DOMAIN,first.example.test,a"))
	for _, rules := range [][]string{
		{"DOMAIN,new.example.test,REJECT", "DOMAIN,first.example.test,a"},
		{"DOMAIN,first.example.test,b"},
	} {
		overlay := w.overlay([]string{"base-set"}, rules...)
		if !w.apply(t, overlay) {
			t.Fatal("full apply, want rules only")
		}
		patched := w.running(t)
		runningRules = nil
		w.apply(t, overlay)
		full := w.running(t)
		if !bytes.Equal(patched.file, full.file) {
			t.Fatalf("config.yaml differs for %v", rules)
		}
		if !reflect.DeepEqual(patched.rules, full.rules) {
			t.Fatalf("rules differ for %v", rules)
		}
	}
}

// What the patch leaves alone stays the very same: the proxies, their
// providers, the rule sets it did not touch, and the connections made
// through them; lookups racing the swap see one list or the other.
func TestRulesPatchLeavesTheRestRunning(t *testing.T) {
	w := newRulesWorld(t, rulesProfile, true)
	w.apply(t, w.overlay([]string{"base-set"}))
	waitRuleSetLoads(t)
	proxies, providers := tunnel.Proxies(), tunnel.Providers()
	baseSet := tunnel.RuleProvidersSnapshot()["base-set"]
	epoch, _ := routeStamp()
	applied := currentConfig
	appliedRules := applied.Rules

	var stop atomic.Bool
	var wg sync.WaitGroup
	var lookups atomic.Int64
	for range 4 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for !stop.Load() {
				metadata, err := lookupMetadata(RuleLookupParams{Host: "new.example.test"})
				if err == nil {
					_, _, _ = tunnel.ResolveRouteRule(metadata)
					lookups.Add(1)
				}
				_ = handleGetRules()
			}
		}()
	}
	for i := 0; i < 30; i++ {
		target := []string{"REJECT", "DIRECT", "a"}[i%3]
		if !w.apply(t, w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,"+target, fmt.Sprintf("DOMAIN,n%d.example.test,b", i))) {
			t.Fatalf("patch %d took the full apply", i)
		}
	}
	stop.Store(true)
	wg.Wait()
	if lookups.Load() == 0 {
		t.Fatal("no lookup ran beside the patches")
	}
	if !sameIdentity(tunnel.Proxies(), proxies) || !sameIdentity(tunnel.Providers(), providers) {
		t.Error("the proxies or their providers were rebuilt")
	}
	if currentConfig == applied || !sameIdentity(applied.Rules, appliedRules) {
		t.Error("the applied config was written in place")
	}
	if !sameIdentity(currentConfig.Rules, tunnel.RulesSnapshot().Rules) {
		t.Error("the current config does not hold the running rules")
	}
	if tunnel.RuleProvidersSnapshot()["base-set"] != baseSet {
		t.Error("an unchanged rule set was rebuilt")
	}
	if now, _ := routeStamp(); now <= epoch {
		t.Errorf("epoch %d, want it past %d: the host keys its rule list by it", now, epoch)
	}
	if proxy, index := realRoute(t, "new.example.test"); proxy != "a" || index != 0 {
		t.Errorf("new.example.test -> %s #%d, want a #0", proxy, index)
	}
}

// Anything but rules and rule sets, or anything the patch cannot vouch for,
// goes through the full apply.
func TestRulesPatchFallsBack(t *testing.T) {
	cases := []struct {
		name  string
		setup func(t *testing.T, w *rulesWorld) *SetupParams
		// Whether the full apply refuses it too.
		refused bool
	}{
		{"a setting changed", func(t *testing.T, w *rulesWorld) *SetupParams {
			return w.params(strings.Replace(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,a"), "mode: rule", "mode: global", 1))
		}, false},
		{"the same setup again", func(t *testing.T, w *rulesWorld) *SetupParams {
			return w.params(w.overlay([]string{"base-set"}))
		}, false},
		{"the base file changed", func(t *testing.T, w *rulesWorld) *SetupParams {
			if err := os.WriteFile(w.base, []byte(strings.Replace(w.profile, "MATCH,Proxy", "MATCH,DIRECT", 1)), 0o600); err != nil {
				t.Fatal(err)
			}
			return w.params(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,a"))
		}, false},
		{"the mounts changed", func(t *testing.T, w *rulesWorld) *SetupParams {
			params := w.params(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,a"))
			mounts := *w.mounts
			mounts.Revision = "r2"
			params.Mounts = &mounts
			return params
		}, false},
		{"rules swapped in elsewhere", func(t *testing.T, w *rulesWorld) *SetupParams {
			state := tunnel.RulesSnapshot()
			tunnel.UpdateRules(append([]C.Rule(nil), state.Rules...), state.SubRules, state.RuleProviders)
			return w.params(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,a"))
		}, false},
		{"config.yaml changed", func(t *testing.T, w *rulesWorld) *SetupParams {
			f, err := os.OpenFile(runningConfigPath(), os.O_APPEND|os.O_WRONLY, 0)
			if err != nil {
				t.Fatal(err)
			}
			_, _ = f.WriteString("# edited\n")
			_ = f.Close()
			return w.params(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,a"))
		}, false},
		{"a disabled rule", func(t *testing.T, w *rulesWorld) *SetupParams {
			tunnel.RulesSnapshot().Rules[0].(C.RuleWrapper).SetDisabled(true)
			return w.params(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,a"))
		}, false},
		{"a dropped rule set the profile uses", func(t *testing.T, w *rulesWorld) *SetupParams {
			return w.params(w.overlay(nil, "DOMAIN,new.example.test,a"))
		}, true},
		{"an unknown target", func(t *testing.T, w *rulesWorld) *SetupParams {
			return w.params(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,Nowhere"))
		}, true},
		{"a malformed rule", func(t *testing.T, w *rulesWorld) *SetupParams {
			return w.params(w.overlay([]string{"base-set"}, "AND,((DOMAIN,x),new.example.test,a"))
		}, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			w := newRulesWorld(t, rulesProfile, true)
			w.apply(t, w.overlay([]string{"base-set"}))
			waitRuleSetLoads(t)
			before := tunnel.RulesSnapshot().Rules
			params := tc.setup(t, w)
			err := applyConfig(params)
			if params.rulesOnly {
				t.Fatal("took the rules path")
			}
			if tc.refused != (err != nil) {
				t.Fatalf("apply error %v, refused %v", err, tc.refused)
			}
			if tc.refused && !sameIdentity(tunnel.RulesSnapshot().Rules, before) {
				t.Error("a refused setup changed the running rules")
			}
		})
	}
}

// A rule set DNS or the sniffer holds by instance is not swapped under them.
func TestRulesPatchKeepsRuleSetsHeldElsewhere(t *testing.T) {
	b := &rulesBaseline{
		rest:         mustSplit(t, "dns: {nameserver-policy: {'rule-set:gone': 1.1.1.1}}\nrules: []\n").rest,
		providerDefs: mustSplit(t, "rule-providers: {gone: {type: inline, behavior: domain, payload: [a.test]}}\nrules: []\n").providerDefs,
	}
	if _, _, ok := patchedRuleProviders(b, mustSplit(t, "rule-providers: {}\nrules: []\n")); ok {
		t.Fatal("dropped a rule set DNS names")
	}
	b.rest = mustSplit(t, "dns: {enable: false}\nrules: []\n").rest
	b.providers = nil
	if _, _, ok := patchedRuleProviders(b, mustSplit(t, "rule-providers: {}\nrules: []\n")); !ok {
		t.Fatal("kept a rule set nothing names")
	}
}

func mustSplit(t *testing.T, overlay string) *overlayParts {
	t.Helper()
	parts, ok := splitOverlay(overlay)
	if !ok {
		t.Fatalf("overlay %q not split", overlay)
	}
	return parts
}

// The host hears the setup took the rules path, and only then.
func TestManagedSetupCallTellsARulesOnlyApply(t *testing.T) {
	w := newRulesWorld(t, rulesProfile, false)
	call := func(overlay string) any {
		t.Helper()
		arguments, err := json.Marshal(w.params(overlay))
		if err != nil {
			t.Fatal(err)
		}
		result, err := handleManagedSetupCall(&MethodCall{Method: configSetupMethod, Arguments: arguments})
		if err != nil {
			t.Fatal(err)
		}
		return result
	}
	if result := call(w.overlay([]string{"base-set"})); result != nil {
		t.Fatalf("full apply told %v", result)
	}
	result := call(w.overlay([]string{"base-set"}, "DOMAIN,new.example.test,a"))
	if setup, ok := result.(*SetupResult); !ok || !setup.RulesOnly {
		t.Fatalf("rules-only apply told %#v", result)
	}
}

// A reload reads a rule set's file again even beside a rule edit.
func TestRulesPatchYieldsToAReload(t *testing.T) {
	w := newRulesWorld(t, rulesProfile, false)
	w.apply(t, w.overlay([]string{"added-set", "base-set"}, "RULE-SET,added-set,a"))
	waitRuleSetLoads(t)
	if err := os.WriteFile(w.sets["added-set"], []byte("+.changed.example.test\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !w.apply(t, w.overlay([]string{"added-set", "base-set"}, "RULE-SET,added-set,a", "DOMAIN,new.example.test,b")) {
		t.Fatal("a rule edit took the full apply")
	}
	if proxy, _ := realRoute(t, "x.changed.example.test"); proxy == "a" {
		t.Fatal("the patch read the set again")
	}
	params := w.params(w.overlay([]string{"added-set", "base-set"}, "RULE-SET,added-set,a", "DOMAIN,new.example.test,REJECT"))
	params.Reload = true
	if err := applyConfig(params); err != nil {
		t.Fatal(err)
	}
	if params.rulesOnly {
		t.Fatal("a reload took the rules path")
	}
	waitRuleSetLoads(t)
	if proxy, index := realRoute(t, "x.changed.example.test"); proxy != "a" || index != 0 {
		t.Fatalf("x.changed.example.test -> %s #%d, want the reloaded set's a #0", proxy, index)
	}

	plain, _ := setupKey(w.params(""))
	reload := w.params("")
	reload.Reload = true
	if keyed, _ := setupKey(reload); !bytes.Equal(plain, keyed) {
		t.Fatal("the reload flag is part of the setup key")
	}
	var decoded SetupParams
	if err := json.Unmarshal([]byte(`{"reload":true,"selected-map":{}}`), &decoded); err != nil || !decoded.Reload {
		t.Fatalf("reload decoded %v, %v", decoded.Reload, err)
	}
}

// A set DNS or the sniffer names is redefined or dropped only by a full apply.
func TestRulesPatchFallsBackForSetsDNSAndTheSnifferName(t *testing.T) {
	for _, held := range []struct {
		name    string
		section string
	}{
		{"dns nameserver-policy", "dns: {enable: true, nameserver: [127.0.0.1], nameserver-policy: {'rule-set:added-set': 127.0.0.2}}\n"},
		{"sniffer skip-domain", "dns: {enable: false}\nsniffer: {enable: true, sniff: {HTTP: {ports: [80]}}, skip-domain: ['rule-set:added-set']}\n"},
	} {
		t.Run(held.name, func(t *testing.T) {
			w := newRulesWorld(t, rulesProfile, false)
			overlay := func(sets []string, rules ...string) string {
				return strings.Replace(w.overlay(sets, rules...), "dns: {enable: false}\n", held.section, 1)
			}
			w.apply(t, overlay([]string{"added-set", "base-set"}, "RULE-SET,added-set,a"))
			waitRuleSetLoads(t)
			if !w.apply(t, overlay([]string{"added-set", "base-set"}, "RULE-SET,added-set,a", "DOMAIN,new.example.test,b")) {
				t.Fatal("an edit beside a held set took the full apply")
			}
			kept := tunnel.RuleProvidersSnapshot()["added-set"]

			redefined := strings.Replace(overlay([]string{"added-set", "base-set"}, "RULE-SET,added-set,a"), w.sets["added-set"], w.sets["other-set"], 1)
			if w.apply(t, redefined) {
				t.Fatal("a held set was redefined by the patch")
			}
			waitRuleSetLoads(t)
			if tunnel.RuleProvidersSnapshot()["added-set"] == kept {
				t.Fatal("the full apply kept the old set")
			}
			if proxy, _ := realRoute(t, "x.other-set.example.test"); proxy != "a" {
				t.Fatalf("x.other-set.example.test -> %s, want the redefined set's a", proxy)
			}

			before := tunnel.RulesSnapshot().Rules
			params := w.params(overlay([]string{"base-set"}))
			if err := applyConfig(params); err == nil || params.rulesOnly {
				t.Fatalf("dropping a held set: error %v, rules only %v", err, params.rulesOnly)
			}
			if !sameIdentity(tunnel.RulesSnapshot().Rules, before) {
				t.Fatal("a refused setup changed the running rules")
			}
		})
	}
}

//go:build with_gvisor && !no_tailscale

package core

import (
	"reflect"
	"strings"
	"testing"
)

const rulesTailscaleProfile = `proxies:
  - {name: a, type: ss, server: a.example.test, port: 1, cipher: aes-128-gcm, password: p}
  - {name: ts, type: tailscale}
proxy-groups:
  - {name: Office, type: select, proxies: [ts, DIRECT]}
  - {name: Proxy, type: select, proxies: [a, DIRECT]}
rules:
  - DOMAIN-SUFFIX,office.example.test,Office
  - MATCH,Proxy
`

func profileRoutesNow() ([]string, []string) {
	tailscaleManagedMu.Lock()
	defer tailscaleManagedMu.Unlock()
	var routes, direct []string
	for _, route := range tailscaleManagedProfile {
		routes = append(routes, route.Rule)
	}
	for _, rule := range tailscaleManagedProfileRules {
		direct = append(direct, ruleText(rule)+","+rule.Adapter())
	}
	return routes, direct
}

func runningProfileRules() []string {
	table := runningTailscaleTable()
	if table == nil {
		return nil
	}
	var out []string
	for _, rule := range table.profileRules {
		out = append(out, ruleText(rule)+","+rule.Adapter())
	}
	return out
}

// A rule added or removed toward a Tailscale node, or a group holding one,
// moves the Tailscale routes as a full apply of the same rules would.
func TestRulesPatchFollowsTailscaleRoutes(t *testing.T) {
	w := newRulesWorld(t, rulesTailscaleProfile, false)
	resetTailscaleSetup(t)
	t.Cleanup(func() {
		closeTailscaleUpTo(tailscaleGenerationMark())
		tailscaleManagedMu.Lock()
		tailscaleRunningSlot, tailscaleStagedSlot, tailscaleStaged = nil, nil, false
		tailscaleRunningRun, tailscaleStagedRun = nil, nil
		tailscaleManagedProfile, tailscaleManagedProfileRules = nil, nil
		tailscaleManagedNameClash = map[string]bool{}
		tailscaleManagedMu.Unlock()
		tailscaleRouting = &tailscaleRouter{}
	})
	setup := &TailscaleSetup{ProfileID: 7, Managed: []TailscaleManagedSetup{{ID: "a1", Attached: true}}}
	apply := func(overlay string) bool {
		t.Helper()
		params := w.params(overlay)
		params.Tailscale = setup
		if err := applyConfig(params); err != nil {
			t.Fatalf("apply: %v", err)
		}
		return params.rulesOnly
	}
	apply(w.overlay(nil))
	if routes, _ := profileRoutesNow(); len(routes) != 1 {
		t.Fatalf("profile routes %v, want the profile's own", routes)
	}
	steps := []struct {
		name  string
		rules []string
		want  string
	}{
		{"to a group", []string{"DOMAIN-SUFFIX,corp.example.test,Office"}, "DomainSuffix,corp.example.test,Office"},
		{"to the node", []string{"DOMAIN-SUFFIX,corp.example.test,Office", "IP-CIDR,100.70.0.0/16,ts"}, "IPCIDR,100.70.0.0/16,ts"},
		{"removed", nil, ""},
	}
	for _, step := range steps {
		overlay := w.overlay(nil, step.rules...)
		if !apply(overlay) {
			t.Fatalf("%s: full apply, want rules only", step.name)
		}
		routes, direct := profileRoutesNow()
		running := runningProfileRules()
		if step.want != "" && !strings.Contains(strings.Join(routes, "\n"), step.want) {
			t.Errorf("%s: routes %v miss %s", step.name, routes, step.want)
		}
		if step.want == "" && len(routes) != 1 {
			t.Errorf("%s: routes %v, want the profile's own", step.name, routes)
		}
		runningRules = nil
		if apply(overlay) {
			t.Fatalf("%s: the full apply took the rules path", step.name)
		}
		fullRoutes, fullDirect := profileRoutesNow()
		if !reflect.DeepEqual(routes, fullRoutes) || !reflect.DeepEqual(direct, fullDirect) {
			t.Errorf("%s: patched %v %v, full %v %v", step.name, routes, direct, fullRoutes, fullDirect)
		}
		if fullRunning := runningProfileRules(); !reflect.DeepEqual(running, fullRunning) {
			t.Errorf("%s: running table %v, full %v", step.name, running, fullRunning)
		}
	}
}

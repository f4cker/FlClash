package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	cp "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"
	R "github.com/metacubex/mihomo/rules"
	RB "github.com/metacubex/mihomo/rules/bundle"
	RC "github.com/metacubex/mihomo/rules/common"
	RP "github.com/metacubex/mihomo/rules/provider"
	RW "github.com/metacubex/mihomo/rules/wrapper"
	"github.com/metacubex/mihomo/tunnel"
	"go.yaml.in/yaml/v3"
)

// What the last full apply ran, so a setup differing only in the overlay's
// rules and rule sets swaps those in alone. Guarded by configMu.
type rulesBaseline struct {
	setup        []byte
	basePath     string
	baseDigest   [sha256.Size]byte
	rest         *yaml.Node
	lines        []string
	ruleNodes    []*yaml.Node
	hasProviders bool
	providerDefs map[string]*yaml.Node
	prefix       int
	// What a rule may target: the parse ran before the managed nodes joined.
	targets                      map[string]struct{}
	tailscaleOwn, tailscaleReach map[string]bool
	rules                        []C.Rule
	providers                    map[string]cp.RuleProvider
	subRules                     map[string][]C.Rule
	fileDigest                   [sha256.Size]byte
	layout                       documentLayout
}

var runningRules *rulesBaseline

// Everything but the overlay and the selections the running groups hold. A
// managed setup's MITM settings reach the Core through mitm.update instead.
func setupKey(params *SetupParams) ([]byte, error) {
	key := struct {
		Managed   bool            `json:"managed"`
		Options   CoreOptions     `json:"options"`
		Tailscale *TailscaleSetup `json:"tailscale"`
		Mounts    *MountSetup     `json:"mounts"`
		Mitm      *MitmSetup      `json:"mitm"`
	}{Managed: params.mitmManaged, Options: params.Options, Tailscale: params.Tailscale, Mounts: params.Mounts}
	if !params.mitmManaged {
		key.Mitm = params.Mitm
	}
	return json.Marshal(key)
}

type overlayParts struct {
	rest         *yaml.Node
	lines        []string
	ruleNodes    []*yaml.Node
	providers    *yaml.Node
	providerDefs map[string]*yaml.Node
}

// Merge keys, or rules that are not a list of lines, are left to a full apply.
func splitOverlay(overlay string) (*overlayParts, bool) {
	var document yaml.Node
	if err := yaml.Unmarshal([]byte(overlay), &document); err != nil {
		return nil, false
	}
	root, err := documentMapping(&document)
	if err != nil {
		return nil, false
	}
	parts := &overlayParts{
		rest:         &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"},
		providerDefs: map[string]*yaml.Node{},
	}
	hasRules := false
	for i := 0; i+1 < len(root.Content); i += 2 {
		key, value := root.Content[i], resolveAlias(root.Content[i+1])
		if key.Kind != yaml.ScalarNode || key.ShortTag() == "!!merge" {
			return nil, false
		}
		switch key.Value {
		case "rules":
			hasRules = true
			if isNull(value) {
				continue
			}
			if value.Kind != yaml.SequenceNode {
				return nil, false
			}
			for _, item := range value.Content {
				item = resolveAlias(item)
				var line string
				if item.Kind != yaml.ScalarNode || item.Decode(&line) != nil {
					return nil, false
				}
				parts.lines = append(parts.lines, line)
				parts.ruleNodes = append(parts.ruleNodes, item)
			}
		case "rule-providers":
			parts.providers = value
			if isNull(value) {
				continue
			}
			if value.Kind != yaml.MappingNode {
				return nil, false
			}
			for j := 0; j+1 < len(value.Content); j += 2 {
				name := value.Content[j]
				if name.Kind != yaml.ScalarNode || name.ShortTag() == "!!merge" {
					return nil, false
				}
				if _, taken := parts.providerDefs[name.Value]; taken {
					return nil, false
				}
				parts.providerDefs[name.Value] = resolveAlias(value.Content[j+1])
			}
		default:
			parts.rest.Content = append(parts.rest.Content, key, value)
		}
	}
	return parts, hasRules
}

func nodesEqual(a, b *yaml.Node) bool {
	a, b = resolveAlias(a), resolveAlias(b)
	if a == nil || b == nil {
		return a == b
	}
	if a.Kind != b.Kind || a.ShortTag() != b.ShortTag() || a.Value != b.Value ||
		a.Style != b.Style || len(a.Content) != len(b.Content) {
		return false
	}
	for i := range a.Content {
		if !nodesEqual(a.Content[i], b.Content[i]) {
			return false
		}
	}
	return true
}

func proxyTargets(proxies map[string]C.Proxy) map[string]struct{} {
	targets := make(map[string]struct{}, len(proxies))
	for name := range proxies {
		targets[name] = struct{}{}
	}
	return targets
}

func recordRulesBaseline(params *SetupParams, candidate *setupCandidate, candidateBytes []byte, cfg *config.Config, targets map[string]struct{}) {
	runningRules = nil
	if params.Base == nil || candidate == nil || candidate.baseDigest == nil || cfg == nil {
		return
	}
	if _, ok := candidate.layout["rules"]; !ok {
		return
	}
	setup, err := setupKey(params)
	if err != nil {
		return
	}
	parts, ok := splitOverlay(params.Base.Overlay)
	if !ok {
		return
	}
	prefix := managedPrefix(cfg.Rules)
	if len(cfg.Rules) < prefix+len(parts.lines) || len(cfg.RuleProviders) != len(parts.providerDefs) {
		return
	}
	for name := range parts.providerDefs {
		if _, ok := cfg.RuleProviders[name]; !ok {
			return
		}
	}
	proxies := make(map[string]C.Proxy, len(targets))
	for name := range targets {
		if proxy := cfg.Proxies[name]; proxy != nil {
			proxies[name] = proxy
		}
	}
	own, reach := tailscaleProfileAdapters(proxies)
	runningRules = &rulesBaseline{
		setup:          setup,
		basePath:       params.Base.Path,
		baseDigest:     *candidate.baseDigest,
		rest:           parts.rest,
		lines:          parts.lines,
		ruleNodes:      parts.ruleNodes,
		hasProviders:   parts.providers != nil,
		providerDefs:   parts.providerDefs,
		prefix:         prefix,
		targets:        targets,
		tailscaleOwn:   own,
		tailscaleReach: reach,
		rules:          cfg.Rules,
		providers:      cfg.RuleProviders,
		subRules:       cfg.SubRules,
		fileDigest:     sha256.Sum256(candidateBytes),
		layout:         candidate.layout,
	}
}

func sameIdentity(a, b any) bool {
	va, vb := reflect.ValueOf(a), reflect.ValueOf(b)
	if va.Len() != vb.Len() {
		return false
	}
	return va.Len() == 0 || va.UnsafePointer() == vb.UnsafePointer()
}

// applyRulesPatch parses only the changed rules, loads only new rule sets and
// writes config.yaml as a full apply would; anything else returns false with
// nothing changed.
func applyRulesPatch(params *SetupParams) bool {
	b := runningRules
	// A profile staged afresh per apply has a new path, so never gets here.
	if params.Reload || b == nil || currentConfig == nil || params.Base == nil || params.Base.Path != b.basePath {
		return false
	}
	setup, err := setupKey(params)
	if err != nil || !bytes.Equal(setup, b.setup) {
		return false
	}
	base, err := os.ReadFile(b.basePath)
	if err != nil || sha256.Sum256(base) != b.baseDigest {
		return false
	}
	parts, ok := splitOverlay(params.Base.Overlay)
	if !ok || (parts.providers != nil) != b.hasProviders || !nodesEqual(parts.rest, b.rest) {
		return false
	}
	// Rules swapped in elsewhere, as by the external controller, fall back.
	state := tunnel.RulesSnapshot()
	if !sameIdentity(state.Rules, b.rules) || !sameIdentity(state.RuleProviders, b.providers) ||
		!sameIdentity(state.SubRules, b.subRules) {
		return false
	}
	// The same setup again is a reload asked for, which only a full apply does.
	if slices.Equal(parts.lines, b.lines) && sameDefinitions(parts.providerDefs, b.providerDefs) {
		return false
	}
	providers, added, ok := patchedRuleProviders(b, parts)
	if !ok {
		return false
	}
	rules, err := patchedRules(b, parts.lines, providers)
	if err != nil {
		log.Infoln("[Rules] full apply: %v", err)
		return false
	}
	file, layout, err := patchedConfigFile(b, parts)
	if err == nil {
		err = replaceRunningConfig(file)
	}
	if err != nil {
		log.Infoln("[Rules] full apply: %v", err)
		return false
	}
	tunnel.UpdateRules(rules, b.subRules, providers)
	updated := *currentConfig
	updated.Rules, updated.RuleProviders = rules, providers
	currentConfig = &updated
	refreshTailscaleProfileRoutes(rules[b.prefix:], b.tailscaleOwn, b.tailscaleReach)
	loadRuleProviders(added)
	refreshGuardSuffixes()
	currentRuleTable.observe()
	bumpRouteEpoch()
	b.lines, b.ruleNodes, b.providerDefs = parts.lines, parts.ruleNodes, parts.providerDefs
	b.rules, b.providers = rules, providers
	b.fileDigest, b.layout = sha256.Sum256(file), layout
	return true
}

// An unchanged rule set keeps its loaded instance. One dropped or redefined
// must not be named outside the rules: DNS and the sniffer hold the instance.
func patchedRuleProviders(b *rulesBaseline, parts *overlayParts) (map[string]cp.RuleProvider, []cp.RuleProvider, bool) {
	providers := make(map[string]cp.RuleProvider, len(parts.providerDefs))
	var added []cp.RuleProvider
	var replaced []string
	for name, definition := range parts.providerDefs {
		if previous, ok := b.providerDefs[name]; ok {
			if nodesEqual(previous, definition) {
				providers[name] = b.providers[name]
				continue
			}
			replaced = append(replaced, name)
		}
		var mapping map[string]any
		if err := definition.Decode(&mapping); err != nil || mapping == nil {
			return nil, nil, false
		}
		provider, err := RP.ParseRuleProvider(name, mapping, R.ParseRule, RB.MakeBundleFile)
		if err != nil {
			log.Infoln("[Rules] full apply: rule set %s: %v", name, err)
			return nil, nil, false
		}
		providers[name] = provider
		added = append(added, provider)
	}
	for name := range b.providerDefs {
		if _, ok := parts.providerDefs[name]; !ok {
			replaced = append(replaced, name)
		}
	}
	for _, name := range replaced {
		if mentions(b.rest, name) || subRulesUse(b.subRules, name) {
			return nil, nil, false
		}
	}
	return providers, added, true
}

func sameDefinitions(a, b map[string]*yaml.Node) bool {
	if len(a) != len(b) {
		return false
	}
	for name, definition := range a {
		if !nodesEqual(definition, b[name]) {
			return false
		}
	}
	return true
}

func mentions(node *yaml.Node, name string) bool {
	node = resolveAlias(node)
	if node == nil {
		return false
	}
	if node.Kind == yaml.ScalarNode && strings.Contains(node.Value, name) {
		return true
	}
	return slices.ContainsFunc(node.Content, func(child *yaml.Node) bool { return mentions(child, name) })
}

func subRulesUse(subRules map[string][]C.Rule, name string) bool {
	for _, rules := range subRules {
		for _, rule := range rules {
			if slices.Contains(rule.ProviderNames(), name) {
				return true
			}
		}
	}
	return false
}

// A line still present keeps its parsed rule. A rule disabled through the
// controller would come back enabled from a full apply, so it falls back.
func patchedRules(b *rulesBaseline, lines []string, providers map[string]cp.RuleProvider) ([]C.Rule, error) {
	start := b.prefix + len(b.lines)
	tail := b.rules[start:]
	held := map[string][]C.Rule{}
	for i, line := range b.lines {
		held[line] = append(held[line], b.rules[b.prefix+i])
	}
	rules := make([]C.Rule, 0, b.prefix+len(lines)+len(tail))
	rules = append(rules, b.rules[:b.prefix]...)
	for i, line := range lines {
		if kept := held[line]; len(kept) > 0 {
			rules, held[line] = append(rules, kept[0]), kept[1:]
			continue
		}
		rule, err := parseOverlayRule(i, line, b.targets, b.subRules)
		if err != nil {
			return nil, err
		}
		rules = append(rules, rule)
	}
	rules = append(rules, tail...)
	for i, rule := range rules[b.prefix:] {
		if wrapper, ok := rule.(C.RuleWrapper); ok && wrapper.IsDisabled() {
			return nil, fmt.Errorf("rules[%d] is disabled", i)
		}
		for _, name := range rule.ProviderNames() {
			if _, ok := providers[name]; !ok {
				return nil, fmt.Errorf("rules[%d] error: rule set [%s] not found", i, name)
			}
		}
	}
	return rules, nil
}

// As mihomo's config parse reads a top-level rule.
func parseOverlayRule(index int, line string, targets map[string]struct{}, subRules map[string][]C.Rule) (C.Rule, error) {
	tp, payload, target, params := RC.ParseRulePayload(line, true)
	if target == "" {
		return nil, fmt.Errorf("rules[%d] [%s] error: format invalid", index, line)
	}
	if _, ok := targets[target]; !ok {
		if tp != "SUB-RULE" {
			return nil, fmt.Errorf("rules[%d] [%s] error: proxy [%s] not found", index, line, target)
		} else if _, ok = subRules[target]; !ok {
			return nil, fmt.Errorf("rules[%d] [%s] error: sub-rule [%s] not found", index, line, target)
		}
	}
	parsed, err := R.ParseRule(tp, payload, target, params, subRules)
	if err != nil {
		return nil, fmt.Errorf("rules[%d] [%s] error: %s", index, line, err.Error())
	}
	return RW.NewRuleWrapper(parsed), nil
}

// As the executor loads a config's providers, without holding up the apply.
func loadRuleProviders(providers []cp.RuleProvider) {
	if len(providers) == 0 {
		return
	}
	go func() {
		slots := make(chan struct{}, executor.ProviderLoadLimit)
		for _, provider := range providers {
			slots <- struct{}{}
			go func() {
				defer func() { <-slots }()
				log.Infoln("Start initial provider %s", provider.Name())
				if err := provider.Initial(); err != nil {
					log.Warnln("initial rule provider %s error: %v", provider.Name(), err)
					return
				}
				if executor.DefaultProviderLoadedHook != nil {
					executor.DefaultProviderLoadedHook(provider.Name())
				}
			}()
		}
	}()
}

func patchedConfigFile(b *rulesBaseline, parts *overlayParts) ([]byte, documentLayout, error) {
	buf, err := os.ReadFile(runningConfigPath())
	if err != nil {
		return nil, nil, err
	}
	if sha256.Sum256(buf) != b.fileDigest {
		return nil, nil, fmt.Errorf("config.yaml changed since it was written")
	}
	type replacement struct {
		key  string
		at   [2]int
		with []byte
	}
	var replacements []replacement
	at, ok := b.layout["rules"]
	if !ok || at[0] > at[1] || at[1] > len(buf) {
		return nil, nil, fmt.Errorf("config.yaml has no rules section")
	}
	piece, err := patchedRulesPiece(buf[at[0]:at[1]], b, parts.ruleNodes)
	if err != nil {
		return nil, nil, err
	}
	replacements = append(replacements, replacement{"rules", at, piece})
	if parts.providers != nil {
		at, ok := b.layout["rule-providers"]
		if !ok || at[0] > at[1] || at[1] > len(buf) {
			return nil, nil, fmt.Errorf("config.yaml has no rule-providers section")
		}
		var out bytes.Buffer
		key := &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: "rule-providers"}
		if err := encodeConfigPair(&out, key, inlined(parts.providers)); err != nil {
			return nil, nil, err
		}
		replacements = append(replacements, replacement{"rule-providers", at, out.Bytes()})
	}
	slices.SortFunc(replacements, func(a, b replacement) int { return a.at[0] - b.at[0] })
	file := make([]byte, 0, len(buf)+len(piece))
	last := 0
	for _, r := range replacements {
		if r.at[0] < last {
			return nil, nil, fmt.Errorf("config.yaml sections overlap")
		}
		file = append(append(file, buf[last:r.at[0]]...), r.with...)
		last = r.at[1]
	}
	file = append(file, buf[last:]...)
	moved := func(start int) int {
		shift := 0
		for _, r := range replacements {
			if r.at[1] <= start {
				shift += len(r.with) - (r.at[1] - r.at[0])
			}
		}
		return start + shift
	}
	layout := make(documentLayout, len(b.layout))
	for name, at := range b.layout {
		layout[name] = [2]int{moved(at[0]), moved(at[0]) + at[1] - at[0]}
	}
	for _, r := range replacements {
		start := moved(r.at[0])
		layout[r.key] = [2]int{start, start + len(r.with)}
	}
	return file, layout, nil
}

func inlined(node *yaml.Node) *yaml.Node {
	inlineAliases(&yaml.Node{Kind: yaml.DocumentNode, Content: []*yaml.Node{node}})
	return node
}

// The encoder writes each list item alone, so the profile's lines are kept as
// written once the old overlay's are found ahead of them.
func patchedRulesPiece(old []byte, b *rulesBaseline, nodes []*yaml.Node) ([]byte, error) {
	kept := len(b.rules) - b.prefix - len(b.lines)
	before, after := len(b.lines)+kept, len(nodes)+kept
	header := []byte("rules:\n")
	if before > 0 && after > 0 && (before > encodeSliceLength) == (after > encodeSliceLength) &&
		bytes.HasPrefix(old, header) {
		sliced := before > encodeSliceLength
		previous, err := encodeRuleItems(b.ruleNodes, sliced)
		if err != nil {
			return nil, err
		}
		if bytes.HasPrefix(old[len(header):], previous) {
			next, err := encodeRuleItems(nodes, sliced)
			if err != nil {
				return nil, err
			}
			piece := make([]byte, 0, len(old)+len(next)-len(previous))
			piece = append(append(append(piece, header...), next...), old[len(header)+len(previous):]...)
			return piece, nil
		}
	}
	var document yaml.Node
	if err := yaml.Unmarshal(old, &document); err != nil {
		return nil, err
	}
	root, err := documentMapping(&document)
	if err != nil {
		return nil, err
	}
	var list *yaml.Node
	if len(root.Content) == 2 {
		list = resolveAlias(root.Content[1])
	}
	if list == nil || (list.Kind != yaml.SequenceNode && !isNull(list)) || len(list.Content) != before {
		return nil, fmt.Errorf("config.yaml rules do not match what runs")
	}
	content := make([]*yaml.Node, 0, after)
	for _, node := range nodes {
		content = append(content, inlined(node))
	}
	content = append(content, list.Content[len(b.lines):]...)
	var out bytes.Buffer
	value := &yaml.Node{Kind: yaml.SequenceNode, Tag: "!!seq", Content: content}
	if err := encodeConfigPair(&out, root.Content[0], value); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

// Indented under the key, or at the margin once the list goes out in slices.
func encodeRuleItems(nodes []*yaml.Node, sliced bool) ([]byte, error) {
	if len(nodes) == 0 {
		return nil, nil
	}
	content := make([]*yaml.Node, 0, len(nodes))
	for _, node := range nodes {
		content = append(content, inlined(node))
	}
	list := &yaml.Node{Kind: yaml.SequenceNode, Tag: "!!seq", Content: content}
	var out bytes.Buffer
	if sliced {
		err := encodeYamlPiece(&out, list, nil)
		return out.Bytes(), err
	}
	key := &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: "rules"}
	pair := &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map", Content: []*yaml.Node{key, list}}
	if err := encodeYamlPiece(&out, pair, nil); err != nil {
		return nil, err
	}
	items, found := bytes.CutPrefix(out.Bytes(), []byte("rules:\n"))
	if !found {
		return nil, fmt.Errorf("rules encode as %q", out.Bytes())
	}
	return items, nil
}

func replaceRunningConfig(file []byte) error {
	path := runningConfigPath()
	temporary, err := os.CreateTemp(filepath.Dir(path), ".config-rules-*.yaml")
	if err != nil {
		return err
	}
	_, err = temporary.Write(file)
	err = errors.Join(err, temporary.Close(), os.Chmod(temporary.Name(), 0o644))
	if err == nil {
		err = os.Rename(temporary.Name(), path)
	}
	if err != nil {
		_ = os.Remove(temporary.Name())
		return err
	}
	scheduleReclaimOwnership()
	return nil
}

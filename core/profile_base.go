package core

import (
	"bufio"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/metacubex/mihomo/component/age"
	"github.com/metacubex/mihomo/config"
	"go.yaml.in/yaml/v3"
)

// What makes a profile large stays in the Core; the overlay the host sends
// back replaces every other section.
var profileBaseSections = []string{"proxies", "proxy-groups", "sub-rules"}

var profileBulkSections = append([]string{"rules"}, profileBaseSections...)

func handleGetProfileBase(params PathParams) (*ProfileBase, error) {
	defer scheduleLoadMemoryRelease()
	buf, err := os.ReadFile(params.Path)
	if err != nil {
		return nil, err
	}
	digest := sha256.Sum256(buf)
	raw, err := unmarshalRawConfig(buf)
	if err != nil {
		return nil, err
	}
	base := &ProfileBase{
		Digest:      hex.EncodeToString(digest[:]),
		MatchRules:  []string{},
		Proxies:     len(raw.Proxy),
		ProxyGroups: len(raw.ProxyGroup),
		Rules:       len(raw.Rule),
	}
	for _, rule := range raw.Rule {
		if isMatchRule(rule) {
			base.MatchRules = append(base.MatchRules, rule)
		}
	}
	if base.Config, err = profileSettings(buf); err != nil {
		return nil, err
	}
	return base, nil
}

// The keys the file writes, as written: a key it leaves out must stay out of
// the overlay so mihomo fills its own default, and the host can tell the two
// apart.
func profileSettings(buf []byte) (map[string]any, error) {
	buf, err := age.DecryptBytes(buf)
	if err != nil {
		return nil, fmt.Errorf("decrypt config error: %w", err)
	}
	var document yaml.Node
	if err := yaml.Unmarshal(buf, &document); err != nil {
		return nil, err
	}
	profile, err := documentMapping(&document)
	if err != nil {
		return nil, err
	}
	settings := &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"}
	for i := 0; i+1 < len(profile.Content); i += 2 {
		if name := profile.Content[i]; name.Kind == yaml.ScalarNode && slices.Contains(profileBulkSections, name.Value) {
			continue
		}
		settings.Content = append(settings.Content, profile.Content[i], profile.Content[i+1])
	}
	values := map[string]any{}
	if err := settings.Decode(&values); err != nil {
		return nil, err
	}
	for _, key := range profileBulkSections {
		delete(values, key)
	}
	return stringKeyed(values).(map[string]any), nil
}

// JSON takes only string keys, and YAML allows a mapping keyed by numbers.
func stringKeyed(value any) any {
	switch value := value.(type) {
	case map[string]any:
		for key, item := range value {
			value[key] = stringKeyed(item)
		}
		return value
	case map[any]any:
		converted := make(map[string]any, len(value))
		for key, item := range value {
			converted[fmt.Sprint(key)] = stringKeyed(item)
		}
		return converted
	case []any:
		for i, item := range value {
			value[i] = stringKeyed(item)
		}
	}
	return value
}

func handleGetProfileOutbounds(params PathParams) (*ProfileOutbounds, error) {
	defer scheduleLoadMemoryRelease()
	buf, err := os.ReadFile(params.Path)
	if err != nil {
		return nil, err
	}
	raw, err := unmarshalRawConfig(buf)
	if err != nil {
		return nil, err
	}
	return &ProfileOutbounds{Proxies: outboundsOf(raw.Proxy), ProxyGroups: outboundsOf(raw.ProxyGroup)}, nil
}

func outboundsOf(mappings []map[string]any) []ProfileOutbound {
	outbounds := make([]ProfileOutbound, 0, len(mappings))
	for _, mapping := range mappings {
		name, _ := mapping["name"].(string)
		kind, _ := mapping["type"].(string)
		outbounds = append(outbounds, ProfileOutbound{Name: name, Type: kind})
	}
	return outbounds
}

// The merged config goes to the spill directory, so the host reads it as text
// and never decodes it.
func handleBuildProfile(params *BuildProfileParams) (string, error) {
	defer scheduleLoadMemoryRelease()
	var mounts *MountSetup
	if params.Mounts != nil {
		mounts = preflightMountSetup(params.Mounts)
	}
	var document *yaml.Node
	var err error
	if params.Path == "" {
		document, _, err = mountedConfigDocument([]byte(params.Config), mounts)
	} else {
		document, _, err = mergeProfileBase(&params.SetupBase, false, mounts)
	}
	if err != nil {
		return "", err
	}
	dir, err := makeSpilledResponseDir()
	if err != nil {
		return "", err
	}
	path, err := writeDocumentFile(dir, "*.yaml", document)
	if err != nil {
		return "", err
	}
	scheduleReclaimOwnership()
	return path, nil
}

// Mirrors Rule.parse in Dart, which reads the type from the first field.
func isMatchRule(rule string) bool {
	kind, _, _ := strings.Cut(rule, ",")
	return strings.EqualFold(strings.TrimSpace(kind), "MATCH")
}

func loadConfigWithBase(base *SetupBase, configPath string, mounts *MountSetup) (*config.Config, *MountReport, error) {
	document, report, err := mergeProfileBase(base, true, mounts)
	if err != nil {
		return nil, nil, err
	}
	raw := config.DefaultRawConfig()
	if err := document.Decode(raw); err != nil {
		return nil, nil, err
	}
	cfg, err := config.ParseRawConfig(raw)
	if err != nil {
		return nil, nil, err
	}
	if err := writeConfigDocument(configPath, document); err != nil {
		return nil, nil, err
	}
	return withPlatformLimits(cfg), report, nil
}

// Only the config being applied takes the Tailscale overrides of the setup.
// Mounts go in first, so those overrides see the groups mihomo will build.
func mergeProfileBase(base *SetupBase, withTailscale bool, mounts *MountSetup) (*yaml.Node, *MountReport, error) {
	document, report, _, err := mergeProfileBaseDigest(base, withTailscale, mounts)
	return document, report, err
}

// The digest is of the base file as read, so a later setup can tell it is
// still the one merged.
func mergeProfileBaseDigest(base *SetupBase, withTailscale bool, mounts *MountSetup) (*yaml.Node, *MountReport, [sha256.Size]byte, error) {
	var digest [sha256.Size]byte
	buf, err := os.ReadFile(base.Path)
	if err != nil {
		return nil, nil, digest, err
	}
	digest = sha256.Sum256(buf)
	document, report, err := mergeProfileBytes(buf, base, withTailscale, mounts)
	return document, report, digest, err
}

func mergeProfileBytes(buf []byte, base *SetupBase, withTailscale bool, mounts *MountSetup) (*yaml.Node, *MountReport, error) {
	buf, err := age.DecryptBytes(buf)
	if err != nil {
		return nil, nil, fmt.Errorf("decrypt config error: %w", err)
	}
	retag := bytes.Contains(buf, []byte("short-id"))
	var profileDocument, overlayDocument yaml.Node
	if err := yaml.Unmarshal(buf, &profileDocument); err != nil {
		return nil, nil, err
	}
	if err := yaml.Unmarshal([]byte(base.Overlay), &overlayDocument); err != nil {
		return nil, nil, err
	}
	profile, err := documentMapping(&profileDocument)
	if err != nil {
		return nil, nil, err
	}
	root, err := documentMapping(&overlayDocument)
	if err != nil {
		return nil, nil, err
	}
	for _, key := range profileBaseSections {
		if value := mappingValue(profile, key); value != nil {
			setMappingValue(root, key, value)
		}
	}
	rules, err := appendRules(mappingValue(root, "rules"), mappingValue(profile, "rules"))
	if err != nil {
		return nil, nil, err
	}
	if rules != nil {
		setMappingValue(root, "rules", rules)
	}
	var report *MountReport
	if mounts != nil {
		if report, err = applyMountOverrides(root, mounts); err != nil {
			return nil, nil, err
		}
	}
	if withTailscale {
		applyTailscaleOverrides(root)
	}
	if retag {
		retagShortIDs(root)
	}
	return &yaml.Node{Kind: yaml.DocumentNode, Content: []*yaml.Node{root}}, report, nil
}

func documentMapping(document *yaml.Node) (*yaml.Node, error) {
	node := document
	if node.Kind == yaml.DocumentNode && len(node.Content) > 0 {
		node = resolveAlias(node.Content[0])
	}
	switch {
	case node.Kind == yaml.MappingNode:
		return node, nil
	case node.Kind == 0, node.Kind == yaml.DocumentNode, isNull(node):
		return &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"}, nil
	}
	return nil, fmt.Errorf("line %d: a config must be a mapping", node.Line)
}

// A key the mapping lacks is looked up in its merge keys, as the decoder does.
func mappingValue(mapping *yaml.Node, key string) *yaml.Node {
	var sources []*yaml.Node
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		name, value := mapping.Content[i], mapping.Content[i+1]
		if name.Kind != yaml.ScalarNode {
			continue
		}
		if name.ShortTag() == "!!merge" {
			sources = append(sources, value)
		} else if name.Value == key {
			return value
		}
	}
	for _, source := range sources {
		source = resolveAlias(source)
		candidates := []*yaml.Node{source}
		if source.Kind == yaml.SequenceNode {
			candidates = source.Content
		}
		for _, candidate := range candidates {
			if candidate = resolveAlias(candidate); candidate.Kind == yaml.MappingNode {
				if value := mappingValue(candidate, key); value != nil {
					return value
				}
			}
		}
	}
	return nil
}

func setMappingValue(mapping *yaml.Node, key string, value *yaml.Node) {
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		if name := mapping.Content[i]; name.Kind == yaml.ScalarNode && name.Value == key {
			mapping.Content[i+1] = value
			return
		}
	}
	mapping.Content = append(
		mapping.Content,
		&yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: key},
		value,
	)
}

// The overlay's rules are the ones the host adds in front of the profile's.
func appendRules(added, profile *yaml.Node) (*yaml.Node, error) {
	if profile == nil {
		return nil, nil
	}
	added, profile = resolveAlias(added), resolveAlias(profile)
	if added == nil || isNull(added) || (added.Kind == yaml.SequenceNode && len(added.Content) == 0) {
		return profile, nil
	}
	if isNull(profile) {
		return added, nil
	}
	if added.Kind != yaml.SequenceNode || profile.Kind != yaml.SequenceNode {
		return nil, fmt.Errorf("line %d: rules must be a list", profile.Line)
	}
	content := make([]*yaml.Node, 0, len(added.Content)+len(profile.Content))
	content = append(append(content, added.Content...), profile.Content...)
	return &yaml.Node{Kind: yaml.SequenceNode, Tag: "!!seq", Content: content}, nil
}

func resolveAlias(node *yaml.Node) *yaml.Node {
	for node != nil && node.Kind == yaml.AliasNode && node.Alias != nil {
		node = node.Alias
	}
	return node
}

func isNull(node *yaml.Node) bool {
	return node.Kind == yaml.ScalarNode && node.ShortTag() == "!!null"
}

// config.yaml is read again without this process: by the Android service
// starting on its own and by mihomo's own reload through the controller.
func writeConfigDocument(path string, document *yaml.Node) error {
	temporary, err := writeDocumentFile(filepath.Dir(path), ".config-*.yaml", document)
	if err != nil {
		return err
	}
	if err := os.Rename(temporary, path); err != nil {
		_ = os.Remove(temporary)
		return err
	}
	scheduleReclaimOwnership()
	return nil
}

func writeDocumentFile(dir, pattern string, document *yaml.Node) (string, error) {
	path, _, err := writeDocumentFileLayout(dir, pattern, document)
	return path, err
}

// Where each top-level key's piece sits in a written config, end exclusive.
type documentLayout map[string][2]int

func writeDocumentFileLayout(dir, pattern string, document *yaml.Node) (string, documentLayout, error) {
	inlineAliases(document)
	file, err := os.CreateTemp(dir, pattern)
	if err != nil {
		return "", nil, err
	}
	writer := bufio.NewWriterSize(file, 1<<20)
	layout := documentLayout{}
	err = errors.Join(
		encodeConfigMappingLayout(writer, document.Content[0], layout),
		writer.Flush(),
		file.Close(),
		os.Chmod(file.Name(), 0o644),
	)
	if err != nil {
		_ = os.Remove(file.Name())
		return "", nil, err
	}
	return file.Name(), layout, nil
}

type countingWriter struct {
	w io.Writer
	n int
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += n
	return n, err
}

// One Encode call keeps every event it emitted until it returns, several times
// the size of a large profile, so a long top-level list goes out in slices.
const encodeSliceLength = 4096

// The mapping is drained as it is written, so the parse that follows does not
// share the heap with the whole tree.
func encodeConfigMapping(w io.Writer, mapping *yaml.Node) error {
	return encodeConfigMappingLayout(w, mapping, nil)
}

func encodeConfigMappingLayout(w io.Writer, mapping *yaml.Node, layout documentLayout) error {
	counter := &countingWriter{w: w}
	for i := 0; i+1 < len(mapping.Content); i += 2 {
		key, value := mapping.Content[i], mapping.Content[i+1]
		mapping.Content[i+1] = nil
		start := counter.n
		if err := encodeConfigPair(counter, key, value); err != nil {
			return err
		}
		if _, seen := layout[key.Value]; layout != nil && key.Kind == yaml.ScalarNode && !seen {
			layout[key.Value] = [2]int{start, counter.n}
		}
	}
	return nil
}

func encodeConfigPair(w io.Writer, key, value *yaml.Node) error {
	if value.Kind != yaml.SequenceNode || len(value.Content) <= encodeSliceLength {
		pair := &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map", Content: []*yaml.Node{key, value}}
		return encodeYamlPiece(w, pair, nil)
	}
	if err := encodeYamlPiece(w, key, []byte(":\n")); err != nil {
		return err
	}
	for start := 0; start < len(value.Content); start += encodeSliceLength {
		items := value.Content[start:min(start+encodeSliceLength, len(value.Content))]
		slice := &yaml.Node{Kind: yaml.SequenceNode, Tag: "!!seq", Content: items}
		if err := encodeYamlPiece(w, slice, nil); err != nil {
			return err
		}
		clear(items)
	}
	return nil
}

// Each piece is a document of its own; an end marker left between two of them
// would end config.yaml there.
func encodeYamlPiece(w io.Writer, node *yaml.Node, suffix []byte) error {
	var buffer bytes.Buffer
	encoder := yaml.NewEncoder(&buffer)
	encoder.SetIndent(2)
	if err := errors.Join(encoder.Encode(node), encoder.Close()); err != nil {
		return err
	}
	piece := bytes.TrimSuffix(buffer.Bytes(), []byte("...\n"))
	if suffix != nil {
		piece = append(bytes.TrimSuffix(piece, []byte("\n")), suffix...)
	}
	_, err := w.Write(piece)
	return err
}

// An anchor may sit in a section the overlay replaced, so every alias is
// written out in full, as the host's own encoder always did.
func inlineAliases(root *yaml.Node) {
	visited := map[*yaml.Node]struct{}{}
	var walk func(node *yaml.Node)
	walk = func(node *yaml.Node) {
		if _, seen := visited[node]; seen {
			return
		}
		if node.Kind == yaml.ScalarNode && node.ShortTag() == "!!merge" && node.Value == "<<" {
			// Dart rejects explicit !!merge tags; a plain << keeps Go's merge semantics.
			node.Tag = ""
			node.Style = 0
		}
		if node.Anchor != "" {
			visited[node] = struct{}{}
			node.Anchor = ""
		}
		for i, child := range node.Content {
			child = resolveAlias(child)
			node.Content[i] = child
			walk(child)
		}
	}
	walk(root)
}

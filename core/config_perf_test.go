package core

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/geodata"
	"github.com/metacubex/mihomo/component/geodata/router"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"go.yaml.in/yaml/v3"
	"google.golang.org/protobuf/proto"
)

type perfLoad struct {
	base    *SetupBase
	mounts  *MountSetup
	profile string
}

const perfRegions = 10

// A subscription the size users report: about 30k rules, 300 nodes, 30
// groups, file rule sets and Geo rules over synthetic Geo data, and five
// mounted subscriptions of 300 nodes plus two that failed to update.
func writePerfLoad(t testing.TB, home string, mounted bool) perfLoad {
	t.Helper()
	writePerfGeoData(t)
	var b strings.Builder
	b.WriteString("proxies:\n")
	for i := 0; i < 300; i++ {
		fmt.Fprintf(&b, "  - {name: 'R%02d base %03d', type: ss, server: n%03d.example.test, port: %d, cipher: aes-128-gcm, password: p%03d}\n", i%perfRegions, i, i, 10000+i, i)
	}
	b.WriteString("proxy-groups:\n")
	b.WriteString("  - {name: Proxy, type: select, proxies: [Auto, Fallback")
	for r := 0; r < perfRegions; r++ {
		fmt.Fprintf(&b, ", Region%02d", r)
	}
	b.WriteString(", DIRECT]}\n")
	b.WriteString("  - {name: Auto, type: url-test, include-all: true, url: 'http://127.0.0.1:9/generate_204', interval: 3600, lazy: true}\n")
	b.WriteString("  - {name: Fallback, type: fallback, include-all: true, url: 'http://127.0.0.1:9/generate_204', interval: 3600, lazy: true}\n")
	for r := 0; r < perfRegions; r++ {
		fmt.Fprintf(&b, "  - {name: Region%02d, type: url-test, include-all: true, filter: 'R%02d', url: 'http://127.0.0.1:9/generate_204', interval: 3600, lazy: true}\n", r, r)
	}
	for s := 0; s < 17; s++ {
		fmt.Fprintf(&b, "  - {name: Service%02d, type: select, proxies: [Proxy, Auto, Region%02d, DIRECT, REJECT]}\n", s, s%perfRegions)
	}
	var providers strings.Builder
	providers.WriteString("rule-providers:\n")
	for p := 0; p < 10; p++ {
		var set strings.Builder
		for d := 0; d < 1000; d++ {
			fmt.Fprintf(&set, "+.set%02d-%04d.example.test\n", p, d)
		}
		path := filepath.Join(home, fmt.Sprintf("set%02d.txt", p))
		if err := os.WriteFile(path, []byte(set.String()), 0o600); err != nil {
			t.Fatal(err)
		}
		fmt.Fprintf(&providers, "  set%02d: {type: file, behavior: domain, format: text, path: %s}\n", p, path)
	}
	b.WriteString("rules:\n")
	for p := 0; p < 10; p++ {
		fmt.Fprintf(&b, "  - RULE-SET,set%02d,Service%02d\n", p, p)
	}
	for g := 0; g < 100; g++ {
		fmt.Fprintf(&b, "  - GEOSITE,site%02d,Service%02d\n", g%20, g%17)
	}
	for i := 0; i < 30000; i++ {
		target := fmt.Sprintf("Service%02d", i%17)
		switch i % 4 {
		case 0:
			fmt.Fprintf(&b, "  - DOMAIN-SUFFIX,d%05d.example.test,%s\n", i, target)
		case 1:
			fmt.Fprintf(&b, "  - DOMAIN,host%05d.example.test,%s\n", i, target)
		case 2:
			fmt.Fprintf(&b, "  - IP-CIDR,10.%d.%d.0/24,%s,no-resolve\n", i/256%256, i%256, target)
		default:
			fmt.Fprintf(&b, "  - DOMAIN-KEYWORD,kw%05d,%s\n", i, target)
		}
	}
	b.WriteString("  - GEOIP,CN,DIRECT,no-resolve\n")
	b.WriteString("  - MATCH,Proxy\n")
	profile := b.String()
	basePath := filepath.Join(home, "profile.yaml")
	if err := os.WriteFile(basePath, []byte(profile), 0o600); err != nil {
		t.Fatal(err)
	}
	overlay := `mixed-port: 0
geodata-mode: true
geo-auto-update: false
dns: {enable: true, respect-rules: true, nameserver: ['https://1.1.1.1/dns-query'], proxy-server-nameserver: [223.5.5.5]}
tun: {enable: false, stack: mixed, auto-route: true, dns-hijack: ['any:53']}
` + providers.String()
	load := perfLoad{base: &SetupBase{Path: basePath, Overlay: overlay}, profile: profile}
	if !mounted {
		return load
	}
	load.mounts = &MountSetup{Target: 1, Revision: "perf"}
	for m := 0; m < 5; m++ {
		var src strings.Builder
		src.WriteString("proxies:\n")
		for i := 0; i < 300; i++ {
			fmt.Fprintf(&src, "  - {name: 'R%02d m%d %03d', type: trojan, server: m%d-%03d.example.test, port: 443, password: p, sni: m%d.example.test}\n", i%perfRegions, m, i, m, i, m)
		}
		path := filepath.Join(home, fmt.Sprintf("mount%d.yaml", m))
		if err := os.WriteFile(path, []byte(src.String()), 0o600); err != nil {
			t.Fatal(err)
		}
		load.mounts.Sources = append(load.mounts.Sources, MountSource{ID: int64(10 + m), Label: fmt.Sprintf("Sub%d", m), Path: path})
	}
	failed := filepath.Join(home, "failed.yaml")
	if err := os.WriteFile(failed, []byte("<html>502 Bad Gateway</html>\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	load.mounts.Sources = append(load.mounts.Sources,
		MountSource{ID: 20, Label: "LiteCN", Path: failed},
		MountSource{ID: 21, Label: "Never", Path: filepath.Join(home, "never-downloaded.yaml")},
	)
	return load
}

func writePerfGeoData(t testing.TB) {
	t.Helper()
	geoMode := geodata.GeodataMode()
	t.Cleanup(func() {
		geodata.SetGeodataMode(geoMode)
		geodata.ClearGeoIPCache()
		geodata.ClearGeoSiteCache()
	})
	ip, err := proto.Marshal(&router.GeoIPList{Entry: []*router.GeoIP{{CountryCode: "CN", Cidr: []*router.CIDR{{Ip: []byte{198, 51, 100, 0}, Prefix: 24}}}}})
	if err != nil {
		t.Fatal(err)
	}
	sites := &router.GeoSiteList{Entry: []*router.GeoSite{{CountryCode: "CN", Domain: []*router.Domain{{Type: router.Domain_Domain, Value: "cn.example.test"}}}}}
	for g := 0; g < 20; g++ {
		site := &router.GeoSite{CountryCode: fmt.Sprintf("SITE%02d", g)}
		for d := 0; d < 2000; d++ {
			site.Domain = append(site.Domain, &router.Domain{Type: router.Domain_Domain, Value: fmt.Sprintf("g%02d-%04d.example.test", g, d)})
		}
		sites.Entry = append(sites.Entry, site)
	}
	site, err := proto.Marshal(sites)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(constant.Path.HomeDir(), "GeoIP.dat"), ip, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(constant.Path.HomeDir(), "GeoSite.dat"), site, 0o600); err != nil {
		t.Fatal(err)
	}
	geodata.ClearGeoIPCache()
	geodata.ClearGeoSiteCache()
}

func perfStage(t *testing.T, name string, run func() error) {
	t.Helper()
	start := time.Now()
	if err := run(); err != nil {
		t.Fatalf("%s: %v", name, err)
	}
	t.Logf("stage %-34s %8.1f ms", name, float64(time.Since(start).Microseconds())/1000)
}

// Timings only: FLASH_CONFIG_PERF=1 go test -tags with_gvisor -run TestConfigPerf -v .
func TestConfigPerf(t *testing.T) {
	if os.Getenv("FLASH_CONFIG_PERF") == "" {
		t.Skip("set FLASH_CONFIG_PERF=1 to measure")
	}
	for _, mounted := range []bool{false, true} {
		t.Run(fmt.Sprintf("mounts=%v", mounted), func(t *testing.T) {
			home := withMountHome(t)
			withCurrentConfig(t, nil)
			keepTunnel(t)
			t.Cleanup(func() { installMountGate(nil, nil); setMountState(nil, false, false) })
			load := writePerfLoad(t, home, mounted)
			t.Logf("profile %d KiB", len(load.profile)/1024)
			params := &SetupParams{Base: load.base, Mounts: load.mounts}
			perfStage(t, "getProfileBase", func() error {
				_, err := handleGetProfileBase(PathParams{Path: load.base.Path})
				return err
			})
			var candidate *setupCandidate
			perfStage(t, "prepareSetupConfig", func() (err error) {
				candidate, err = prepareSetupConfig(params)
				return err
			})
			candidate.report.discardInputs()
			buf, err := os.ReadFile(candidate.path)
			if err != nil {
				t.Fatal(err)
			}
			_ = os.Remove(candidate.path)
			var document *yaml.Node
			perfStage(t, "merge mounts into the base", func() (err error) {
				var report *MountReport
				document, report, err = mergeProfileBase(load.base, false, load.mounts)
				report.discardInputs()
				return err
			})
			perfStage(t, "validate", func() error { return validateSetupDocument(document, nil) })
			perfStage(t, "write the candidate", func() error {
				path, err := writeDocumentFile(home, ".perf-*.yaml", document)
				_ = os.Remove(path)
				return err
			})
			perfStage(t, "written (prepare, read back, rename)", func() error {
				candidate, err := prepareSetupConfig(params)
				if err != nil {
					return err
				}
				candidate.report.discardInputs()
				if _, err := os.ReadFile(candidate.path); err != nil {
					return err
				}
				return os.Rename(candidate.path, filepath.Join(home, "perf-running.yaml"))
			})
			perfStage(t, "ParseWithBytes", func() error {
				_, err := executor.ParseWithBytes(buf)
				return err
			})
			for pass := 1; pass <= 6; pass++ {
				perfStage(t, fmt.Sprintf("applyConfig pass %d", pass), func() error { return applyConfig(params) })
				perfStage(t, fmt.Sprintf("provider loads pass %d", pass), func() error { waitProviderLoads(t); return nil })
				t.Logf("goroutines %d", runtime.NumGoroutine())
				if pass == 1 {
					perfStage(t, "getProxies + encode", func() error {
						buf, err := json.Marshal(handleGetProxies())
						t.Logf("proxies response %d KiB", len(buf)/1024)
						return err
					})
					perfStage(t, "getMountState + encode", func() error {
						_, err := json.Marshal(handleMountState())
						return err
					})
				}
				if dump := os.Getenv("FLASH_CONFIG_PERF_DUMP"); dump != "" && pass == 6 && mounted {
					stack := make([]byte, 512<<20)
					_ = os.WriteFile(dump, stack[:runtime.Stack(stack, true)], 0o600)
				}
			}
		})
	}
}

func perfListRules(t *testing.T, filter string) (*RuleList, error) {
	list, err := handleListRules(RuleListParams{Filter: filter})
	if err != nil {
		return nil, err
	}
	buf, err := json.Marshal(list)
	t.Logf("rules response %d KiB", len(buf)/1024)
	if dump := os.Getenv("FLASH_CONFIG_PERF_RULES"); dump != "" && filter == "" {
		_ = os.WriteFile(dump, buf, 0o600)
	}
	return list, err
}

func perfSetStatus(list *RuleList, name string) string {
	for _, rule := range list.Rules {
		if rule.RuleSet != nil && rule.RuleSet.Name == name {
			return rule.RuleSet.Status
		}
	}
	return ""
}

// What adding one rule or one rule set costs the Core, through to the
// listing the host polls: FLASH_CONFIG_PERF=1 go test -tags with_gvisor -run TestAddRulePerf -v .
func TestAddRulePerf(t *testing.T) {
	if os.Getenv("FLASH_CONFIG_PERF") == "" {
		t.Skip("set FLASH_CONFIG_PERF=1 to measure")
	}
	t.Run("mounts=true", func(t *testing.T) {
		home := withMountHome(t)
		withCurrentConfig(t, nil)
		keepTunnel(t)
		isInit.Store(true)
		t.Cleanup(func() {
			isInit.Store(false)
			installMountGate(nil, nil)
			setMountState(nil, false, false)
		})
		load := writePerfLoad(t, home, true)
		if err := applyConfig(&SetupParams{Base: load.base, Mounts: load.mounts}); err != nil {
			t.Fatal(err)
		}
		waitProviderLoads(t)
		perfStage(t, "listRules + encode", func() error { _, err := perfListRules(t, ""); return err })
		perfStage(t, "listRules filter + encode", func() error { _, err := perfListRules(t, "added"); return err })
		rule := *load.base
		rule.Overlay += "rules: ['DOMAIN,added.example.test,Proxy']\n"
		perfStage(t, "apply one added rule", func() error {
			return applyConfig(&SetupParams{Base: &rule, Mounts: load.mounts})
		})
		perfStage(t, "provider loads after rule", func() error { waitProviderLoads(t); return nil })
		var set strings.Builder
		for d := 0; d < 2000; d++ {
			fmt.Fprintf(&set, "+.added-%04d.example.test\n", d)
		}
		setPath := filepath.Join(home, "added-set.txt")
		if err := os.WriteFile(setPath, []byte(set.String()), 0o600); err != nil {
			t.Fatal(err)
		}
		withSet := *load.base
		withSet.Overlay = strings.Replace(withSet.Overlay, "rule-providers:\n",
			"rule-providers:\n  added: {type: file, behavior: domain, format: text, path: "+setPath+"}\n", 1) +
			"rules: ['DOMAIN,added.example.test,Proxy', 'RULE-SET,added,Proxy']\n"
		perfStage(t, "apply one added rule set", func() error {
			return applyConfig(&SetupParams{Base: &withSet, Mounts: load.mounts})
		})
		polls := 0
		perfStage(t, "rule set loaded (listRules polls)", func() error {
			for deadline := time.Now().Add(15 * time.Second); ; polls++ {
				list, err := perfListRules(t, "")
				if err != nil {
					return err
				}
				if status := perfSetStatus(list, "added"); status == "ok" || status == "failed" {
					if status == "failed" {
						return fmt.Errorf("rule set failed")
					}
					return nil
				}
				if time.Now().After(deadline) {
					return fmt.Errorf("rule set not loaded after 15s")
				}
				time.Sleep(5 * time.Millisecond)
			}
		})
		t.Logf("rule set polls %d", polls+1)
		waitProviderLoads(t)
	})
}

func BenchmarkPrepareMountedSetup(b *testing.B) {
	home := b.TempDir()
	previous := constant.Path.HomeDir()
	constant.SetHomeDir(home)
	b.Cleanup(func() { constant.SetHomeDir(previous) })
	load := writePerfLoad(b, home, true)
	params := &SetupParams{Base: load.base, Mounts: load.mounts}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		candidate, err := prepareSetupConfig(params)
		if err != nil {
			b.Fatal(err)
		}
		candidate.report.discardInputs()
		_ = os.Remove(candidate.path)
	}
}

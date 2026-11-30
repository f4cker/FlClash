package core

import (
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	cp "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/hub/executor"
)

// A check builds the mount providers to load them, and must not test their
// nodes on the way: each test dials out, through every mounted node.
func TestMountCheckSendsNoHealthCheck(t *testing.T) {
	home := withMountHome(t)
	var probes atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		probes.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	profile := fmt.Sprintf(`proxy-groups:
  - {name: Auto, type: url-test, include-all: true, url: '%s/generate_204', interval: 300}
rules:
  - MATCH,Auto
`, server.URL)
	base := &SetupBase{Path: writeMountFile(t, home, "base.yaml", profile), Overlay: "{}"}
	var nodes strings.Builder
	nodes.WriteString("proxies:\n")
	for i := 0; i < 300; i++ {
		fmt.Fprintf(&nodes, "  - {name: d%d, type: direct}\n", i)
	}
	source := writeMountFile(t, home, "1.yaml", nodes.String())
	params := &SetupParams{Base: base, Mounts: &MountSetup{Revision: "r", Sources: []MountSource{{ID: 1, Label: "S", Path: source}}}}

	candidate, err := prepareSetupConfig(params)
	if err != nil {
		t.Fatal(err)
	}
	candidate.report.discardInputs()
	_ = os.Remove(candidate.path)
	if _, err := handleMountPreflight(MountPreflightParams{Base: base, Mounts: params.Mounts}); err != nil {
		t.Fatal(err)
	}
	time.Sleep(300 * time.Millisecond)
	if n := probes.Load(); n != 0 {
		t.Fatalf("a check sent %d health checks", n)
	}
}

// Each apply builds its providers anew; the ones it replaced must stop
// testing their nodes then, not when the collector gets to them.
func TestApplyClosesTheProvidersItReplaced(t *testing.T) {
	home := withMountHome(t)
	withCurrentConfig(t, nil)
	keepTunnel(t)
	t.Cleanup(func() { installMountGate(nil, nil); setMountState(nil, false, false) })
	var probes atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		probes.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	profile := fmt.Sprintf(`proxy-groups:
  - {name: Auto, type: url-test, include-all: true, url: '%s/generate_204', interval: 300}
rules:
  - MATCH,Auto
`, server.URL)
	base := &SetupBase{Path: writeMountFile(t, home, "base.yaml", profile), Overlay: "mixed-port: 0\n"}
	source := writeMountFile(t, home, "1.yaml", "proxies:\n  - {name: d1, type: direct}\n  - {name: d2, type: direct}\n")
	params := &SetupParams{Base: base, Mounts: &MountSetup{Revision: "r", Sources: []MountSource{{ID: 1, Label: "S", Path: source}}}}
	waitProbes := func(want int32) {
		t.Helper()
		deadline := time.Now().Add(5 * time.Second)
		for probes.Load() < want {
			if time.Now().After(deadline) {
				t.Fatalf("%d health checks, want %d", probes.Load(), want)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}

	if err := applyConfig(params); err != nil {
		t.Fatal(err)
	}
	waitProviderLoads(t)
	var replaced []cp.ProxyProvider
	for pd := range runningProxyProviders() {
		replaced = append(replaced, pd)
	}
	waitProbes(2)
	if err := applyConfig(params); err != nil {
		t.Fatal(err)
	}
	waitProviderLoads(t)
	waitProbes(4)
	running := runningProxyProviders()
	// A check joins the round of the last second instead of starting one.
	time.Sleep(1100 * time.Millisecond)
	sent := probes.Load()
	for _, pd := range replaced {
		if _, kept := running[pd]; kept {
			t.Fatalf("%s survived the apply", pd.Name())
		}
		pd.HealthCheck()
	}
	if n := probes.Load() - sent; n != 0 {
		t.Fatalf("the replaced providers sent %d health checks", n)
	}
}

func TestBlockedApplyClosesTheProvidersItBlocked(t *testing.T) {
	home := withMountHome(t)
	withCurrentConfig(t, nil)
	keepTunnel(t)
	t.Cleanup(func() { installMountGate(nil, nil); setMountState(nil, false, false) })
	var probes atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		probes.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	profile := fmt.Sprintf(`proxy-groups:
  - {name: Auto, type: url-test, include-all: true, url: '%s/generate_204', interval: 300}
rules:
  - MATCH,Auto
`, server.URL)
	base := &SetupBase{Path: writeMountFile(t, home, "base.yaml", profile), Overlay: "mixed-port: 0\n"}
	source := writeMountFile(t, home, "1.yaml", "proxies:\n  - {name: d1, type: direct}\n  - {name: d2, type: direct}\n")
	params := &SetupParams{Base: base, Mounts: &MountSetup{Revision: "r", Sources: []MountSource{{ID: 1, Label: "S", Path: source}}}}
	// The runtime check finds a violation once, so the apply runs the blocking
	// config over the one it just loaded.
	previous := executor.FlashBeforeRunning
	t.Cleanup(func() { executor.FlashBeforeRunning = previous })
	var blockedProviders map[cp.ProxyProvider]struct{}
	executor.FlashBeforeRunning = func() error {
		if blockedProviders != nil {
			return nil
		}
		blockedProviders = runningProxyProviders()
		mountGateMu.Lock()
		defer mountGateMu.Unlock()
		mountRuntimeError = errors.New("a mounted node reaches Tailscale")
		return mountRuntimeError
	}

	if err := applyConfig(params); err == nil {
		t.Fatal("applyConfig = nil, want the profile blocked")
	}
	waitProviderLoads(t)
	if len(blockedProviders) == 0 {
		t.Fatal("the blocked config held no providers")
	}
	time.Sleep(1100 * time.Millisecond)
	sent := probes.Load()
	for pd := range blockedProviders {
		pd.HealthCheck()
	}
	if n := probes.Load() - sent; n != 0 {
		t.Fatalf("the blocked config's providers sent %d health checks", n)
	}
}

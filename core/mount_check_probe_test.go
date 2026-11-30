package core

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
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

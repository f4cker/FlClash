//go:build !darwin

package core

import "testing"

func TestNetworkIsUnknownWithoutARouteReading(t *testing.T) {
	if _, ok := currentNetworkIdentity(); ok {
		t.Error("identity read, want unknown so a network change only clears DNS")
	}
}

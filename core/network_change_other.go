//go:build !darwin

package core

// Without a default-route reading, an address set would count virtual
// adapters (wintun, Hyper-V, Docker) coming and going as a new network.
func currentNetworkIdentity() (networkIdentity, bool) {
	return networkIdentity{}, false
}

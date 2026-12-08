//go:build !darwin

package core

func currentNetworkIdentity() (networkIdentity, bool) {
	return addressSetIdentity()
}

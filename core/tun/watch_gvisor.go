//go:build android && with_gvisor

package tun

import "github.com/metacubex/gvisor/pkg/tcpip/stack"

// gVisor reads the descriptor directly. Wait only after the stack has
// started and attached the endpoint, or it can return before the first read.
func (d *watchedTun) NewEndpoint() (stack.LinkEndpoint, stack.NICOptions, error) {
	endpoint, options, err := d.NativeTun.NewEndpoint()
	if err == nil {
		d.watch.Wait = endpoint.Wait
	}
	return endpoint, options, err
}

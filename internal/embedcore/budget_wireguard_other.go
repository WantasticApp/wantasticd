//go:build !ios && !wantastic_iosbudget

package embedcore

import wgdevice "wantastic-agent/internal/device/wireguard-go/device"

// Outside iOS wireguard-go's queue and pool sizes are constants: the
// budget's WireGuard fields are reported, not applied.

func setWireGuardSizes(int, int) {}

func wireguardQueueSizes() (queue, buffers, segment int) {
	return wgdevice.QueueOutboundSize, int(wgdevice.PreallocatedBuffersPerPool), wgdevice.MaxSegmentSize
}

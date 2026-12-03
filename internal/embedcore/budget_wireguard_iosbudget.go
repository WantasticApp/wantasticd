//go:build ios || wantastic_iosbudget

package embedcore

import wgdevice "wantastic-agent/internal/device/wireguard-go/device"

// On iOS wireguard-go's queue and pool sizes are variables
// (queueconstants_ios.go), read when a device and its peers are created.

// iosWireGuardDefaults are the sizes queueconstants_ios.go starts with, for
// a budget that asks for the default (0).
var iosWireGuardQueue, iosWireGuardBuffers = wgdevice.QueueOutboundSize, int(wgdevice.PreallocatedBuffersPerPool)

func setWireGuardSizes(queue, buffers int) {
	if queue <= 0 {
		queue = iosWireGuardQueue
	}
	if buffers <= 0 {
		buffers = iosWireGuardBuffers
	}
	wgdevice.QueueOutboundSize = queue
	wgdevice.QueueInboundSize = queue
	wgdevice.QueueHandshakeSize = queue
	wgdevice.QueueStagedSize = min(queue, 128)
	wgdevice.PreallocatedBuffersPerPool = uint32(buffers)
}

func wireguardQueueSizes() (queue, buffers, segment int) {
	return wgdevice.QueueOutboundSize, int(wgdevice.PreallocatedBuffersPerPool), wgdevice.MaxSegmentSize
}

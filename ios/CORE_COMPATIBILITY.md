# iOS Core API compatibility

This note compares the iOS native integration in the reference project with the
Go mobile API currently present in this repository. It is a porting checklist,
not a claim that the iOS tunnel is implemented.

## Mobile entry points already present

The current `core/mobile/mobile.go` exposes the core operations needed by the
basic Packet Tunnel lifecycle:

- `QuickSetup`, `StartTun`, and `StopTun`
- `InvokeMethod` and `SetEventListener`
- `StartListener` and `StopListener`
- `UpdateDns` and `ResetNetwork`
- `GetTraffic` and `GetTotalTraffic`
- `ForceGC` and `SetMitmPressure`

The shared `TunHandler` contract includes socket protection and UID/package
lookup callbacks. iOS cannot provide Android package ownership information;
the iOS implementation must return documented neutral values and must not
claim per-app VPN support.

## Blocking Go build-tag gaps

The source audit found a hard build blocker that must be fixed before a
`PacketTunnelProvider` can safely call the mobile wrapper:

- `core/mobile/mobile.go` is tagged `android || ios` and calls `core.StartTun`,
  `core.QuickSetup`, `core.InvokeMethod`, and the other core entry points.
- The implementation file `core/lib.go` is tagged **android only**, so those
  core entry points are not compiled for iOS.
- `core/tun/tun.go`, which implements the Android file-descriptor TUN adapter,
  is also tagged **android only**.

Simply widening those tags is unsafe: `core/lib.go` contains Android-specific
socket protection and process/UID resolution behavior. iOS needs a deliberate
platform implementation and neutral process-resolution semantics, while the
shared TUN adapter must be audited for Darwin syscall and Mihomo iOS support.
Until that Go-side split exists, an iOS gomobile framework cannot be assumed to
build, and writing a Swift provider that calls it would be misleading.

## Reference-only memory diagnostics

The reference project's `TunnelMemoryMonitor.swift` also calls:

- `MobileReportMemoryFootprint`
- `MobileGetMemoryDiagnostics`
- `MobileRequestMemoryProfile`

Those methods are not exported by this repository's current
`core/mobile/mobile.go`. The reference monitor therefore cannot be copied
unchanged. First implement the basic tunnel lifecycle using APIs that exist
here; consider memory diagnostics only if the matching Go-side implementation
is deliberately ported and tested. Do not add empty Swift stubs that imply
diagnostics work.

## Native integration must be adapted, not copied

The reference Swift files depend on its generated `ClashCore` framework,
`Shared` module, App Group helpers, mailbox protocol, and Core method schema.
This repository has different generated bindings and a different Core method
implementation. The iOS Runner and Packet Tunnel targets must be created around
this repository's own channel contracts:

- `com.follow.clash/service`
- `com.follow.clash/core`

The app and extension must share one App Group, and the extension must own the
NetworkExtension-provided packet tunnel descriptor. The Go framework must be
built from this repository's `core/mobile` package and linked into the
extension; do not substitute a framework generated from the reference fork.

## Shared VPN configuration decoding

`ios/Native/PacketTunnelConfiguration.swift` decodes the Flutter `SharedState`
JSON shape used by `Service.syncState`. It validates the required `setupParams`,
VPN enabled flag, port, and stack, and extracts the existing routing, DNS,
proxy, MTU, and congestion fields without inventing new app settings. This is a
configuration adapter only; it does not yet call the generated Go framework.

`ios/Native/PacketTunnelNetworkConfiguration.swift` now maps these options to
`NEPacketTunnelNetworkSettings`, including configured CIDR routes, IPv6, DNS,
optional loopback HTTP(S) proxy, and the TUN address/DNS strings passed to
`mobile.StartTun`. The MTU follows the reference port's 9000 default and clamps
configured values to the IPv6-safe 1280–65535 range. These network defaults
still require validation against a built Core and real iOS devices.

## Packet Tunnel descriptor ownership

`ios/Native/TunnelFileDescriptor.swift` contains the NetworkExtension-side utun
lookup and an explicit `dup` helper. The original descriptor stays owned by
iOS; only the duplicate may be passed to `mobile.StartTun`, because the Go Core
owns and closes the descriptor it receives. This helper is not yet called by a
`NEPacketTunnelProvider` and has not been compiled with an Apple SDK.

## Current status

No Xcode project, Runner target, Packet Tunnel extension, generated Go framework,
or iOS signing configuration is present in this repository branch. The Swift
integration and actual VPN lifecycle remain unimplemented and unverified.

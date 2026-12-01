# iOS port

This branch ports the existing FlClash application to iOS. It does not add product features.
The Flutter application and mihomo core remain shared with Android; only platform integration
is implemented separately where Apple requires it.

## Porting constraints

- Keep the existing Flutter screens, profile/configuration models, rule engine, proxy groups,
  connection/log views, backup/restore, and subscription workflows as the source of truth.
- Reuse the existing Go mihomo core. Do not fork or replace its configuration and RPC behavior.
- Implement VPN lifecycle and packet routing with Apple's NetworkExtension
  (`NEPacketTunnelProvider`), not Android's `VpnService`.
- Keep Android-only capabilities (per-app VPN selection, Android TV, Quick Settings tile,
  Android package/UID resolution) platform-specific; do not invent iOS substitutes.
- Do not import unrelated product/UI additions from the reference fork.

## Core binding

`core/mobile/mobile.go` is shared by Android and iOS. Its callback interface is retained so
the exported gomobile API remains stable. The iOS tunnel adapter must implement
`TunHandler`; operations that only exist on Android (UID/package lookup and Android socket
protection) must return safe platform-appropriate results rather than claim those features exist.

The iOS build must generate an iOS arm64 framework from `core/mobile` with gomobile and link
it into both the app and the packet-tunnel extension. The extension owns the TUN file descriptor
provided by NetworkExtension and passes a duplicated descriptor to the Go core.

## Implementation sequence

1. [x] Enable the shared Go binding for the `ios` build tag.
2. [x] Route the shared Flutter Core controller and service abstraction through the mobile
   method-channel implementation on iOS; keep Android-only manager/tile wrappers Android-only.
3. [ ] Add the Flutter iOS Runner and Packet Tunnel extension targets, entitlements, and App Group.
4. [ ] Bridge the existing `com.follow.clash/service` and `com.follow.clash/core` method-channel
   contracts to the tunnel coordinator and shared Go core.
5. [ ] Map iOS VPN lifecycle, network settings, DNS, IPv4/IPv6 routes, and shared-state persistence.
6. [ ] Verify parity for every platform-neutral Android workflow and document unavoidable Apple
   platform restrictions.
7. [ ] Build and test on a macOS/Xcode host with a valid Network Extension provisioning profile.

## Validation status

The Go binding build tag and Dart-side mobile service routing are committed. The iOS Xcode
Runner/Packet Tunnel targets, signing, gomobile framework generation, native channel handlers,
and device VPN tests are not yet implemented or verified. This repository has no iOS project
at this point, so an iOS build cannot yet be run from the current branch.

import NetworkExtension

/// Translates the existing Flutter VPN options into iOS NetworkExtension
/// settings and the address/DNS strings expected by mobile.StartTun.
/// The virtual addresses match the Mihomo TUN defaults used by the reference
/// iOS port; keep these values aligned with the Core's TUN implementation.
final class PacketTunnelNetworkConfiguration {
  private let ipv4Address = "198.18.0.1"
  private let ipv4SubnetMask = "255.255.255.252"
  private let ipv4DNS = "198.18.0.2"
  private let ipv6Address = "fdfe:dcba:9876::1"
  private let ipv6DNS = "fdfe:dcba:9876::2"

  func makeSettings(for options: PacketTunnelConfiguration) -> NEPacketTunnelNetworkSettings {
    let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
    settings.mtu = NSNumber(value: options.tunMTU)

    let ipv4 = NEIPv4Settings(addresses: [ipv4Address], subnetMasks: [ipv4SubnetMask])
    let v4Routes = options.routeAddress.compactMap { route -> NEIPv4Route? in
      guard route.contains("."), let cidr = CIDRRoute(route),
            let mask = Self.ipv4Mask(prefixLength: cidr.prefixLength) else { return nil }
      return NEIPv4Route(destinationAddress: cidr.address, subnetMask: mask)
    }
    ipv4.includedRoutes = v4Routes.isEmpty ? [.default()] : v4Routes
    settings.ipv4Settings = ipv4

    if options.ipv6 {
      let ipv6 = NEIPv6Settings(
        addresses: [ipv6Address],
        networkPrefixLengths: [NSNumber(value: 126)]
      )
      let v6Routes = options.routeAddress.compactMap { route -> NEIPv6Route? in
        guard route.contains(":"), let cidr = CIDRRoute(route),
              (0...128).contains(cidr.prefixLength) else { return nil }
        return NEIPv6Route(
          destinationAddress: cidr.address,
          networkPrefixLength: NSNumber(value: cidr.prefixLength)
        )
      }
      ipv6.includedRoutes = v6Routes.isEmpty ? [.default()] : v6Routes
      settings.ipv6Settings = ipv6
    }

    let dnsServers = options.ipv6 ? [ipv4DNS, ipv6DNS] : [ipv4DNS]
    let dns = NEDNSSettings(servers: dnsServers)
    dns.matchDomains = [""]
    dns.matchDomainsNoSearch = true
    settings.dnsSettings = dns

    if options.systemProxy {
      let proxy = NEProxySettings()
      proxy.httpEnabled = true
      proxy.httpServer = NEProxyServer(address: "127.0.0.1", port: options.port)
      proxy.httpsEnabled = true
      proxy.httpsServer = NEProxyServer(address: "127.0.0.1", port: options.port)
      proxy.exceptionList = options.bypassDomain
      proxy.matchDomains = [""]
      settings.proxySettings = proxy
    }
    return settings
  }

  func tunAddress(for options: PacketTunnelConfiguration) -> String {
    options.ipv6
      ? "198.18.0.1/30,fdfe:dcba:9876::1/126"
      : "198.18.0.1/30"
  }

  func tunDNS(for options: PacketTunnelConfiguration) -> String {
    if options.dnsHijacking { return "0.0.0.0" }
    return options.ipv6 ? "\(ipv4DNS),\(ipv6DNS)" : ipv4DNS
  }

  private static func ipv4Mask(prefixLength: Int) -> String? {
    guard (0...32).contains(prefixLength) else { return nil }
    let mask: UInt32 = prefixLength == 0 ? 0 : UInt32.max << UInt32(32 - prefixLength)
    return [
      (mask >> 24) & 0xff, (mask >> 16) & 0xff,
      (mask >> 8) & 0xff, mask & 0xff,
    ].map(String.init).joined(separator: ".")
  }
}

private struct CIDRRoute {
  let address: String
  let prefixLength: Int

  init?(_ value: String) {
    let parts = value.split(separator: "/", maxSplits: 1).map(String.init)
    guard parts.count == 2, let prefix = Int(parts[1]),
          value.contains(":" ) ? (0...128).contains(prefix) : (0...32).contains(prefix)
    else { return nil }
    address = parts[0]
    prefixLength = prefix
  }
}

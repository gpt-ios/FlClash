import Foundation

/// The subset of Flutter's SharedState required to start the system tunnel.
/// Values are decoded from the exact JSON produced by json.encode(SharedState).
struct PacketTunnelConfiguration {
  enum ConfigurationError: LocalizedError {
    case invalidJSON
    case missingVPNOptions
    case tunnelDisabled
    case missingSetupParameters
    case invalidField(String)

    var errorDescription: String? {
      switch self {
      case .invalidJSON: return "Shared state is not a valid JSON object."
      case .missingVPNOptions: return "Shared state does not contain VPN options."
      case .tunnelDisabled: return "VPN mode is disabled in the shared state."
      case .missingSetupParameters: return "Shared state does not contain Core setup parameters."
      case .invalidField(let field): return "Invalid or missing VPN field: \(field)."
      }
    }
  }

  let setupParametersJSON: String
  let port: Int
  let ipv6: Bool
  let dnsHijacking: Bool
  let systemProxy: Bool
  let bypassDomain: [String]
  let stack: String
  let routeAddress: [String]
  let mtu: Int
  let congestionController: String

  var tunMTU: Int {
    mtu > 0 ? min(max(mtu, 1280), 65535) : 9000
  }

  init(sharedStateJSON: Data) throws {
    guard
      let root = try? JSONSerialization.jsonObject(with: sharedStateJSON) as? [String: Any]
    else { throw ConfigurationError.invalidJSON }
    guard let setup = root["setupParams"] as? [String: Any] else {
      throw ConfigurationError.missingSetupParameters
    }
    guard let vpn = root["vpnOptions"] as? [String: Any] else {
      throw ConfigurationError.missingVPNOptions
    }
    guard (vpn["enable"] as? Bool) == true else {
      throw ConfigurationError.tunnelDisabled
    }

    guard let port = vpn["port"] as? Int, (1...65535).contains(port) else {
      throw ConfigurationError.invalidField("port")
    }
    guard let stack = vpn["stack"] as? String, !stack.isEmpty else {
      throw ConfigurationError.invalidField("stack")
    }

    self.setupParametersJSON = String(decoding: try JSONSerialization.data(withJSONObject: setup), as: UTF8.self)
    self.port = port
    self.ipv6 = vpn["ipv6"] as? Bool ?? false
    self.dnsHijacking = vpn["dnsHijacking"] as? Bool ?? false
    self.systemProxy = vpn["systemProxy"] as? Bool ?? false
    self.bypassDomain = vpn["bypassDomain"] as? [String] ?? []
    self.stack = stack
    self.routeAddress = vpn["routeAddress"] as? [String] ?? []
    self.mtu = max(0, vpn["mtu"] as? Int ?? 0)
    self.congestionController = vpn["congestionController"] as? String ?? ""
  }
}

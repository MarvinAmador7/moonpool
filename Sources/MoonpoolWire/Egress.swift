import Foundation

// The egress policy of a VM in base-URL mode (SPEC §5.1, mode 1; §5.2, rule 3).
//
// A guest has no network device. Its only way out is plain HTTP to 127.0.0.1:3128, which the agent relays to
// the helper over vsock. The first path segment names a capability:
//
//   http://127.0.0.1:3128/anthropic/v1/messages  ->  rule "anthropic"  ->  https://api.anthropic.com/v1/messages
//
// A capability is a fixed upstream, the methods and paths allowed on it, and the identity the host pins to it.

/// Where the host's secret goes in a request to the upstream.
public struct EgressInject: Codable, Sendable, Equatable {
  /// A name set with `secret.set`. The value never leaves the helper except towards the upstream.
  public var secret: String
  /// The request header that carries it, e.g. `x-api-key` or `authorization`.
  public var header: String
  /// Written before the value. Default: `"Bearer "` when the header is `authorization`, else nothing.
  public var prefix: String?

  public init(secret: String, header: String, prefix: String? = nil) {
    self.secret = secret
    self.header = header
    self.prefix = prefix
  }
}

/// One capability. A rule is in base-URL mode (§5.1, mode 1) by default; `mode: "tunnel"` makes it a blind
/// CONNECT passthrough (§5.1, mode 3) instead, for a credential-neutral host such as a package registry.
public struct EgressRule: Codable, Sendable, Equatable {
  /// The first path segment the guest uses: 1 to 32 of `a-z`, `0-9` and `-`. For a tunnel rule it is a
  /// label only (the guest reaches a tunnel with `CONNECT host:443`, not through a path), and defaults to
  /// the host.
  public var name: String
  /// `https://host[:port]`, nothing after it. `http://` is accepted only with `allowPrivateAddress`. Unused
  /// by a tunnel rule.
  public var upstream: String
  /// `"tunnel"` for a blind TLS passthrough (CONNECT) rule; absent for base-URL mode. A tunnel does no
  /// credential injection and cannot see inside the encrypted stream, so it is only for hosts where every
  /// account is equally harmless (§5.3, rule 3).
  public var mode: String?
  /// The tunnel target host, for a `mode: "tunnel"` rule (a host name or IP; no port — a tunnel reaches
  /// port 443 only). Unused in base-URL mode.
  public var host: String?
  /// Allowed methods. Default: `GET`, `HEAD`, `POST`. `CONNECT` is never allowed. Unused by a tunnel rule,
  /// which cannot see the method inside TLS.
  public var methods: [String]?
  /// Allowed paths on the upstream, without the query. `*` matches within one segment, `**` across segments.
  /// Unused by a tunnel rule, which cannot see the path inside TLS.
  public var paths: [String]
  /// The identity the host pins. Without it nothing is added; the guest's credentials are stripped all the
  /// same. A tunnel rule injects nothing and must not set it.
  public var inject: EgressInject?
  /// More request headers to remove, besides the credential headers that are always removed.
  public var strip: [String]?
  /// Lets the upstream resolve to a loopback, link-local or private address. Off by default; it exists for
  /// tests against a local stand-in and for a service on the host's own network that the owner chose.
  public var allowPrivateAddress: Bool?
  /// A host file of PEM certificates. When set, the upstream's certificate must chain to one of them and
  /// the system roots are not used. Unused by a tunnel rule (the broker does not terminate TLS on a tunnel).
  public var caFile: String?
  /// The most one request body may hold (base-URL mode), or the most a tunnel may send upstream in all.
  /// Default: no limit besides the VM's budget.
  public var maxRequestBytes: UInt64?
  /// The most one response body may hold (base-URL mode), or the most a tunnel may receive in all.
  public var maxResponseBytes: UInt64?

  public init(
    name: String, upstream: String, methods: [String]? = nil, paths: [String], inject: EgressInject? = nil,
    strip: [String]? = nil, allowPrivateAddress: Bool? = nil, caFile: String? = nil, maxRequestBytes: UInt64? = nil,
    maxResponseBytes: UInt64? = nil
  ) {
    self.name = name
    self.upstream = upstream
    self.mode = nil
    self.host = nil
    self.methods = methods
    self.paths = paths
    self.inject = inject
    self.strip = strip
    self.allowPrivateAddress = allowPrivateAddress
    self.caFile = caFile
    self.maxRequestBytes = maxRequestBytes
    self.maxResponseBytes = maxResponseBytes
  }

  /// A tunnel rule: a blind TLS passthrough (CONNECT) to `host` on port 443, with no credential injection.
  /// For a credential-neutral host where every account is equally harmless — a package registry such as
  /// `registry.npmjs.org`, `pypi.org` or `crates.io`.
  public static func tunnel(
    host: String, allowPrivateAddress: Bool? = nil, maxRequestBytes: UInt64? = nil, maxResponseBytes: UInt64? = nil
  ) -> EgressRule {
    var rule = EgressRule(name: host, upstream: "", paths: [])
    rule.mode = "tunnel"
    rule.host = host
    rule.allowPrivateAddress = allowPrivateAddress
    rule.maxRequestBytes = maxRequestBytes
    rule.maxResponseBytes = maxResponseBytes
    return rule
  }

  private enum CodingKeys: String, CodingKey {
    case name, upstream, mode, host, methods, paths, inject, strip, allowPrivateAddress, caFile, maxRequestBytes, maxResponseBytes
  }

  /// A base-URL rule needs `name`, `upstream` and `paths`; a tunnel rule needs only `host` (and `name`
  /// defaults to it), so those three are optional when `mode` is `"tunnel"`.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    mode = try container.decodeIfPresent(String.self, forKey: .mode)
    host = try container.decodeIfPresent(String.self, forKey: .host)
    if mode == "tunnel" {
      name = try container.decodeIfPresent(String.self, forKey: .name) ?? host ?? ""
      upstream = try container.decodeIfPresent(String.self, forKey: .upstream) ?? ""
      paths = try container.decodeIfPresent([String].self, forKey: .paths) ?? []
    } else {
      name = try container.decode(String.self, forKey: .name)
      upstream = try container.decode(String.self, forKey: .upstream)
      paths = try container.decode([String].self, forKey: .paths)
    }
    methods = try container.decodeIfPresent([String].self, forKey: .methods)
    inject = try container.decodeIfPresent(EgressInject.self, forKey: .inject)
    strip = try container.decodeIfPresent([String].self, forKey: .strip)
    allowPrivateAddress = try container.decodeIfPresent(Bool.self, forKey: .allowPrivateAddress)
    caFile = try container.decodeIfPresent(String.self, forKey: .caFile)
    maxRequestBytes = try container.decodeIfPresent(UInt64.self, forKey: .maxRequestBytes)
    maxResponseBytes = try container.decodeIfPresent(UInt64.self, forKey: .maxResponseBytes)
  }
}

/// What a VM may spend through the broker from the moment the policy is set. A limit that is absent is
/// not enforced.
public struct EgressBudget: Codable, Sendable, Equatable {
  public var requests: UInt64?
  /// Bytes sent to upstreams: request heads and bodies.
  public var bytesOut: UInt64?
  /// Bytes received from upstreams: response heads and bodies.
  public var bytesIn: UInt64?

  public init(requests: UInt64? = nil, bytesOut: UInt64? = nil, bytesIn: UInt64? = nil) {
    self.requests = requests
    self.bytesOut = bytesOut
    self.bytesIn = bytesIn
  }
}

/// A VM's egress policy. No rules means nothing leaves the guest.
public struct EgressPolicy: Codable, Sendable, Equatable {
  public var rules: [EgressRule]
  public var budget: EgressBudget?

  public init(rules: [EgressRule] = [], budget: EgressBudget? = nil) {
    self.rules = rules
    self.budget = budget
  }

  public static let denyAll = EgressPolicy()

  private enum CodingKeys: String, CodingKey { case rules, budget }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    rules = try container.decodeIfPresent([EgressRule].self, forKey: .rules) ?? []
    budget = try container.decodeIfPresent(EgressBudget.self, forKey: .budget)
  }
}

/// What one capability of one VM has carried since the helper started.
public struct EgressCounters: Codable, Sendable, Equatable {
  public var name: String
  /// Requests forwarded to the upstream.
  public var requests: UInt64
  /// Requests refused before anything was sent upstream.
  public var denied: UInt64
  public var bytesOut: UInt64
  public var bytesIn: UInt64

  public init(name: String, requests: UInt64 = 0, denied: UInt64 = 0, bytesOut: UInt64 = 0, bytesIn: UInt64 = 0) {
    self.name = name
    self.requests = requests
    self.denied = denied
    self.bytesOut = bytesOut
    self.bytesIn = bytesIn
  }
}

/// A VM's policy and what it has used, as `vm.stats` and `vm.setEgress` report it.
public struct EgressStatus: Codable, Sendable, Equatable {
  public var policy: EgressPolicy
  public var capabilities: [EgressCounters]
  /// Refusals that matched no capability (malformed requests, unknown names).
  public var deniedOther: UInt64
  /// Spent against `policy.budget` since the policy was last set.
  public var used: EgressBudget
  /// Guest connections open right now.
  public var connections: Int

  public init(policy: EgressPolicy, capabilities: [EgressCounters], deniedOther: UInt64, used: EgressBudget, connections: Int) {
    self.policy = policy
    self.capabilities = capabilities
    self.deniedOther = deniedOther
    self.used = used
    self.connections = connections
  }
}

/// `egress.denied`: the broker refused a guest's request. Every field that came from the guest is cut to a
/// fixed length and carries no header value, query or body.
public struct EgressEvent: Codable, Sendable, Equatable {
  public var event: String
  public var vm: String
  public var capability: String?
  /// A stable word: `unknown_capability`, `method`, `path`, `connect`, `absolute_uri`, `host`, `malformed`,
  /// `smuggling`, `private_address`, `redirect`, `secret_echo`, `budget`, `too_large`, `no_policy`,
  /// `secret_missing`, `upstream`.
  public var reason: String
  public var method: String?
  public var path: String?
  /// The sentence the guest was given.
  public var message: String
  /// Refusals for this VM since the helper started, this one included.
  public var denials: UInt64
  /// Events for this VM that were not sent because they came too fast, since the last one sent.
  public var suppressed: UInt64?

  public init(
    vm: String, capability: String?, reason: String, method: String?, path: String?, message: String, denials: UInt64,
    suppressed: UInt64? = nil
  ) {
    event = "egress.denied"
    self.vm = vm
    self.capability = capability
    self.reason = reason
    self.method = method
    self.path = path
    self.message = message
    self.denials = denials
    self.suppressed = suppressed
  }
}

/// A secret as `secret.list` shows it. Never the value, nor its length.
public struct SecretInfo: Codable, Sendable, Equatable {
  public var name: String
  public var setAt: Date

  public init(name: String, setAt: Date) {
    self.name = name
    self.setAt = setAt
  }
}

import CryptoKit
import Foundation
import MoonpoolClient

// mp: a debug CLI over the helper's socket. Every command prints the helper's JSON result, which carries
// the helper's and the guest's durations in `ms`.

let usage = """
  usage: mp [--home DIR] [--no-start] <command>
         mp --version

    hello                                   the helper's version, protocol and capabilities
    capacity | gc | events
    call METHOD [JSON]                      any socket method, with raw params

    template create NAME (--disk PATH | --vm VM) [--key KEY]   an existing template with KEY is returned
    template key [--with STRING]... FILE...                    sha256 of the files and strings, for --key
    template list | template delete NAME

    vm create --template T [--name N] [--cpus N] [--mem MIB] [--floor MIB] [--ttl SECONDS]
              [--label K=V]... [--kernel VERSION] [--idem KEY] [--boot]
    vm list [--label K=V]...
    vm boot|park|wake|pause|resume|destroy|stats|ping VM
    vm exec VM [--cwd DIR] [--env K=V]... [--user U] [--timeout MS] [--cap BYTES] [--stdin]
               [--ws WS] [--branch B] [--mem-limit MIB] [--max-pids N] [--keep-output] [--json] -- ARGV...
    vm fork VM [--count N] [--live]         --live carries running processes (experimental); else disk only
    vm checkpoint VM NAME | vm rollback VM NAME | vm ttl VM SECONDS
    vm copy-in VM LOCAL GUEST [--mode OCTAL] | vm copy-out VM GUEST LOCAL
    vm egress VM                            the VM's egress policy, its counters and its budget's use
    vm egress VM (--rules FILE | --rule JSON... | --clear) [--max-requests N] [--max-bytes-out N]
              [--max-bytes-in N]            replace the policy, live. FILE holds a JSON array of rules, or
                                            {"rules": [...], "budget": {...}}. A rule:
                                            {"name": "anthropic", "upstream": "https://api.anthropic.com",
                                             "methods": ["POST"], "paths": ["/v1/messages"],
                                             "inject": {"secret": "ANTHROPIC_API_KEY", "header": "x-api-key"}}
                                            The guest then uses http://127.0.0.1:3128/anthropic/v1/messages
                                            A tunnel rule (blind CONNECT passthrough, no injection, for a
                                            package registry): {"host": "registry.npmjs.org", "mode": "tunnel"}
                                            The guest then uses CONNECT registry.npmjs.org:443

    secret set NAME [--from-env VAR | --file PATH]
                                            store a secret for the broker to inject; the value is read from
                                            stdin unless an option names its source, never from the arguments
    secret list | secret delete NAME        list shows names and dates, never values

    ws open VM PATH | ws begin VM WS NAME | ws commit VM WS | ws rollback VM WS [TO]
    ws diff VM WS | ws log VM WS | ws changed-since VM WS NAME | ws branch VM WS COUNT [--cpus-each N]
    ws export VM WS TX OUT                  the patch since the workspace's base, into the new file OUT

    verify --template T [--patch FILE] [--path DIR] [--base ID] [--env K=V]... [--cwd DIR]
           [--cpus N] [--mem MIB] [--timeout MS] [--cap BYTES] [--run-all] [--idem KEY]
           [--check JSON-ARGV]... [-- ARGV... [-- ARGV...]...]
                                            apply FILE (from ws export) to a new VM cloned from T, run each
                                            check there, destroy the VM. Exits 0 when it passed, 1 when not
    output REF [--stream stdout|stderr] [--offset N] [--limit N] [--json]
                                            the output kept under an outputRef, from the offset to its end

  TX, TO, NAME and B name a transaction or a branch: all digits is its id, anything else its name.
  VM is an id (vm-...) or a name that only one VM has. The home is --home, else $MOONPOOL_HOME, else
  ~/.moonpool. Without --no-start, mp starts the moonpoold next to it when none is serving the home.
  """

func fail(_ message: String, code: Int32 = 1) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(code)
}

func show(_ value: JSONValue) { print(WireJSON.pretty(value)) }

/// The arguments after the command words, split into positionals and options.
struct Arguments {
  var positional: [String] = []
  var options: [String: [String]] = [:]
  var flags: Set<String> = []
  var rest: [String] = []

  init(_ arguments: [String], flags known: Set<String> = []) {
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      if argument == "--" {
        rest = Array(arguments[(index + 1)...])
        break
      }
      if argument.hasPrefix("--") {
        let name = String(argument.dropFirst(2))
        if known.contains(name) {
          flags.insert(name)
        } else {
          guard index + 1 < arguments.count else { fail("mp: --\(name) needs a value") }
          options[name, default: []].append(arguments[index + 1])
          index += 1
        }
      } else {
        positional.append(argument)
      }
      index += 1
    }
  }

  func one(_ name: String) -> String? { options[name]?.last }
  func int(_ name: String) -> Int64? {
    guard let text = one(name) else { return nil }
    guard let value = Int64(text) else { fail("mp: --\(name) needs a number, got \(text)") }
    return value
  }
  func double(_ name: String) -> Double? {
    guard let text = one(name) else { return nil }
    guard let value = Double(text) else { fail("mp: --\(name) needs a number, got \(text)") }
    return value
  }
  func pairs(_ name: String) -> [String: String] {
    var result: [String: String] = [:]
    for item in options[name] ?? [] {
      guard let separator = item.firstIndex(of: "=") else { fail("mp: --\(name) needs KEY=VALUE, got \(item)") }
      result[String(item[..<separator])] = String(item[item.index(after: separator)...])
    }
    return result
  }
  func at(_ index: Int, _ what: String) -> String {
    guard index < positional.count else { fail("mp: missing \(what)\n\(usage)", code: 2) }
    return positional[index]
  }
}

// Line-buffered even into a pipe or a file, so `mp events > log` shows each event as it happens.
setvbuf(stdout, nil, _IOLBF, 0)

var words = Array(CommandLine.arguments.dropFirst())
var options = MoonpoolClient.Options()
options.sdk = "mp/\(MoonpoolVersion.current)"
while let first = words.first, first.hasPrefix("--") {
  words.removeFirst()
  switch first {
  case "--home":
    guard !words.isEmpty else { fail("mp: --home needs a directory", code: 2) }
    options.home = URL(fileURLWithPath: words.removeFirst())
  case "--no-start": options.startHelper = false
  case "--help":
    print(usage)
    exit(0)
  case "--version":
    print("mp \(MoonpoolVersion.current)")
    exit(0)
  default: fail("mp: unknown option \(first)\n\(usage)", code: 2)
  }
}
guard let command = words.first else { fail(usage, code: 2) }
words.removeFirst()
if command == "events" { options.events = true }

// `template key` needs no helper: it only hashes its inputs.
if command == "template", words.first == "key" {
  let arguments = Arguments(Array(words.dropFirst()))
  var hash = SHA256()
  // Each part is framed by its length, so ("ab", "c") and ("a", "bc") differ.
  func add(_ data: Data) {
    hash.update(data: Data("\(data.count):".utf8))
    hash.update(data: data)
  }
  for text in arguments.options["with"] ?? [] { add(Data(text.utf8)) }
  for path in arguments.positional {
    guard let data = FileManager.default.contents(atPath: path) else { fail("mp: cannot read \(path)") }
    add(data)
  }
  guard !(arguments.positional.isEmpty && arguments.options["with"] == nil) else { fail("mp: template key needs a file or --with", code: 2) }
  print("sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined())
  exit(0)
}

let client: MoonpoolClient
do { client = try MoonpoolClient(options) } catch { fail("mp: \(error)") }

/// Resolves a VM argument: an id, or the name of exactly one VM.
func resolve(_ reference: String) throws -> String {
  if reference.hasPrefix("vm-") { return reference }
  let listed = try client.call("vm.list")["vms"]?.arrayValue ?? []
  let matches = listed.filter { $0["name"]?.stringValue == reference }.compactMap { $0["id"]?.stringValue }
  guard matches.count == 1 else {
    throw WireError(
      matches.isEmpty ? .notFound : .invalid,
      matches.isEmpty ? "no VM is named \(reference)" : "\(matches.count) VMs are named \(reference)",
      hint: matches.isEmpty ? "mp vm list shows the VMs" : "use an id: \(matches.joined(separator: ", "))")
  }
  return matches[0]
}

func runExec(_ arguments: Arguments) throws -> Never {
  let vm = try resolve(arguments.at(0, "VM"))
  guard !arguments.rest.isEmpty else { fail("mp: vm exec needs a command after --", code: 2) }
  let env = arguments.pairs("env")
  let request = ExecRequest(
    argv: arguments.rest, env: env.isEmpty ? nil : env, cwd: arguments.one("cwd"), user: arguments.one("user"),
    stdin: arguments.flags.contains("stdin") ? true : nil, timeoutMs: arguments.int("timeout").map(Int.init),
    outputCapBytes: arguments.int("cap").map(Int.init), ws: arguments.one("ws"), branch: arguments.one("branch").map { TxRef(parsing: $0) },
    memoryMb: arguments.int("mem-limit").map(UInt64.init), maxPids: arguments.int("max-pids").map(Int.init))
  let exec = try client.exec(vm: vm, request, keepOutput: arguments.flags.contains("keep-output"))
  if arguments.flags.contains("stdin") {
    // Forward this process's stdin until it ends, then close the guest process's stdin.
    let thread = Thread {
      while true {
        let data = FileHandle.standardInput.availableData
        if data.isEmpty { break }
        guard (try? exec.write(data)) != nil else { return }
      }
      try? exec.closeStdin()
    }
    thread.start()
  }
  while true {
    switch try exec.next() {
    case .started: continue
    case .stdout(let data): FileHandle.standardOutput.write(data)
    case .stderr(let data): FileHandle.standardError.write(data)
    case .exit(let status):
      if arguments.flags.contains("json") {
        FileHandle.standardError.write(Data((WireJSON.pretty(status) + "\n").utf8))
      }
      if status.timedOut { exit(124) }
      exit(status.code ?? 128)
    }
  }
}

func vmCommand(_ words: [String]) throws {
  guard let verb = words.first else { fail(usage, code: 2) }
  let arguments = Arguments(Array(words.dropFirst()), flags: ["boot", "stdin", "json", "keep-output", "clear", "live"])
  switch verb {
  case "create":
    guard let template = arguments.one("template") else { fail("mp: vm create needs --template", code: 2) }
    var params: [String: JSONValue] = ["template": .string(template), "name": .string(arguments.one("name") ?? template)]
    if let cpus = arguments.int("cpus") { params["cpus"] = .int(cpus) }
    var memory: [String: JSONValue] = [:]
    if let max = arguments.int("mem") { memory["maxMb"] = .int(max) }
    if let floor = arguments.int("floor") { memory["floorMb"] = .int(floor) }
    if !memory.isEmpty { params["memory"] = .object(memory) }
    if let ttl = arguments.int("ttl") { params["deleteAfterSeconds"] = .int(ttl) }
    if let kernel = arguments.one("kernel") { params["kernel"] = .string(kernel) }
    if let key = arguments.one("idem") { params["idemKey"] = .string(key) }
    let labels = arguments.pairs("label")
    if !labels.isEmpty { params["labels"] = .object(labels.mapValues { .string($0) }) }
    let created = try client.call("vm.create", .object(params))
    show(created)
    if arguments.flags.contains("boot"), let id = created["vm"]?["id"]?.stringValue {
      show(try client.call("vm.boot", ["vm": .string(id)]))
    }
  case "list":
    let labels = arguments.pairs("label")
    show(try client.call("vm.list", labels.isEmpty ? [:] : ["labels": .object(labels.mapValues { .string($0) })]))
  case "boot", "park", "wake", "pause", "resume", "destroy", "stats", "ping":
    show(try client.call("vm.\(verb)", ["vm": .string(try resolve(arguments.at(0, "VM")))]))
  case "exec":
    try runExec(arguments)
  case "fork":
    show(try client.call("vm.fork", [
      "vm": .string(try resolve(arguments.at(0, "VM"))), "count": .int(arguments.int("count") ?? 1),
      "live": .bool(arguments.flags.contains("live")),
    ]))
  case "checkpoint", "rollback":
    show(try client.call("vm.\(verb)", ["vm": .string(try resolve(arguments.at(0, "VM"))), "name": .string(arguments.at(1, "NAME"))]))
  case "ttl":
    guard let seconds = Double(arguments.at(1, "SECONDS")) else { fail("mp: SECONDS must be a number", code: 2) }
    show(try client.call("vm.extendTtl", ["vm": .string(try resolve(arguments.at(0, "VM"))), "deleteAfterSeconds": .double(seconds)]))
  case "copy-in":
    let mode = arguments.one("mode").flatMap { UInt16($0, radix: 8) } ?? 0o644
    show(try client.copyIn(vm: try resolve(arguments.at(0, "VM")), file: arguments.at(1, "LOCAL"), to: arguments.at(2, "GUEST"), mode: mode))
  case "copy-out":
    show(try client.copyOut(vm: try resolve(arguments.at(0, "VM")), arguments.at(1, "GUEST"), to: arguments.at(2, "LOCAL")))
  case "egress":
    try egressCommand(arguments)
  default:
    fail("mp: unknown command vm \(verb)\n\(usage)", code: 2)
  }
}

/// `mp vm egress`: show the policy, or replace it.
func egressCommand(_ arguments: Arguments) throws {
  let vm = try resolve(arguments.at(0, "VM"))
  let changes = arguments.flags.contains("clear") || arguments.options["rules"] != nil || arguments.options["rule"] != nil
  guard changes else {
    show(try client.call("vm.stats", ["vm": .string(vm)])["stats"]?["egress"] ?? .null)
    return
  }
  var rules: [JSONValue] = []
  var budget: [String: JSONValue] = [:]
  func parse(_ text: Data, _ what: String) -> JSONValue {
    do { return try WireJSON.decode(JSONValue.self, from: text) } catch { fail("mp: \(what) is not JSON: \(error)", code: 2) }
  }
  for file in arguments.options["rules"] ?? [] {
    guard let data = FileManager.default.contents(atPath: file) else { fail("mp: cannot read \(file)", code: 2) }
    let value = parse(data, file)
    if let list = value.arrayValue {
      rules += list
    } else if let list = value["rules"]?.arrayValue {
      rules += list
      if let given = value["budget"]?.objectValue { budget = given }
    } else {
      fail(#"mp: \#(file) must hold a JSON array of rules, or {"rules": [...], "budget": {...}}"#, code: 2)
    }
  }
  for text in arguments.options["rule"] ?? [] { rules.append(parse(Data(text.utf8), "--rule")) }
  if arguments.flags.contains("clear") { rules = [] }
  for (option, key) in [("max-requests", "requests"), ("max-bytes-out", "bytesOut"), ("max-bytes-in", "bytesIn")] {
    if let value = arguments.int(option) { budget[key] = .int(value) }
  }
  var params: [String: JSONValue] = ["vm": .string(vm), "rules": .array(rules)]
  if !budget.isEmpty { params["budget"] = .object(budget) }
  show(try client.call("vm.setEgress", .object(params)))
}

/// `mp secret`. A value never travels in the arguments, where `ps` would show it.
func secretCommand(_ words: [String]) throws {
  guard let verb = words.first else { fail(usage, code: 2) }
  let arguments = Arguments(Array(words.dropFirst()))
  switch verb {
  case "set":
    let name = arguments.at(0, "NAME")
    guard arguments.positional.count == 1 else {
      fail("mp: secret set takes the name only; the value comes from stdin, --from-env VAR or --file PATH", code: 2)
    }
    var value: String
    if let variable = arguments.one("from-env") {
      guard let found = ProcessInfo.processInfo.environment[variable] else { fail("mp: the environment has no \(variable)", code: 2) }
      value = found
    } else {
      let data: Data
      if let file = arguments.one("file") {
        guard let contents = FileManager.default.contents(atPath: file) else { fail("mp: cannot read \(file)", code: 2) }
        data = contents
      } else {
        data = FileHandle.standardInput.readDataToEndOfFile()
      }
      guard let text = String(data: data, encoding: .utf8) else { fail("mp: the value is not UTF-8 text", code: 2) }
      value = text
    }
    // The newline that echo, a here-string or an editor adds is not part of the secret.
    if value.hasSuffix("\r\n") { value.removeLast() } else if value.hasSuffix("\n") { value.removeLast() }
    show(try client.call("secret.set", ["name": .string(name), "value": .string(value)]))
  case "list": show(try client.call("secret.list"))
  case "delete": show(try client.call("secret.delete", ["name": .string(arguments.at(0, "NAME"))]))
  default: fail("mp: unknown command secret \(verb)\n\(usage)", code: 2)
  }
}

func wsCommand(_ words: [String]) throws {
  guard let verb = words.first else { fail(usage, code: 2) }
  let arguments = Arguments(Array(words.dropFirst()))
  let vm = JSONValue.string(try resolve(arguments.at(0, "VM")))
  switch verb {
  case "open":
    show(try client.call("ws.open", ["vm": vm, "path": .string(arguments.at(1, "PATH"))]))
  case "begin":
    show(try client.call("ws.begin", ["vm": vm, "ws": .string(arguments.at(1, "WS")), "name": .string(arguments.at(2, "NAME"))]))
  case "commit", "diff", "log":
    show(try client.call("ws.\(verb)", ["vm": vm, "ws": .string(arguments.at(1, "WS"))]))
  case "rollback":
    var params: [String: JSONValue] = ["vm": vm, "ws": .string(arguments.at(1, "WS"))]
    if arguments.positional.count > 2 { params["to"] = TxRef(parsing: arguments.positional[2]).json }
    show(try client.call("ws.rollback", .object(params)))
  case "changed-since":
    show(try client.call("ws.changedSince", ["vm": vm, "ws": .string(arguments.at(1, "WS")), "tx": TxRef(parsing: arguments.at(2, "NAME")).json]))
  case "branch":
    guard let count = Int64(arguments.at(2, "COUNT")) else { fail("mp: COUNT must be a number", code: 2) }
    var params: [String: JSONValue] = ["vm": vm, "ws": .string(arguments.at(1, "WS")), "count": .int(count)]
    if let cpusEach = arguments.double("cpus-each") { params["cpusEach"] = .double(cpusEach) }
    show(try client.call("ws.branch", .object(params)))
  case "export":
    guard case .string(let id) = vm else { fail("mp: bad VM") }
    show(try client.export(vm: id, ws: arguments.at(1, "WS"), tx: TxRef(parsing: arguments.at(2, "TX")), to: arguments.at(3, "OUT")))
  default:
    fail("mp: unknown command ws \(verb)\n\(usage)", code: 2)
  }
}

/// `mp verify`: the checks are the `--check` values (each a JSON array) and then the argument lists after
/// each `--`.
func verifyCommand(_ words: [String]) throws -> Never {
  let arguments = Arguments(words, flags: ["run-all", "no-protect"])
  guard let template = arguments.one("template") else { fail("mp: verify needs --template", code: 2) }
  var checks: [[String]] = []
  for text in arguments.options["check"] ?? [] {
    guard let argv = try? WireJSON.decode([String].self, from: Data(text.utf8)), !argv.isEmpty else {
      fail(#"mp: --check needs a JSON array of strings, like '["npm","test"]', got \#(text)"#, code: 2)
    }
    checks.append(argv)
  }
  checks += arguments.rest.split(separator: "--", omittingEmptySubsequences: true).map(Array.init)
  guard !checks.isEmpty else { fail("mp: verify needs at least one check: --check JSON-ARGV, or -- ARGV...", code: 2) }
  let env = arguments.pairs("env")
  // --protect PATH (repeatable) sets the protected prefixes; --no-protect turns protection off;
  // neither uses the default (node_modules).
  let protectedPaths: [String]? = arguments.flags.contains("no-protect") ? [] : arguments.options["protect"]
  let request = VerifyRequest(
    template: template, patch: arguments.one("patch").map { URL(fileURLWithPath: $0).standardizedFileURL.path },
    path: arguments.one("path"), base: arguments.one("base"), checks: checks, env: env.isEmpty ? nil : env, cwd: arguments.one("cwd"),
    cpus: arguments.int("cpus").map(Int.init), memoryMb: arguments.int("mem").flatMap { UInt64(exactly: $0) },
    timeoutMs: arguments.int("timeout").map(Int.init), outputCapBytes: arguments.int("cap").map(Int.init),
    runAll: arguments.flags.contains("run-all") ? true : nil, idemKey: arguments.one("idem"),
    protectedPaths: protectedPaths)
  let result = try client.verify(request)
  print(WireJSON.pretty(result))
  exit(result.passed ? 0 : 1)
}

func outputCommand(_ words: [String]) throws {
  let arguments = Arguments(words, flags: ["json"])
  let ref = arguments.at(0, "REF")
  let stream = arguments.one("stream") ?? "stdout"
  var offset = UInt64(clamping: arguments.int("offset") ?? 0)
  var left = arguments.int("limit").map(Int.init)
  if arguments.flags.contains("json") {
    print(WireJSON.pretty(try client.output(ref: ref, stream: stream, offset: offset, limit: left)))
    return
  }
  while left ?? 1 > 0 {
    let page = try client.output(ref: ref, stream: stream, offset: offset, limit: left, base64: true)
    FileHandle.standardOutput.write(Data(base64Encoded: page.base64 ?? "") ?? Data())
    offset += UInt64(page.bytes)
    if let remaining = left { left = remaining - page.bytes }
    if page.eof || page.bytes == 0 { break }
  }
}

do {
  switch command {
  case "verify":
    try verifyCommand(words)
  case "output":
    try outputCommand(words)
  case "hello":
    show(try JSONValue(encoding: client.hello))
  case "capacity":
    show(try client.call("capacity.get"))
  case "gc":
    show(try client.call("gc.run"))
  case "events":
    while let event = try client.nextEvent() { print(WireJSON.pretty(event.body)) }
  case "call":
    guard let method = words.first else { fail("mp: call needs a method", code: 2) }
    var params: JSONValue = [:]
    if words.count > 1 {
      do { params = try WireJSON.decode(JSONValue.self, from: Data(words[1].utf8)) } catch { fail("mp: the params are not JSON: \(error)", code: 2) }
    }
    show(try client.call(method, params))
  case "template":
    guard let verb = words.first else { fail(usage, code: 2) }
    let arguments = Arguments(Array(words.dropFirst()))
    switch verb {
    case "create":
      var from: [String: JSONValue] = [:]
      if let disk = arguments.one("disk") { from["disk"] = .string(URL(fileURLWithPath: disk).standardizedFileURL.path) }
      if let vm = arguments.one("vm") { from["vm"] = .string(try resolve(vm)) }
      var params: [String: JSONValue] = ["name": .string(arguments.at(0, "NAME")), "from": .object(from)]
      if let key = arguments.one("key") { params["key"] = .string(key) }
      show(try client.call("template.create", .object(params)))
    case "list": show(try client.call("template.list"))
    case "delete": show(try client.call("template.delete", ["name": .string(arguments.at(0, "NAME"))]))
    default: fail("mp: unknown command template \(verb)\n\(usage)", code: 2)
    }
  case "vm":
    try vmCommand(words)
  case "ws":
    try wsCommand(words)
  case "secret":
    try secretCommand(words)
  default:
    fail("mp: unknown command \(command)\n\(usage)", code: 2)
  }
} catch let error as WireError {
  var message = "mp: \(error.code.rawValue): \(error.message)"
  if let hint = error.hint { message += "\n    hint: \(hint)" }
  fail(message)
} catch {
  fail("mp: \(error)")
}

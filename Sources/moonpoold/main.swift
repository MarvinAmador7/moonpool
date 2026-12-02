import Foundation
import Moonpool
import MoonpoolHelper

// moonpoold: the Moonpool helper. Serves <home>/run/moonpool.sock until it is idle or told to stop.

func fail(_ message: String, code: Int32 = 1) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(code)
}

let usage = """
  usage: moonpoold [--home DIR] [--idle-exit SECONDS | --no-idle-exit] [--reserve-mb N]
                   [--balloon-before-park] [--no-reclaim] [--reclaim-margin-mb N]
                   [--reclaim-headroom-mb N] [--skip-entitlement-check]
         moonpoold --version

    --home DIR               the store (default: $MOONPOOL_HOME, else ~/.moonpool); must be on APFS
    --idle-exit SECONDS      exit after this long with no VM running and no request (default 120)
    --no-idle-exit           never exit when idle
    --reserve-mb N           host memory kept out of the VM budget (default 4096)
    --balloon-before-park    squeeze a VM to its floor before saving its state
    --no-reclaim             do not squeeze idle VMs; hold each VM at its max until parked
    --reclaim-margin-mb N    footprint over working set before an idle VM is squeezed (default 256)
    --reclaim-headroom-mb N  slack left above the guest's working set when squeezing (default 128)
  """

var home = ProcessInfo.processInfo.environment["MOONPOOL_HOME"].map { URL(fileURLWithPath: $0) }
var config = HelperConfig()
var options = MoonpoolOptions()
var checkEntitlement = true
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
  let argument = arguments.removeFirst()
  func value() -> String {
    guard !arguments.isEmpty else { fail("moonpoold: \(argument) needs a value\n\(usage)", code: 2) }
    return arguments.removeFirst()
  }
  switch argument {
  case "--home": home = URL(fileURLWithPath: value())
  case "--idle-exit":
    guard let seconds = Double(value()), seconds > 0 else { fail("moonpoold: --idle-exit needs a positive number of seconds", code: 2) }
    config.idleExit = .milliseconds(Int64(seconds * 1000))
  case "--no-idle-exit": config.idleExit = nil
  case "--reserve-mb":
    guard let megabytes = UInt64(value()) else { fail("moonpoold: --reserve-mb needs a number", code: 2) }
    options.reserve = .mib(megabytes)
  case "--balloon-before-park": options.balloonBeforePark = true
  case "--no-reclaim": options.reclaim.enabled = false
  case "--reclaim-margin-mb":
    guard let megabytes = UInt64(value()) else { fail("moonpoold: --reclaim-margin-mb needs a number", code: 2) }
    options.reclaim.margin = .mib(megabytes)
  case "--reclaim-headroom-mb":
    guard let megabytes = UInt64(value()) else { fail("moonpoold: --reclaim-headroom-mb needs a number", code: 2) }
    options.reclaim.headroom = .mib(megabytes)
  case "--skip-entitlement-check": checkEntitlement = false
  case "--help", "-h":
    print(usage)
    exit(0)
  case "--version":
    print("moonpoold \(Moonpool.version)")
    exit(0)
  default: fail("moonpoold: unknown argument \(argument)\n\(usage)", code: 2)
  }
}

if checkEntitlement && !Entitlement.isPresent {
  let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
  fail(Entitlement.resignInstructions(executable: executable), code: 78)
}

// A client that goes away must not kill the helper.
signal(SIGPIPE, SIG_IGN)

let pool: Moonpool
let server: HelperServer
do {
  pool = try Moonpool(home: home, options: options)
  server = HelperServer(pool: pool, config: config)
  try server.start()
} catch {
  fail("moonpoold: \(error)")
}
FileHandle.standardError.write(Data("moonpoold: serving \(server.socketPath)\n".utf8))

// SIGTERM and SIGINT stop the VMs and remove the socket before the exit.
var sources: [any DispatchSourceSignal] = []
for number in [SIGTERM, SIGINT] {
  signal(number, SIG_IGN)
  let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
  source.setEventHandler { Task { await server.stop(reason: "signal \(number)") } }
  source.resume()
  sources.append(source)
}

Task {
  let reason = await server.waitUntilStopped()
  FileHandle.standardError.write(Data("moonpoold: stopped (\(reason))\n".utf8))
  exit(0)
}

// Virtualization.framework is driven from the main queue. The run loop keeps the main queue on the main
// thread, which is what the main actor expects; dispatchMain() would hand the queue to other threads.
RunLoop.main.run()
fail("moonpoold: the main run loop ended")

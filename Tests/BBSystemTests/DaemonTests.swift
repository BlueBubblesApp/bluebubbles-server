//  DaemonTests
//  The tunnel supervisor, driven against real processes.
//
//  `/bin/sh` stands in for ngrok. That is not a shortcut: the things worth testing here are
//  process lifecycle and output scraping, and a fake process double would only prove the
//  double behaves as I imagined. A real process that prints and exits exercises the pipe
//  handling, the termination handler, and the readiness race for real.

import BBCore
import BBHostInfo
import BBServiceKit
import BBTestCore
import Foundation
import Testing

@testable import BBProxy

/// A daemon that prints the given lines and then waits, or exits.
private func shellDaemon(
  script: String,
  name: String = "test-daemon"
) -> DaemonConfiguration {
  DaemonConfiguration(
    name: name,
    executablePath: "/bin/sh",
    arguments: ["-c", script]
  )
}

/// A ledger in a throwaway directory.
///
/// NEVER `.shared`, whose file lives in the real
/// `~/Library/Application Support/bluebubbles-server`: these tests spawn actual processes, and
/// would record their pids into the file a real server reaps from and SIGTERMs. A `swift test`
/// run was observed modifying it. `DaemonProcess` takes the ledger with no default, and this
/// is what these suites pass.
private func throwawayLedger() -> DaemonLedger {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("bb-daemon-\(UUID().uuidString)", isDirectory: true)
  try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  return DaemonLedger(file: directory.appendingPathComponent("daemons.json"))
}

@Suite("Daemon lifecycle", .serialized)
struct DaemonLifecycleTests {

  /// The core of every tunnel: run a binary, watch its output, pull a URL out.
  @Test("A readiness signal extracts a value from the output")
  func readinessExtractsValue() async throws {
    let daemon = DaemonProcess(
      configuration: shellDaemon(
        script: "echo 'starting up'; echo 'url=https://example.ngrok-free.app'; sleep 20"
      ), ledger: throwawayLedger())
    let signal = ReadinessSignal(timeout: .seconds(10)) { line in
      guard let range = line.range(of: "url=") else { return nil }
      return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
    }

    let url = try await daemon.start(waitingFor: signal)
    #expect(url == "https://example.ngrok-free.app")
    #expect(await daemon.isRunning)
    await daemon.stop()
  }

  /// A tunnel binary that dies before printing a URL has failed to start, and its own
  /// output is the only useful explanation anyone will get: "exited with 1" is not one.
  @Test("An early exit surfaces the daemon's own output")
  func earlyExitCarriesOutput() async {
    let daemon = DaemonProcess(
      configuration: shellDaemon(
        script: "echo 'ERR_NGROK_108: your authtoken is invalid' >&2; exit 1"
      ), ledger: throwawayLedger())
    let signal = ReadinessSignal(timeout: .seconds(10)) { line in
      line.contains("url=") ? line : nil
    }

    do {
      _ = try await daemon.start(waitingFor: signal)
      Issue.record("expected a failure")
    } catch let error as DaemonError {
      guard case .exitedBeforeReady(let code, let output) = error else {
        Issue.record("expected exitedBeforeReady, got \(error)")
        return
      }
      #expect(code == 1)
      // The actual cause, not a status code.
      #expect(output.contains("ERR_NGROK_108"))
    } catch {
      Issue.record("unexpected error: \(error)")
    }
  }

  /// A daemon that starts but never announces itself must not hang the server forever.
  @Test("A daemon that never signals readiness times out")
  func readinessTimeout() async {
    let daemon = DaemonProcess(
      configuration: shellDaemon(script: "sleep 20"), ledger: throwawayLedger())
    let signal = ReadinessSignal(timeout: .milliseconds(300)) { _ in nil }

    do {
      _ = try await daemon.start(waitingFor: signal)
      Issue.record("expected a timeout")
    } catch let error as DaemonError {
      guard case .readyTimeout = error else {
        Issue.record("expected readyTimeout, got \(error)")
        return
      }
    } catch {
      Issue.record("unexpected error: \(error)")
    }
    await daemon.stop()
  }

  /// Left running after a timeout, the daemon held the slot, so the next start returned nil
  /// without launching anything and a tunnel's reconnect loop read that as success.
  @Test("A daemon that timed out is stopped, and the next start launches a fresh one")
  func timedOutDaemonIsStopped() async throws {
    let daemon = DaemonProcess(
      configuration: shellDaemon(script: "sleep 20"), ledger: throwawayLedger())
    let silent = ReadinessSignal(timeout: .milliseconds(300)) { _ in nil }

    await #expect(throws: DaemonError.self) { _ = try await daemon.start(waitingFor: silent) }
    #expect(await !daemon.isRunning, "the daemon that never became ready is still running")

    // The slot is free: the same daemon launches again rather than answering nil.
    _ = try await daemon.start()
    #expect(await daemon.isRunning)
    await daemon.stop()
  }

  @Test("A missing executable is reported by path")
  func missingExecutable() async {
    let daemon = DaemonProcess(
      configuration: DaemonConfiguration(
        name: "absent", executablePath: "/nope/not-a-binary"
      ), ledger: throwawayLedger())
    await #expect(throws: DaemonError.executableMissing(path: "/nope/not-a-binary")) {
      _ = try await daemon.start()
    }
  }

  @Test("Stopping terminates the process")
  func stopTerminates() async throws {
    let daemon = DaemonProcess(
      configuration: shellDaemon(script: "sleep 20"), ledger: throwawayLedger())
    _ = try await daemon.start()
    #expect(await daemon.isRunning)

    await daemon.stop()
    #expect(await !daemon.isRunning)
  }

  /// cloudflared runs helpers and a shell wrapper has a child: signaling the daemon alone
  /// left them running, holding the pipe and the session. And the premise the group signal
  /// rests on, that `Process` makes the daemon lead a group that is not ours, is asserted
  /// here rather than trusted: if it stops holding, `stop` quietly falls back to the pid.
  @Test("Stopping ends what the daemon spawned, and nothing outside its own group")
  func stopEndsTheTree() async throws {
    let daemon = DaemonProcess(
      configuration: shellDaemon(script: "sleep 30 & echo \"pids=$$ $!\"; wait"),
      ledger: throwawayLedger())
    let signal = ReadinessSignal(timeout: .seconds(10)) { line in
      guard let range = line.range(of: "pids=") else { return nil }
      return String(line[range.upperBound...])
    }
    let reported = try #require(try await daemon.start(waitingFor: signal))
    let pids = reported.split(separator: " ").compactMap { pid_t($0) }
    try #require(pids.count == 2)
    let (shell, child) = (pids[0], pids[1])

    #expect(DaemonProcess.leadsOwnGroup(shell), "the daemon shares a group with this process")
    #expect(getpgid(child) == shell, "the shell's child is not in the daemon's group")

    await daemon.stop()
    try await waitUntil("the daemon's child to exit after the stop") {
      !DaemonLedger.isAlive(child)
    }
    #expect(!DaemonLedger.isAlive(child), "the daemon's child outlived the stop")
  }

  /// Both streams are merged because these binaries print their URL to one and their errors
  /// to the other, and which is which differs between them and between versions.
  @Test("Output is captured from both stdout and stderr")
  func capturesBothStreams() async throws {
    let daemon = DaemonProcess(
      configuration: shellDaemon(script: "echo out; echo err >&2; sleep 5"),
      ledger: throwawayLedger())
    _ = try await daemon.start()

    let output = try await waitFor("both lines of output") {
      let output = await daemon.recentOutput
      return output.count >= 2 ? output : nil
    }
    #expect(output.contains("out"))
    #expect(output.contains("err"))
    await daemon.stop()
  }

  /// A read returns whatever the pipe holds, not a line. Split per read, the first half of
  /// this URL matched as a complete line and was published as the tunnel's address.
  @Test("A line that arrives across two reads is matched whole")
  func lineSplitAcrossReadsIsReassembled() async throws {
    let daemon = DaemonProcess(
      configuration: shellDaemon(
        script: "printf 'url=https://split'; sleep 0.5; printf '.example.com\\n'; sleep 20"
      ), ledger: throwawayLedger())
    let signal = ReadinessSignal(timeout: .seconds(10)) { Tunnels.ngrokAddress(in: $0) }

    let url = try await daemon.start(waitingFor: signal)
    #expect(url == "https://split.example.com")
    #expect(await daemon.recentOutput == ["url=https://split.example.com"])
    await daemon.stop()
  }

  /// Held back for its newline, the last thing a daemon printed before dying would be lost
  /// when no newline came. It is usually the explanation.
  @Test("Output with no trailing newline is still reported when the daemon exits")
  func unterminatedLastLineIsFlushedAtExit() async {
    let daemon = DaemonProcess(
      configuration: shellDaemon(script: "echo starting; printf 'ERR_TEST: last words'; exit 3"),
      ledger: throwawayLedger())
    let signal = ReadinessSignal(timeout: .seconds(10)) { _ in nil }

    do {
      _ = try await daemon.start(waitingFor: signal)
      Issue.record("expected a failure")
    } catch let error as DaemonError {
      guard case .exitedBeforeReady(let code, let output) = error else {
        Issue.record("expected exitedBeforeReady, got \(error)")
        return
      }
      #expect(code == 3)
      #expect(output.contains("ERR_TEST: last words"), "output was \(output)")
    } catch {
      Issue.record("unexpected error: \(error)")
    }
  }

  /// The termination handler reaches the actor through a `Task`, so it can land after its
  /// process was stopped and a new one started. It must not take the NEW process down with
  /// it: cleared, removed from the ledger and reported as an unexpected exit.
  @Test("Reading stops when the daemon's output closes, rather than spinning at EOF")
  func readingStopsAtEndOfFile() async throws {
    let pipe = Pipe()
    let reader = pipe.fileHandleForReading
    let buffer = PipeBuffer()
    let arrivals = Locked(0)
    buffer.follow(reader) { arrivals.withLock { $0 += 1 } }

    try pipe.fileHandleForWriting.write(contentsOf: Data("last words\n".utf8))
    try await waitUntil("the write was read") { arrivals.value == 1 }
    try pipe.fileHandleForWriting.close()

    // A pipe at EOF is always readable, so a handler still installed is called without end.
    try await waitUntil("the handler removed itself") { reader.readabilityHandler == nil }
    #expect(arrivals.value == 1, "a read that found nothing was reported as output")
    #expect(buffer.take() == Data("last words\n".utf8))
  }

  @Test("A late termination from a previous process leaves the current one alone")
  func staleTerminationIsIgnored() async throws {
    let ledger = throwawayLedger()
    let daemon = DaemonProcess(
      configuration: shellDaemon(script: "sleep 20"), ledger: ledger)
    let exits = Locked(0)
    await daemon.onTermination { _ in exits.withLock { $0 += 1 } }

    _ = try await daemon.start()
    let previous = await daemon.currentGeneration
    await daemon.stop()
    _ = try await daemon.start()
    #expect(await daemon.currentGeneration != previous)

    // The first process's termination, delivered after the second has started.
    await daemon.handleTermination(code: 0, generation: previous)

    #expect(await daemon.isRunning, "the current process was torn down by its predecessor")
    #expect(ledger.entries().count == 1, "the current process was removed from the ledger")
    #expect(exits.value == 0, "a stale termination was reported as an unexpected exit")
    await daemon.stop()
  }
}

@Suite("Tunnel URL extraction")
struct TunnelParsingTests {

  private static let tunnel = ServiceIdentifier("app.test.proxy.tunnel")

  /// ngrok's own API URL also appears in its log, so matching bare "https" yields a tunnel
  /// to nowhere. The `url=` key is what distinguishes them.
  @Test("ngrok's logfmt URL is matched by key, not by scheme")
  func ngrokParsing() {
    // The matcher the ngrok tunnel's readiness signal calls, called here directly rather
    // than restated: a copy of the parser in the test would pass whatever the real one did.
    let started =
      "t=2026-01-01T00:00:00+0000 lvl=info msg=\"started tunnel\" url=https://abcd.ngrok-free.app"
    #expect(Tunnels.ngrokAddress(in: started) == "https://abcd.ngrok-free.app")

    // The line that names ngrok's own API endpoint is not the tunnel's address.
    let api =
      "t=2026-01-01T00:00:00+0000 lvl=info msg=\"starting web service\" "
      + "addr=127.0.0.1:4040 allow_hosts=[] api=https://api.ngrok.com"
    #expect(Tunnels.ngrokAddress(in: api) == nil)
    #expect(Tunnels.ngrokAddress(in: "url=http://plain.example.com") == nil)
  }

  /// The three tunnels differ only in configuration, which is the point of unifying them.
  @Test("Each tunnel declares whether it needs periodic refreshing")
  func refreshRequirements() {
    let ledger = throwawayLedger()
    // ngrok's free tier expires sessions; the others do not.
    #expect(
      Tunnels.ngrok(identifier: Self.tunnel, executablePath: "/bin/sh", port: 1, ledger: ledger)
        .requiresRefresh)
    #expect(
      !Tunnels.cloudflare(
        identifier: Self.tunnel, executablePath: "/bin/sh", port: 1,
        options: CloudflareOptions(configFile: "/dev/null"),
        ledger: ledger
      ).requiresRefresh)
    #expect(
      !Tunnels.zrok(identifier: Self.tunnel, executablePath: "/bin/sh", port: 1, ledger: ledger)
        .requiresRefresh)
  }
}

@Suite("Cloudflare arguments")
struct CloudflareArgumentTests {

  /// The regression that motivated all of this: cloudflared reads `~/.cloudflared/config.yml`
  /// unless told otherwise, and Cloudflare documents quick tunnels as unsupported when it
  /// finds one. A user running cloudflared for something else had this server's DEFAULT
  /// connection method fail with nothing on screen to explain it.
  @Test("A configuration file is always specified")
  func configAlwaysPassed() {
    let arguments = CloudflareOptions(configFile: "/tmp/bb/config.yml")
      .arguments(forwardingTo: 1234)

    guard let index = arguments.firstIndex(of: "--config") else {
      Issue.record("cloudflared was left to find its own configuration")
      return
    }
    #expect(arguments[index + 1] == "/tmp/bb/config.yml")
  }

  /// Anything the user left alone must not appear at all. A flag beats a config file, so
  /// restating cloudflared's own default as a flag would silently overrule whatever the user
  /// had set in a configuration file they imported.
  @Test("Defaults are omitted rather than restated")
  func defaultsAreOmitted() {
    let arguments = CloudflareOptions(configFile: "/tmp/config.yml")
      .arguments(forwardingTo: 1234)

    #expect(!arguments.contains("--protocol"))
    #expect(!arguments.contains("--edge-ip-version"))
    #expect(!arguments.contains("--region"))
    #expect(!arguments.contains("--loglevel"))
  }

  @Test("An explicit choice is passed through")
  func explicitChoicesArePassed() {
    let arguments = CloudflareOptions(
      configFile: "/tmp/config.yml",
      transportProtocol: "http2",
      edgeIPVersion: "6",
      region: "us",
      verboseLogging: true
    ).arguments(forwardingTo: 1234)

    #expect(arguments.contains("--protocol"))
    #expect(arguments.contains("http2"))
    #expect(arguments.contains("--edge-ip-version"))
    #expect(arguments.contains("6"))
    #expect(arguments.contains("--region"))
    #expect(arguments.contains("us"))
    #expect(arguments.contains("--loglevel"))
    #expect(arguments.contains("debug"))
  }

  /// "Serve over HTTPS" makes the local server speak TLS. The origin URL was hardcoded to
  /// http, so turning that setting on left cloudflared retrying against a port that would
  /// never answer it in plaintext.
  @Test("The origin scheme follows this server's own TLS setting")
  func originSchemeFollowsTLS() {
    let plain = CloudflareOptions(configFile: "/tmp/config.yml")
      .arguments(forwardingTo: 1234)
    #expect(plain.contains("http://localhost:1234"))
    #expect(!plain.contains("--no-tls-verify"))

    let secured = CloudflareOptions(configFile: "/tmp/config.yml", originUsesTLS: true)
      .arguments(forwardingTo: 1234)
    #expect(secured.contains("https://localhost:1234"))
    // The certificate on loopback is self-signed or privately imported; verifying it would
    // be checking this Mac against itself.
    #expect(secured.contains("--no-tls-verify"))
  }

  /// The one that matters most. A process's arguments are world-readable on macOS, so a
  /// token on the command line hands control of the user's tunnel to every account on the
  /// machine. It travels in the environment, which reading requires root.
  @Test("The tunnel token never appears on the command line")
  func tokenIsNotAnArgument() {
    let secret = "eyJhIjoiSECRETVALUE"
    let options = CloudflareOptions(
      configFile: "/tmp/config.yml",
      mode: .token,
      token: secret,
      hostname: "messages.example.com"
    )

    let arguments = options.arguments(forwardingTo: 1234)
    #expect(!arguments.contains("--token"))
    for argument in arguments {
      #expect(!argument.contains(secret))
    }
    // It has to reach cloudflared somehow, and this is the documented way.
    #expect(options.environment["TUNNEL_TOKEN"] == secret)
  }

  /// Nothing is put in the environment for the modes that have no token, so a stale value
  /// cannot leak into a quick tunnel after someone switches back.
  @Test("Only a token tunnel carries a token in its environment")
  func environmentIsEmptyWithoutAToken() {
    #expect(CloudflareOptions(configFile: "/c.yml").environment.isEmpty)
    #expect(
      CloudflareOptions(configFile: "/c.yml", mode: .configuration, token: "leftover")
        .environment.isEmpty)
    #expect(
      CloudflareOptions(configFile: "/c.yml", mode: .token, token: "")
        .environment.isEmpty)
  }

  /// cloudflared declares the token and credentials flags on `tunnel run`, and a quick
  /// tunnel takes no subcommand at all. A flag on the wrong side of the subcommand is a
  /// usage error, not something it quietly tolerates.
  @Test("Named tunnels use the run subcommand and quick tunnels do not")
  func subcommandPlacement() {
    let quick = CloudflareOptions(configFile: "/c.yml").arguments(forwardingTo: 80)
    #expect(!quick.contains("run"))

    for mode in [CloudflareOptions.Mode.token, .configuration] {
      let arguments = CloudflareOptions(
        configFile: "/c.yml", mode: mode, token: "t", hostname: "h.example.com"
      ).arguments(forwardingTo: 80)

      guard let run = arguments.firstIndex(of: "run") else {
        Issue.record("\(mode) should run a named tunnel")
        return
      }
      // Global flags before the subcommand, origin flags after it.
      guard let config = arguments.firstIndex(of: "--config"),
        let url = arguments.firstIndex(of: "--url")
      else {
        Issue.record("expected both --config and --url")
        return
      }
      #expect(config < run)
      #expect(url > run)
    }
  }

  /// A quick tunnel's address is scraped, so there is nothing to announce in advance.
  @Test("A quick tunnel announces no address of its own")
  func quickTunnelHasNoAnnouncedAddress() {
    #expect(CloudflareOptions(configFile: "/tmp/config.yml").publishedAddress == nil)
    // Not even if a hostname is left over from a mode the user has since switched away
    // from: a quick tunnel's address is whatever cloudflared invents, and publishing a
    // stale hostname would point every client somewhere that is not serving them.
    #expect(
      CloudflareOptions(configFile: "/c.yml", hostname: "stale.example.com")
        .publishedAddress == nil)
    #expect(
      CloudflareOptions(configFile: "/c.yml", mode: .token, hostname: "   ")
        .publishedAddress == nil)
  }

  /// A tunnel the user configured themselves never prints its hostname, so the one they
  /// typed IS the address: normalized the way `DynamicDNSProxy` normalizes its own.
  @Test("A user's own hostname is published as https")
  func hostnameIsNormalized() {
    #expect(
      CloudflareOptions(
        configFile: "/c.yml", mode: .token, hostname: "messages.example.com"
      ).publishedAddress == "https://messages.example.com")
    // A scheme the user typed is left alone rather than doubled.
    #expect(
      CloudflareOptions(
        configFile: "/c.yml", mode: .configuration, hostname: "http://inside.lan"
      ).publishedAddress == "http://inside.lan")
  }
}

/// Config-file mode hands the tunnel's settings to the user's own `config.yml`.
///
/// The UI grays those fields out; this is the half that makes the graying true. A flag beats
/// a config file, so continuing to pass them would leave the controls looking locked while
/// still overriding the file they say is in charge.
@Suite("Cloudflare config-file mode")
struct CloudflareConfigModeTests {

  private func arguments(mode: CloudflareOptions.Mode) -> [String] {
    CloudflareOptions(
      configFile: "/tmp/config.yml",
      mode: mode,
      hostname: mode == .quick ? "" : "messages.example.com",
      transportProtocol: "http2",
      edgeIPVersion: "6",
      region: "us",
      verboseLogging: true
    ).arguments(forwardingTo: 1234)
  }

  @Test("Tunnel settings are not passed when a config file owns them")
  func tunnelSettingsAreOmittedInConfigMode() {
    let arguments = arguments(mode: .configuration)

    #expect(!arguments.contains("--protocol"))
    #expect(!arguments.contains("--edge-ip-version"))
    #expect(!arguments.contains("--region"))
  }

  @Test("The same settings are passed in the other modes")
  func tunnelSettingsArePassedOtherwise() {
    // The omission has to be specific to config mode, or this is just a regression in
    // the advanced settings.
    for mode in [CloudflareOptions.Mode.quick, .token] {
      let arguments = arguments(mode: mode)
      #expect(arguments.contains("--protocol"), "\(mode) should pass --protocol")
      #expect(arguments.contains("--edge-ip-version"), "\(mode) should pass --edge-ip-version")
      #expect(arguments.contains("--region"), "\(mode) should pass --region")
    }
  }

  @Test("Verbose logging still works in config-file mode")
  func verboseLoggingSurvivesConfigMode() {
    // Deliberately exempt. Verbose logging is not tunnel configuration: it is how
    // somebody diagnoses a tunnel that will not start, which is exactly when a
    // config-file user needs it and the worst moment to make them edit YAML and restart.
    #expect(arguments(mode: .configuration).contains("--loglevel"))
  }

  @Test("The config file itself is still passed")
  func configFileIsStillPassed() {
    let arguments = arguments(mode: .configuration)
    #expect(arguments.contains("--config"))
    #expect(arguments.contains("/tmp/config.yml"))
  }
}

@Suite("ngrok arguments")
struct NgrokArgumentTests {

  /// The one that matters most, and it was wrong. A process's arguments are world-readable
  /// on macOS, so `--authtoken <secret>` handed control of the user's ngrok account to every
  /// other account on the machine. `NGROK_AUTHTOKEN` is ngrok's own variable for this, and
  /// reading another user's environment requires root.
  @Test("The authtoken never appears on the command line")
  func authTokenIsNotAnArgument() {
    let secret = "2abcSECRETTOKENvalue"
    let options = NgrokOptions(authToken: secret)

    let arguments = options.arguments(forwardingTo: 1234)
    #expect(!arguments.contains("--authtoken"))
    for argument in arguments {
      #expect(!argument.contains(secret))
    }
    #expect(options.environment["NGROK_AUTHTOKEN"] == secret)
  }

  /// Nothing in the environment without one, so a blank field cannot set an empty variable
  /// that ngrok would then prefer over its own configuration file.
  @Test("An empty token puts nothing in the environment")
  func emptyTokenIsNotExported() {
    #expect(NgrokOptions().environment.isEmpty)
    #expect(NgrokOptions(authToken: "   ").environment.isEmpty)
  }

  /// Anything left alone must not appear. A flag beats `ngrok.yml`, so restating ngrok's own
  /// default as a flag would silently overrule whatever the user had configured there.
  @Test("Defaults are omitted rather than restated")
  func defaultsAreOmitted() {
    let arguments = NgrokOptions(authToken: "t").arguments(forwardingTo: 1234)

    #expect(!arguments.contains("--region"))
    #expect(!arguments.contains("--domain"))
    #expect(!arguments.contains("--host-header"))
    #expect(!arguments.contains("--inspect=false"))
    #expect(!arguments.contains("--traffic-policy-file"))
    #expect(!arguments.contains("--log-level"))
  }

  @Test("An explicit choice is passed through")
  func explicitChoicesArePassed() {
    let arguments = NgrokOptions(
      authToken: "t",
      region: "eu",
      domain: "messages.example.com",
      hostHeader: "rewrite",
      disableInspection: true,
      trafficPolicyFile: "/tmp/policy.yml",
      verboseLogging: true
    ).arguments(forwardingTo: 1234)

    #expect(arguments.contains("--region"))
    #expect(arguments.contains("eu"))
    #expect(arguments.contains("--domain"))
    #expect(arguments.contains("messages.example.com"))
    #expect(arguments.contains("--host-header"))
    #expect(arguments.contains("rewrite"))
    // One token, not two: `--inspect false` would be parsed as a flag plus a positional.
    #expect(arguments.contains("--inspect=false"))
    #expect(arguments.contains("--traffic-policy-file"))
    #expect(arguments.contains("/tmp/policy.yml"))
    #expect(arguments.contains("--log-level"))
    #expect(arguments.contains("debug"))
  }

  /// Only HTTP endpoints, and that is a decision rather than an omission: the Electron
  /// server offered TCP and then forced the setting back to `http` on every launch, because
  /// a bare host and port is not something a BlueBubbles client can connect to.
  @Test("Only an HTTP endpoint is ever requested")
  func onlyHTTPEndpoints() {
    #expect(NgrokOptions(authToken: "t").arguments(forwardingTo: 1234).first == "http")
  }

  /// The same bug Cloudflare had. "Serve over HTTPS" makes the local server speak TLS, and a
  /// bare port means plaintext, so turning that on left ngrok forwarding into a socket that
  /// would never answer it.
  @Test("The origin scheme follows this server's own TLS setting")
  func originSchemeFollowsTLS() {
    #expect(
      NgrokOptions(authToken: "t").arguments(forwardingTo: 1234)
        .contains("http://localhost:1234"))
    #expect(
      NgrokOptions(authToken: "t", originUsesTLS: true).arguments(forwardingTo: 1234)
        .contains("https://localhost:1234"))
  }
}

@Suite("zrok arguments")
struct ZrokArgumentTests {

  /// Without a reserved token zrok makes a throwaway share, which is what an install that
  /// has never reserved anything should get.
  @Test("An unreserved share is public and proxied")
  func publicShare() {
    let arguments = ZrokOptions().arguments(forwardingTo: 1234)
    #expect(arguments.starts(with: ["share", "public", "http://localhost:1234"]))
    #expect(arguments.contains("--backend-mode"))
    #expect(arguments.contains("proxy"))
    #expect(arguments.contains("--headless"))
    #expect(!arguments.contains("--insecure"))
  }

  /// A reserved share already knows its backend mode from when it was reserved;
  /// `--override-endpoint` is what lets this server's port change without re-reserving.
  @Test("A reserved share is addressed by its token")
  func reservedShare() {
    let arguments = ZrokOptions(reservedToken: "myserver").arguments(forwardingTo: 1234)
    #expect(arguments.starts(with: ["share", "reserved", "myserver"]))
    #expect(arguments.contains("--override-endpoint"))
    #expect(arguments.contains("http://localhost:1234"))
    #expect(!arguments.contains("--backend-mode"))
  }

  /// The third time this file makes the same point: the origin scheme follows the server,
  /// and a certificate on loopback chains to nothing the agent trusts.
  @Test("The origin scheme follows this server's own TLS setting")
  func originSchemeFollowsTLS() {
    let secured = ZrokOptions(originUsesTLS: true).arguments(forwardingTo: 8443)
    #expect(secured.contains("https://localhost:8443"))
    #expect(secured.contains("--insecure"))
  }

  /// Only a self-hosted controller puts anything in the environment, so a blank field cannot
  /// point the agent at nowhere.
  @Test("A self-hosted controller travels in the environment")
  func apiEndpointIsExported() {
    #expect(ZrokOptions().environment.isEmpty)
    #expect(ZrokOptions(apiEndpoint: "  ").environment.isEmpty)
    #expect(
      ZrokOptions(apiEndpoint: "https://zrok.example.com").environment["ZROK_API_ENDPOINT"]
        == "https://zrok.example.com")
  }

  @Test("Verbose logging is opt-in")
  func verboseIsOptIn() {
    #expect(!ZrokOptions().arguments(forwardingTo: 1).contains("-v"))
    #expect(ZrokOptions(verboseLogging: true).arguments(forwardingTo: 1).contains("-v"))
  }
}

@Suite("zrok setup output")
struct ZrokEnvironmentParsingTests {

  /// `zrok reserve` prints the token inside a sentence, alongside a URL that also contains a
  /// token-shaped word, which is why this matches the sentence rather than the shape.
  @Test("The reserved share token is read out of zrok's own sentence")
  func reservedTokenIsParsed() {
    let output = """
      [   0.412]    INFO main.(*reservePublic).run: your reserved share token is 'q1w2e3r4'
      [   0.413]    INFO main.(*reservePublic).run: reserved frontend endpoint: https://q1w2e3r4.share.zrok.io
      """
    #expect(ZrokEnvironment.reservedToken(in: output) == "q1w2e3r4")
  }

  /// A reserve that succeeded but printed something unfamiliar is reported rather than
  /// guessed at: adopting the wrong token means sharing to an address nobody is watching.
  @Test("Unrecognized output yields no token")
  func unparseableOutputYieldsNil() {
    #expect(ZrokEnvironment.reservedToken(in: "") == nil)
    #expect(ZrokEnvironment.reservedToken(in: "something else entirely") == nil)
    // An unterminated quote is not a token.
    #expect(ZrokEnvironment.reservedToken(in: "reserved share token is 'abc") == nil)
  }

  /// The four conditions the TypeScript server checked before adopting a share, kept in one
  /// place so "is this ours" cannot be answered differently in two callers.
  @Test("A share is only adopted when it matches this server exactly")
  func shareMatching() {
    func share(
      mode: String = "public",
      backend: String = "proxy",
      endpoint: String = "http://localhost:1234",
      reserved: Bool = true
    ) -> ZrokShare {
      ZrokShare(
        token: "t", shareMode: mode, backendMode: backend,
        backendProxyEndpoint: endpoint, isReserved: reserved
      )
    }
    let endpoint = "http://localhost:1234"

    #expect(share().matches(endpoint: endpoint, backendMode: "proxy"))
    // A share left over from a different port must not be adopted: it would forward to
    // something that is no longer this server.
    #expect(
      !share(endpoint: "http://localhost:9999").matches(endpoint: endpoint, backendMode: "proxy"))
    #expect(!share(reserved: false).matches(endpoint: endpoint, backendMode: "proxy"))
    #expect(!share(mode: "private").matches(endpoint: endpoint, backendMode: "proxy"))
    #expect(!share(backend: "web").matches(endpoint: endpoint, backendMode: "proxy"))
  }
}

@Suite("A tunnel that dies says so", .serialized)
struct TunnelDropReportingTests {

  private static func tunnel(script: String, name: String) -> BinaryTunnel {
    BinaryTunnel(
      identifier: ServiceIdentifier("app.test.proxy.tunnel"),
      requiresRefresh: false,
      configuration: DaemonConfiguration(
        name: name, executablePath: "/bin/sh", arguments: ["-c", script]),
      readiness: ReadinessSignal(timeout: .seconds(10)) { line in
        guard let range = line.range(of: "url=") else { return nil }
        return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
      },
      ledger: throwawayLedger()
    )
  }

  /// A daemon that dies after its address is published is reported, and NOT restarted by the
  /// tunnel: `TunnelSupervisor` paces the next attempt, and a tunnel with a reconnect loop of
  /// its own would be a second retry layer that a restart from outside tears down.
  @Test("An exit after connecting is reported as a drop, and the tunnel stays down")
  func exitIsReportedNotRestarted() async throws {
    let marker = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-drop-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: marker) }
    // Counts its runs, so a restart the tunnel made on its own would be seen.
    let tunnel = Self.tunnel(
      script: "echo run >> \(marker); echo 'url=https://first.example.com'; sleep 2; exit 3",
      name: "drop-test")
    let drops = Drops()
    await tunnel.observe(ProxyObserver(disconnected: { await drops.record($0) }))

    #expect(try await tunnel.connect() == "https://first.example.com")
    try await waitUntil("the drop to be reported", timeout: .seconds(10)) {
      await drops.count == 1
    }
    #expect(await drops.reasons.first?.contains("exited with code 3") == true)
    #expect(await tunnel.currentAddress == nil)
    let runs = try String(contentsOfFile: marker, encoding: .utf8)
      .split(separator: "\n").count
    #expect(runs == 1, "the tunnel restarted its own daemon")
    await tunnel.disconnect()
  }

  /// A daemon that prints its address and dies in the same moment (cloudflared rate-limited,
  /// a port taken) has not connected: publishing that address would hand every client a URL
  /// nothing is serving.
  @Test("An exit during connect fails the connect rather than publishing a dead address")
  func exitDuringConnectFails() async throws {
    let tunnel = Self.tunnel(
      script: "echo 'url=https://gone.example.com'; exit 3", name: "instant-exit-test")
    let drops = Drops()
    await tunnel.observe(ProxyObserver(disconnected: { await drops.record($0) }))

    do {
      let address = try await tunnel.connect()
      // The exit can land after `connect` has returned, in which case it is a drop.
      #expect(address == "https://gone.example.com")
      try await waitUntil("the drop to be reported", timeout: .seconds(10)) {
        await drops.count == 1
      }
    } catch ProxyError.tunnelFailed {
      #expect(await drops.count == 0, "an exit during connect was reported twice")
    }
    #expect(await tunnel.currentAddress == nil)
    await tunnel.disconnect()
  }

  /// Stopping deliberately is not a crash.
  @Test("Disconnecting reports no drop")
  func deliberateStopIsNotADrop() async throws {
    // Deliberately FORKS rather than execs, so `sleep` outlives the shell and goes on
    // holding the output pipe. That is what a tunnel binary with a helper process looks like,
    // and a blocking drain waits the full twenty seconds for it.
    let tunnel = Self.tunnel(
      script: "echo 'url=https://only.example.com'; sleep 20", name: "stop-test")
    let drops = Drops()
    await tunnel.observe(ProxyObserver(disconnected: { await drops.record($0) }))

    _ = try await tunnel.connect()
    await tunnel.disconnect()

    #expect(await drops.count == 0)
    #expect(await tunnel.currentAddress == nil)
  }
}

/// Collects the drops a tunnel reported, from whichever task the observer runs on.
private actor Drops {
  private(set) var reasons: [String] = []
  var count: Int { reasons.count }
  func record(_ reason: String) { reasons.append(reason) }
}

@Suite("Non-tunneling providers")
struct StaticProviderTests {

  /// A user who typed a bare hostname should still get a usable URL.
  @Test("A dynamic DNS address is normalized to a URL")
  func dynamicDNSNormalization() async throws {
    #expect(
      try await DynamicDNSProxy(address: "home.example.com").connect()
        == "https://home.example.com")
    // An explicit scheme is respected.
    #expect(
      try await DynamicDNSProxy(address: "http://home.example.com").connect()
        == "http://home.example.com")
    #expect(
      try await DynamicDNSProxy(address: "  home.example.com  ").connect()
        == "https://home.example.com")
  }

  @Test("An empty dynamic DNS address is refused")
  func emptyDynamicDNS() async {
    await #expect(throws: ProxyError.self) {
      _ = try await DynamicDNSProxy(address: "   ").connect()
    }
  }

  @Test("The LAN provider builds a URL from the resolved address")
  func lanAddress() async throws {
    let proxy = LANProxy(port: 1234, useTLS: false) { "192.168.1.42" }
    #expect(try await proxy.connect() == "http://192.168.1.42:1234")

    let secure = LANProxy(port: 443, useTLS: true) { "192.168.1.42" }
    #expect(try await secure.connect() == "https://192.168.1.42:443")
  }

  @Test("An unresolvable LAN address is reported rather than guessed")
  func lanUnavailable() async {
    let proxy = LANProxy(port: 1234) { nil }
    await #expect(throws: ProxyError.addressUnavailable) { _ = try await proxy.connect() }
  }

  /// Reads the machine's real interfaces, so this asserts shape rather than a value.
  @Test("Interface enumeration returns plausible IPv4 addresses")
  func interfaceEnumeration() {
    for address in SystemInfo.localAddresses(.ipv4) {
      let octets = address.split(separator: ".")
      #expect(octets.count == 4, "\(address) is not a dotted quad")
      #expect(!address.hasPrefix("127."), "loopback should be excluded")
    }
  }
}

@Suite("Refresh policy")
struct RefreshPolicyTests {

  /// Restarting mid-download truncates an attachment transfer, which is why the tunnel
  /// waits for the server to be idle before recycling its session.
  @Test("A recent connection means the server is not idle")
  func idleDetection() {
    let policy = RefreshPolicy(idleThreshold: .seconds(120))
    let now = Date()

    #expect(!policy.isIdle(lastConnectionAt: now, now: now))
    #expect(!policy.isIdle(lastConnectionAt: now.addingTimeInterval(-60), now: now))
    #expect(policy.isIdle(lastConnectionAt: now.addingTimeInterval(-300), now: now))
    // Never connected.
    #expect(policy.isIdle(lastConnectionAt: nil, now: now))
  }

  /// Seven hours, comfortably inside ngrok's free-tier session limit.
  @Test("The default refresh interval stays under the session limit")
  func defaultInterval() {
    #expect(RefreshPolicy.default.interval == .seconds(7 * 60 * 60))
    // And it gives up waiting for idle rather than holding a dead tunnel forever.
    #expect(RefreshPolicy.default.maximumWait == .seconds(600))
  }

  @Test("Daemon trace URL redaction strips published tunnel URLs and query parameters")
  func daemonTraceRedactsURLs() {
    let line = "tunnel ready at https://secret-tunnel.example.test/path?token=abc123 done"
    let redacted = DaemonProcess.redactURLs(in: line)
    #expect(!redacted.contains("secret-tunnel.example.test"))
    #expect(!redacted.contains("abc123"))
    #expect(redacted.contains("[redacted-url]"))
    #expect(DaemonProcess.redactURLs(in: "plain status line") == "plain status line")
  }
}

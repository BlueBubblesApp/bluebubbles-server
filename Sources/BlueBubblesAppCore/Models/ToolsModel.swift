//  ToolsModel
//  The external programs services depend on: their statuses, followed for the life of the
//  server, and the Install / Update / Revert buttons, joined to `ToolManager` and run on
//  tasks this model owns.
//
//  Following the stream rather than reading once is what makes a download's progress bar
//  move: an install runs for tens of seconds, and a view that read the status once would show
//  "downloading 0%" for all of it. The statuses are held here rather than read per redraw
//  because a status crosses an actor boundary and the install page redraws on every progress
//  step.
//
//  Nothing here decides anything. Every action is something a person pressed, which is the
//  invariant the whole managed-tool design rests on: the server checks and reports, and a
//  human installs. See `ToolManager` for why an automatic update to the tunnel binary is the
//  one update that must never happen unattended. What a status SAYS is the `ToolStatus`
//  presentation in `ToolActions.swift`.

import AppKit
import BBCore
import BBDiagnostics
import BBServiceKit
import BBTooling
import Foundation
import Observation

@Observable
@MainActor
package final class ToolsModel {

  /// Every managed program's status, by tool id. Empty when there is no server.
  ///
  /// Keyed by the id's text, which is what a `ToolStatus` carries; asked by `ToolID`.
  package private(set) var statuses: [String: ToolStatus] = [:]

  /// The programs an action started here is running for. See `start(_:for:)`.
  package private(set) var acting: Set<ToolID> = []

  package init() {}

  /// What `chooseExisting` found and could not identify, waiting on the person's answer.
  private var unidentifiedChoices: [ToolID: String] = [:]

  /// One owned task per program, for the action a person started on it.
  @ObservationIgnored private var actions: [ToolID: OwnedTask] = [:]

  /// The manager the actions drive, and where a refused action is said. Nil with no server,
  /// which every action answers by doing nothing.
  @ObservationIgnored private var manager: ToolManager?
  @ObservationIgnored private var alerts: (any AlertRaising)?

  private let stream = OwnedTask()

  /// The status of every managed program, in a stable order.
  package var statusList: [ToolStatus] { statuses.values.sorted { $0.id < $1.id } }

  package func status(_ toolID: ToolID) -> ToolStatus? { statuses[toolID.rawValue] }

  /// Follows the manager's statuses: subscribes, then seeds, then applies each one.
  ///
  /// Subscribed BEFORE the seed read, so a status published between the two is not lost.
  package func attach(_ manager: ToolManager, alerts: any AlertRaising) {
    self.manager = manager
    self.alerts = alerts
    stream.run { @MainActor [weak self] in
      let changes = await manager.stream()
      guard let model = self else { return }
      model.apply(await manager.statuses())
      for await moved in changes {
        guard let model = self else { return }
        model.apply(Array(moved.values))
      }
    }
  }

  /// Stops following and clears every status, so a stopped server shows none.
  ///
  /// Waits for the follow to return before clearing, so a status it was applying as it was
  /// canceled lands before the clear rather than after it.
  package func detach() async {
    await stream.stop()
    // Every action as well, and waited for: an install that finished after the stop would
    // write a status into the list this has just cleared.
    for task in actions.values { await task.stop() }
    actions = [:]
    acting = []
    unidentifiedChoices = [:]
    manager = nil
    alerts = nil
    statuses = [:]
  }

  private func apply(_ updates: [ToolStatus]) {
    for status in updates { statuses[status.id] = status }
  }

  // MARK: - Actions

  /// Starts what a person pressed on a program's panel, on a task this model owns.
  ///
  /// Owned here rather than a `Task {}` in the button, because an install runs for tens of
  /// seconds and a button's task belonged to nobody: nothing could wait for it, and nothing
  /// stopped it when the server did, so a download finishing after a stop wrote a status
  /// into a model that had just cleared them. `detach` stops every one and waits.
  ///
  /// ONE action per program at a time. A second press while one is running is ignored, and
  /// the panel says so by disabling its buttons on `isActing(on:)` from the moment of the
  /// press, before the manager has reported any activity of its own: a status's `isBusy`
  /// alone left a window in which Install could be pressed twice.
  package func start(_ action: ToolAction, for toolID: ToolID) {
    guard manager != nil, !acting.contains(toolID) else { return }
    acting.insert(toolID)
    let task = actions[toolID] ?? OwnedTask()
    actions[toolID] = task
    task.run { @MainActor [weak self] in
      await self?.perform(action, for: toolID)
      self?.acting.remove(toolID)
    }
  }

  /// Whether an action started here for `toolID` is still running.
  package func isActing(on toolID: ToolID) -> Bool { acting.contains(toolID) }

  /// Waits for the action running for `toolID`, if any. For a test, which has to know when
  /// a press has finished without sampling the status it moves through.
  package func settle(_ toolID: ToolID) async { await actions[toolID]?.wait() }

  /// A program the person picked that ran but would not say which version it is, held for
  /// the panel's confirmation rather than adopted quietly. "Use a program we could not
  /// identify" is a choice a person makes.
  package func unidentifiedChoice(for toolID: ToolID) -> String? { unidentifiedChoices[toolID] }

  /// The person put the confirmation away without choosing.
  package func dismissUnidentifiedChoice(for toolID: ToolID) {
    unidentifiedChoices[toolID] = nil
  }

  /// Runs one action to the end. Internal for the tests; `start` is the only other caller.
  package func perform(_ action: ToolAction, for toolID: ToolID) async {
    guard let manager else { return }
    switch action {
    case .install(let channel):
      await install(toolID, channel: channel, manager: manager)
    case .checkForUpdate:
      do {
        try await manager.checkForUpdate(toolID)
      } catch {
        // Reported here and not by the manager, which runs the same check on a schedule and
        // keeps an unreachable vendor to a log line there.
        await reportFailure("Could not check for a newer version", error)
      }
    case .revert:
      do {
        try await manager.revert(toolID)
      } catch {
        await reportFailure("Could not go back to the previous version", error)
      }
    case .chooseExisting:
      await chooseBinary(toolID, manager: manager)
    case .useUnidentified(let path):
      unidentifiedChoices[toolID] = nil
      do {
        _ = try await manager.adoptExternalBinary(
          at: path, for: toolID, ifVersionUnreadable: .accept)
      } catch {
        await reportFailure(Self.unusableProgram, error)
      }
    case .stopUsingChosenCopy:
      do {
        try await manager.clearExternalBinary(for: toolID)
      } catch {
        await reportFailure("Could not stop using the program you chose", error)
      }
    case .installDedicatedCopy:
      // The two halves are one action because choosing the dedicated install while nothing
      // is installed would otherwise leave the connection with no program at all.
      do {
        try await manager.setPreference(.dedicated, for: toolID)
      } catch {
        // Not installed either: the preference did not change, so a download now would be
        // one nobody asked for.
        await reportFailure("Could not change which copy is used", error)
        break
      }
      await refresh(toolID)
      if await manager.status(of: toolID)?.executablePath == nil {
        await install(toolID, channel: .recommended, manager: manager)
      }
    case .useCopyOnThisMac:
      do {
        try await manager.setPreference(.automatic, for: toolID)
      } catch {
        await reportFailure("Could not change which copy is used", error)
      }
      await manager.scanForExistingCopy(toolID)
    case .checkAgain:
      await manager.scanForExistingCopy(toolID)
    }
    await refresh(toolID)
  }

  /// Installs the version the plugin recommends, or the newest published one.
  private func install(_ toolID: ToolID, channel: ToolChannel, manager: ToolManager) async {
    // Failures are surfaced as an alert by the manager itself and as `.failed` on the
    // status here, so nothing is swallowed by this `try?`; it is not the reporting path.
    _ = try? await manager.install(toolID, channel: channel)
  }

  /// Lets someone point at a copy they already have.
  ///
  /// The offline path, and the reason it exists: setting up a tunnel is something people do
  /// on a machine whose connection is the problem being solved, and a copy the scan did not
  /// reach is still a copy. A file chooser rather than a text field so the path is real by
  /// construction. A copy whose version could not be read is held in `unidentifiedChoice`
  /// for the panel to confirm.
  private func chooseBinary(_ toolID: ToolID, manager: ToolManager) async {
    guard let descriptor = statuses[toolID.rawValue]?.descriptor else { return }

    let panel = NSOpenPanel()
    panel.title = "Choose \(descriptor.displayName)"
    panel.message = "Pick the \(descriptor.executableName) program to use."
    panel.prompt = "Use This"
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    // Started somewhere a hand-installed binary plausibly is, rather than in Documents.
    panel.directoryURL = URL(fileURLWithPath: "/usr/local/bin")
    panel.showsHiddenFiles = true

    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      _ = try await manager.adoptExternalBinary(at: url.path, for: toolID)
    } catch let error as ToolError {
      if case .externalBinaryVersionUnreadable(_, let path) = error {
        unidentifiedChoices[toolID] = path
        return
      }
      await reportFailure(Self.unusableProgram, error)
    } catch {
      await reportFailure(Self.unusableProgram, error)
    }
  }

  private static let unusableProgram = "That program cannot be used"

  /// Says why a button did nothing.
  ///
  /// `ToolManager` raises its own alert for a failed install and nothing else: every other
  /// action only throws, so without this a refused one is a button that does nothing.
  private func reportFailure(_ title: String, _ error: any Error) async {
    await alerts?.raise(
      UserAlert(
        severity: .warning,
        title: title,
        body: DiagnosticText.sentence(for: error),
        source: .programs
      )
    )
  }

  private func refresh(_ toolID: ToolID) async {
    guard let manager, let status = await manager.status(of: toolID) else { return }
    statuses[toolID.rawValue] = status
  }
}

/// What a person can ask of a program from its panel. Each is one button (or one answer to a
/// confirmation); which are offered is `ToolButtons`'s decision.
package enum ToolAction: Equatable, Sendable {
  /// Install, Update, Reinstall and Install Newest: the channel says which build.
  case install(ToolChannel)
  case checkForUpdate
  /// Back to the previous version, which is kept on disk for this.
  case revert
  /// Choose Existing: a file chooser, then the copy chosen.
  case chooseExisting
  /// Use a chosen copy whose version could not be read, after the person said to.
  case useUnidentified(path: String)
  case stopUsingChosenCopy
  /// Stop using a copy somebody else installed, and install one of our own if none is.
  case installDedicatedCopy
  /// Go back to using whatever is already on this Mac.
  case useCopyOnThisMac
  /// Look again, for someone who has just installed one.
  case checkAgain
}

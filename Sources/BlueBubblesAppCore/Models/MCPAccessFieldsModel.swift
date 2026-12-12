//  MCPAccessFieldsModel
//  The two fields of the MCP service that the token section reads, and the warning one of
//  them raises.
//
//  The service's form draws and writes its own fields. This follows two of them for what
//  sits beside the form: whether Allow Sending is on, which decides what the send grant's
//  note says, and Reachable From, whose widest value is answered with a warning the moment
//  it is chosen (`MCPExposureWarning`). The page re-reads on every write to the service's
//  namespace, so a value set from the form, the API or anywhere else is seen the same way.
//
//  A page model rather than `@State` on the view, so the sequence (read, compare with the
//  last read, warn, and write the narrow value back when asked) is driven by a test.

import BBAuth
import BBBuiltIns
import BBCore
import Observation

@MainActor
@Observable
package final class MCPAccessFieldsModel {

  /// The stored reach, or nil before the first read.
  package private(set) var exposure: MCPExposure?
  package private(set) var isSendingAllowed = false
  /// Whether the widest-reach warning is up. Settable because a dialog's binding writes it.
  package var isWarningPresented = false
  /// Why the fields could not be read or the reach written back.
  package private(set) var problem: String?

  @ObservationIgnored private let settingsModel: SettingsModel

  private static let manifest = BuiltInManifests.mcp
  package static let exposureKey = manifest.storageKey(for: \MCPFields.exposure)
  package static let allowSendingKey = manifest.storageKey(for: \MCPFields.allowSending)

  package init(settingsModel: SettingsModel) {
    self.settingsModel = settingsModel
  }

  /// Reads both fields, and raises the warning when the reach has just become the widest.
  package func read() async {
    do {
      // An unset or unreadable reach is this Mac only, which is the server's own rule.
      let stored = try await settingsModel.string(forKey: Self.exposureKey) ?? ""
      let current = MCPExposure(rawValue: stored) ?? .thisMac
      if MCPExposureWarning.isDue(previous: exposure, current: current) {
        isWarningPresented = true
      }
      exposure = current
      let sending = try await settingsModel.string(forKey: Self.allowSendingKey) ?? ""
      isSendingAllowed = Bool(loose: sending) ?? false
      problem = nil
    } catch {
      problem = DiagnosticText.sentence(for: error)
    }
  }

  /// Puts the reach back to this Mac only: the warning's other button.
  package func narrowExposure() async {
    do {
      try await settingsModel.set(
        MCPExposureWarning.fallback.rawValue, forKey: Self.exposureKey, isSecret: false)
      problem = nil
      await read()
    } catch {
      problem = DiagnosticText.sentence(for: error)
    }
  }
}

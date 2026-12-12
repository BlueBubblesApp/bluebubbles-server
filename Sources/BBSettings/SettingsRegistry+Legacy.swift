//  SettingsRegistry+Legacy
//  The settings the Electron server had and this one does not read.
//
//  Its own file so the reserved keys are read as what they are: rows `LegacyConfigMigration`
//  brings across so a later setting cannot reuse a name whose stored value means something
//  else. Nothing outside the migration reads any of them, which `LegacySettingsKeyTests`
//  enforces. The lists that make a setting exist stay in `SettingsRegistry.swift`.

import Foundation

extension Settings {

  /// Settings the Electron server had and this one does not read: see this file's header.
  package enum Legacy {
    package static let startViaTerminal = Setting<Bool>("start_via_terminal", default: false)
    /// The CLI's `--headless` flag is the real switch; this row is the Electron one.
    package static let headless = Setting<Bool>("headless", default: false)
    package static let disableGPU = Setting<Bool>("disable_gpu", default: false)
    /// Deliberately not read: someone coming from the Electron server walks setup again. It is a
    /// new server (a tunnel tool may need downloading again, and there are settings Electron
    /// never had), and the walkthrough starts from what the migration brought across: the
    /// stored password and port, the connection method, and goals implied by existing devices,
    /// webhooks and Firebase (`OnboardingSession.seedGoalsFromServer`).
    package static let tutorialIsDone = Setting<Bool>("tutorial_is_done", default: false)
    /// Force-disabled at startup by the Electron server; the sealed-v2 codec supersedes it.
    package static let encryptComs = Setting<Bool>("encrypt_coms", default: false)
    /// The Electron server's choice of injection mechanism. There is one here.
    package static let privateAPIMode = Setting<String>(
      "private_api_mode", default: "process-dylib")

    /// Every legacy row, for the coverage checks.
    package static let all: [AnySetting] = [
      startViaTerminal.erased, headless.erased, disableGPU.erased,
      tutorialIsDone.erased, encryptComs.erased, privateAPIMode.erased,
    ]
  }

  /// The Electron-only keys, for a caller that has to RECOGNIZE one without reading it: an
  /// export leaves them out (`SettingPortability`). Spelled here because only this file and
  /// the migration may name `Legacy`, which `LegacySettingsKeyTests` enforces.
  package static let electronOnlyKeys: Set<String> = Set(Legacy.all.map(\.key))
}

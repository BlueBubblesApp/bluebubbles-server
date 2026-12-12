//  StructuralSettingsTests
//  The settings that the composition reads once, at assembly, are declared as needing a
//  restart.
//
//  `SettingsPropagation` is the composition root's: it decides which saved keys restart a
//  service, which apply live and which only take effect on the next start. A key the
//  composition reads while building the graph and that is missing here saves, reads back, and
//  changes nothing until a restart nobody is told about.

import BBSettings
import Testing

@testable import BlueBubblesServerCore

@Suite("Settings that only apply on restart")
struct StructuralSettingsTests {

  @Test("The build-time settings are declared structural")
  func structuralKeysAreDeclared() {
    // These configure objects the composition builds BEFORE any service exists, so a
    // service restart would hand the service back the same object. Saving them silently
    // is indistinguishable, from outside, from never having wired them up.
    // A feature flag is here because it decides whether a route group mounts, and mounting
    // happens once at assembly.
    // `chat_db_readers` decides what kind of connection chat.db is opened with, which
    // happens once in `build`: every interface then holds the handle that already exists.
    #expect(
      SettingsPropagation.structuralKeys
        == Set(
          [
            "auth_mode", "event_payload_codec", "chat_db_readers",
            // The license client is built once with the composition, so pointing the
            // server at a different issuer takes a restart.
            "license_endpoint",
          ] + Features.allKeys
        ))
  }

  @Test("Every feature flag is structural")
  func featureFlagsAreStructural() {
    // A flag decides whether a route GROUP is mounted, and mounting happens once. A flag
    // missing from this set would save, read back as on, and change nothing until the
    // next restart, with nothing telling the user why.
    for flag in Features.all {
      #expect(
        SettingsPropagation.structuralKeys.contains(flag.key),
        "\(flag.key) is a feature flag but is not declared structural"
      )
    }
  }

  @Test("Nothing is both structural and live-applied")
  func structuralAndUnownedDoNotOverlap() {
    // An overlap would mean applying the change AND telling the user it needs a restart.
    #expect(
      SettingsPropagation.structuralKeys
        .isDisjoint(with: SettingsPropagation.unownedKeys))
  }

  @Test("Every structural key has a name to put in the notice")
  func structuralKeysAreNameable() {
    for key in SettingsPropagation.structuralKeys {
      #expect(
        Settings.label(forKey: key) != key,
        "the restart notice would name '\(key)' by its storage key"
      )
    }
  }
}

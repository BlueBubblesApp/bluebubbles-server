//  KeychainStatusSummaryTests
//  What the Security tab says about where the secrets are kept.
//
//  The claim that matters is the reassuring one. `usingDataProtection` answers yes on every
//  build until a write proves otherwise, so a page that showed the data protection keychain
//  before the probe had answered would say it on exactly the copies it exists to warn about.

import BBSettings
import BlueBubblesAppCore
import Testing

@Suite("Keychain status summary")
struct KeychainStatusSummaryTests {

  @Test("The data protection keychain is said as good, and says what it protects against")
  func dataProtection() {
    let notice = KeychainStatusSummary.notice(for: .loaded(.dataProtectionKeychain))
    #expect(notice.tone == .good)
    #expect(notice.title == "Secrets are stored in the data protection keychain")
    #expect(notice.messages.joined().contains("bound to this app's signature"))
  }

  @Test("The legacy keychain is a warning that says who can read them and what fixes it")
  func legacy() {
    let notice = KeychainStatusSummary.notice(for: .loaded(.legacyKeychain))
    #expect(notice.tone == .attention)
    #expect(notice.title == "Secrets are stored in the legacy keychain")
    let text = notice.messages.joined(separator: " ")
    #expect(text.contains("Other apps you run can read them"))
    #expect(text.contains("Reinstall a correctly signed copy"))
  }

  @Test(
    "Nothing short of a resolved answer claims the data protection keychain",
    arguments: [
      ScreenState<SecretStorageLocation>.idle, .loading,
      .failed("The Keychain could not be reached."),
    ])
  func unresolvedNeverClaimsDataProtection(state: ScreenState<SecretStorageLocation>) {
    let notice = KeychainStatusSummary.notice(for: state)
    #expect(notice.tone != .good)
    #expect(!notice.title.contains("data protection"))
    #expect(!notice.messages.joined().contains("data protection"))
  }

  @Test("A failed probe says so in its own words")
  func failure() {
    let state = ScreenState<SecretStorageLocation>.failed("The Keychain could not be reached.")
    let notice = KeychainStatusSummary.notice(for: state)
    #expect(notice.tone == .problem)
    #expect(notice.title == "Could not tell where secrets are stored")
    #expect(notice.messages == ["The Keychain could not be reached."])
  }

  @Test("A store that is not a keychain does not read as one")
  func memory() {
    let notice = KeychainStatusSummary.notice(for: .loaded(.memory))
    #expect(notice.tone == .attention)
    #expect(!notice.title.contains("data protection"))
  }
}

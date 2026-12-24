//  TestDataPolicyTests
//  CONTRIBUTING § "Test data: never real addresses", enforced instead of asked for.
//
//  The policy is unambiguous: no phone number, email, chat GUID or message body from
//  anyone's real chat.db, "not in a test, not in a fixture, not in a comment", and it had
//  drifted anyway, because nothing checked it. A sweep found a real Gmail address serving as
//  a worked example in two source files and two tests, a second one in the FaceTime helper,
//  a maintainer's own address in the conformance recorder, and two phone numbers on live
//  area codes in wire-shape tests.
//
//  Those addresses are deliberately NOT quoted here. A file that enforces the rule must not
//  be the last place in the repository still breaking it, which it was, on the first run.
//
//  None of that is catchable by review at the moment it is written: an address in a comment
//  looks like documentation, and the reviewer has no way to know whose it is. So it is
//  checked here, in the same shape as `NamingConventionTests`: read the sources, assert the
//  rule.
//
//  WHAT IS NOT CHECKED, and is part of the same policy: **chat GUIDs**. CONTRIBUTING forbids
//  a real one as plainly as it forbids an address, and nothing enforces it. The reason is
//  measured rather than principled: the recorded fixture corpus is NAMED after the requests
//  it captured, so real group GUIDs are spelled into dozens of filenames, and the recorder
//  scrubs addresses without scrubbing those. A check added now would be red on arrival and
//  would be disabled rather than obeyed. Re-recording the corpus with scrubbed group
//  identifiers is the prerequisite, and it is its own change.
//
//  WHAT COUNTS AS SAFE
//
//  The property that matters is that a committed value CANNOT REACH A PERSON, which is
//  slightly broader than the single example CONTRIBUTING gives:
//
//    * `NPA-555-0100`–`0199`: the block reserved for fiction, valid area code. The
//      documented form, and what new data should use.
//    * Area code 555: not assignable to anyone, so `+1555…` cannot route whatever follows.
//      This is what the conformance recorder substitutes (`+15555550100`), and it is why
//      the recorded corpus passes without being rewritten.
//
//  Emails must sit on a domain that can never receive mail: the RFC 2606 `example.*` names
//  and the reserved TLDs.
//
//  EXEMPTIONS are listed explicitly below, each with the reason. They are all identifiers of
//  a SERVICE rather than of a person: `gmail.com` where the code infers a Google account
//  from it, Google's service-account domains, and the project's own published contact
//  address in the license files.

import BBTestCore
import Foundation
import Testing

@Suite("Test data policy")
struct TestDataPolicyTests {

  static let reservedEmails = PolicyRule(
    rule: "No committed email can reach a real mailbox: every address sits on a reserved "
      + "domain, in code, fixtures, comments and documents alike.",
    fix: "Use `someone@example.com`, or add a documented exemption to this file if the domain "
      + "names a SERVICE rather than a person.",
    home: #"docs/TESTING.md, "Test data: never real addresses""#)

  static let unroutableNumbers = PolicyRule(
    rule: "No committed phone number can reach a real handset: every number is in a reserved "
      + "range.",
    fix: "Use `+12025550143` or another number in the NPA-555-0100 to 0199 block.",
    home: #"docs/TESTING.md, "Test data: never real addresses""#)

  // MARK: - What is allowed

  /// Domains that can never receive mail.
  private static let reservedDomains: Set<String> = [
    "example.com", "example.org", "example.net", "example.edu",
  ]
  private static let reservedTLDs: Set<String> = ["invalid", "test", "localhost", "example"]

  /// Addresses that name a SERVICE, not a person.
  ///
  /// Each is load-bearing where it appears: removing it does not tidy a test, it breaks one.
  private static let exemptAddresses: Set<String> = [
    // `ContactAccount.infer` keys on `lowered.contains("gmail")`, so the test that proves a
    // CardDAV container is a Google account has to use a Google address.
    "me@gmail.com",
    // The project's own published contact address, in the license and CLA files.
    "bluebubblesapp@gmail.com",
  ]

  /// Domains that identify a service.
  private static let exemptDomains: Set<String> = [
    // Google service accounts. Synthetic project ids, and the shape is what the push
    // credential parser is being tested against.
    "iam.gserviceaccount.com",
    "appspot.gserviceaccount.com",
    // Git identities in commit trailers and workflow files.
    "users.noreply.github.com",
    "noreply.github.com",
    "anthropic.com",
  ]

  // MARK: - Detection
  //
  // Deliberately conservative: only strings WRITTEN AS a phone number are considered. A bare
  // run of ten digits is far more often a timestamp, a row id, a hash or a blurhash alphabet,
  // and a check that cries wolf on those gets disabled rather than obeyed.

  private static let phonePatterns = [
    #"\+\d{10,15}"#,  // E.164
    #"\(\d{3}\)\s?\d{3}-\d{4}"#,  // (202) 555-0143
    #"\b\d{3}-\d{3}-\d{4}\b"#,  // 202-555-0143
    #"\b\d{3}\.\d{3}\.\d{4}\b"#,  // 202.555.0143
  ]

  private static let emailPattern = #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#

  /// Whether a phone-shaped string is incapable of reaching anyone.
  static func isUnroutable(_ raw: String) -> Bool {
    var digits = raw.filter(\.isNumber)
    // Non-North-American numbers are judged by their own reserved ranges.
    if !raw.hasPrefix("+") || raw.hasPrefix("+1") {
      if digits.count == 11, digits.hasPrefix("1") { digits = String(digits.dropFirst()) }
      guard digits.count == 10 else {
        // Not an NANP number; fall through to the international ranges.
        return isReservedInternational(raw)
      }
      let npa = String(digits.prefix(3))
      let nxx = String(digits.dropFirst(3).prefix(3))
      let line = Int(String(digits.suffix(4))) ?? -1
      // Area code 555 is unassignable, so nothing behind it can route.
      if npa == "555" { return true }
      // The block reserved for fiction.
      return nxx == "555" && (100...199).contains(line)
    }
    return isReservedInternational(raw)
  }

  /// Ranges other regulators reserve for drama and documentation.
  private static func isReservedInternational(_ raw: String) -> Bool {
    let digits = raw.filter(\.isNumber)
    // Ofcom reserves these for drama and documentation: 07700 900000–900999 (mobile) and
    // 020 7946 0000–0999 (London), which are +447700900xxx and +442079460xxx in E.164.
    return digits.hasPrefix("447700900") || digits.hasPrefix("442079460")
  }

  static func isReservedEmail(_ raw: String) -> Bool {
    var lowered = raw.lowercased()
    if exemptAddresses.contains(lowered) { return true }

    // A recorded fixture is NAMED after the request it captured, so a filename like
    // `get_api_v1_contact_person@example.com_avatar-5baa61-200.json` looks to the pattern
    // like an address at the domain `example.com_avatar-5baa61-200.json`. Trimming the
    // fixture suffix judges the address itself, which is what this check is for, and it
    // judges it strictly, since what is left still has to be a reserved domain. The suffix is
    // the query hash, the status and an optional variant (`-200-macos27.json`).
    if let suffix = lowered.firstMatch(of: /-[0-9a-f]{6}-[0-9]{3}(-[a-z0-9]+)*\.json$/) {
      lowered = String(lowered[..<suffix.range.lowerBound])
    }

    guard let domain = lowered.split(separator: "@").last.map(String.init) else { return false }
    if reservedDomains.contains(domain) { return true }
    if let tld = domain.split(separator: ".").last.map(String.init),
      reservedTLDs.contains(tld)
    {
      return true
    }
    return exemptDomains.contains(where: { domain == $0 || domain.hasSuffix("." + $0) })
  }

  // MARK: - The check

  /// The lines of `text` that `admits` lets through, for a pattern to search.
  ///
  /// A `Regex` searched across every file in the tree was most of these tests' cost, and
  /// almost no line can match: an address needs an `@`, and every phone pattern needs ten
  /// digits. The search is per line, so a number split by a line break is not found, and that
  /// is not a number written out in a document or a fixture.
  static func lines(of text: String, where admits: (Substring) -> Bool) -> [Substring] {
    text.split(separator: "\n", omittingEmptySubsequences: true).filter(admits)
  }

  /// Whether a line holds the ten digits that every phone pattern needs.
  static func hasTenDigits(_ line: Substring) -> Bool {
    var digits = 0
    for byte in line.utf8 where byte >= 48 && byte <= 57 {
      digits += 1
      if digits == 10 { return true }
    }
    return false
  }

  @Test("No committed email can reach a real mailbox")
  func emailsAreReserved() throws {
    let regex = try SourceScanner.regex(Self.emailPattern)
    var offenders: [String: Set<String>] = [:]

    for file in try Sources.scannable() {
      for line in Self.lines(of: file.text, where: { $0.utf8.contains(UInt8(ascii: "@")) }) {
        for match in line.matches(of: regex) {
          let address = String(line[match.range])
          guard !Self.isReservedEmail(address) else { continue }
          offenders[address, default: []].insert(file.path)
        }
      }
    }

    #expect(offenders.isEmpty, Self.reservedEmails.comment(Self.describe(offenders)))
  }

  @Test("No committed phone number can reach a real handset")
  func phoneNumbersAreUnroutable() throws {
    var offenders: [String: Set<String>] = [:]

    let regexes = try Self.phonePatterns.map { try SourceScanner.regex($0) }
    for file in try Sources.scannable() {
      for line in Self.lines(of: file.text, where: Self.hasTenDigits) {
        for regex in regexes {
          for match in line.matches(of: regex) {
            let number = String(line[match.range])
            guard !Self.isUnroutable(number) else { continue }
            offenders[number, default: []].insert(file.path)
          }
        }
      }
    }

    #expect(offenders.isEmpty, Self.unroutableNumbers.comment(Self.describe(offenders)))
  }

  /// Guards the guard: a detector that stopped recognizing anything would pass silently.
  @Test("The detector recognizes what it is supposed to reject")
  func detectorWorks() {
    // Safe.
    #expect(Self.isUnroutable("+12025550143"))
    #expect(Self.isUnroutable("(202) 555-0143"))
    #expect(Self.isUnroutable("+15555550100"))  // area code 555
    #expect(Self.isUnroutable("+447700900123"))
    #expect(Self.isReservedEmail("someone@example.com"))
    #expect(Self.isReservedEmail("a@example.invalid"))
    #expect(Self.isReservedEmail("person@example.com-5baa61-200.json"))
    #expect(Self.isReservedEmail("person@example.com-5baa61-200-macos27.json"))

    // Not safe.
    // Area code 999 is unassigned, so this reaches nobody, but it is outside every reserved
    // range and must still be refused.
    #expect(!Self.isUnroutable("+19995550000"))
    #expect(!Self.isUnroutable("+12025551234"))  // 555 exchange, line outside 0100-0199
    #expect(!Self.isReservedEmail("someone@gmail.com"))
    #expect(!Self.isReservedEmail("nobody@not-a-reserved-domain.com"))
    #expect(!Self.isReservedEmail("someone@gmail.com-5baa61-200-macos27.json"))
  }

  /// Guards the widening: the two checks above pass identically whether the documentation
  /// tree is in the corpus or silently absent, which is the shape this repository keeps
  /// finding. So the corpus is asserted to contain what it was widened to cover.
  @Test("The scan reads the documentation tree, not only the code")
  func corpusIncludesDocumentation() throws {
    let labels = try Sources.scannable().map(\.path)
    #expect(labels.contains { $0.hasPrefix("docs/") }, "docs/ is not being scanned")
    #expect(labels.contains { $0.hasPrefix(".agents/") }, ".agents/ is not being scanned")
    #expect(labels.contains("AGENTS.md"), "top-level markdown is not being scanned")
    #expect(labels.contains { $0.hasPrefix("Sources/") }, "the code roots were lost")
    // A per-machine instruction file is where a maintainer's own live addresses belong, and
    // it is git-ignored, so it must never reach the scan.
    #expect(
      !labels.contains { $0.hasSuffix(".local.md") },
      "a *.local.md reached the scan; it is untracked and holds real addresses on purpose")
  }

  private static func describe(_ offenders: [String: Set<String>]) -> [String] {
    offenders.sorted { $0.key < $1.key }
      .map { "  \($0.key)  in \($0.value.sorted().joined(separator: ", "))" }
  }
}

// MARK: - Reading the tree

private enum Sources {
  /// A `*.local.md` is a per-machine instruction file: globally git-ignored, so it cannot be
  /// committed and is not part of the repository this rule governs. Scanning one would fail
  /// the build over a file no reviewer will ever see, on a machine whose owner put their own
  /// live test addresses there ON PURPOSE, which is the one place those belong.
  static func isExempt(_ file: SourceFile) -> Bool {
    file.name.hasSuffix(".local.md")
  }

  /// Everything a person writes. Excludes build products, vendored third-party bundles, and
  /// the recorded corpus: the corpus is scrubbed by the recorder, whose own self-test is
  /// where that behavior is pinned.
  ///
  /// **The documentation tree is scanned too, and it was not always.** For most of this
  /// file's life the roots were the four code directories, which left every `.md` outside
  /// them unchecked — and a prose document is exactly where an address goes unnoticed, since
  /// it reads as a worked example rather than as data. `docs/CHAT_CONTROLS_PLAN.md` named a
  /// real test conversation, in a plan nobody reread after it shipped, for as long as the
  /// plan existed. A rule enforced over the code and not over the writing about the code is
  /// a rule with a hole in the shape of the thing people actually read.
  ///
  /// The whole text is read, comments included: the rule forbids an address "not in a
  /// comment" either, so the lexer's split between code and comment does not apply here.
  ///
  /// The scanner skips hidden directories and `node_modules`, which keeps out `.build`, a
  /// vendored package tree, and Wrangler's local cache under `Tools/license-worker`:
  /// git-ignored tool state, which holds the Cloudflare account's own email and would trip
  /// this scan the first time anyone runs `wrangler`. This test is about what is COMMITTED;
  /// a path git will never take cannot be.
  static func scannable() throws -> [SourceFile] {
    // The router, the contributor guides and the license files sit at the top level rather
    // than under any root, and they are prose that names addresses: CLA and CONTRIBUTING
    // carry the project's own published contact, which is why it has an exemption above.
    let top = try SourceScanner.files(under: [""], extensions: ["md"], recursive: false)
    // A floor: a scan of nothing passes while looking exactly like a tree with no real
    // addresses in it.
    let tree = try SourceScanner.files(
      under: ["Sources", "Tests", "Helper", "Tools", "docs", ".agents"],
      extensions: ["swift", "mjs", "js", "py", "json", "md"], minimum: 201)
    return (top + tree).filter { file in
      !isExempt(file) && !file.path.contains("/Resources/APIDocs/")
        // This file states the rule, so it has to contain examples of what the rule
        // forbids: the exemption list and the detector's own negative cases. Scanning
        // it would make the check permanently red on its own contents.
        && file.name != "TestDataPolicyTests.swift"
    }
  }
}

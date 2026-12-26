//  AuditMetadataRedactionTests
//  The audit record's declared metadata keys pass the same vocabulary a log key does.
//
//  An audit record leaves the machine: it is exported as CSV and forwarded to a syslog
//  receiver, which is a wider audience than a support log. The rule for what it may carry is
//  the log rule plus one exception (`docs/AUDIT_LOG.md`): no message content, no address
//  other than a client's, a secret only as `JSONValue.redacted`. The keys an emitter writes are
//  declared up front in `AuditEventKind.metadataFields`, so the check is over DATA rather than
//  source text, and it costs a loop over a few hundred names.

import BBAudit
import BBTestCore
import Testing

@Suite("Audit metadata keys pass the log-redaction vocabulary")
struct AuditMetadataRedactionTests {

  /// Declared keys that the vocabulary flags and the record may still carry, each with why.
  /// Keyed `kind.rawValue/field`, so an allowance covers one field of one kind and nothing
  /// that happens to share its name.
  static let allowed: [String: String] = [
    "webhook.created/url": webhookEndpoint,
    "webhook.updated/url": webhookEndpoint,
  ]

  private static let webhookEndpoint =
    "the operator's own endpoint, not a person's, written through `Redaction.url` so a "
    + "credential in its query is removed"

  @Test("No declared audit metadata key names content, a person or a path")
  func keysPassTheVocabulary() {
    var flagged: [String] = []
    var examined = 0
    for kind in AuditEventKind.allCases {
      for field in kind.metadataFields {
        examined += 1
        let key = "\(kind.rawValue)/\(field.name)"
        let reasons = [
          LogKeyVocabulary.namesContent(field.name) ? "content" : nil,
          LogKeyVocabulary.namesAnAddress(field.name) ? "address" : nil,
          LogKeyVocabulary.namesAPath(field.name) ? "path" : nil,
        ].compactMap { $0 }
        guard !reasons.isEmpty, Self.allowed[key] == nil else { continue }
        flagged.append("\(key) (\(reasons.joined(separator: ", ")))")
      }
    }
    #expect(examined > 50, "only \(examined) declared fields, so this checked almost nothing")
    #expect(
      flagged.isEmpty,
      """
      An audit record carries no message content, no address other than a client's and no \
      path. Rename the field, or allow it in `AuditMetadataRedactionTests.allowed` with the \
      reason its value is not what the name suggests. Rule: docs/AUDIT_LOG.md.
      \(flagged.joined(separator: "\n"))
      """)
  }

  @Test("Every allowance still names a declared field the vocabulary flags")
  func allowancesAreLive() {
    let declared = Set(
      AuditEventKind.allCases.flatMap { kind in
        kind.metadataFields.map { "\(kind.rawValue)/\($0.name)" }
      })
    for key in Self.allowed.keys.sorted() {
      #expect(declared.contains(key), "\(key) is allowed but no kind declares it; remove it")
    }
  }
}

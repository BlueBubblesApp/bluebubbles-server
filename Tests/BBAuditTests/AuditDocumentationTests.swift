//  AuditDocumentationTests
//  What `docs/AUDIT_LOG.md` writes by hand names every value the server can write.
//
//  The documentation is the contract a SIEM rule or a Postgres query is written against. Its
//  catalog of kinds, the categories and the severities are generated from the declarations
//  (`GeneratedDocsTests` holds them); the envelope, the outcomes, the sources, the actor and
//  subject kinds, the CSV columns and the syslog layout are prose, so this reads the document
//  and refuses a value of any of those it does not name.

import BBAudit
import BBCore
import BBTestCore
import Foundation
import Testing

@Suite("Audit log documentation")
struct AuditDocumentationTests {

  private static func document() throws -> String {
    try Repository.read("docs/AUDIT_LOG.md")
  }

  @Test("Every category, outcome, severity, source and actor kind is documented")
  func everyEnumerationIsDocumented() throws {
    let text = try Self.document()
    var missing: [String] = []
    for category in AuditCategory.allCases where !text.contains("`\(category.rawValue)`") {
      missing.append("category \(category.rawValue)")
    }
    for outcome in AuditOutcome.allCases where !text.contains("`\(outcome.rawValue)`") {
      missing.append("outcome \(outcome.rawValue)")
    }
    for severity in AuditSeverity.allCases where !text.contains("`\(severity.rawValue)`") {
      missing.append("severity \(severity.rawValue)")
    }
    for source in AuditSource.allCases where !text.contains("`\(source.rawValue)`") {
      missing.append("source \(source.rawValue)")
    }
    let actors: [AuditActor] = [
      .client(address: nil), .operator, .system(component: "x"), .unattributed,
    ]
    for actor in actors.map(\.kind) where !text.contains("`\(actor)`") {
      missing.append("actor kind \(actor)")
    }
    #expect(missing.isEmpty, Comment(rawValue: "undocumented: " + missing.joined(separator: ", ")))
  }

  @Test("Every subject kind the server writes is documented")
  func subjectKinds() throws {
    let text = try Self.document()
    let subjects = [
      AuditSubject.setting("k"), .service("s"), .client("c"), .route("r"), .webhook(1),
      .scheduledMessage(1), .allowlistEntry("a"), .mcpClient(1),
    ]
    for subject in subjects {
      #expect(text.contains("`\(subject.kind)`"), "subject kind \(subject.kind) is undocumented")
    }
  }

  @Test("Every CSV column and every envelope key is documented")
  func columnsAndKeys() throws {
    let text = try Self.document()
    for column in AuditCSV.columns {
      #expect(text.contains("`\(column)`"), "CSV column \(column) is undocumented")
    }
    let keys = AuditEvent(kind: .recordingStarted, summary: "x").document(hostname: "h").keys
    for key in keys {
      #expect(text.contains("`\(key)`"), "envelope key \(key) is undocumented")
    }
    #expect(text.contains("`schema_version`"))
    #expect(text.contains(String(AuditEvent.schemaVersion)))
  }

  @Test("The syslog layout the document describes is the one the code writes")
  func syslogLayout() throws {
    let text = try Self.document()
    #expect(text.contains(SyslogMessage.appName))
    #expect(text.contains("RFC 5424"))
    #expect(text.contains("\(SyslogTransportKind.tls.defaultPort)"))
    #expect(text.contains("\(SyslogTransportKind.tcp.defaultPort)"))
    #expect(text.contains("\(AuditRetentionPolicy.defaultDays)"))
  }
}

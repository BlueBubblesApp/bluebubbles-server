//  CapabilityReportTests
//  The body of `GET /api/v2/server/capabilities`: which facts it reads from the connection,
//  and the exact values it sends for them.
//
//  The assessment itself is `CapabilityAssessmentTests`'. What is held here is the part only
//  the report does: that each capability is assessed against the helper it RUNS IN (the
//  FaceTime helper comes and goes on its own), that only the Messages helper's report is
//  consulted and only for a capability it checks, and that no selector reaches the wire.

import BBCore
import BBInterfaces
import BBLicenseModel
import BBPrivateAPICatalog
import BBPrivateAPIContract
import BBRouteContract
import Foundation
import Testing

@Suite("Capability report")
struct CapabilityReportTests {

  /// A connection with each helper's state and the Messages helper's report scripted.
  private struct ScriptedConnection: PrivateAPIConnection {
    var connected: Set<HelperHost>
    var report: HelperCapabilityReport?
    var events: AsyncStream<PrivateAPIEvent> { AsyncStream { $0.finish() } }
    func isConnected(to host: HelperHost) async -> Bool { connected.contains(host) }
    func reportedCapabilities(of host: HelperHost) async -> HelperCapabilityReport? {
      host == .messages ? report : nil
    }
  }

  private static let pro = LicenseStatus.active(
    EntitlementToken(
      version: 1, subject: "cus_test", tier: .pro, features: [], machine: "m",
      issuedAt: .init(timeIntervalSince1970: 0), expiresAt: .init(timeIntervalSince1970: 100),
      subscriptionEndsAt: nil, identifier: "tok_test", isPerpetual: true))

  private static func strings(_ values: String...) -> JSONValue {
    .array(values.map(JSONValue.string))
  }

  /// The capabilities array, by id.
  private static func byID(_ report: CapabilityReport) -> [String: JSONValue] {
    guard case .array(let rows)? = CapabilityReport.serialize(report).json["capabilities"]
    else { return [:] }
    return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"]?.stringValue ?? "", $0) })
  }

  @Test("Messages connected, FaceTime not, with a report: each answer and its source")
  func connectedWithReport() async {
    let connection = ScriptedConnection(
      connected: [.messages],
      report: HelperCapabilityReport(resolved: [.polls: false, .emojiReactions: true]))
    let report = await CapabilityReport.current(
      helper: connection, messageDatabaseReadable: true, license: Self.pro, macOSMajor: 27)
    let rows = Self.byID(report)

    // Reported absent on a release the table says has it.
    #expect(
      rows["polls"]
        == .object([
          "id": .string("polls"), "title": .string("Polls"),
          "summary": .string(PrivateAPICapability.polls.summary),
          "category": .string("messages"), "category_title": .string("Messages"),
          "available": .bool(false), "reasons": Self.strings("not_resolved_by_helper"),
          "answered_by": .string("helper_report"), "helper": .string("messages"),
          "minimum_macos": .int(26), "minimum_tier": .string("pro"),
          "subscription_refusal": .null,
        ]))
    // Reported present.
    #expect(rows["emoji-reactions"]?["available"] == .bool(true))
    #expect(rows["emoji-reactions"]?["answered_by"] == .string("helper_report"))
    // Not a capability the helper checks: the version table answers.
    #expect(rows["replies"]?["available"] == .bool(true))
    #expect(rows["replies"]?["answered_by"] == .string("version_table"))
    // Runs in FaceTime's helper, which is not connected, though Messages' is.
    #expect(rows["facetime"]?["reasons"] == Self.strings("needs_private_api"))
    #expect(rows["facetime"]?["helper"] == .string("facetime"))

    #expect(
      CapabilityReport.serialize(report).json["server"]
        == .object([
          "messages_helper_connected": .bool(true), "facetime_helper_connected": .bool(false),
          "helper_reported_capabilities": .bool(true), "message_database_readable": .bool(true),
        ]))
    #expect(CapabilityReport.serialize(report).json["macos_major"] == .int(27))
    #expect(CapabilityReport.serialize(report).json["macos_name"] == .string("macOS 27"))
  }

  @Test("No Private API, no chat.db, no license: every reason, from the version table")
  func nothing() async {
    let report = await CapabilityReport.current(
      helper: nil, messageDatabaseReadable: false, license: .none, macOSMajor: 15)
    let rows = Self.byID(report)
    #expect(rows.count == PrivateAPICapability.all.count)
    #expect(
      rows["polls"]?["reasons"]
        == Self.strings("needs_newer_macos", "needs_private_api", "needs_subscription"))
    #expect(rows["polls"]?["subscription_refusal"] == .string("no_license"))
    #expect(rows["replies"]?["reasons"] == Self.strings("needs_private_api"))
    for row in rows.values {
      #expect(row["answered_by"] == .string("version_table"))
      #expect(row["available"] == .bool(false))
    }
    #expect(
      CapabilityReport.serialize(report).json["server"]
        == .object([
          "messages_helper_connected": .bool(false), "facetime_helper_connected": .bool(false),
          "helper_reported_capabilities": .bool(false),
          "message_database_readable": .bool(false),
        ]))
  }

  @Test("Rows come in catalog order, and no selector or class name reaches the wire")
  func featuresNotSelectors() async {
    let report = await CapabilityReport.current(
      helper: ScriptedConnection(connected: [.messages, .faceTime], report: nil),
      messageDatabaseReadable: true, license: Self.pro, macOSMajor: 27)
    let json = CapabilityReport.serialize(report).json
    guard case .array(let rows)? = json["capabilities"] else {
      Issue.record("no capabilities")
      return
    }
    #expect(rows.map { $0["id"]?.stringValue } == PrivateAPICapability.all.map(\.id))
    let text = String(decoding: (try? json.serialize()) ?? Data(), as: UTF8.self)
    #expect(!text.isEmpty)
    for capability in HelperCapability.allCases {
      #expect(!text.contains(capability.requirement), "\(capability.requirement) on the wire")
    }
    #expect(!text.contains("com.apple."), "a bundle identifier on the wire")
  }
}

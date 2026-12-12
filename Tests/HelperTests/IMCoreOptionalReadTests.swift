//  IMCoreOptionalReadTests
//
//  The optional reads (`IMCoreRuntime.readObject` and its siblings) exist to split two answers
//  a `try?` folded together: a property that is nil, and a selector this macOS does not have.
//  The first is a value; the second is recorded so it reaches the server instead of reading as
//  a plausible default. What is pinned here is that split, against classes declared below,
//  whose runtime names are unique so the process-wide record can be read per test.

import BBPrivateAPIContract
import Foundation
import HelperShared
import Testing

@objc(BBOptionalReadTarget) final class OptionalReadTarget: NSObject {
  @objc var present: NSString? = "present"
  @objc var absentValue: NSString?
  @objc var flag = true
  @objc var count = 3
  @objc var ratio = 0.5
  @objc var items: NSArray = ["a", "b"]
}

/// Answers its singleton under `sharedInstance`.
@objc(BBOptionalReadSingleton) final class OptionalReadSingleton: NSObject {
  @objc static func sharedInstance() -> OptionalReadSingleton? { OptionalReadSingleton() }
}

/// Has the accessor, and answers nil from it: a singleton this configuration does not have.
@objc(BBOptionalReadNilSingleton) final class OptionalReadNilSingleton: NSObject {
  @objc static func sharedInstance() -> OptionalReadNilSingleton? { nil }
}

/// A class with no singleton accessor at all.
@objc(BBOptionalReadNoSingleton) final class OptionalReadNoSingleton: NSObject {}

@Suite("IMCoreRuntime optional reads", .serialized)
struct IMCoreOptionalReadTests {

  /// What the process-wide record holds for one class.
  private func recorded(_ className: String) -> [HelperMissingSelector] {
    IMCoreRuntime.missingSelectors.report.selectors.filter { $0.className == className }
  }

  @Test("A present property answers its value and records nothing")
  func presentValue() {
    let target = OptionalReadTarget()
    #expect(IMCoreRuntime.readString(target, "present") == "present")
    #expect(IMCoreRuntime.readBool(target, "flag") == true)
    #expect(IMCoreRuntime.readInteger(target, "count") == 3)
    #expect(IMCoreRuntime.readDouble(target, "ratio") == 0.5)
    #expect(IMCoreRuntime.readObjects(target, "items").count == 2)
    #expect(IMCoreRuntime.readObject(target, "present") as? String == "present")
    // Other tests record misses against this class on purpose; none of these is one.
    let read: Set<String?> = ["count", "ratio", "items"]
    #expect(!recorded("BBOptionalReadTarget").contains { read.contains($0.selector) })
  }

  /// The case a `try?` could not tell from a missing selector.
  @Test("A nil property answers nil and records nothing")
  func genuineNil() {
    let target = OptionalReadTarget()
    #expect(IMCoreRuntime.readString(target, "absentValue") == nil)
    #expect(IMCoreRuntime.readObject(target, "absentValue") == nil)
    #expect(
      !recorded("BBOptionalReadTarget").contains { $0.selector == "absentValue" },
      "a nil value was recorded as a missing selector")
  }

  @Test("A selector the class lacks answers nil and is recorded with the class and selector")
  func missingSelectorIsRecorded() {
    let target = OptionalReadTarget()
    #expect(IMCoreRuntime.readBool(target, "bbGone") == nil)
    #expect(
      recorded("BBOptionalReadTarget").contains(
        HelperMissingSelector(className: "BBOptionalReadTarget", selector: "bbGone")))
  }

  @Test("A selector met many times is recorded once")
  func deduplicated() {
    let target = OptionalReadTarget()
    for _ in 0..<5 {
      _ = IMCoreRuntime.readString(target, "bbGoneTwice")
      _ = IMCoreRuntime.readBool(target, "bbGoneTwice")
    }
    #expect(recorded("BBOptionalReadTarget").filter { $0.selector == "bbGoneTwice" }.count == 1)
  }

  /// A getter that now answers a scalar where an object was read is the selector the helper
  /// was written against gone, whatever the call site expected about its NAME.
  @Test("A selector present in another shape is recorded, even where absence is expected")
  func shapeChangeIsRecorded() {
    let target = OptionalReadTarget()
    #expect(IMCoreRuntime.readObject(target, "flag", absence: .expected) == nil)
    #expect(IMCoreRuntime.readBool(target, "present") == nil)
    let entries = recorded("BBOptionalReadTarget")
    #expect(entries.contains { $0.selector == "flag" })
    #expect(entries.contains { $0.selector == "present" })
  }

  @Test("An expected absence is not recorded; one expected only below a release is, from it on")
  func expectedAbsence() {
    let target = OptionalReadTarget()
    #expect(IMCoreRuntime.readString(target, "bbLadderRung", absence: .expected) == nil)
    // Below a release no macOS will reach: excused here.
    #expect(
      IMCoreRuntime.readBool(target, "bbArrivesLater", absence: .expectedBefore(macOS: 999))
        == nil)
    // Below a release every supported macOS is past: recorded.
    #expect(
      IMCoreRuntime.readBool(target, "bbArrivedLongAgo", absence: .expectedBefore(macOS: 14))
        == nil)
    let selectors = Set(recorded("BBOptionalReadTarget").compactMap(\.selector))
    #expect(!selectors.contains("bbLadderRung"))
    #expect(!selectors.contains("bbArrivesLater"))
    #expect(selectors.contains("bbArrivedLongAgo"))
  }

  /// A raise is a refusal from an API that is there: no evidence about the release.
  @Test("A raise answers nil and is not recorded")
  func raiseIsNotRecorded() {
    let dictionary = NSMutableDictionary()
    // A nil key raises, so this is a raise and not a lookup failure.
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.send(dictionary, "setObject:forKey:", "value", nil)
    }
    #expect(IMCoreRuntime.readObject(dictionary, "setObject:forKey:", "value", nil) == nil)
    #expect(
      IMCoreRuntime.missingSelectors.report.selectors.allSatisfy {
        $0.selector != "setObject:forKey:"
      })
  }

  @Test("A missing class is recorded with no selector, and an expected one is not")
  func missingClass() {
    #expect(IMCoreRuntime.readSharedInstance(ofClass: "BBOptionalReadNoSuchClass") == nil)
    #expect(
      recorded("BBOptionalReadNoSuchClass")
        == [HelperMissingSelector(className: "BBOptionalReadNoSuchClass", selector: nil)])
    #expect(
      IMCoreRuntime.readSharedInstance(ofClass: "BBOptionalReadAlsoAbsent", absence: .expected)
        == nil)
    #expect(recorded("BBOptionalReadAlsoAbsent").isEmpty)
  }

  @Test("A class with no singleton accessor is recorded under every accessor tried")
  func missingAccessor() {
    #expect(
      IMCoreRuntime.readSharedInstance(
        ofClass: "BBOptionalReadNoSingleton", accessors: ["sharedInstance", "sharedList"])
        == nil)
    #expect(
      recorded("BBOptionalReadNoSingleton")
        == [
          HelperMissingSelector(
            className: "BBOptionalReadNoSingleton", selector: "sharedInstance / sharedList")
        ])
  }

  /// FindMy switched off by policy: every name is there and the singleton is not.
  @Test("A singleton that answers nil is not a miss")
  func nilSingleton() {
    #expect(IMCoreRuntime.readSharedInstance(ofClass: "BBOptionalReadNilSingleton") == nil)
    #expect(recorded("BBOptionalReadNilSingleton").isEmpty)
    #expect(IMCoreRuntime.readSharedInstance(ofClass: "BBOptionalReadSingleton") != nil)
    #expect(recorded("BBOptionalReadSingleton").isEmpty)
  }

  @Test("The record is bounded, and says whether an entry was new")
  func bounded() {
    let log = MissingSelectorLog()
    #expect(log.record(HelperMissingSelector(className: "A", selector: "a")))
    #expect(!log.record(HelperMissingSelector(className: "A", selector: "a")))
    for index in 0..<(MissingSelectorLog.limit + 10) {
      log.record(HelperMissingSelector(className: "B", selector: "s\(index)"))
    }
    #expect(log.report.selectors.count == MissingSelectorLog.limit)
  }

  /// Both helpers answer a heartbeat with this; an empty record sends no fields at all.
  @Test("The heartbeat reply carries the record, and nothing while it is empty")
  func heartbeatReply() throws {
    let log = MissingSelectorLog()
    #expect(log.heartbeat.wire.fields.isEmpty)
    log.record(HelperMissingSelector(className: "IMChat", selector: "bbGone"))
    log.record(HelperMissingSelector(className: "IMFMFSession", selector: nil))
    let data = try JSONEncoder().encode(log.heartbeat.wire.json)
    let decoded = try JSONDecoder().decode(WireJSON.self, from: data)
    #expect(try MessagesHelper.Heartbeat.reply(from: decoded).missingSelectors == log.report)
  }
}

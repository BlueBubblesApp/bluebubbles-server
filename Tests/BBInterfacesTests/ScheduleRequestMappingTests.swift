//  ScheduleRequestMappingTests
//  What a `/message/schedule` body becomes, read through the routes' declared fields
//  (`ScheduleCreateInput`, `ScheduleUpdateInput`) rather than by key.
//
//  This pins the readings a client can see: a quoted
//  `scheduledFor` is a date (the validator's `numeric` passes it, so refusing it would
//  contradict the rule it just passed), the refusals come in the order the route has always
//  used, and on an update `"schedule": null` takes the recurrence away while an absent one
//  leaves it alone.

import BBCore
import Foundation
import Testing

@testable import BBInterfaces

@Suite("Schedule request mapping")
struct ScheduleRequestMappingTests {

  private static let payload: JSONValue = .object([
    "chatGuid": .string("any;-;someone@example.com"),
    "message": .string("BB test schedule"),
    "method": .string("apple-script"),
  ])

  private func refusal(_ body: [String: JSONValue]) -> String? {
    do {
      _ = try ScheduleInterface.NewMessage(v1: RequestValues(.object(body)))
      return nil
    } catch InterfaceError.invalidRequest(let sentence) {
      return sentence
    } catch {
      return "\(error)"
    }
  }

  @Test("A create reads every field, a quoted date included, and keeps the payload whole")
  func create() throws {
    let message = try ScheduleInterface.NewMessage(
      v1: RequestValues(
        .object([
          "type": .string("send-message"),
          "payload": Self.payload,
          "scheduledFor": .string("1788440082220"),
          "schedule": .object(["type": .string("once")]),
        ])))
    #expect(message.type == "send-message")
    #expect(message.payload.json == Self.payload)
    #expect(message.scheduledFor == Date(timeIntervalSince1970: 1_788_440_082.220))
    #expect(message.schedule?.value == .object(["type": .string("once")]))
  }

  @Test("A create refuses the payload first, then the date")
  func createRefusalOrder() {
    #expect(refusal([:]) == "`payload` is required and must be an object")
    #expect(refusal(["payload": .string("x")]) == "`payload` is required and must be an object")
    #expect(
      refusal(["payload": Self.payload, "schedule": .object(["type": .string("once")])])
        == "`scheduledFor` is required, as epoch milliseconds")
  }

  @Test("An update leaves out what is absent, and a null schedule removes the recurrence")
  func update() throws {
    let untouched = try ScheduleInterface.Change(v1: RequestValues(.object([:])))
    #expect(untouched.payload == nil)
    #expect(untouched.scheduledFor == nil)
    #expect(untouched.schedule == nil)

    let cleared = try ScheduleInterface.Change(
      v1: RequestValues(.object(["schedule": .null, "scheduledFor": .int(1_788_443_682_220)])))
    #expect(cleared.schedule == .some(nil))
    #expect(cleared.scheduledFor == Date(timeIntervalSince1970: 1_788_443_682.220))
  }
}

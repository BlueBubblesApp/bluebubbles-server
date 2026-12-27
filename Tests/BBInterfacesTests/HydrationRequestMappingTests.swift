//  HydrationRequestMappingTests
//  `POST /api/v1/message/hydrate`'s body read into a `HydrationRequest`, refused in the route's
//  order and with its sentences, without HTTP.

import BBCore
import BBEvents
import BBInterfaces
import Foundation
import Testing

@Suite("Hydration request mapping")
struct HydrationRequestMappingTests {

  @Test("No body, no GUIDs and too many GUIDs are each refused with the route's sentence")
  func refusals() throws {
    #expect(throws: InterfaceError.invalidRequest("a JSON body with `guids` is required")) {
      _ = try HydrationRequest(v1: nil)
    }
    #expect(throws: InterfaceError.invalidRequest("`guids` must not be empty")) {
      _ = try HydrationRequest(v1: .object([:]))
    }
    let limit = HydrationRequest.maximumGUIDs
    let tooMany = (0...limit).map { JSONValue.string("guid-\($0)") }
    #expect(
      throws: InterfaceError.invalidRequest(
        "asked for \(limit + 1) messages; the limit is \(limit)")
    ) {
      _ = try HydrationRequest(v1: .object(["guids": .array(tooMany)]))
    }
  }

  @Test("A body within the limits reads its GUIDs and the attachment flag")
  func accepted() throws {
    let request = try HydrationRequest(
      v1: .object([
        "guids": .array([.string("A1"), .string("A1")]), "withAttachments": .bool(true),
      ]))
    #expect(request.guids == ["A1", "A1"])
    #expect(request.uniqueGUIDs == ["A1"])
    #expect(request.withAttachments)
  }
}

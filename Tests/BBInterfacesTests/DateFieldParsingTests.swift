//  DateFieldParsingTests
//  `dateField` on the wire: absent and `created` are the reference's behavior, the three
//  additions parse case-insensitively, and anything else is refused rather than defaulted.

import BBCore
import BBIMessage
import BBInterfaces
import Testing

@Suite("dateField parsing")
struct DateFieldParsingTests {

  @Test("absent and created bracket on date, as the reference does")
  func defaults() throws {
    #expect(try MessageReader.Query.dateField(named: nil) == .created)
    #expect(try MessageReader.Query.dateField(named: "") == .created)
    #expect(try MessageReader.Query.dateField(named: "created") == .created)
    #expect(try MessageReader.Query.parse(.object([:])).dateField == .created)
  }

  @Test("the five additions parse, whatever the case")
  func additions() throws {
    #expect(try MessageReader.Query.dateField(named: "delivered") == .delivered)
    #expect(try MessageReader.Query.dateField(named: "Read") == .read)
    #expect(try MessageReader.Query.dateField(named: "UPDATED") == .updated)
    #expect(try MessageReader.Query.dateField(named: "edited") == .edited)
    #expect(try MessageReader.Query.dateField(named: "retracted") == .retracted)
    let query = try MessageReader.Query.parse(.object(["dateField": .string("read")]))
    #expect(query.dateField == .read)
  }

  @Test("an unknown value is refused, never read as the default")
  func unknownIsRefused() {
    #expect(throws: InterfaceError.self) {
      try MessageReader.Query.dateField(named: "sent")
    }
    #expect(throws: InterfaceError.self) {
      try MessageReader.Query.parse(.object(["dateField": .string("played")]))
    }
  }
}

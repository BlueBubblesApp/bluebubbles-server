//  ResponseEnvelopeTests
//  The envelope every JSON response uses.
//
//  `data` and `metadata` are absent rather than null when there is nothing to carry, and the
//  error types keep their wire strings. A strict parser rejects a null where it expected a
//  missing key, and a client branches on `error.type`.

import BBCore
import BBHTTPAPI
import Foundation
import Testing

@Suite("Response envelope")
struct ResponseEnvelopeTests {

  /// `data` and `metadata` are omitted when absent, never emitted as null. A strict client
  /// parser treats the two differently.
  @Test("Absent data and metadata are omitted, not nulled")
  func absentFieldsAreOmitted() throws {
    let envelope = ResponseEnvelope(status: 200, message: "Success")
    let decoded = try JSONValue.parse(envelope.encoded())

    #expect(decoded.objectKeys == ["status", "message"])
    #expect(decoded["status"] == .int64(200))
    #expect(decoded["message"] == .string("Success"))
  }

  @Test("Present data is included")
  func presentDataIsIncluded() throws {
    let envelope = ResponseEnvelope.success(
      .object(["guid": .string("A1")]),
      metadata: .object(["total": .int(1)])
    )
    let decoded = try JSONValue.parse(envelope.encoded())

    #expect(decoded["data"]?["guid"] == .string("A1"))
    #expect(decoded["metadata"]?["total"] == .int64(1))
  }

  /// The AES path is retired but clients still read the field, so it must survive when set
  /// and stay absent when not, rather than appearing as false.
  @Test("encrypted appears only when set")
  func encryptedIsOptional() throws {
    let without = try JSONValue.parse(ResponseEnvelope(status: 200, message: "Success").encoded())
    #expect(!without.objectKeys.contains("encrypted"))

    let with = try JSONValue.parse(
      ResponseEnvelope(status: 200, message: "Success", encrypted: false).encoded()
    )
    #expect(with["encrypted"] == .bool(false))
  }

  @Test("An error body carries its type and message")
  func errorBodyShape() throws {
    let envelope = ResponseEnvelope(
      status: 400,
      message: ResponseMessage.badRequest.rawValue,
      error: ErrorBody(type: .validationError, message: "chatGuid is required")
    )
    let decoded = try JSONValue.parse(envelope.encoded())

    #expect(decoded["error"]?["type"] == .string("Validation Error"))
    #expect(decoded["error"]?["message"] == .string("chatGuid is required"))
  }

  /// POST /facetime/leave/:call_uuid answers 201 "No Data" rather than 200 "Success".
  @Test("noData is 201, not 200")
  func noDataStatus() throws {
    let decoded = try JSONValue.parse(ResponseEnvelope.noData().encoded())
    #expect(decoded["status"] == .int64(201))
    #expect(decoded["message"] == .string("No Data"))
  }

  /// The original enum spells this DATABSE_ERROR. The wire value is what clients match on,
  /// so it is the spelling that has to be right.
  @Test("Wire strings for the error types are frozen")
  func errorTypeWireValues() {
    #expect(ErrorType.databaseError.rawValue == "Database Error")
    #expect(ErrorType.iMessageError.rawValue == "iMessage Error")
    #expect(ResponseMessage.unknownIMessageError.rawValue == "Unknown iMessage Error")
  }
}

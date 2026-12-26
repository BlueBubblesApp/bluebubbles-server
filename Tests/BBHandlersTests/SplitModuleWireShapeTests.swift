//  SplitModuleWireShapeTests
//  Splitting a module must not change a single byte a client sees.
//
//  `BBMedia` and `BBAppStore` sit below `BBInterfaces`, so they cannot throw `InterfaceError`
//  — the domain layer depends on them, so naming its error type would be a cycle — and each
//  has its own vocabulary: `UploadError` and `StoreError`.
//
//  Rule 1 says module layout is not a reason for a client to see anything different. The
//  translations in `UploadError+HTTP` and `StoreError+HTTP` follow `InterfaceError+HTTP`
//  rather than deciding again, and this asserts them against it rather than against
//  themselves: every case is compared to the `InterfaceError` case it stands for, so a
//  divergence in status, error type or envelope sentence fails here rather than in somebody's
//  client.
//
//  It also pins the pairing that looks wrong and is the contract: 404 reports "Database
//  Error", not "Not Found".

import BBAppStore
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBMedia
import BBSerialization
import Foundation
import Testing

@Suite("Split-module wire shape")
struct SplitModuleWireShapeTests {

  /// Everything a client can observe about an error response.
  private struct Shape: Equatable, CustomStringConvertible {
    let status: Int
    let errorType: ErrorType
    let responseMessage: String
    let errorMessage: String

    init(_ error: any HTTPError) {
      status = error.status
      errorType = error.errorType
      responseMessage = error.responseMessage
      errorMessage = error.errorMessage
    }

    var description: String {
      "\(status) \(errorType) message=\(responseMessage) error=\(errorMessage)"
    }
  }

  @Test("An upload refusal is the 400 it was as an InterfaceError")
  func uploadRefusalIsUnchanged() {
    let sentence = "`filePath` must name a file returned by /api/v1/attachment/upload"
    #expect(
      Shape(UploadError.pathNotPermitted)
        == Shape(InterfaceError.invalidRequest(sentence)))
  }

  /// The reference raises this inside the chunk route's send `try`, whose catch makes it an
  /// `IMessageError` carrying the route's sentence. It replaced `chunkOutOfOrder`, a 400 for
  /// a slice arriving before slice 0, which the reference never refused.
  @Test("A transfer completed with a chunk missing is the reference's iMessage Error")
  func missingChunksIsTheReferences() {
    let error = UploadError.missingChunks(expected: 2, found: 1)
    #expect(error.status == 500)
    #expect(error.errorType == .iMessageError)
    #expect(error.responseMessage == "Attachment Chunk Send Error")
    #expect(error.errorMessage == "Missing chunks. Expected 2 chunks, but found 1.")
  }

  /// The one case with no `InterfaceError` predecessor: the chunked route had no size bound
  /// at all, so there is nothing to transcribe and the status is a decision rather than a
  /// transcription. A 413 because that is what `PayloadTooLarge` already answers for the
  /// per-request ceiling, and this is the same refusal about the same upload one scale up.
  ///
  /// Unreachable by a shipped client — the ceiling is ten times what the whole-file route
  /// accepts — which is what makes choosing a new status safe under rule 1.
  @Test("The transfer ceiling is a 413, beside the 400s it sits with")
  func transferCeilingIsPayloadTooLarge() {
    let error = UploadError.transferTooLarge(limit: 1024 * 1024 * 1024)
    let perRequest = PayloadTooLarge(limit: 1024 * 1024 * 1024)
    #expect(error.status == perRequest.status)
    #expect(error.errorType == perRequest.errorType)
    #expect(error.responseMessage == perRequest.responseMessage)
    // The SENTENCE differs, and has to: a client told "request body" about a 4 MB chunk that
    // was accepted would shrink its chunks forever against a limit on the whole transfer.
    #expect(error.errorMessage == "Upload exceeds the 1024 MB limit for a single transfer")
    #expect(error.status == 413)
    #expect(UploadError.pathNotPermitted.status == 400)
  }

  @Test("A store not-found is the 404 it was, reporting Database Error")
  func storeNotFoundIsUnchanged() {
    let message = ReferenceMessages.webhookNotFound
    #expect(Shape(StoreError.notFound(.webhook)) == Shape(InterfaceError.notFound(message)))
    // The sentence too, verbatim: the store names the table and the translation supplies the
    // reference's wording, so a client reads what it always read.
    #expect(StoreError.notFound(.webhook).errorMessage == "Webhook does not exist!")
    // Stated separately as well as compared, because this is the pairing a reader will
    // assume is a mistake and correct: the reference sends "Database Error" with a 404 and
    // clients have branched on it for years.
    #expect(StoreError.notFound(.webhook).status == 404)
    #expect(StoreError.notFound(.webhook).errorType == .databaseError)
  }

  @Test("A store invalid-request is the 400 it was")
  func storeInvalidRequestIsUnchanged() {
    let message = "another webhook is already registered for that URL"
    #expect(
      Shape(StoreError.invalidRequest(message)) == Shape(InterfaceError.invalidRequest(message)))
  }

  @Test("Both new error types reach the renderer as HTTPError, not as a generic 500")
  func bothConformToHTTPError() {
    // The failure mode this guards: an error the renderer does not recognize comes back as a
    // generic `Server Error` 500. A 400 that silently became a 500 would be invisible to
    // every other test here, because the sentence would still be right.
    // `missingChunks` is left out: it IS a 500, by the reference's choice, and
    // `missingChunksIsTheReferences` holds it to the iMessage Error that 500 has to be.
    let errors: [any Error] = [
      UploadError.pathNotPermitted,
      UploadError.transferTooLarge(limit: 1024),
      StoreError.notFound(.webhook),
      StoreError.invalidRequest("x"),
    ]
    for error in errors {
      #expect(error is any HTTPError, "\(type(of: error)) must carry its own status")
      #expect((error as? any HTTPError)?.status != 500)
    }
  }

  /// The rename refusal moved from the handler into `ChatInterface.update`, which cannot name
  /// an HTTP type. Held to the `IMessageError` the handler threw, both halves verbatim.
  @Test("A rename refused for a one-to-one chat is the 500 the handler threw")
  func renameRefusalIsUnchanged() {
    let refusal = ChatInterface.RenameRefusal.notAGroup
    let original = IMessageError("Chat is not a group", message: "Cannot rename a non-group chat!")
    #expect(Shape(refusal) == Shape(original))
    #expect(refusal.data == original.data)
  }
}

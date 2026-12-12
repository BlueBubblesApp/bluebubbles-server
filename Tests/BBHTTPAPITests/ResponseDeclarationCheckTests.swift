//  ResponseDeclarationCheckTests
//  A route that declares its `ResponseShape` is refused, in a DEBUG build, any other answer.

import BBCore
import BBRouteContract
import Testing

@testable import BBHTTPAPI

@Suite("Response declaration check")
struct ResponseDeclarationCheckTests {

  static let route = RouteDefinition(
    .get, "status", .genmojiStatus, response: .object(GenmojiStatusResponse.self, summary: ""))

  @Test("The declared shape passes, cached or not")
  func declaredShapePasses() throws {
    try ResponseDeclarationCheck.check(.encoded(GenmojiStatusResponse.example), against: Self.route)
    try ResponseDeclarationCheck.check(
      .cached(.encoded(GenmojiStatusResponse.example), .revalidated("t")), against: Self.route)
  }

  @Test("Another shape, or a hand-built tree, is refused")
  func otherAnswersAreRefused() {
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(
        .encoded(GenmojiDeletedResponse.example), against: Self.route)
    }
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(.data(.object([:])), against: Self.route)
    }
  }

  @Test("A listing is held row by row")
  func listsAreChecked() throws {
    let route = RouteDefinition(
      .get, "library", .genmojiLibrary,
      response: .list(GenmojiLibraryRowResponse.self, summary: ""))
    try ResponseDeclarationCheck.check(
      .page([GenmojiLibraryRowResponse.example], Page(limit: 1, offset: 0)), against: route)
    try ResponseDeclarationCheck.check(.encodedList([GenmojiLibraryRowResponse]()), against: route)
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(
        .encodedList([GenmojiStatusResponse.example]), against: route)
    }
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(.page([JSONValue.object([:])]), against: route)
    }
  }

  @Test("No data, one entity row and a listing of them are held to what they declare")
  func shapelessDeclarations() throws {
    let empty = RouteDefinition(.post, "pin", .chatPin, response: .empty(summary: ""))
    try ResponseDeclarationCheck.check(.data(nil), against: empty)
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(.data(.object([:])), against: empty)
    }
    let row = RouteDefinition(
      .post, "app", .messageSendApp, response: .entity(.message, summary: ""))
    try ResponseDeclarationCheck.check(.data(.object(["guid": .string("g")])), against: row)
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(.data(nil), against: row)
    }
    let rows = RouteDefinition(
      .get, "pin", .chatPinned, response: .entityList(.chat, summary: ""))
    try ResponseDeclarationCheck.check(.page([.object([:])]), against: rows)
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(.data(.object([:])), against: rows)
    }
  }

  @Test("A listing of shapes carries the metadata a listing of JSON does")
  func typedPagesKeepTheirMetadata() {
    let rows = [GenmojiLibraryRowResponse.example, GenmojiLibraryRowResponse.example]
    for window in [nil, Page(limit: 5, offset: 1)] as [Page?] {
      for total in [nil, 9] as [Int?] {
        guard
          case .encodedList(let typed, let typedMetadata) = RouteResult.page(
            rows, window, total: total, extra: ["revision": .string("r")]),
          case .data(let json, let jsonMetadata, nil) = RouteResult.page(
            rows.map(\.json), window, total: total, extra: ["revision": .string("r")])
        else {
          Issue.record("expected a typed listing and a JSON one")
          continue
        }
        #expect(typedMetadata == jsonMetadata)
        #expect(JSONValue.array(typed.map(\.json)) == json)
      }
    }
  }

  @Test("A route that declares nothing is not checked")
  func undeclaredRoutesPass() throws {
    try ResponseDeclarationCheck.check(
      .data(.object([:])), against: RouteDefinition(.get, "x", .genmojiStatus))
  }
}

//  ContactAvatarEntryTests
//  Every entry of a contact write carries its `avatar` to the interface.
//
//  The create and update routes take one object or an array of them, and wrap the first form
//  into the second. The picture has to survive that wrapping for each entry on its own: a
//  batch where the first entry's picture was applied to all of them, or to none, answers 200
//  either way.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBInterfaces
import Foundation
import Testing

@testable import BBHandlers

@Suite("Contact write entries carry their avatar")
struct ContactAvatarEntryTests {

  private func drafts(_ json: String) throws -> [ContactInterface.ContactDraft] {
    ContactHandlers.entries(in: try JSONValue.parse(Data(json.utf8)))
      .map(ContactInterface.ContactDraft.init(v1:))
  }

  @Test("A bare object is one entry, with its avatar")
  func bareObject() throws {
    let drafts = try drafts(
      #"{"firstName":"Ada","phoneNumbers":["+12025550143"],"avatar":"iVBORw0KGgo="}"#)
    #expect(drafts.map(\.avatar) == [.encoded("iVBORw0KGgo=")])
  }

  @Test("Each entry of a batch keeps its own: a picture, none, and a removal")
  func batch() throws {
    let drafts = try drafts(
      """
      [{"firstName":"Ada","phoneNumbers":["+12025550143"],"avatar":"iVBORw0KGgo="},
       {"firstName":"Bea","emails":["someone@example.com"]},
       {"firstName":"Cy","phoneNumbers":["+12025550144"],"avatar":""}]
      """)
    #expect(drafts.map(\.avatar) == [.encoded("iVBORw0KGgo="), .keep, .encoded("")])
  }
}

//  StickerResponseShapeTests
//  `sticker.save` answers two ways, and the route declares both.
//
//  The sticker as the store holds it, or, on a Mac without Full Disk Access, a four-field
//  acknowledgment. A hand-written table once described only the first, so the document
//  declared `identifier`, `kind` and `effect` REQUIRED on a response that carries none of
//  them and omitted `saved` entirely. The route now declares `ResponseDeclaration.oneOf`
//  over the two shapes, the document's schema is generated from them (`ResponseShapeTests`),
//  a DEBUG build refuses an answer of any other type (`ResponseDeclarationCheck`), and the
//  exact trees are pinned in `V2ResponsePinTests`. What is left here is what is particular
//  to the two shapes: that the degraded one says the save worked and offers no identifier,
//  and that the fields they share are spelled alike.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBOpenAPI
import BBPrivateAPIContract
import BBRouteContract
import Testing

@Suite("The sticker save declares and sends both of its shapes")
struct StickerResponseShapeTests {

  private func keys(_ shape: any ResponseShape.Type) -> Set<String> {
    Set(shape.properties.map(\.name))
  }

  @Test("sticker.save declares both of the shapes it can answer with")
  func bothShapesAreDeclared() {
    guard
      case .oneOf(let variants, _)? = RouteTable.everyRoute.first(where: {
        $0.handlerID == .stickerSave
      })?.response
    else {
      Issue.record("sticker.save does not declare a oneOf")
      return
    }
    #expect(variants.count == 2)
    #expect(ResponseBodies.byHandler[.stickerSave]?.variants.count == 2)
  }

  @Test("The degraded response carries no identifier, in either spelling, and says it saved")
  func degradedCarriesNoIdentifier() {
    // The reason the shapes differ at all. The only identifier available at that point is
    // the donation's, which every read route answers 404 for, so sending it would hand a
    // client something worse than nothing.
    let saved = SavedSticker(
      identifier: "8A7657D3-E58A-440B-8FCA-7F4389F49DEA",
      externalURI: "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA",
      byteCount: 528)
    guard case .object(let fields) = StickerInterface.serialize(saved).json else {
      Issue.record("expected an object")
      return
    }
    #expect(fields["identifier"] == nil)
    #expect(fields["id"] == nil)
    #expect(fields["saved"] == .bool(true))
  }

  @Test("The two shapes agree about every field they share")
  func sharedFieldsAgree() {
    // `external_uri`, `byte_count` and `shelf` are on both. A client that reads those before
    // branching must not have to know which shape it got.
    let full = keys(StickerResponse.self)
    let degraded = keys(StickerSavedUnreadableResponse.self)
    #expect(degraded.subtracting(["saved"]).isSubset(of: full))
  }
}

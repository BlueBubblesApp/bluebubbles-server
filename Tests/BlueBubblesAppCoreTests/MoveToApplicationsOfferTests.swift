//  MoveToApplicationsOfferTests
//  Who is asked to move the app to Applications, and what they are told.

import BBSystem
import BlueBubblesAppCore
import Testing

@Suite("The offer to move to Applications")
struct MoveToApplicationsOfferTests {

  @Test("Asked of a person who opened a temporary copy, and of nobody else")
  func whoIsAsked() {
    let offer = MoveToApplicationsOffer.shouldOffer
    #expect(offer(.translocated, false, false))
    #expect(offer(.readOnlyVolume, false, false))
    // A copy that is fine where it is.
    #expect(!offer(nil, false, false))
    // The launch agent, and a script or headless launch, have nobody to answer a dialog.
    #expect(!offer(.readOnlyVolume, true, false))
    #expect(!offer(.translocated, false, true))
  }

  @Test("The message names the place, and the copy it replaces only when there is one")
  func message() {
    let fresh = MoveToApplicationsOffer.message(location: .readOnlyVolume, replacing: nil)
    #expect(fresh.contains("disk image"))
    #expect(!fresh.contains("Trash"))

    let replacing = MoveToApplicationsOffer.message(
      location: .translocated, replacing: .init(version: "1.2.3"))
    #expect(replacing.contains("temporary copy"))
    #expect(replacing.contains("(version 1.2.3) will be moved to the Trash"))

    let unversioned = MoveToApplicationsOffer.message(
      location: .translocated, replacing: .init(version: nil))
    #expect(unversioned.contains("The copy already in Applications will be moved to the Trash"))
  }
}

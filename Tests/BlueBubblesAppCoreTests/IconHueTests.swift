//  IconHueTests
//  Every kind of service has a tile color, and no two kinds share one.

import BBServiceKit
import BlueBubblesAppCore
import Testing

@Suite("Icon hue")
struct IconHueTests {

  /// A list of services is scanned by color before a word is read, which only works while
  /// one color means one kind.
  @Test("Each service category has its own hue")
  func categoriesAreDistinct() {
    let hues = ServiceCategory.allCases.map(IconHue.init)
    #expect(Set(hues).count == ServiceCategory.allCases.count)
  }

  @Test("A connection method is blue, and where events go is not")
  func theTwoBusiestSections() {
    // The two sections at the top of the Integrations page, one under the other.
    #expect(IconHue(.reverseProxy) == .blue)
    #expect(IconHue(.eventSink) != IconHue(.reverseProxy))
  }
}

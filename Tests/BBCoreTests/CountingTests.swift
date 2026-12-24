//  CountingTests
//  The plural helper every count-and-noun sentence goes through.

import BBCore
import Foundation
import Testing

@Suite("Counting")
struct CountingTests {

  @Test("One is singular, everything else is not")
  func agreement() {
    #expect(1.counted("device") == "1 device")
    #expect(2.counted("device") == "2 devices")
    // Zero is plural in English, which is the case a naive `> 1` gets wrong.
    #expect(0.counted("device") == "0 devices")
  }

  @Test("An irregular plural can be given")
  func irregular() {
    #expect(1.counted("entry", "entries") == "1 entry")
    #expect(3.counted("entry", "entries") == "3 entries")
  }

  @Test("The number is formatted")
  func grouping() {
    // A count in a sentence is a quantity, so it takes a thousands separator, unlike a
    // port, which is an identifier and is rendered with grouping switched off. The locale is
    // named: the separator is the Mac's, and "1,024" is only what a US English Mac writes.
    let english = Locale(identifier: "en_US")
    #expect(1024.counted("message", locale: english) == "1,024 messages")
    #expect(1024.counted("message", locale: Locale(identifier: "de_DE")) == "1.024 messages")
  }
}

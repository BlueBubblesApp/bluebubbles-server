//  NewContactFormTests
//  The Add Contact sheet says what is missing before Add is pressed, by the server's own
//  rules, and splits several addresses typed into one field.

import BBInterfaces
import BlueBubblesAppCore
import Testing

@Suite("New contact form")
struct NewContactFormTests {

  @Test("An empty form asks for a name first")
  func empty() {
    let form = NewContactForm()
    #expect(form.missing == "Enter a first, last or display name.")
    #expect(form.draft == nil)
  }

  @Test("A name alone asks for an address", arguments: ["first", "last", "display"])
  func nameOnly(_ field: String) {
    var form = NewContactForm()
    switch field {
    case "first": form.firstName = "Ada"
    case "last": form.lastName = "Lovelace"
    default: form.displayName = "Ada L."
    }
    #expect(form.missing == "Enter at least one phone number or email address.")
  }

  @Test("Blank names do not count as names")
  func blankName() {
    var form = NewContactForm()
    form.firstName = "   "
    form.emailAddresses = "someone@example.com"
    #expect(form.missing == "Enter a first, last or display name.")
  }

  @Test("Several entries split on commas and new lines, trimmed, blanks dropped")
  func entries() throws {
    var form = NewContactForm()
    form.firstName = " Ada "
    form.phoneNumbers = "+12025550143, \n +12025550144,,"
    form.emailAddresses = "someone@example.com\n"
    let draft = try #require(form.draft)
    #expect(draft.firstName == "Ada")
    #expect(draft.lastName == nil)
    #expect(draft.phoneNumbers == ["+12025550143", "+12025550144"])
    #expect(draft.emailAddresses == ["someone@example.com"])
  }
}

//  AttachmentCacheModelTests
//  The cache's size reads, a clear says what it removed, and a refusal is said.

import BBCore
import BlueBubblesAppCore
import Testing

@Suite("Attachment cache model")
@MainActor
struct AttachmentCacheModelTests {

  private struct Refused: Error {}

  @Test("The size reads, and a clear says what went and re-reads it")
  func clear() async {
    var held = AttachmentCacheModel.Usage(files: 3, bytes: 3_000_000)
    let model = AttachmentCacheModel(
      doors: .init(
        usage: { held },
        clear: {
          defer { held = .init(files: 0, bytes: 0) }
          return held
        }))
    await model.screen.reload()
    #expect(model.screen.state.value == .init(files: 3, bytes: 3_000_000))

    await model.clear()
    #expect(model.status == .done("Cleared 3 files, 3 MB."))
    #expect(model.screen.state.value?.summary == "Empty")
  }

  @Test("An empty cache says there was nothing to clear")
  func nothingToClear() async {
    let model = AttachmentCacheModel(
      doors: .init(usage: { .init(files: 0, bytes: 0) }, clear: { .init(files: 0, bytes: 0) }))
    await model.clear()
    #expect(model.status == .done("There was nothing to clear."))
  }

  @Test("A clear that fails says so and leaves no status")
  func refused() async {
    let model = AttachmentCacheModel(
      doors: .init(usage: { .init(files: 1, bytes: 1) }, clear: { throw Refused() }))
    await model.clear()
    #expect(model.status == nil)
    #expect(model.screen.problem == "Could not clear the converted attachments.")
  }
}

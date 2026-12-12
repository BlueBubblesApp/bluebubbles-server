//  AttachmentInputs
//  What the attachment reads take: one attachment by GUID, the download, the forced
//  download, and the blurhash.
//
//  The two download routes and blurhash share one rule set in the reference, and so share
//  it here: `AttachmentDownloadRules` is its every rule. A rule whose field a route does not
//  read is listed from there; a field a route reads is declared on that route under the
//  same rules, because each reads differently (the download refuses a width below 1, the
//  blurhash reads any number). `ValidationRuleParityTests` holds all three to the reference.

/// The reference's download rules, shared by `attachment/:guid/download`,
/// `attachment/:guid/download/force` and `attachment/:guid/blurhash`, in its order.
package enum AttachmentDownloadRules {
  package static let height: [ValidationRule] = [.numeric, .min(1)]
  package static let width: [ValidationRule] = [.numeric, .min(1)]
  package static let quality: [ValidationRule] = [.string, .inList(["good", "better", "best"])]
  package static let force: [ValidationRule] = [.boolean]
  package static let original: [ValidationRule] = [.boolean]

  /// A rule no route here reads a field for: validated, never documented.
  package static func unread(_ name: String, _ rules: [ValidationRule]) -> InputDescriptor {
    InputDescriptor.rule(name, rules, in: .query)
  }
}

/// `GET attachment/:guid`.
package enum AttachmentFindInput {
  package static let guid = InputField.string("guid", in: .path).rules(.required, .string)

  package static let input = RouteInput(Self.self, validates: .path, [guid])
}

/// `GET attachment/:guid/download`.
package enum AttachmentDownloadInput {
  package static let height = InputField.integer("height", .positive, in: .query)
    .rules(.numeric, .min(1))
    .described("Resize height in pixels, preserving aspect.")
  package static let width = InputField.integer("width", .positive, in: .query)
    .rules(.numeric, .min(1))
    .described("Resize width in pixels, preserving aspect.")
  /// The sentence is the conversion's own refusal, with every quality it knows.
  package static let quality = InputField.choice(
    "quality", ["good", "better", "best"],
    rejection: "Invalid quality specified! Must be one of: good, better, best", in: .query
  )
  .rules(.string, .inList(["good", "better", "best"]))
  .described(
    "Re-encode quality when converting or resizing: `good`, `better` or `best`. Anything "
      + "else is a 400.")
  package static let original = InputField.boolean("original", .truthy, in: .query)
    .rules(.boolean)
    .described(
      "Serve the file as stored rather than converting it. HEIC and CAF are converted by "
        + "default for clients that cannot read them, to the type the attachment's "
        + "`mimeType` reports.", default: "false")

  package static let input = RouteInput(
    Self.self, validates: .query,
    [
      height, width, quality,
      AttachmentDownloadRules.unread("force", AttachmentDownloadRules.force),
      original,
    ])
}

/// `GET attachment/:guid/download/force`, which validates the download's query and reads
/// none of it.
package enum AttachmentForceDownloadInput {
  package static let input = RouteInput(
    Self.self, validates: .query,
    [
      AttachmentDownloadRules.unread("height", AttachmentDownloadRules.height),
      AttachmentDownloadRules.unread("width", AttachmentDownloadRules.width),
      AttachmentDownloadRules.unread("quality", AttachmentDownloadRules.quality),
      AttachmentDownloadRules.unread("force", AttachmentDownloadRules.force),
      AttachmentDownloadRules.unread("original", AttachmentDownloadRules.original),
    ])
}

/// `GET attachment/:guid/blurhash`.
package enum AttachmentBlurhashInput {
  package static let height = InputField.integer("height", .parseInt, in: .query)
    .rules(.numeric, .min(1))
    .described("As `width`; the larger of the two is used.")
  package static let width = InputField.integer("width", .parseInt, in: .query)
    .rules(.numeric, .min(1))
    .described(
      "Upper bound on the box the image is scaled into before hashing. A blurhash is a "
        + "very low-frequency summary, so a smaller box is the same hash for less work.",
      default: "64")
  /// Validated, and has no effect: see the blurhash handler.
  package static let quality = InputField.string("quality", in: .query)
    .rules(.string, .inList(["good", "better", "best"]))
    .described(
      "Accepted for compatibility and has no effect: it selects Electron's image resize "
        + "filter, which has no counterpart in the Core Graphics path used here."
    )
    .inert(
      "selects the reference's image resize filter, which has no counterpart in the Core "
        + "Graphics path used here; changes no byte of the hash")
  package static let componentX = InputField.integer("componentX", .parseInt, in: .query)
    .described("Horizontal BlurHash components.", default: "3")
  package static let componentY = InputField.integer("componentY", .parseInt, in: .query)
    .described("Vertical BlurHash components.", default: "3")

  package static let input = RouteInput(
    Self.self, validates: .query,
    [
      height, width, quality,
      AttachmentDownloadRules.unread("force", AttachmentDownloadRules.force),
      AttachmentDownloadRules.unread("original", AttachmentDownloadRules.original),
      componentX, componentY,
    ])
}

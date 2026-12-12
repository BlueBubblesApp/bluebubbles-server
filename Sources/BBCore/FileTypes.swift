//  FileTypes
//  The MIME type and kind of a file, from its extension or a uniform type identifier.
//
//  A lookup in `UniformTypeIdentifiers`, with no I/O, and in BBCore because handlers and
//  interfaces both ask it: a handler names the `Content-Type` of a file it serves, and an
//  interface describes the type of an attachment, a sticker or a Genmoji. Beside the media
//  converters in BBMedia, a handler would link the converters to name a MIME type, and
//  `HandlerBoundaryPolicyTests` counts that as infrastructure a handler should not reach.

import Foundation
import UniformTypeIdentifiers

package enum FileTypes {

  /// The MIME type for a path.
  ///
  /// Derived from the extension via UTType rather than shelling out to `file`. A type that
  /// cannot be identified is reported as the generic binary type rather than guessed at:
  /// a wrong MIME type makes a client render an attachment as the wrong kind of thing.
  package static func mimeType(for path: String) -> String {
    let ext = (path as NSString).pathExtension
    guard !ext.isEmpty,
      let type = UTType(filenameExtension: ext),
      let mime = type.preferredMIMEType
    else { return "application/octet-stream" }
    return mime
  }

  /// The MIME type for a UNIFORM TYPE IDENTIFIER, as a store or a database records one.
  ///
  /// Separate from `mimeType(for:)` because there is no path involved: the sticker store
  /// keeps `public.png` and `public.heic` per representation and never a filename, so
  /// deriving a type from an extension would mean inventing one first.
  package static func mimeType(forIdentifier identifier: String) -> String {
    guard let type = UTType(identifier), let mime = type.preferredMIMEType else {
      return "application/octet-stream"
    }
    return mime
  }

  /// The filename extension for a uniform type identifier, for a download's filename.
  package static func fileExtension(forIdentifier identifier: String) -> String? {
    UTType(identifier)?.preferredFilenameExtension
  }

  package static func isImage(_ path: String) -> Bool { conforms(path, to: .image) }
  package static func isAudio(_ path: String) -> Bool { conforms(path, to: .audio) }
  package static func isVideo(_ path: String) -> Bool { conforms(path, to: .movie) }

  private static func conforms(_ path: String, to parent: UTType) -> Bool {
    let ext = (path as NSString).pathExtension
    guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
    return type.conforms(to: parent)
  }
}

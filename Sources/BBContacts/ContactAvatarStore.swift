//  ContactAvatarStore
//  The pictures clients upload for the contacts they create, as files named by their digest.
//
//  Files rather than a column, for the lookup that runs once per handle on every serialized
//  message: a picture in the `contact` row would put tens of kilobytes on every page that
//  lookup reads, and on a spinning disk that is the cost of a name.
//
//  **Named by the SHA-256 of the bytes exactly as they were uploaded.** Three things follow
//  from that one choice:
//
//    - A client can hash the picture it holds and compare it with the digest a contact
//      carries, so an unchanged picture is never uploaded twice.
//    - The digest is the entity tag, so "is my copy current" is answered from the row with
//      no file read.
//    - Two contacts with the same picture share one file, and writing a picture that is
//      already stored writes nothing.
//
//  The bytes are never re-encoded, because a re-encoded picture has a different digest from
//  the one the client computed. The size cap is what bounds a file instead.
//
//  A file is removed by whoever removes the last row naming it; see `remove(hash:)`. Nothing
//  here reads the database.

import BBCore
import CryptoKit
import Foundation

package struct ContactAvatarStore: Sendable {

  /// The largest picture accepted, in bytes.
  ///
  /// A contact picture is a thumbnail. One megabyte is several times what a client sends
  /// for one, and it is what keeps a batch of uploads from being a batch of photographs.
  package static let maximumBytes = 1_048_576

  package enum StoreError: BBError, Equatable {
    case empty
    case tooLarge(bytes: Int)
    case notAnImage

    package var code: String {
      switch self {
      case .empty: "contacts.avatar_empty"
      case .tooLarge: "contacts.avatar_too_large"
      case .notAnImage: "contacts.avatar_not_an_image"
      }
    }

    package var domain: Subsystem { .contacts }
    package var title: String { "The contact picture was not stored" }

    package var body: String {
      switch self {
      case .empty:
        "The picture is empty."
      case .tooLarge(let bytes):
        "The picture is \(bytes) bytes, and the largest accepted is "
          + "\(ContactAvatarStore.maximumBytes)."
      case .notAnImage:
        "The data is not a JPEG, PNG, GIF, HEIC or WebP image."
      }
    }
  }

  private let directory: URL

  package init(directory: URL = ApplicationSupport.contactAvatars) {
    self.directory = directory
  }

  /// The lowercase hex SHA-256 of `data`: what a contact's `avatarHash` holds.
  package static func hash(of data: Data) -> String {
    SHA256.hash(data: data).hexString()
  }

  /// The media type of an image, from its leading bytes, or nil when it is not one this
  /// store accepts.
  ///
  /// Read from the bytes rather than taken from the request, because the bytes are what is
  /// served back and a client's label for them is not evidence.
  package static func contentType(of data: Data) -> String? {
    let head = [UInt8](data.prefix(12))
    if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
    if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
    if head.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
    if head.count >= 12, head[0...3] == [0x52, 0x49, 0x46, 0x46],
      head[8...11] == [0x57, 0x45, 0x42, 0x50]
    {
      return "image/webp"
    }
    if head.count >= 12, head[4...7] == [0x66, 0x74, 0x79, 0x70] {
      let brand = String(decoding: head[8...11], as: UTF8.self)
      if ["heic", "heix", "mif1", "msf1", "hevc"].contains(brand) { return "image/heic" }
    }
    return nil
  }

  /// Stores a picture and returns its digest. Storing one that is already stored writes
  /// nothing and returns the same digest.
  @discardableResult
  package func store(_ data: Data) throws -> String {
    guard !data.isEmpty else { throw StoreError.empty }
    guard data.count <= Self.maximumBytes else { throw StoreError.tooLarge(bytes: data.count) }
    guard Self.contentType(of: data) != nil else { throw StoreError.notAnImage }

    let hash = Self.hash(of: data)
    let file = url(for: hash)
    if FileManager.default.fileExists(atPath: file.path) { return hash }
    try ApplicationSupport.hardenDirectory(at: directory)
    // Atomic, so a reader never opens half a picture and a crash leaves none.
    try data.write(to: file, options: .atomic)
    return hash
  }

  /// The picture stored under `hash`, or nil when there is none.
  ///
  /// A digest that is not sixty-four hex digits names no file, which is also what keeps a
  /// value from a row or a request from walking out of the directory.
  package func data(hash: String) -> Data? {
    guard Self.isHash(hash) else { return nil }
    // Absent is the answer a caller acts on; a file that exists and cannot be read is
    // served as absent too, and the next upload of the same picture rewrites it.
    return try? Data(contentsOf: url(for: hash))
  }

  /// Removes the picture stored under `hash`. The caller has checked no contact names it.
  package func remove(hash: String) {
    guard Self.isHash(hash) else { return }
    // A file already gone is the state this asks for.
    try? FileManager.default.removeItem(at: url(for: hash))
  }

  static func isHash(_ value: String) -> Bool {
    value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
  }

  private func url(for hash: String) -> URL {
    directory.appendingPathComponent(hash, isDirectory: false)
  }
}

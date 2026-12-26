//  JSONFile
//  One small state file kept as JSON: read it, set aside one that will not decode, replace it
//  atomically.
//
//  The tool records, the FaceTime link ledger and the tunnel daemon ledger each wrote this
//  themselves, and the copies drifted: one set an undecodable file aside and one did not, so
//  its next save overwrote the only record of what it named. A file that will not decode is
//  the evidence of what went wrong and of what the file listed, so it is moved beside itself
//  as `<name>.unreadable` before anything can write over it, here, for every caller.
//
//  The write goes through a temporary file renamed over the old one, so a power loss mid-write
//  leaves the previous file rather than a truncated one, and a failed rename throws: a caller
//  told the file was saved can rely on the next read finding it.
//
//  Logging is the caller's, because only the caller can say what the file was for.

import Foundation

package struct JSONFile: Sendable {

  /// What a read found.
  package enum Read<Value> {
    /// No file: nothing was ever saved, or it was removed.
    case missing
    case value(Value)
    /// The file is there and did not decode. `data` is what it held, and `keptAt` is where it
    /// was moved, or nil when the move failed and it is still in place.
    case undecodable(data: Data, error: any Error, keptAt: URL?)
    /// The file is there and could not be read at all, a permission among the causes.
    case unreadable(any Error)
  }

  package let url: URL

  package init(_ url: URL) {
    self.url = url
  }

  /// Where an undecodable file is moved. One name, replacing an older one: the newest
  /// unreadable file is the evidence worth keeping.
  package var asideURL: URL { url.appendingPathExtension("unreadable") }

  package func read<Value: Decodable>(
    _ type: Value.Type, using decoder: JSONDecoder = JSONDecoder()
  ) -> Read<Value> {
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return .missing
    } catch {
      return .unreadable(error)
    }
    do {
      return .value(try decoder.decode(type, from: data))
    } catch {
      return .undecodable(data: data, error: error, keptAt: setAside())
    }
  }

  /// Replaces the file with `value`, creating its folder if it has none.
  package func write<Value: Encodable>(_ value: Value, using encoder: JSONEncoder) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try encoder.encode(value).write(to: url, options: .atomic)
  }

  /// The encoder a file a person may open is written with: indented, keys in order.
  package static var readableEncoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
  }

  private func setAside() -> URL? {
    // `try?`: there is normally no earlier copy to remove. A failed move is the nil the
    // caller is handed, and the file stays where it was, to be set aside on the next read.
    try? FileManager.default.removeItem(at: asideURL)
    do {
      try FileManager.default.moveItem(at: url, to: asideURL)
      return asideURL
    } catch {
      return nil
    }
  }
}

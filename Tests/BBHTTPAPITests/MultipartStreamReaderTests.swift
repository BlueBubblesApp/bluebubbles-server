//  MultipartStreamReaderTests
//
//  The reader for a body that arrives in pieces answers exactly as the buffered parser does
//  for the same bytes, wherever the pieces are cut.
//
//  That is the whole claim, and it is checked by doing it: each body below is fed through
//  `MultipartStreamReader` split at EVERY offset, and a byte at a time, and the parts that
//  come out are compared with `MultipartForm.parse(body:contentType:)`. A delimiter that
//  straddles two pieces is where a reader like this goes wrong, and it goes wrong quietly:
//  the file is a few bytes short or a few bytes long and the request succeeds.

import Foundation
import Testing

@testable import BBHTTPAPI

@Suite("MultipartStreamReader")
struct MultipartStreamReaderTests {

  private static let boundary = "----BBStreamBoundary7MA4YWxk"
  private static var contentType: String { "multipart/form-data; boundary=\(boundary)" }

  /// A part as either reader reports it: its headers and all of its bytes.
  private struct Seen: Equatable {
    let name: String
    let filename: String?
    let contentType: String?
    let bytes: Data
  }

  private enum Outcome: Equatable {
    case parts([Seen])
    case refused(MultipartForm.MultipartError)
  }

  private static func buffered(_ body: Data) -> Outcome {
    do {
      let form = try MultipartForm.parse(body: body, contentType: contentType)
      return .parts(
        form.parts.map { part in
          guard case .memory(let bytes) = part.content else { return nil }
          return Seen(
            name: part.name, filename: part.filename, contentType: part.contentType,
            bytes: Data(bytes))
        }.compactMap { $0 })
    } catch let refusal as MultipartForm.MultipartError {
      return .refused(refusal)
    } catch {
      return .refused(.malformed("\(error)"))
    }
  }

  /// The body through the stream reader, cut into `pieces`.
  private static func streamed(_ pieces: [Data]) -> Outcome {
    var reader = MultipartStreamReader(boundary: boundary)
    var parts: [Seen] = []
    var open: (headers: MultipartForm.PartHeaders?, bytes: Data)?
    do {
      for piece in pieces {
        for event in try reader.consume(piece) {
          switch event {
          case .partBegan(let headers): open = (headers, Data())
          case .body(let bytes): open?.bytes.append(bytes)
          case .partEnded:
            if let headers = open?.headers {
              parts.append(
                Seen(
                  name: headers.name, filename: headers.filename,
                  contentType: headers.contentType, bytes: open?.bytes ?? Data()))
            }
            open = nil
          }
        }
      }
      return .parts(parts)
    } catch let refusal as MultipartForm.MultipartError {
      return .refused(refusal)
    } catch {
      return .refused(.malformed("\(error)"))
    }
  }

  private static func part(_ headers: String, _ content: Data) -> Data {
    Data("--\(boundary)\r\n\(headers)\r\n\r\n".utf8) + content + Data("\r\n".utf8)
  }

  private static let closing = Data("--\(boundary)--\r\n".utf8)

  /// Bytes chosen to look like structure: CRLFs, dashes, a near-miss of the delimiter, the
  /// delimiter's own first bytes at the very end, and bytes that are not UTF-8.
  private static var awkward: Data {
    var bytes = Data([0xFF, 0xD8, 0x00, 0x80, 0x0D, 0x0A, 0x0D, 0x0A, 0x2D, 0x2D])
    bytes += Data("\r\n--\(boundary.dropLast())X\r\n".utf8)
    bytes += Data("\r\n--not-it\r\n\r\n".utf8)
    bytes += Data((0...255).map(UInt8.init))
    bytes += Data("\r\n--\(boundary.prefix(6))".utf8)
    return bytes
  }

  private static var bodies: [(String, Data)] {
    let field = part("Content-Disposition: form-data; name=\"chatGuid\"", Data("value".utf8))
    let file = part(
      "Content-Disposition: form-data; name=\"attachment\"; filename=\"photo.jpg\"\r\n"
        + "Content-Type: image/jpeg", awkward)
    let empty = part("Content-Disposition: form-data; name=\"empty\"", Data())
    let unnamed = part("Content-Type: text/plain", Data("nobody".utf8))
    return [
      ("fields and a file", field + file + field + closing),
      ("a file first", file + field + closing),
      ("an empty part", empty + field + closing),
      ("a part with no name", unnamed + field + closing),
      ("a preamble", Data("ignored\r\n".utf8) + field + closing),
      ("an epilogue", field + closing + Data("trailing bytes\r\n".utf8)),
      ("no closing delimiter", field + file),
      ("a body cut inside a file", field + file.prefix(file.count - 9)),
      ("no parts", closing),
      ("nothing", Data()),
      (
        "a delimiter where the blank line should end",
        Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n".utf8) + closing
      ),
      (
        "no blank line",
        Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"a\"\r\n".utf8)
          + Data("\r\n".utf8) + closing.dropFirst(0) + field + closing
      ),
      (
        "no CRLF after a delimiter",
        Data("--\(boundary)Content-Disposition: form-data; name=\"a\"\r\n\r\nv\r\n".utf8) + closing
      ),
    ]
  }

  @Test("Cut in two at every offset, a body reads as the buffered parser reads it")
  func everySplitMatchesTheBufferedParser() {
    for (label, body) in Self.bodies {
      let expected = Self.buffered(body)
      for offset in 0...body.count {
        let pieces = [Data(body.prefix(offset)), Data(body.dropFirst(offset))]
        let got = Self.streamed(pieces)
        guard got == expected else {
          Issue.record(
            "\(label), cut at \(offset): \(got) but the buffered parser says \(expected)")
          return
        }
      }
    }
  }

  @Test("A byte at a time, a body reads as the buffered parser reads it")
  func byteAtATimeMatchesTheBufferedParser() {
    for (label, body) in Self.bodies {
      let got = Self.streamed(body.map { Data([$0]) })
      #expect(got == Self.buffered(body), "\(label)")
    }
  }

  @Test("The bodies cover a refusal and a file whose bytes look like structure")
  func theBodiesExerciseWhatTheyClaim() throws {
    // A differential test passes vacuously if both readers return nothing, so the corpus is
    // held to having real content in it.
    let outcomes = Self.bodies.map { Self.buffered($0.1) }
    #expect(outcomes.contains { if case .refused = $0 { true } else { false } })
    let file = outcomes.compactMap { outcome -> Seen? in
      guard case .parts(let parts) = outcome else { return nil }
      return parts.first { $0.filename == "photo.jpg" }
    }.first
    #expect(try #require(file).bytes == Self.awkward)
  }

  @Test("A file's bytes are handed on as they arrive, not held to the end of the part")
  func contentIsReleasedBeforeThePartEnds() throws {
    var reader = MultipartStreamReader(boundary: Self.boundary)
    let opening = Data(
      "--\(Self.boundary)\r\nContent-Disposition: form-data; name=\"f\"; filename=\"f\"\r\n\r\n"
        .utf8)
    _ = try reader.consume(opening)
    let events = try reader.consume(Data(repeating: 0x41, count: 4096))
    let released = events.reduce(0) { total, event in
      if case .body(let bytes) = event { total + bytes.count } else { total }
    }
    // All but what could still be the start of a delimiter.
    #expect(released >= 4096 - (Self.boundary.utf8.count + 4))
    #expect(reader.isInsidePart)
  }

  @Test("Headers that never end are refused rather than held")
  func endlessHeadersAreRefused() throws {
    var reader = MultipartStreamReader(boundary: Self.boundary)
    _ = try reader.consume(Data("--\(Self.boundary)\r\n".utf8))
    #expect(throws: MultipartForm.MultipartError.self) {
      _ = try reader.consume(
        Data(repeating: 0x41, count: MultipartStreamReader.maximumHeaderBytes + 1))
    }
  }
}

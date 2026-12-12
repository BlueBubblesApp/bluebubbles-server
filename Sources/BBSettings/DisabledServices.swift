//  DisabledServices
//  The value of `disabled_services`: the services a person has switched off.
//
//  Stored as the comma-separated list of identifiers an install already holds, under the
//  `string` type tag, so every stored row reads back unchanged and a row written here is
//  byte-for-byte the same shape: the identifiers sorted and joined with commas, no spaces.
//  Another representation would need a migration for a value that is reachable from the CLI
//  and the settings API, where people type it by hand.
//
//  One parse, here, read by the server that applies the list and the app that draws the
//  switches. Two spellings of "is this in the list" is how the two came to disagree about a
//  hand-edited value with a space in it.

import Foundation

package struct DisabledServices: SettingValue, RawRepresentable, Hashable, Sendable,
  ExpressibleByArrayLiteral
{

  /// The identifiers, as stored. A raw `ServiceIdentifier` value each: this module sits below
  /// the one that declares the type.
  package let identifiers: Set<String>

  package init(_ identifiers: Set<String> = []) {
    self.identifiers = identifiers
  }

  package init(arrayLiteral identifiers: String...) {
    self.init(Set(identifiers))
  }

  /// Whitespace-tolerant and empty-tolerant: this value is reachable from the settings API
  /// and the CLI, so it arrives hand-typed as often as not. Never fails, because there is no
  /// list that is not one: `--set disabled_services=` is the documented way to switch
  /// everything back on, and it has to parse.
  package init(rawValue: String) {
    self.identifiers = Set(
      rawValue.split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    )
  }

  /// The stored form, sorted so a write that did not change the set does not change the row.
  package var rawValue: String { identifiers.sorted().joined(separator: ",") }

  /// `string`, because that is the tag every stored row already carries.
  package static var typeTag: String { String.typeTag }

  /// A JSON string, written out rather than left to synthesis: a synthesized conformance
  /// would store `{"identifiers":[…]}`, which no existing install holds.
  package init(from decoder: any Decoder) throws {
    self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
  }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }

  package func contains(_ identifier: String) -> Bool { identifiers.contains(identifier) }

  package func adding(_ more: Set<String>) -> DisabledServices {
    DisabledServices(identifiers.union(more))
  }

  package func removing(_ fewer: Set<String>) -> DisabledServices {
    DisabledServices(identifiers.subtracting(fewer))
  }

  package var isEmpty: Bool { identifiers.isEmpty }
}

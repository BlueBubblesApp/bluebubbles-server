//  SchemaColumnTests
//  An absent column, a NULL cell, a zero date and a mistyped cell are four different things
//  to the row, and only the first is an absent key on the wire.
//
//  `MappedRow.optional` folds all four into nil, which is why a schema-variant field is read
//  as a `SchemaColumn` instead. These hold the reading itself; the serializer's half is in
//  `MessageSerializerTests`, and the bytes on each committed schema are the parity suites'.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB
import Testing

@testable import BBIMessage

@Suite("Schema-variant columns")
struct SchemaColumnTests {

  private func read<Value: DatabaseValueConvertible & Sendable>(
    _ cells: [String: (any DatabaseValueConvertible)?], _ column: String, as _: Value.Type
  ) -> SchemaColumn<Value> {
    Row(cells).mapped(in: .chatDatabase) { $0.schemaColumn(column) }
  }

  @Test("An unselected column is absent; a selected one is present, NULL or not")
  func absentIsNotNull() {
    #expect(read(["ROWID": 1], "part_count", as: Int.self) == .absent)
    #expect(
      read(["ROWID": 1, "part_count": nil as Int?], "part_count", as: Int.self) == .present(nil))
    #expect(read(["ROWID": 1, "part_count": 2], "part_count", as: Int.self) == .present(2))
  }

  @Test("A mistyped cell is a present column with no value, never an absent one")
  func mistypedIsPresent() {
    let cell = read(["ROWID": 1, "part_count": Data([0xFF])], "part_count", as: Int.self)
    #expect(cell == .present(nil))
  }

  @Test("A flag reads 1 as true, anything else present as false, NULL as nil")
  func flags() {
    func flag(_ cell: (any DatabaseValueConvertible)?) -> SchemaColumn<Bool> {
      Row(["ROWID": 1, "did_notify_recipient": cell]).mapped(in: .chatDatabase) {
        $0.schemaFlag("did_notify_recipient")
      }
    }
    #expect(flag(1) == .present(true))
    #expect(flag(0) == .present(false))
    #expect(flag(nil as Int?) == .present(nil))
    #expect(
      Row(["ROWID": 1]).mapped(in: .chatDatabase) { $0.schemaFlag("did_notify_recipient") }
        == .absent)
  }

  /// The case a plain optional got wrong in the other direction: a zero date is "never
  /// edited", read as nil, and the column is still there.
  @Test("A zero edit date is present and empty; an absent column is absent")
  func zeroDate() throws {
    var cells: [String: (any DatabaseValueConvertible)?] = [
      "ROWID": 1, "guid": "SCHEMA-COLUMN-1", "date_edited": 0,
    ]
    let edited = try Row(cells).mapped(in: .chatDatabase) {
      try IMessageRow($0, dateUnit: .nanoseconds)
    }
    #expect(edited.schemaVariant.dateEdited == .present(nil))
    #expect(edited.dateEdited == nil)
    #expect(edited.schemaVariant.dateRetracted == .absent)

    cells["date_edited"] = 700_000_000_000_000_000
    let later = try Row(cells).mapped(in: .chatDatabase) {
      try IMessageRow($0, dateUnit: .nanoseconds)
    }
    #expect(later.schemaVariant.dateEdited.value?.rawValue == 700_000_000_000_000_000)
  }
}

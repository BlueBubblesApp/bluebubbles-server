//  SchemaColumn
//  A cell of a column only some chat.db schemas have, which says whether this one does.
//
//  A field absent from the schema must be ABSENT from the JSON, not null, and clients tell the
//  two apart. An optional cannot carry that: `MappedRow.optional` reads an absent column, a
//  NULL and a mistyped cell all as nil, and a converter such as `AppleTimestamp.column` turns
//  a zero into nil as well. So a schema-variant field is read as this type, from the
//  `ColumnIndex` of the statement that produced the row, and the serializer emits its key
//  exactly when the case is `present`. The statement's columns are the schema's, because every
//  message read selects through `SchemaProfile.select`, which leaves out what the schema lacks.
//
//  See `.claude/docs/database.md`, "`SchemaProfile` drives the wire format".

/// Whether this schema has a column, and if it does, what the cell held.
package enum SchemaColumn<Value: Sendable>: Sendable {
  /// The schema has no such column: the key is left out of the JSON.
  case absent
  /// The schema has the column. Nil is a NULL cell, an unreadable one, or a value the row
  /// type reads as unset (a zero date): the key is present, and null.
  case present(Value?)

  /// The value, or nil for an absent column and an empty cell alike. For a reader that only
  /// wants the value; the serializer switches on the case.
  package var value: Value? {
    switch self {
    case .absent: nil
    case .present(let value): value
    }
  }

  /// The same presence, with the cell's value converted.
  package func map<Converted>(_ transform: (Value) -> Converted?) -> SchemaColumn<Converted> {
    switch self {
    case .absent: .absent
    case .present(let value): .present(value.flatMap(transform))
    }
  }
}

extension SchemaColumn: Equatable where Value: Equatable {}
extension SchemaColumn: Hashable where Value: Hashable {}

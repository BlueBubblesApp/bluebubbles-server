//  SQL+BoundList
//  Statements in this module are GRDB `SQL` literals, and a list is built from its values.
//
//  `"m.ROWID > \(rowID)"` writes the placeholder where the value is bound, and a fragment
//  carries its bindings into whatever it is joined into. Text and arguments kept as two
//  arrays in step by hand fail without a sound: a value appended out of order binds to
//  another condition's placeholder, SQLite runs it, and the rows look plausible. In the
//  chat-GUID clause that is the other service's conversation. `BoundValueOrderTests` is the
//  query that would return the wrong rows.
//
//  Interpolation BINDS. A String interpolated into an `SQL` literal is a value, never text:
//  a column list, an alias or a clause written in Swift goes in as `\(sql: text)`. A
//  literal the planner has to see, like the `schedule_type = 2` a partial index is keyed on,
//  goes in the same way, because a bound `?` cannot reach that index.
//
//  `list` writes `?, ?, ?`, rather than GRDB's `\(values)`, which writes `(?,?,?)` and turns
//  an empty list into `(SELECT NULL WHERE NULL)`: the statement text the plan tests and the
//  statement logs read stays what it is.

import GRDB

extension SQL {

  /// `values`, each bound where its placeholder is, comma-separated: `?, ?, ?`.
  ///
  /// Empty for no values, so `IN ()` reaches SQLite, which matches nothing. A caller that
  /// needs a different answer for an empty list guards before it gets here.
  static func list<Value: DatabaseValueConvertible>(_ values: some Sequence<Value>) -> SQL {
    values.map { SQL($0.databaseValue) }.joined(separator: ", ")
  }
}

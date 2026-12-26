//  SortDirection
//  Which way an ordered listing runs, named at the call rather than passed as a flag.

/// Which way an ordered listing runs.
package enum SortDirection: Sendable, Equatable {
  case ascending
  case descending

  /// The SQL keyword.
  package var sql: String { self == .ascending ? "ASC" : "DESC" }
}

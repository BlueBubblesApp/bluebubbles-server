//  AuditLogQuery
//  What the Audit Log page is asking the table for.
//
//  A reference type for the reason `ContactsQuery` is one: `ScreenModel`'s read is a closure
//  built once in the view's `init`, so a value captured there would be frozen at whatever the
//  query was when the page first appeared. Every later page, filter and search has to reach
//  the same object.
//
//  The paging rules are the contact page's, shared as `PageCursor`, a value this holds: the
//  two pages differ in what a page is ORDERED by (a column the person picks, against always
//  newest first), so the order stays here and only the cursor is shared.
//
//  Off the view for the usual reason: the search rules are decisions, and touching a SwiftUI
//  `View` type from a test process traps.

import BBAudit
import Foundation
import Observation

@Observable
@MainActor
package final class AuditLogQuery {

  /// Empty means every category.
  package var category: AuditCategory? {
    didSet { if category != oldValue { cursor.reset() } }
  }
  /// Empty means every outcome.
  package var outcome: AuditOutcome? {
    didSet { if outcome != oldValue { cursor.reset() } }
  }
  /// What the table is searched for, and what the field holds while it is typed; only the
  /// committed half is part of the query. See `SearchDraft`.
  package var search = SearchDraft() {
    didSet { if search.committed != oldValue.committed { cursor.reset() } }
  }

  /// How many records one page holds. Not a ceiling: everything older is one click away.
  package static let pageSize = 100

  /// The page being shown, newest first.
  package var cursor = PageCursor(limit: AuditLogQuery.pageSize)

  /// Everything a change to which means the page has to be read again, as one key so the
  /// read in flight is canceled rather than raced; see `ContactsQuery.reloadKey`.
  package var reloadKey: String {
    [category?.rawValue ?? "", outcome?.rawValue ?? "", search.committed, String(cursor.offset)]
      .joined(separator: "\u{1F}")
  }

  /// The repository's shape of this query.
  package var repositoryQuery: AuditQuery {
    var query = AuditQuery()
    if let category { query.categories = [category] }
    if let outcome { query.outcomes = [outcome] }
    query.search = search.committed
    return query
  }

  /// Whether anything narrows the table. What the export records as `filtered`.
  package var isFiltered: Bool { repositoryQuery.isFiltered }
}

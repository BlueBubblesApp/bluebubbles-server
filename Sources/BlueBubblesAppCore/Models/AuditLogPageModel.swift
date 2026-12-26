//  AuditLogPageModel
//  What the Audit Log page holds: the query it is asking for, and the read of one page of it.
//
//  The read is a closure built once and has to see the CURRENT query, which is why both live
//  on one object rather than as two `@State` values that the view's initializer tied together:
//  built per pass, a second query object and a second screen were allocated and thrown away on
//  every redraw. The same shape as `ContactsPageModel`, over a door rather than the
//  repository, so a test hands it a page of records (`PageModelsTests`).

import BBAudit
import Observation

@MainActor
@Observable
package final class AuditLogPageModel {

  /// One page of the table for a query, or nil with no server (or the audit table not open).
  package typealias ReadPage =
    @MainActor (AuditQuery, _ limit: Int, _ offset: Int) async throws -> AuditPage?

  package let query: AuditLogQuery
  package let screen: ScreenModel<AuditPage>

  package init(read: @escaping ReadPage) {
    let query = AuditLogQuery()
    self.query = query
    // Not `(try? …) ?? empty`: a table that cannot be read must not look like a server on
    // which nothing has happened.
    screen = ScreenModel {
      try await read(query.repositoryQuery, query.cursor.limit, query.cursor.offset)
    }
  }
}

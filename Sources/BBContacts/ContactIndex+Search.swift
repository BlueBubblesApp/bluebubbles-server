//  ContactIndex+Search
//  A page of contacts, filtered, ordered and counted by the database.
//
//  The order and the count are SQL's because a page is a window onto an ordered set: sorting
//  or counting the window in the caller shows the wrong rows under a control that looks like
//  it sorts all of them, and reading the whole address book to do it properly is the memory
//  cost paging exists to avoid.

import BBCore
import BBPersistence
import Foundation
import GRDB

extension ContactIndex {

  /// How a paged read is ordered.
  ///
  /// The table's four sortable columns, expressed once here rather than as SQL at the call
  /// site: a page is a window onto an ordered set, so the order has to be the DATABASE's or
  /// the window shows the wrong rows. Sorting a page in the app would reorder fifty of four
  /// thousand contacts behind a control that looks exactly like one sorting all of them.
  /// Which contacts a listing takes in: those served to clients, or the switched-off ones
  /// too, which only the Contacts page asks for.
  package enum ContactInclusion: Sendable, Equatable {
    case enabledOnly
    case all
  }

  package enum ContactOrder: String, Sendable, CaseIterable {
    case name
    case phone
    case email
    case account

    /// The ORDER BY expression, over `contact c`.
    ///
    /// Phone and email order by the contact's FIRST address of that kind. A contact has any
    /// number of them and "sort by phone" has no other meaning; `MIN` makes it deterministic
    /// rather than dependent on insertion order. A contact with none sorts last under `ASC`,
    /// because `NULL` is ordered first by SQLite and an empty column at the top is a column
    /// that looks unsorted.
    var expression: String {
      switch self {
      case .name:
        // What the table shows in that column, so clicking it sorts what is on screen.
        "COALESCE(NULLIF(TRIM(c.display_name), ''), "
          + "NULLIF(TRIM(COALESCE(c.first_name, '') || ' ' || COALESCE(c.last_name, '')), ''), "
          + "c.id)"
      case .phone:
        "(SELECT MIN(COALESCE(a.raw, a.normalized)) FROM contact_address a "
          + "WHERE a.contact_id = c.id AND a.kind = \(AddressKind.phone.rawValue))"
      case .email:
        "(SELECT MIN(COALESCE(a.raw, a.normalized)) FROM contact_address a "
          + "WHERE a.contact_id = c.id AND a.kind = \(AddressKind.email.rawValue))"
      case .account:
        // The label the column actually shows, so the order matches it and the bulk control
        // groups by it: the account name, then the account kind, then the SOURCE — spelled the
        // way the table spells it.
        //
        // `CAST(c.source AS TEXT)` was the fallback, which is the stored enum's raw value: a
        // contact with no account grouped under "2", while the row beside it read "Local".
        // Two names for one group, and the bulk menu offered the one nobody could see.
        "COALESCE(NULLIF(TRIM(c.account_name), ''), NULLIF(TRIM(c.account_kind), ''), "
          + "CASE c.source WHEN \(ContactSource.macOS.rawValue) THEN "
          + "'\(ContactSource.macOS.label)' ELSE '\(ContactSource.local.label)' END)"
      }
    }
  }

  /// One page of contacts, with how many match in total.
  ///
  /// The two together, from ONE read, deliberately. Asked separately they are two reads of a
  /// table that an ingest can rewrite between them, and the page then says "showing 51-100 of
  /// 40" — which is what a person sees the moment a Google account is unlinked while they are
  /// looking at the list.
  package struct ContactPage: Sendable {
    package let contacts: [ContactRecord]
    /// Matching the query, before the page was taken.
    package let total: Int
    /// Which of THESE contacts are switched off.
    ///
    /// Beside the records rather than on them: `ContactRecord` is what the API serializes, and
    /// a disabled contact never reaches the API, so the flag would be a wire field that is
    /// false in every response it could ever appear in.
    package let disabledIDs: Set<String>

    package init(contacts: [ContactRecord], total: Int, disabledIDs: Set<String> = []) {
      self.contacts = contacts
      self.total = total
      self.disabledIDs = disabledIDs
    }
  }

  /// A page of contacts matching `query`, ordered and counted in SQL.
  ///
  /// An empty query matches everything, which is the direction that cannot hide a person's
  /// contacts from them.
  ///
  /// Matching prefers the stored `search_haystack` and falls back to the name and address
  /// columns when it is NULL. That fallback is what keeps a contact indexed before the
  /// haystack existed findable until its next re-index, rather than making everyone's
  /// contacts vanish from search on upgrade. It is not identical — the fallback cannot match
  /// the FORMATTED spelling of a number — which is the honest cost of not backfilling a
  /// column whose input some old rows no longer have.
  /// - Parameter inclusion: whether contacts the user has switched off are returned.
  ///   Defaults to `.enabledOnly`, so every caller that forgets to think about it gets the
  ///   serving behavior rather than the administering one. The app's own table passes
  ///   `.all`, because a switch you cannot see is a switch you cannot undo.
  package func search(
    query: String,
    order: ContactOrder = .name,
    direction: SortDirection = .ascending,
    limit: Int,
    offset: Int,
    including inclusion: ContactInclusion = .enabledOnly
  ) async throws -> ContactPage {
    let pattern = ContactSearchText.pattern(for: query)

    // `\` as the escape character, matching what `pattern(for:)` escapes with: without it a
    // query containing % or _ is a wildcard rather than the characters somebody typed.
    let enabled = inclusion == .all ? "1" : Self.enabledPredicate
    let matching =
      pattern == nil
      ? "1"
      : """
      CASE WHEN c.search_haystack IS NOT NULL
           THEN c.search_haystack LIKE :pattern ESCAPE '\\'
           ELSE (
             LOWER(COALESCE(c.display_name, '')) LIKE :pattern ESCAPE '\\'
             OR LOWER(COALESCE(c.first_name, '')) LIKE :pattern ESCAPE '\\'
             OR LOWER(COALESCE(c.last_name, '')) LIKE :pattern ESCAPE '\\'
             OR LOWER(COALESCE(c.nickname, '')) LIKE :pattern ESCAPE '\\'
             OR EXISTS (
               SELECT 1 FROM contact_address a WHERE a.contact_id = c.id
               AND (a.normalized LIKE :pattern ESCAPE '\\'
                    OR LOWER(COALESCE(a.raw, '')) LIKE :pattern ESCAPE '\\')
             )
           )
      END
      """
    // Both halves, and the enabled half is not optional: a caller that asks for a page
    // without saying it wants the switched-off ones must not be shown them.
    let predicate = "(\(enabled)) AND (\(matching))"

    return try await database.read { db in
      var arguments: [String: any DatabaseValueConvertible] = [:]
      if let pattern { arguments["pattern"] = pattern }

      let total =
        try Int.fetchOne(
          db, sql: "SELECT COUNT(*) FROM contact c WHERE \(predicate)",
          arguments: StatementArguments(arguments)
        ) ?? 0

      var pageArguments = arguments
      pageArguments["limit"] = limit
      pageArguments["offset"] = offset
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT \(Self.contactColumns)
          FROM contact c
          WHERE \(predicate)
          -- Nullness FIRST, so a contact with no address of this kind sorts last in both
          -- directions. SQLite orders NULL before everything, so without this an ascending
          -- sort by Phone opened with every contact that has no phone number, which reads as
          -- a sort that did not happen. `c.id` breaks ties so a page is stable: equal keys in
          -- an arbitrary order mean a row can appear on two pages and on neither.
          ORDER BY (\(order.expression)) IS NULL ASC, \(order.expression) \(direction.sql), c.id ASC
          LIMIT :limit OFFSET :offset
          """,
        arguments: StatementArguments(pageArguments))

      let contacts = try Self.hydrate(rows: rows, db: db)
      var disabled: Set<String> = []
      if inclusion == .all, !contacts.isEmpty {
        for batch in contacts.map(\.id).chunked(into: Self.sqlChunkSize) {
          let placeholders = SQLPlaceholders.list(batch.count)
          disabled.formUnion(
            try String.fetchAll(
              db,
              sql: "SELECT contact_id FROM contact_disabled WHERE contact_id IN (\(placeholders))",
              arguments: StatementArguments(batch)))
        }
      }
      return ContactPage(contacts: contacts, total: total, disabledIDs: disabled)
    }
  }
}

//  PagingInput
//  The paging fields most listings take, declared once and adopted per route.
//
//  A route declares its own `limit` as `PagingInput.limit` (or a copy of it with the
//  reference's rules), so the reading and the sentence the document shows are the same on
//  every listing that has not said otherwise.

/// `limit` and `offset` in the query string, read with `parseInt` as the reference reads
/// them: `?limit=25.0` is 25, as it is there.
package enum PagingInput {
  package static let limit = InputField.integer("limit", .parseInt, in: .query)
    .described("Maximum rows to return.", default: "100")
  package static let offset = InputField.integer("offset", .parseInt, in: .query)
    .described("Rows to skip, for paging.", default: "0")
}

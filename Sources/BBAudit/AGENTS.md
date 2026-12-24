# BBAudit

The audit log: the record, its kinds, where it is stored and how it leaves the machine. The
reference for every kind, the envelope, the CSV columns and the syslog layout is
[`docs/AUDIT_LOG.md`](../../docs/AUDIT_LOG.md).

- **It ships switched off**, on an upgrade as well as a fresh install: every state-changing
  request becomes a row in `app.db`, for a record most installs never read.
- **A record nothing attributed is `unattributed`, never the person.** A wrong name in a
  forensic record cannot be told from a right one, while an unattributed row is a finding about
  the code that somebody can fix.

## Where do I add…?

| To add | Go to |
|---|---|
| An audit event kind | A case on `AuditEventKind` (`Sources/BBAudit/AuditEventKind.swift`) spelled `<category>.<name>`, its `metadataFields` (every key the emitter writes, with a type and a sentence) and its `documentation` (what the page says about it), then `swift run bb-docs emit`, which writes its entry in `docs/AUDIT_LOG.md`; `GeneratedDocsTests` fails the build until it has run. Emit it where the fact is KNOWN: an interface records what it changed, a service what it did, never a handler. Build the `AuditEvent` with no `actor:`, so the task-local `AuditContext` names who (a client inside a request, a service inside its start, the operator otherwise), unless the record is the server's own decision taken inside somebody else's request, as an automatic block is. A record carries no message content, no address other than a client's, and a secret only as `JSONValue.redacted`; a route is always the template. If nothing in the server has to import `BBAudit` to know the fact (the auth layer, the settings store), declare a protocol beside the fact and translate in `AuditWiring.swift` |

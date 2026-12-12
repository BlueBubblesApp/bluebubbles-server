# BBBuiltIns

The manifests of the services compiled into this binary, and the tools they run. The types a
manifest is built from are `BBServiceKit`'s (`Sources/BBServiceKit/ServiceManifest.swift`);
the services themselves live under `Sources/BlueBubblesServerCore/Composition/Services/`. The
job of adding one, in order, is the `add-a-service` skill.

## The manifest takes no speculative capability

**`BBServiceKit` grows only for what a service in this binary needs.** Nothing loads a
third-party manifest: `ServiceManifest` is not `Codable` and there is no loader. So a new
entitlement kind, manifest field or descriptor case goes in when a built-in service is blocked
without it, never because a future plugin might want it.

**The plugin boundary that exists is kept on purpose.** Third-party plugins are planned, so
what names a manifest that is not built in (`isBuiltIn`, `entitlementReservedForBuiltIns`) and
`Codable` on the manifest's nested types stay, unexercised as they are: they are what the loader
will be built against. Any other part that nothing exercises may still be deleted. The
decisions are
[the plugin boundary is kept](../../.claude/docs/decisions/architecture.md#the-third-party-plugin-boundary-is-kept-because-plugins-are-planned-2026-11-28)
and
[no speculative capability](../../.claude/docs/decisions/architecture.md#the-manifest-takes-no-speculative-capability-and-what-nothing-uses-is-deleted-2026-11-26).

## Where do I add…?

| To add | Go to |
|---|---|
| A macOS permission a service needs | A `ServicePermission` on its manifest: id, `.required`/`.recommended`/`.feature`, and a purpose sentence. `Service.requiredPermissions` derives from it; there is no protocol to conform to. **`.required` IS a start gate**: `ServiceRegistry.performStart` refuses to start a service whose required permission is missing and records why. `.recommended` and `.feature` are not gates. A grant comes back by itself: `ServiceRegistry.permissionsGranted` starts a refused service from this declaration, and a running one that has something to do conforms to `PermissionRespondingService`. What a refusal must not stop (deleting a file when a switch goes off) goes in the static `Service.beforeGates`, which runs ahead of every gate with no instance. None of them is a boundary between services — macOS grants TCC to the app, not to code inside it — and all of them are what the user is SHOWN, so they have to be accurate |
| An external binary a service runs | A `ManagedToolDescriptor` on its manifest (`Sources/BBBuiltIns/BuiltInTools.swift`). Do not write a downloader. **Declare `compatible:`**, the range of versions your code actually drives, or a copy the user already has is never used and a duplicate is downloaded beside it. It is not `recommended` (the one build we fetch) and is strictly wider; its ceiling is EXCLUSIVE, which is what keeps a published major that dropped a subcommand — zrok 2 — from being adopted off disk. Measure both bounds by running a build; a floor fails closed, refusing a copy that works |
| A field on a service's form | A typed handle on the manifest's field set in `ManifestFields.swift` (`AuditLogFields` beside its manifest): `.text`, `.flag` or `.integer`, which decides what the service reads back. Then its descriptor in the form, built from the key path (`FieldDescriptor(\ZrokFields.reservedName, …)`), and `fields:` on the manifest names the set. The service reads it as `scoped.own(\ZrokFields.reservedName)` (`host.own(\.reservedName)` through `ProxyHost`); a key path to a field the set lacks does not compile, and `ManifestValidator` refuses a set and a form that disagree, or a handle whose type the kind does not store. No codec exists for `date`, `decimal` or `multiSelect` because no built-in declares one: add it when one does |
| A validation rule on a SERVICE field (a manifest form) | `FieldValidation` on the `FieldDescriptor` (`Sources/BBServiceKit/ServiceManifest.swift`): a pattern and the message to show, as DATA, because a manifest holds no behavior. `ServiceFormLayout.validationFailure` puts it under the field and `ServiceFormModel` refuses the write before it reaches the store (`ServiceFormModelTests`). Check only what can be checked — zrok's reserved name is `[a-z0-9]{4,32}`, and its profanity screen is deliberately not modeled because the list is not published and a guess would refuse names zrok accepts. Not to be confused with `ValidationRules.swift`, which is the v1 REQUEST layer |

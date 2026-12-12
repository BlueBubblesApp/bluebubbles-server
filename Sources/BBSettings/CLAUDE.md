# BBSettings

Every setting the server and the app read: its declaration, its storage, its presentation and
its validation. The job of adding one, in order, is the `add-a-setting` skill; what a storage
key costs and how settings are stored is
[`.claude/docs/database.md`](../../.claude/docs/database.md).

## Where do I add…?

| To add | Go to |
|---|---|
| A setting | `Sources/BBSettings/`: declare a `Setting<T>` with `presentation:` in the `SettingsRegistry+<Section>.swift` file for its section, and add it to `Settings.renderable` (or `Settings.hidden` if it has no UI) in `SettingsRegistry.swift`. `allKeys` is derived. A `.number(range:)` control's range is ENFORCED, on writes and on `--set`/config-file overrides alike (`Setting.rangeViolation`); do not repeat it in `validate`, which is for anything else and binds writes only. Mark it `application: .composition` if only a restart applies it. Never write a key as a string literal elsewhere: use `Settings.x.key`. **If a service reads it, add it to that service's `readSettings` entitlement too** (`.readSettings([Settings.x])`, by declaration, not by key string): an undeclared read throws. **If it does nothing while another switch is off, say so**: `presentation: .init(…, requires: Settings.parent.key)` grays the generated row out and names the switch to turn on, so no screen has to know the group by name. Presentation only, never a gate on reads or writes; chains are walked whole (`Settings.requirementChain`) and the row names the OUTERMOST switch that is off, because the ones under it are grayed out too. `SettingDependencyTests` enforces the shape, and pins the two settings that look like dependencies and are not |

| A change to which layer wins | `SettingsResolver.swift`, which is pure; add the case to `SettingsResolverTests`. `SettingsStore` only logs what the resolver observed |
| A change to the `setting` table's SQL | `SettingsRepository.swift`, the only code that reads or writes those rows |
| A change to how secrets are written or rolled back | `SecretSettings.swift`, and keep `SettingsCommitFailureTests` green: it forces each Keychain and database failure through the `SecretStore` seam |

## Tests that will catch you

`Tests/BBSettingsTests/`: `SettingDependencyTests` holds the `requires:` shape,
`RenderableSettingsTests` holds `Settings.renderable` to the declared settings,
`SettingKeyLiteralTests` refuses a key written as a string literal, and `SettingRangeTests`
holds a control's range on every write path.

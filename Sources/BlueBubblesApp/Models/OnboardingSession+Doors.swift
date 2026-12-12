//  OnboardingSession+Doors
//  The walkthrough's doors on a running app: which of the app's facades answers each one.
//
//  Out of the view, because three of them are decisions rather than wiring, and decisions on a
//  `View` cannot be asserted. Whether the MCP server is on is "not known" until the switches
//  have been read (`IntegrationsModel.knownEnabled`); switching it is a flip only when it is
//  known to be the other way (`IntegrationsModel.setEnabled(_:to:)`); and what the server
//  already holds that implies a goal is four reads, each of which counts as none when it
//  cannot be made (`existingState(of:)`). `OnboardingSessionTests` drives the session through
//  doors of its own; these are the ones the sheet hands it.

import BBBuiltIns
import BBServiceKit

extension OnboardingSession.Doors {

  @MainActor
  static func live(_ model: AppModel) -> Self {
    Self(
      settingsModel: model.settings,
      onboarding: model.onboarding,
      readMissingFields: { await model.integrations.readMissingFields() },
      recordPermissionSkip: { model.permissions.recordOnboardingSkip($0) },
      finishSetup: { await model.finishSetup() },
      existingState: { await existingState(of: model) },
      isMCPEnabled: { mcpManifest.flatMap { model.integrations.knownEnabled($0) } },
      setMCPEnabled: { isOn in
        guard let manifest = mcpManifest else { return }
        await model.integrations.setEnabled(manifest, to: isOn)
      },
      mintMCPToken: { try await model.mcpClients.create($0) })
  }

  private static var mcpManifest: ServiceManifest? {
    IntegrationCatalog.manifest(BuiltInManifests.ID.mcp)
  }

  /// What the server already holds that implies a goal; nil with no server, so the seed
  /// waits for one.
  @MainActor
  private static func existingState(of model: AppModel) async -> OnboardingSession.ExistingState? {
    guard model.phase.isRunning else { return nil }
    // `hasServiceAccount`, not `isConfigured`: the key alone is what lets this server
    // republish its address, which is the half of Firebase a desktop client uses. A server
    // with a key and no `google-services.json` still does that. See `PushStatus`.
    return OnboardingSession.ExistingState(
      // A count that could not be read counts as none: see `ExistingState`.
      pushDevices: (try? await model.delivery.pushDevices?.all().count) ?? nil,
      webhooks: await model.delivery.webhooks?.targets().count,
      firebaseConfigured: await model.delivery.push?.pushInterface().status().hasServiceAccount,
      // Unreadable counts as none here too, so the box is left for the person to tick.
      mcpClients: (try? await model.mcpClients.clients()?.count) ?? nil)
  }
}

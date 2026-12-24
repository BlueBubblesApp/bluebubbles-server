//  ServicePages
//  The two sidebar rows that are a service's own page: the chosen connection method, and the
//  MCP Server.
//
//  Both draw `IntegrationDetailView`, the page Integrations pushes, so there is one
//  description of a service however a person reaches it.

import BBBuiltIns
import BBServiceKit
import BlueBubblesAppCore
import SwiftUI

/// The chosen connection method's page, or the choice while there is none.
struct ConnectionMethodView: View {

  let model: AppModel

  var body: some View {
    // Both, because a stop detaches the integrations before the settings go: a model that has
    // read nothing has no method either, and would read here as nobody having chosen one.
    if !model.settings.isAvailable || !model.integrations.isAttached {
      ServerStoppedNotice(
        server: model.serverControl,
        placement: .page(symbol: Destination.connection.symbol),
        purpose: "manage the connection method")
    } else if let manifest = model.integrations.selectedConnectionMethod
      .flatMap(IntegrationCatalog.manifest)
    {
      // A method's page is that method's: what one was in the middle of (a reset's outcome,
      // a form's drafts) is not carried to the next one picked.
      IntegrationDetailView(manifest: manifest, model: model, page: .connection)
        .id(manifest.id)
    } else {
      SettingsPage {
        SettingsSection(
          "Choose a Connection Method",
          subtitle: "How your phone and other devices reach this Mac. Only one is used at a time."
        ) {
          SettingsRow(title: "Connection method") {
            ConnectionMethodPicker(integrations: model.integrations)
          }
          // An override can name no method, which is a choice too.
          if let lock = model.integrations.connectionMethodLock { IntegrationsLockLabel(lock) }
        }
      }
    }
  }
}

/// The MCP Server's page.
struct AgentsView: View {

  let model: AppModel

  var body: some View {
    if !model.settings.isAvailable {
      ServerStoppedNotice(
        server: model.serverControl, placement: .page(symbol: Destination.agents.symbol),
        purpose: "manage AI assistants")
    } else {
      IntegrationDetailView(manifest: BuiltInManifests.mcp, model: model, page: .agents)
    }
  }
}

/// Which connection method is in use, as a menu of the installed ones. The one such menu, on
/// the page and on the Settings row, so choosing a method does the same thing in both
/// (`IntegrationsModel.select`). Disabled while an override names the method; whoever places it
/// says why, with `IntegrationsLockLabel` or the settings row's own footnote.
struct ConnectionMethodPicker: View {

  let integrations: IntegrationsModel

  var body: some View {
    Picker(
      "Connection Method",
      selection: Binding(
        get: { integrations.selectedConnectionMethod?.rawValue ?? "" },
        set: { id in
          guard let manifest = IntegrationCatalog.manifest(ServiceIdentifier(id)) else { return }
          Task { await integrations.select(manifest) }
        })
    ) {
      // A selection with no matching tag draws an empty menu.
      if integrations.selectedConnectionMethod == nil { Text("Choose…").tag("") }
      ForEach(ConnectionMethodChoices.available()) { choice in
        Text(choice.label).tag(choice.value)
      }
    }
    .labelsHidden()
    .fixedSize()
    .disabled(integrations.connectionMethodLock != nil)
  }
}

//  GroupChatShortcutSection
//  Setting up group chat creation for a server without the Private API.
//
//  WHY THIS SCREEN EXISTS
//  ---------------------
//  Creating a group chat is the one thing a non-SIP install cannot do that users reliably
//  expect to work. AppleScript has had no group path since Big Sur (three releases below
//  this app's floor) so on every macOS we support, the alternatives are the Private API or
//  a Shortcut, and nothing else. Rather than let `chat.create` fail at the moment somebody
//  tries it, the capability is stated here with the one action that fixes it.
//
//  IT IS A THREE-STEP FLOW BECAUSE THE SYSTEM MAKES IT ONE
//  ------------------------------------------------------
//  Neither step can be done for the user, and both are enforced by Shortcuts itself:
//
//    1. **Install.** The `shortcuts` CLI has no `add`. We generate and sign the workflow and
//       hand it to the Shortcuts app, which shows a sheet only a person can confirm.
//    2. **Approve.** The first run raises "Allow … to send a message?", which BLOCKS the run
//       until answered; measured at 63 seconds before the CLI gave up on its own. Choosing
//       **Always Allow** writes a durable grant; a run that is merely permitted once fails
//       afterwards with no prompt and no diagnostic. So the test send is not a nicety, it is
//       how the grant gets created, and the copy has to name the button.
//    3. **Verify.** The only detection there is is `shortcuts list`, so the user deleting the
//       shortcut later is invisible until we look again. Status is re-read on appear and
//       after every action.
//
//  The sequence is `GroupChatShortcutModel`'s; this file draws it.
//
//  Removal is a person, in the Shortcuts app. The CLI has no `delete`, and the only
//  programmatic route would be writing to the private Core Data store of a running
//  application; not a trade worth making to save one click.
//
//  SHOWN ONLY WHILE THE PRIVATE API IS OFF FOR MESSAGES. With it on, the helper creates
//  groups directly and an install button here would be a second answer to a question that
//  already has one. The same rule puts the step into setup: `OnboardingRules
//  .needsGroupChatShortcut`.

import BBCore
import BBInterfaces
import BBSettings
import BBShortcuts
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

struct GroupChatShortcutSection: View {

  let model: AppModel
  /// Whether the header says why the Shortcut exists. False in setup, whose step title and
  /// purpose sentence, directly above, already say it: the same sentence twice on one screen
  /// reads as the screen not knowing what it has said.
  let explainsItself: Bool
  @BuiltOnce private var page: GroupChatShortcutModel

  init(model: AppModel, explainsItself: Bool = true) {
    self.model = model
    self.explainsItself = explainsItself
    _page = BuiltOnce(wrappedValue: model.pages.groupChatShortcut())
  }

  var body: some View {
    // Keyed on the server phase, never a bare `.task`. The bare one ran once, and opening
    // this tab before the server was up read nothing and never read again, so the section
    // stayed hidden on exactly the server that needed it. `ScreenReloadPolicyTests` is the
    // rule this follows. Read on appear and whenever the server starts or stops, rather than
    // observed: the toggle lives on another tab, and switching back here re-creates this view.
    content
      .task(id: model.phase.isRunning) { await page.readPrivateAPIState() }
  }

  @ViewBuilder private var content: some View {
    if page.isShown {
      section
    } else {
      // Zero height rather than `EmptyView`: a view with nothing to draw takes its `.task`
      // with it, and the read above would never run.
      Color.clear.frame(height: 0)
    }
  }

  private var section: some View {
    SettingsSection(
      "Group Chat Creation",
      subtitle: subtitle
    ) {
      VStack(alignment: .leading, spacing: 14) {
        if page.needsAddress {
          // Only shown when self-send is unavailable.
          VStack(alignment: .leading, spacing: 6) {
            Text("Send the test message to")
              .font(.caption)
              .foregroundStyle(.secondary)
            TextField("name@example.com", text: $page.testAddress)
              .textFieldStyle(.roundedBorder)
              .frame(maxWidth: SettingsMetrics.controlWidth)
          }
        }

        if let outcome = page.runner.outcome {
          ActionOutcomeLine(outcome)
        }

        HStack(spacing: 10) {
          // Offered only when nothing is installed. A second copy of the same name does
          // not replace the first: it is added alongside it, and the CLI addresses
          // shortcuts by name, so two entries make every run fail. Removal comes first.
          Button("Install Shortcut") { Task { await page.install() } }
            .disabled(page.runner.isRunning || page.isInstalled)

          Button("Send Test Message") { Task { await page.sendTest() } }
            .disabled(page.runner.isRunning || !page.isInstalled)

          if page.isInstalled {
            Button("Remove…") { Task { await page.remove() } }
              .disabled(page.runner.isRunning)
          }

          Spacer()

          Button("Check Again") { Task { await page.refresh() } }
            .buttonStyle(.link)
            .disabled(page.runner.isRunning)
        }
      }
    } trailing: {
      statusTag
    }
    .task(id: model.phase.isRunning) { await page.refresh() }
  }

  private var subtitle: String? {
    guard explainsItself else { return nil }
    return "Without the Private API, macOS gives no way to create a group chat except a "
      + "Shortcut. Install it once to turn the feature on."
  }

  @ViewBuilder private var statusTag: some View {
    if !page.hasChecked {
      Text("Checking…").font(.caption).foregroundStyle(.secondary)
    } else if page.isInstalled {
      Label("Installed", systemImage: "checkmark.circle.fill")
        .font(.caption)
        .foregroundStyle(StatusTone.good.tint)
    } else {
      Label("Not installed", systemImage: "circle.dashed")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }
}

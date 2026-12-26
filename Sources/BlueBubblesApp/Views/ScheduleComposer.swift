//  ScheduleComposer
//  Creating a scheduled message.
//
//  The recipient is chosen from EXISTING chats rather than typed as a GUID. A chat GUID is
//  `iMessage;-;+15550101234` and getting the service prefix wrong produces a message that
//  fails at send time, hours later, with the user long gone. Picking from chats that already
//  exist means the GUID is never assembled by hand.
//
//  There is still an escape hatch for an address with no chat yet, because refusing that case
//  would make the composer unable to do something the API can. It says plainly what it will
//  build, so a failure is at least predictable.
//
//  Conversations are labeled with contact names where the address book has them. This is a
//  best-effort layer over the same list: an address with no contact (including every address
//  on a server that was never granted contact access) keeps the formatted number it has
//  always shown, so the screen degrades to exactly what it was rather than to something worse.
//  A one-to-one conversation shows the address after the name, in secondary color, because a
//  name is the friendly answer and the address is the true one.
//
//  The conversation is chosen from a live-filtered list, `ConversationPicker` in single
//  selection, over a `ConversationPickerModel` that reads the conversations and then labels
//  them; the access-token sheet ticks its allowlist from the same one.
//
//  See `docs/agents/architecture.md`.

import BBCore
import BBInterfaces
import BlueBubblesAppCore
import BlueBubblesServerCore
import SwiftUI

struct ScheduleComposer: View {

  let model: AppModel
  let onDone: () -> Void

  /// The conversations, read and labeled; see `ConversationPickerModel`.
  @BuiltOnce private var picker: ConversationPickerModel

  init(model: AppModel, onDone: @escaping () -> Void) {
    self.model = model
    self.onDone = onDone
    _picker = BuiltOnce(wrappedValue: model.pages.conversationPicker(listsSelfFirst: false))
  }

  @Environment(\.dismiss) private var dismiss

  /// What the form holds, and what Save sends: `ScheduleDraft`, which decides whether the
  /// form is complete and what the request carries, off the view so it can be asserted.
  @State private var draft = ScheduleDraft()
  /// The save in flight and why it was refused, run as the operator.
  @BuiltOnce private var runner = ActionRunner()

  var body: some View {
    SheetScaffold(
      title: "Schedule a Message",
      subtitle: "It is stored on the server and sent even if this window is closed.",
      confirmTitle: "Schedule",
      isConfirmEnabled: draft.canSave && !runner.isRunning,
      error: runner.failure,
      confirm: save
    ) {
      recipientSection
      messageSection
      timingSection
    }
  }

  // MARK: - Sections

  private var recipientSection: some View {
    SettingsSection("Send to") {
      SettingsRow(title: "Recipient") {
        Picker("", selection: $draft.recipient) {
          ForEach(ScheduleDraft.Recipient.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
      }

      SettingsDivider()

      if draft.recipient == .existingChat {
        SettingsWideRow(
          title: "Conversation",
          help: "Only conversations that already exist. Start a new one in Messages "
            + "first, or send to an address below."
        ) {
          ConversationPicker(
            picker: picker, selection: .single($draft.selectedChatGUID),
            isServerRunning: model.phase.isRunning)
        }
      } else {
        SettingsRow(title: "Address", help: "A phone number or email address.") {
          TextField("+15550101234", text: $draft.address)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
        }
        SettingsDivider()
        SettingsRow(title: "Service") {
          Picker("", selection: $draft.service) {
            Text("iMessage").tag("iMessage")
            Text("SMS").tag("SMS")
          }
          .labelsHidden()
          .controlSize(.large)
          .frame(maxWidth: 200, alignment: .trailing)
        }
        if draft.hasAddress {
          SettingsDivider()
          // Shown rather than assembled invisibly: if this is wrong, it fails at
          // send time and the user is not there to see it.
          SettingsRow(title: "Will send to") {
            Text(draft.composedGUID)
              .font(.system(.callout, design: .monospaced))
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
        }
      }
    }
  }

  private var messageSection: some View {
    SettingsSection("Message") {
      SettingsWideRow(title: "Text") {
        TextEditor(text: $draft.message)
          .font(.body)
          .frame(minHeight: 110)
          .scrollContentBackground(.hidden)
          .padding(6)
          .contentSurface(cornerRadius: SettingsMetrics.fieldCornerRadius)
      }
    }
  }

  private var timingSection: some View {
    SettingsSection("When") {
      SettingsRow(
        title: "Send at",
        help: "The server sends it at this time, so this Mac has to be awake and the server "
          + "running then."
      ) {
        // Bounded at now, so a past time cannot be chosen at all. The server refuses one,
        // and finding that out when the Schedule button reports it is finding out late.
        DatePicker(
          "", selection: $draft.sendAt, in: Date()...,
          displayedComponents: [.date, .hourAndMinute]
        )
        .labelsHidden()
        .controlSize(.large)
      }

      SettingsDivider()

      SettingsRow(title: "Repeat") {
        Picker("", selection: $draft.repeats) {
          ForEach(ScheduleRecurrence.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .controlSize(.large)
        .frame(maxWidth: 200, alignment: .trailing)
      }

      if draft.repeats != .never {
        SettingsDivider()
        SettingsRow(
          title: "Every",
          help: "How many \(draft.repeats.period.map { $0 + "s" } ?? "periods") between sends."
        ) {
          HStack(spacing: 8) {
            Spacer(minLength: 0)
            // Clamped as typed, by the draft: see `ScheduleDraft.every`.
            TextField("", value: $draft.every, format: .number)
              .textFieldStyle(.roundedBorder)
              .controlSize(.large)
              .frame(width: 90)
            Stepper("", value: $draft.every, in: ScheduleDraft.intervalRange).labelsHidden()
          }
        }
        SettingsDivider()
        SettingsRow(title: "Ends", help: draft.hasEnd ? "The last day it can be sent." : nil) {
          HStack(spacing: 12) {
            Spacer(minLength: 0)
            if draft.hasEnd {
              DatePicker(
                "End date", selection: $draft.endDate, in: draft.sendAt...,
                displayedComponents: .date
              )
              .labelsHidden()
              .controlSize(.large)
            }
            Picker("Ends", selection: $draft.hasEnd) {
              Text("Never").tag(false)
              Text("On a date").tag(true)
            }
            .labelsHidden()
            .controlSize(.large)
            .fixedSize()
          }
        }
        SettingsDivider()
        // Calendar months and years, and the one edge that has: a date not every month
        // has. Said where the interval is chosen, so the 31st is picked knowing what
        // February does with it.
        SettingsFootnote(text: draft.repeats.note(ends: draft.hasEnd), symbol: "info.circle")
          .padding(.vertical, 4)
      }
    }
  }

  // MARK: - Saving

  private func save() async {
    // Scheduling touches only the app database: the chat.db gate belongs on the picker's
    // read, which is what actually reads conversations.
    //
    // A refusal is the server's own words, the runner's default. "`scheduledFor` is in the
    // past" tells someone exactly what to change; "could not schedule" sends them guessing.
    await runner.perform {
      // What the draft says to send; see `ScheduleDraft.request`. Nil only while Save is
      // disabled, so there is nothing to report.
      guard let request = draft.request else { return nil }
      try await model.messaging.schedule(request)
      onDone()
      dismiss()
      return nil
    }
  }
}

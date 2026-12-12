//  SecurityAdministration
//  Blocklist and allowlist administration, as part of the Security settings tab.
//
//  Rate limiting without an unblock path is a support burden waiting to happen, so access
//  control is designed as an administered system rather than a silent filter. This is the
//  administration.
//
//  It sits under the settings that CAUSE it rather than on a page of its own. "Failures before
//  block" and the list of clients that tripped it are one subject, and splitting them across a
//  sidebar page and a settings section meant tuning the threshold in one place and discovering
//  its effect in another.
//
//  The lists are FOLLOWED, not read: `AppModel.accessControl` is the service's own snapshot,
//  streamed on every block, unblock, allowlist edit, recorded failure and (the one nothing
//  else could deliver) automatic expiry. A section that re-reads after its own actions and
//  never otherwise keeps a block that lapsed while the page was open listed, with "expired"
//  beside it and an Unblock button that acts on an entry already gone. Reading off the model,
//  the way tool statuses are read, is what makes that impossible.
//
//  Emits sections, not a page: the host scrolls.
//
//  See `docs/AUTH.md`.

import BBAuth
import BlueBubblesAppCore
import SwiftUI

struct SecurityAdministration: View {

  let accessControl: AccessControlModel
  let server: ServerControl
  /// For the certificate import's page model.
  let pages: PageModels

  @State private var newAllowEntry = ""
  /// Why the entry in the field cannot be added. Cleared as soon as it is edited.
  @State private var allowEntryProblem: String?
  @State private var newAllowNote = ""
  /// The local-network switch's position while its write is in flight, so the switch does
  /// not flip back for the round trip; see `OptimisticWrite`.
  @State private var pendingLocalNetwork: Bool?

  private var blocked: [BlockedClient] { accessControl.snapshot?.blocked ?? [] }
  private var allowed: [AllowedClient] { accessControl.snapshot?.allowed ?? [] }
  private var failures: [AuthFailureRecord] { accessControl.snapshot?.failures ?? [] }

  var body: some View {
    Group {
      if server.phase.isRunning {
        // Configured rather than administered, and the only one here that affects
        // whether traffic is encrypted at all, so it comes first.
        CertificateImportView(pages: pages, server: server)
        blocklist
        allowlist
        recentFailures
      } else {
        ServerStoppedNotice(
          server: server, placement: .section(title: "Access control"),
          purpose: "administer blocks and the allowlist")
      }
    }
  }

  // MARK: - Blocklist

  private var blocklist: some View {
    SettingsSection(
      "Blocked clients",
      subtitle: "Addresses that failed authentication too many times. Automatic blocks "
        + "expire on their own."
    ) {
      if blocked.isEmpty {
        SectionEmptyText("Nothing is blocked.")
      } else {
        DividedForEach(blocked) { client in
          blockedRow(client)
        }
      }
    } trailing: {
      if !blocked.isEmpty {
        Button("Clear All", role: .destructive) {
          Task { await accessControl.clearAllBlocks() }
        }
        .disabled(isChanging)
      }
    }
  }

  private func blockedRow(_ client: BlockedClient) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 20) {
      VStack(alignment: .leading, spacing: 4) {
        Text(client.address).font(.system(.body, design: .monospaced))
        Text(BlockedClientSummary.describe(client))
          .font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      // The address and the reason it was blocked belong together; the two unblock
      // buttons beside them stay separate.
      .accessibilityElement(children: .combine)
      Spacer(minLength: 12)
      // Both actions, because they answer different questions. "Unblock" is for a user
      // who mistyped their password; "Unblock and allowlist" is for one whose address
      // keeps tripping the counter and should stop being counted.
      HStack(spacing: 8) {
        Button("Unblock") {
          Task { await accessControl.unblock(id: client.id) }
        }
        .disabled(isChanging)
        Button("Unblock & Allow") {
          Task { await accessControl.unblockAndAllow(client) }
        }
        .disabled(isChanging)
      }
    }
    .padding(.vertical, SettingsMetrics.rowSpacing / 2)
  }

  // MARK: - Allowlist

  private var allowlist: some View {
    SettingsSection(
      "Allowlist",
      subtitle: "An address or CIDR block here is never counted and never blocked."
    ) {
      // The one-click case, because a LAN-only user has little to gain from blocking
      // and much to lose from a false positive.
      SettingsRow(
        title: "Trust my local network",
        help: "Allowlists the private address ranges in one step.",
        controlWidth: nil
      ) {
        Toggle(
          "",
          // Asked by RANGE, not by the note beside it. This compared `$0.note` against this
          // view's own copy of the words "Local network", which the server writes
          // independently in another module: rewording either side made the switch read off
          // for a rule that was on, and flipping it then appended a second copy of every
          // range. The ranges ARE the switch; the note is its label.
          //
          // The service has published the new list by the time the change returns, so when
          // the held position is let go the switch falls back to what is actually allowlisted.
          isOn: .optimistic(
            allowed.contains { AccessControlService.isLocalNetworkRange($0.cidr) },
            pending: $pendingLocalNetwork
          ) { enabled in
            await accessControl.trustLocalNetwork(enabled)
          }
        )
        .toggleStyle(.switch)
        .labelsHidden()
        .disabled(isChanging)
      }

      SettingsDivider()

      SettingsWideRow(
        title: "Add an address",
        help: "A single address, or a CIDR block such as 192.168.1.0/24."
      ) {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 10) {
            TextField("192.168.1.0/24", text: $newAllowEntry)
              .textFieldStyle(.roundedBorder)
              .controlSize(.large)
              .frame(maxWidth: 220)
              .onChange(of: newAllowEntry) { allowEntryProblem = nil }
            TextField("Note (optional)", text: $newAllowNote)
              .textFieldStyle(.roundedBorder)
              .controlSize(.large)
            Button("Add") { add() }
              .disabled(
                newAllowEntry.trimmingCharacters(in: .whitespaces).isEmpty || isChanging)
          }
          // Beside the field, because that is where the mistake is. The service answers
          // "no" by returning a result rather than by failing, so there is no error to
          // surface from it; the check has to happen here.
          if let allowEntryProblem {
            ErrorLine(allowEntryProblem)
          }
        }
      }

      if allowed.isEmpty {
        SettingsDivider()
        SectionEmptyText("Nothing is allowlisted.")
      } else {
        ForEach(allowed) { entry in
          SettingsDivider()
          HStack(spacing: 12) {
            Text(entry.cidr).font(.system(.body, design: .monospaced))
            if let note = entry.note {
              Text(note).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Remove") {
              Task { await accessControl.disallow(id: entry.id) }
            }
            .disabled(isChanging)
          }
          .padding(.vertical, SettingsMetrics.rowSpacing / 2)
        }
      }
    }
  }

  private func add() {
    let entry = newAllowEntry.trimmingCharacters(in: .whitespaces)
    guard !entry.isEmpty else { return }
    // Refused here, with the reason beside the field; see `AllowlistEntry`.
    if let problem = AllowlistEntry.problem(with: entry) {
      allowEntryProblem = problem
      return
    }
    allowEntryProblem = nil
    let note = newAllowNote.isEmpty ? nil : newAllowNote
    Task {
      await accessControl.allow(cidr: entry, note: note)
      newAllowEntry = ""
      newAllowNote = ""
    }
  }

  // MARK: - Recent failures

  /// Failures from addresses that are NOT blocked.
  ///
  /// This is the part that makes an attack visible before it trips anything: a slow
  /// distributed guess never crosses the threshold from any one address, so the blocklist
  /// stays empty while the attempt is plainly here.
  private var recentFailures: some View {
    SettingsSection(
      "Recent authentication failures",
      subtitle: "Including addresses that have not been blocked, a slow, distributed "
        + "guess never crosses the threshold from any one of them."
    ) {
      if failures.isEmpty {
        SectionEmptyText("None recorded.")
      } else {
        VStack(alignment: .leading, spacing: 8) {
          ForEach(failures.prefix(50)) { failure in
            HStack(spacing: 12) {
              Text(failure.address ?? "unknown")
                .font(.system(.callout, design: .monospaced))
                .frame(width: 150, alignment: .leading)
              Text(failure.path).font(.callout).foregroundStyle(.secondary)
              Spacer(minLength: 12)
              Text(failure.at.formatted(date: .omitted, time: .standard))
                .font(.callout).foregroundStyle(.secondary)
            }
          }
        }
        .padding(.vertical, 4)
      }
    }
  }

  // MARK: - Plumbing

  /// A change is in flight; see `AccessControlModel.isChanging`. Every change goes through
  /// `accessControl`, which runs it as the operator.
  private var isChanging: Bool { accessControl.isChanging }
}

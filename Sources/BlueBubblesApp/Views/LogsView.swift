//  LogsView
//  The log viewer, with level and text filtering.
//
//  The two filters sit directly over the lines they filter; what the page DOES (follow,
//  copy, the log file and the folders) is in the window toolbar, so the page has one row of
//  chrome and the log has the rest of the height.
//
//  Reads the tail the model follows from the file sink (see `LogsModel`) so the
//  page shows what is already there when it opens and each new line as it is written.
//
//  The lines themselves are `LogTextView`, one read-only text document rather than a stack of
//  `Text` rows, because a SwiftUI selection cannot span two `Text`s and copying a stack trace
//  out of the log meant copying it a line at a time. That file has the rest of it, following
//  the tail included.
//
//  See `docs/agents/architecture.md`.

import BBCore
import BBDiagnostics
import BlueBubblesAppCore
import SwiftUI

struct LogsView: View {

  /// The followed tail; the one thing this page reads.
  let logs: LogsModel

  @State private var filter = ""
  @State private var level: LogLevelFilter = .all
  @State private var isFollowing = true
  @State private var isConfirmingClear = false

  // `LogLevelFilter` and the two-filter rule are `LogFiltering.swift`, not nested here: a
  // type inside a View cannot be named from a test, so the level rules were unasserted.

  var body: some View {
    VStack(spacing: 0) {
      // The two filters, together and directly over what they filter. What the page DOES
      // (follow, copy, the file) is in the toolbar.
      HStack {
        // `SearchField`, the one search box in this app. It filters lines already in
        // memory, so it filters as typed rather than waiting for a pause.
        SearchField("Filter log", text: $filter)
          .frame(maxWidth: 320)
        Spacer(minLength: 12)
        Picker("Level", selection: $level) {
          ForEach(LogLevelFilter.allCases) { level in
            Text(level.title).tag(level)
          }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Show only lines at this level")
      }
      .padding(10)

      Divider()

      LogTextView(lines: visible, isFollowing: $isFollowing)
        // The way back, where the person's eye is when they notice they have stopped
        // following.
        .overlay(alignment: .bottomTrailing) {
          if !isFollowing, !visible.isEmpty {
            Button {
              isFollowing = true
            } label: {
              Label("Jump to latest", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .padding(16)
          }
        }
    }
    .toolbar { toolbar }
    // Stop tailing when the Logs view leaves the hierarchy (for example when the main window
    // is closed to the menu bar) so the log sink does not keep waking the main actor.
    .onAppear { logs.setShowing(true) }
    .onDisappear { logs.setShowing(false) }
    .confirmationDialog(
      "Clear the log?",
      isPresented: $isConfirmingClear,
      titleVisibility: .visible
    ) {
      Button("Clear Log", role: .destructive) { logs.clear() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "The log file and its rotated copies are emptied. Nothing else is affected, "
          + "and logging carries on into the empty file.")
    }
    // Keyed on the two filters and a version that moves whenever the tail is published --
    // the line count cannot serve, because once the tail is at its 2,000-line cap every
    // append also drops one from the front and the count stops moving.
    //
    // No wait here: a filter change applies at once, and the tail's version moves at most
    // once per `LogsModel.publishInterval` however fast lines are written, so a burst costs
    // a few passes a second rather than one per line.
    .task(id: LogFiltering.Key(level: level, query: filter, version: logs.version)) {
      visible = LogFiltering.visible(logs.lines, level: level, query: filter)
    }
  }

  /// The page's actions. In the toolbar, where every other page's are, rather than in a
  /// second row of buttons under it.
  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    ToolbarItem {
      Toggle(isOn: $isFollowing) {
        Label("Follow", systemImage: "arrow.down.to.line")
      }
      .help("Keep the newest line in view as lines arrive")
    }
    ToolbarItem {
      Button {
        // Copies what is ON SCREEN, not the whole file. Someone filtering to one
        // error wants that error in their issue report, not ten thousand lines.
        Pasteboard.copy(visible.map(\.text).joined(separator: "\n"))
      } label: {
        Label("Copy", systemImage: "doc.on.doc")
      }
      .help("Copy the lines shown")
      .disabled(visible.isEmpty)
    }
    ToolbarItem {
      Menu {
        // For the support thread that wants the whole file rather than the lines on screen.
        // The one way to the file: it opens the folder with the log selected, so the
        // rotated copies beside it are in the same window. The sink's own path while there
        // is a server, so this cannot point at a default that is not the one in use, and
        // the default without one.
        Button("Reveal Log in Finder") {
          NSWorkspace.shared.activateFileViewerSelecting([logs.fileURL ?? LogDestination.fileURL])
        }
        if logs.fileURL != nil {
          Button("Clear Log…", role: .destructive) { isConfirmingClear = true }
        }
        Divider()
        // The other places a support thread asks about: where this server keeps its data,
        // and which copy of the app is running (a second copy in Downloads is a common
        // cause of "my settings vanished"). The injected helpers log to the unified log,
        // not this file, so Messages' side is in Console under their subsystem.
        Button("Open Data Folder") { NSWorkspace.shared.open(ApplicationSupport.directory) }
        Button("Reveal App in Finder") {
          NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
        Button("Copy App Path") { Pasteboard.copy(Bundle.main.bundleURL.path) }
      } label: {
        Label("More", systemImage: "ellipsis.circle")
      }
      .menuIndicator(.hidden)
      .help("The log file, the data folder and the app")
    }
  }

  /// HELD, not recomputed per render.
  ///
  /// Computed in the body, every render re-filtered the whole 2,000-line tail -- several
  /// times over, since `visible` is read by the list, the follow-to-bottom handler and the
  /// jump button. With a query typed that was 2.38ms of ICU per line, which on a busy server
  /// is a quarter of a core doing nothing but re-answering the same question.
  @State private var visible: [LogLine] = []
}

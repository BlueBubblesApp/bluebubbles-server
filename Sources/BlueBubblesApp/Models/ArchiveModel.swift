//  ArchiveModel
//  Exporting this server to a ZIP, and reading one back.
//
//  A child model rather than a facade, for the reason `MigrationModel` is one: this owns
//  work with its own lifetime. An export walks every table and shells out to `ditto`, an
//  import unpacks into a temporary directory that must be cleaned up whether or not the
//  person goes through with it, and both have a result worth keeping on screen afterwards.
//  None of that belongs in a view, and a view cannot own the cleanup.
//
//  **The two halves are asymmetric on purpose.** An export is one action: tick, press, done.
//  An import is inspect-then-apply, so what is about to be overwritten can be read before
//  anything is. `ServerImporter` splits those into two calls precisely so a UI can put a
//  decision between them.
//
//  **Each half keeps its own ticks, and the view keeps a password per half.** The two lists
//  answer different questions: what leaves this Mac, and what an archive is allowed to
//  replace. One shared set would let opening a backup tick every section on the Export side,
//  and unticking a section to keep it out of an import untick it from the next export too.
//
//  The passwords are held in `@State` on the view and passed in, never stored here. One is the
//  server's own password; keeping a copy on a model that outlives the sheet would be a
//  credential sitting in memory for the life of the app for no reason.

import BBCore
import BBExport
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation
import Observation

@Observable
@MainActor
final class ArchiveModel {

  /// What the person has ticked to export. Configuration only until they say otherwise;
  /// see `ExportSection.defaultSelection`.
  var exportSelection: Set<ExportSection> = ExportSection.defaultSelection

  /// What the person has ticked to import from the pending archive. Set to everything the
  /// archive holds each time one is opened; see `inspect`.
  var importSelection: Set<ExportSection> = []

  /// An export or import is running. Every button disables on it, so a second press cannot
  /// start a second walk over the same tables.
  private(set) var isWorking = false

  /// The last export, kept so the section can offer to reveal it in the Finder.
  private(set) var lastExport: ServerExporter.Report?

  /// An archive that has been opened and not yet applied or dismissed.
  private(set) var pending: ServerImporter.Inspection?
  /// What the last import changed.
  private(set) var lastImport: ServerImporter.Report?

  /// The sentence to show when export or import failed, kept separate so an export error
  /// renders under Export rather than under Import. Through `DiagnosticText`, never a raw
  /// enum; see the app's `AGENTS.md`.
  private(set) var exportProblem: String?
  private(set) var importProblem: String?

  private var storage: ServerComposition.Storage?

  func attach(storage: ServerComposition.Storage) {
    self.storage = storage
  }

  func detach() {
    storage = nil
    discardPending()
    lastExport = nil
    lastImport = nil
    exportProblem = nil
    importProblem = nil
  }

  // MARK: - Export

  /// Writes the ticked sections into `directory`.
  ///
  /// - Parameter serverPassword: only read when a sealed section is ticked (the passwords
  ///   and keys, the Firebase credentials or the TLS certificate). `ServerExporter`
  ///   checks it against this server's own password and refuses anything else, which is
  ///   what stops an export granting an ability the person did not already have.
  func export(to directory: URL, serverPassword: String) async {
    guard !isWorking else { return }
    guard let storage else {
      exportProblem = ServerNotRunning().body
      return
    }
    isWorking = true
    exportProblem = nil
    defer { isWorking = false }

    do {
      lastExport = try await storage.exporter().export(
        sections: exportSelection, to: directory, serverPassword: serverPassword)
    } catch {
      lastExport = nil
      exportProblem = DiagnosticText.sentence(for: error)
    }
  }

  // MARK: - Import

  /// Opens an archive and reports what is in it. Writes nothing.
  func inspect(_ archive: URL) async {
    guard !isWorking else { return }
    guard let storage else {
      importProblem = ServerNotRunning().body
      return
    }
    isWorking = true
    importProblem = nil
    defer { isWorking = false }

    // A previous inspection's directory goes first: two open at once would leak the older
    // one, and it holds somebody's settings in the clear.
    discardPending()
    lastImport = nil

    do {
      let inspection = try await storage.importer().inspect(archive)
      // `detach()` can run while `inspect` is unpacking. Discard immediately rather than
      // storing stale pending state or leaking the unpacked directory on disk.
      guard self.storage != nil else {
        try? FileManager.default.removeItem(at: inspection.directory)
        return
      }
      pending = inspection
      // Everything the archive offers, pre-ticked. This is a restore: somebody who opened
      // a backup means to put it back, and the ticks are there to take things OUT.
      importSelection = Set(inspection.sections)
    } catch {
      guard self.storage != nil else { return }
      importProblem = DiagnosticText.sentence(for: error)
    }
  }

  /// Applies the sections still ticked on the pending inspection.
  func applyPending(serverPassword: String) async {
    guard !isWorking, let inspection = pending else { return }
    guard let storage else {
      importProblem = ServerNotRunning().body
      return
    }
    isWorking = true
    importProblem = nil
    defer { isWorking = false }

    let importer = storage.importer()
    do {
      let sections = importSelection
      lastImport = try await asOperator {
        try await importer.apply(inspection, sections: sections, serverPassword: serverPassword)
      }
      discardPending()
    } catch {
      // The inspection is KEPT on a failure. A wrong password is the likely reason, and
      // making somebody choose the file again to retype it would be the wrong lesson to
      // draw from a typo.
      importProblem = DiagnosticText.sentence(for: error)
    }
  }

  /// Forgets an opened archive and removes what it was unpacked into.
  ///
  /// Called on cancel, on a new inspection, on a successful apply and on detach. The
  /// directory holds the archive's contents in the clear — the same material the export
  /// went to trouble over — so every path out of here removes it.
  func discardPending() {
    guard let inspection = pending else { return }
    try? FileManager.default.removeItem(at: inspection.directory)
    pending = nil
    importSelection = []
  }
}

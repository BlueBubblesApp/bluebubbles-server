//  ScreenModel+Reload
//  How a page keys its `ScreenModel`'s read on the server phase.
//
//  Beside the views rather than beside the model, because it is a `View` modifier and reads
//  `AppModel`; the model builds without SwiftUI.

import BlueBubblesAppCore
import Foundation
import SwiftUI

// MARK: - Reading with the server

extension View {
  /// Reads when the page appears, and again whenever the server comes up or goes down.
  ///
  /// NOT a bare `.task { await screen.reload() }`, and the difference is the whole bug it
  /// replaces. A bare task reads once for the life of the view, and every list page is a
  /// `ListPage` that switches between `ServerStoppedNotice` and its content: the same view,
  /// so the same task. `ServerStoppedNotice` puts a Start button on every page, which makes
  /// the common path: open Devices, press Start, server comes up, page shows "No devices"
  /// over a read that ran once against no server and never again. Contacts told the person
  /// to grant a permission they already had. Keyed on `isRunning`, the read runs again the
  /// moment there is a server to read from, and the stopped notice returns to `.idle` when
  /// there is not. `ScreenReloadPolicyTests` refuses the bare form.
  func reloads<Value>(_ screen: ScreenModel<Value>, following model: AppModel) -> some View {
    task(id: model.phase.isRunning) { await screen.reload() }
  }

  /// The same, and again whenever `key` changes: for a page whose rows are written by
  /// something other than the page, such as a webhook registered by a client over HTTP.
  /// The key is a version the model follows from a stream, never a timer.
  func reloads<Value, Key: Hashable>(
    _ screen: ScreenModel<Value>, following model: AppModel, alsoOn key: Key
  ) -> some View {
    task(id: ReloadKey(isRunning: model.phase.isRunning, key: key)) { await screen.reload() }
  }

  /// The same, for a screen held on the model: the visit reads only when the key moved or
  /// the value it holds is older than `maxAge`. See `ScreenModel.reload(for:unlessFresherThan:)`.
  func reloads<Value, Key: Hashable>(
    _ screen: ScreenModel<Value>, following model: AppModel, alsoOn key: Key,
    unlessFresherThan maxAge: TimeInterval
  ) -> some View {
    let key = ReloadKey(isRunning: model.phase.isRunning, key: key)
    return task(id: key) {
      await screen.reload(for: AnyHashable(key), unlessFresherThan: maxAge)
    }
  }
}

private struct ReloadKey<Key: Hashable>: Hashable {
  let isRunning: Bool
  let key: Key
}

//  SocketTransport+Liveness
//  Noticing, once, that a helper's main thread has stopped.
//
//  A helper whose main thread is blocked keeps its socket open: the read thread is alive and
//  frames still arrive, but every dispatch is `@MainActor` and none of them runs. Without a
//  probe each request found that out for itself, by waiting out its whole budget (two minutes
//  for a change), and a client polling a cheap read was held for fifteen seconds a time.
//
//  So each registered helper is sent `heartbeat` on a schedule. The helper answers it on its
//  main actor and nowhere else, so a reply proves what a request needs. A probe that times
//  out marks that connection as not answering: `connectedProcesses` leaves it out, so
//  `isConnected(to:)` is false and the routes refuse at once (a send picks AppleScript), and
//  routing skips it, so a request already past that check fails with `notConnected` rather
//  than waiting. ANY reply from the connection afterwards (the next probe's, or a late one
//  to an earlier request) restores it.
//
//  Nothing is announced to subscribers. The connection is still there, and the runtime treats
//  a disconnect as a reason to re-inject, which a busy helper does not need: it needs to be
//  left alone until it answers.

import BBCore
import BBPrivateAPIContract
import Foundation
import Logging
import NIOCore

/// How often a helper's main thread is probed, and how long it has to answer.
package struct HelperLiveness: Sendable {
  package let interval: Duration
  package let timeout: Duration

  package init(interval: Duration, timeout: Duration) {
    self.interval = interval
    self.timeout = timeout
  }

  /// Every thirty seconds, with a read's budget to answer: long enough that a main thread
  /// busy with a slow IMCore call is not mistaken for a stopped one, short enough that a
  /// client polling a read is told within one poll interval or two.
  package static let standard = HelperLiveness(
    interval: .seconds(30), timeout: HelperActionBudget.read.duration)
}

extension SocketTransport {

  /// Starts probing on `liveness`'s schedule. The first probe waits one interval: a helper
  /// that has just registered has just proved itself.
  func startLivenessProbe() {
    livenessProbe.runPeriodically(every: liveness.interval, after: liveness.interval) {
      [weak self] in
      await self?.probeHelpers()
    }
  }

  /// Sends every registered helper one `heartbeat`, together, and records who answered.
  func probeHelpers() async {
    let targets = connections.registered
    await withTaskGroup(of: Void.self) { group in
      for target in targets {
        group.addTask { [weak self] in
          await self?.probe(target.process, on: target.key)
        }
      }
    }
  }

  private func probe(_ process: HelperHost, on key: ObjectIdentifier) async {
    let transactionId = UUID().uuidString
    defer { connections.finished(transactionId) }
    do {
      let reply = try await transactions.await(
        id: transactionId, action: MessagesHelper.Heartbeat.action.rawValue,
        timeout: liveness.timeout
      ) { [weak self] in
        try await self?.sendHeartbeat(transactionId, on: key)
      }
      answering(true, on: key)
      // The reply is also how a selector the helper met AFTER registering reaches here.
      // Read through the request's own reply type; either helper's heartbeat answers the
      // same `HelperHeartbeat`.
      if let heartbeat = try? MessagesHelper.Heartbeat.reply(from: reply) {
        noteMissingSelectors(heartbeat.missingSelectors, on: key)
      }
    } catch PrivateAPIError.timedOut {
      answering(false, on: key)
    } catch {
      // Gone, or refused: the close that follows is what reports it.
      logger.debug(
        "Liveness probe failed",
        metadata: ["process": .string(process.rawValue), "error": .string(Redaction.error(error))])
    }
  }

  /// Writes the probe to the connection itself, past the routing that skips a helper that
  /// is not answering: that helper is exactly the one the probe has to reach.
  private func sendHeartbeat(_ transactionId: String, on key: ObjectIdentifier) async throws {
    guard let entry = connections.entry(for: key) else { throw PrivateAPIError.notConnected }
    let payload = try Self.requestFrame(
      action: MessagesHelper.Heartbeat.action.rawValue,
      data: MessagesHelper.Heartbeat().wire.json, transactionId: transactionId)
    guard await deliver(payload, to: entry, transactionId: transactionId) else {
      throw PrivateAPIError.notConnected
    }
  }

  /// Records whether the helper on `key` is answering, logging only a change.
  func answering(_ answering: Bool, on key: ObjectIdentifier) {
    for process in connections.setAnswering(answering, on: key) {
      if answering {
        logger.info("Helper is answering again", metadata: ["process": .string(process.rawValue)])
      } else {
        logger.warning(
          "Helper did not answer its liveness probe; refusing its requests until it does",
          metadata: [
            "process": .string(process.rawValue),
            "timeoutS": .stringConvertible(Int(liveness.timeout.seconds)),
          ])
      }
    }
  }
}

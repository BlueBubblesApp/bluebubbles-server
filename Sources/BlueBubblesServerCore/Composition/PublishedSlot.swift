//  PublishedSlot
//  Something a service hands to the container while it runs, and takes back when it stops.
//
//  A service that constructs a runtime publishes it under its `RuntimeKey` so handlers, the
//  app and `interfaces()` can reach it. The publication is half of a pair, and the other half
//  is the easy one to leave out: a runtime left published after its service stops is still
//  reached through the interfaces, as though the service were running. A slot is built from
//  the key and the publisher together, so a service holding one has said how it will take the
//  value back, and its `stop()` calls `withdraw()`.

/// One value a service publishes for as long as it runs.
///
/// Remembers whether it published, so `withdraw()` takes back only what this slot handed over:
/// a stop that follows a start which never got as far as publishing withdraws nothing.
actor PublishedSlot<Value: Sendable> {

  private let key: RuntimeKey<Value>
  private let publisher: any RuntimePublishing
  /// What this slot has handed over and not yet taken back.
  private(set) var value: Value?

  init(_ key: RuntimeKey<Value>, in publisher: any RuntimePublishing) {
    self.key = key
    self.publisher = publisher
  }

  /// Hands `value` to the container, replacing whatever it held.
  func publish(_ value: Value) async {
    self.value = value
    await publisher.publish(value, at: key)
  }

  /// Takes back what `publish` handed over, or does nothing if it handed over nothing.
  func withdraw() async {
    guard value != nil else { return }
    value = nil
    await publisher.withdraw(key)
  }
}

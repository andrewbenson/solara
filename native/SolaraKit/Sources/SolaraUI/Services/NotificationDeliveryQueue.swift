@MainActor
public final class NotificationDeliveryQueue<Event> {
  private var pending: [Event] = []
  private var draining = false
  private let consume: (Event, @escaping () -> Void) -> Void

  public init(consume: @escaping (Event, @escaping () -> Void) -> Void) {
    self.consume = consume
  }

  public func enqueue(_ event: Event) {
    pending.append(event)
    guard !draining else { return }
    schedule()
  }

  private func schedule() {
    draining = true
    Task { self.deliver() }
  }

  private func deliver() {
    guard !pending.isEmpty else {
      draining = false
      return
    }
    consume(pending.removeFirst()) { self.schedule() }
  }
}

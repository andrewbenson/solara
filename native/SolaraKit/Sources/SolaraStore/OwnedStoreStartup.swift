@MainActor
public final class OwnedStoreStartup {
  public typealias IsCurrent = @MainActor () -> Bool
  public typealias Start = @MainActor (Store, @escaping IsCurrent) -> (@MainActor () -> Void)

  private var listener: Int?
  private weak var store: Store?
  private var cancel: (@MainActor () -> Void)?
  private var generation = 0

  public init() {}

  public func install(_ start: @escaping Start) {
    guard listener == nil else { return }
    listener = NativeStoreHandle.subscribeLifecycle(deliverInitial: false) { [weak self] in self?.bind(start) }
    bind(start)
  }

  public func stop() {
    if let listener { NativeStoreHandle.unsubscribeLifecycle(listener) }
    listener = nil
    _ = retire()
  }

  private static var ownedStore: Store? {
    guard NativeStoreHandle.opened, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return nil }
    return NativeStoreHandle.store
  }

  private func retire() -> Int {
    generation += 1
    let ticket = generation
    store = nil
    let cleanup = cancel
    cancel = nil
    cleanup?()
    return ticket
  }

  private func bind(_ start: Start) {
    let next = Self.ownedStore
    guard next !== store || (next == nil && cancel != nil) else { return }
    let ticket = retire()
    guard let next, listener != nil, ticket == generation, Self.ownedStore === next else { return }
    store = next
    let isCurrent: IsCurrent = { [weak self, weak next] in
      guard let self, let next else { return false }
      return self.generation == ticket && Self.ownedStore === next
    }
    let cleanup = start(next, isCurrent)
    if isCurrent() { cancel = cleanup }
    else { cleanup() }
  }
}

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
    listener = NativeStoreHandle.subscribeLifecycle { [weak self] in self?.bind(start) }
  }

  public func stop() {
    if let listener { NativeStoreHandle.unsubscribeLifecycle(listener) }
    listener = nil
    retire()
  }

  private static var ownedStore: Store? {
    guard NativeStoreHandle.opened, NativeStoreHandle.ownsWorkspace, !NativeStoreHandle.frozen else { return nil }
    return NativeStoreHandle.store
  }

  private func retire() {
    generation += 1
    store = nil
    let cleanup = cancel
    cancel = nil
    cleanup?()
  }

  private func bind(_ start: Start) {
    let next = Self.ownedStore
    guard next !== store else { return }
    retire()
    guard let next else { return }
    store = next
    let ticket = generation
    let isCurrent: IsCurrent = { [weak self, weak next] in
      guard let self, let next else { return false }
      return self.generation == ticket && Self.ownedStore === next
    }
    let cleanup = start(next, isCurrent)
    if isCurrent() { cancel = cleanup }
    else { cleanup() }
  }
}

import SolaraModel
import SolaraStore

@MainActor
public final class OmniboxWorkspaceFeed {
  private let sources: NewTabSources
  private let ownsWorkspace: () -> Bool
  private let resolve: () -> Store?
  private let bookmarked: (String?, String) -> Bool
  private let commandShortcuts: () -> CommandShortcutSnapshot
  private let currentOwnershipGeneration: () -> Int
  private var ownershipGeneration: Int
  private var store: Store?
  private var listener: Int?
  private(set) var generation = 0
  private var projection: OmniboxWorkspaceSources?
  private var revision = -1
  private var started = false
  private var lifecycleListener: Int?
  var didSubscribe: ((Store) -> Void)?

  public init(sources: NewTabSources, ownsWorkspace: @escaping () -> Bool,
    ownershipGeneration: @escaping () -> Int = { NativeStoreHandle.ownershipGeneration },
    resolve: @escaping () -> Store?,
    bookmarked: @escaping (String?, String) -> Bool = { _, _ in false },
    commandShortcuts: @escaping () -> CommandShortcutSnapshot = { CommandShortcutSnapshot(resolvedHints: [:]) }) {
    self.sources = sources
    self.ownsWorkspace = ownsWorkspace
    currentOwnershipGeneration = ownershipGeneration
    self.ownershipGeneration = ownershipGeneration()
    self.resolve = resolve
    self.bookmarked = bookmarked
    self.commandShortcuts = commandShortcuts
  }

  public func start() {
    guard !started else { return }
    started = true
    let listener = NativeStoreHandle.subscribeLifecycle { [weak self] in
      guard let self, self.started else { return }
      self.reconcile()
    }
    if started {
      lifecycleListener = listener
    } else {
      NativeStoreHandle.unsubscribeLifecycle(listener)
    }
  }

  public func stop() {
    started = false
    if let lifecycleListener { NativeStoreHandle.unsubscribeLifecycle(lifecycleListener) }
    lifecycleListener = nil
    detach()
  }

  public func reconcile() {
    let nextOwnershipGeneration = currentOwnershipGeneration()
    if ownershipGeneration != nextOwnershipGeneration {
      ownershipGeneration = nextOwnershipGeneration
      if store != nil { detach() }
    }
    guard ownsWorkspace(), let resolved = resolve() else {
      if store != nil { detach() }
      return
    }
    guard store !== resolved else { return }
    if store != nil { detach() }
    generation += 1
    let ticket = generation
    store = resolved
    revision = -1
    listener = resolved.subscribe { [weak self] commit in
      Task { @MainActor [weak self] in
        self?.receive(state: commit.state, revision: commit.rev, generation: ticket, changes: commit.changes)
      }
    }
    didSubscribe?(resolved)
    let snapshot = resolved.snapshot
    receive(state: snapshot.state, revision: snapshot.rev, generation: ticket)
  }

  func receive(state: BrowserState, revision nextRevision: Int, generation ticket: Int, changes: ChangeSet? = nil) {
    guard ticket == generation, let store else { return }
    guard ownershipGeneration == currentOwnershipGeneration(), ownsWorkspace(), resolve() === store else {
      reconcile()
      return
    }
    guard nextRevision > revision else { return }
    let skippedRevisions = nextRevision > revision + 1
    revision = nextRevision
    let next = OmniboxWorkspaceSources(state)
    if projection != next {
      projection = next
      sources.applyWorkspace(next)
    }
    if skippedRevisions || changes.map(Self.affectsCommandRows) != false {
      publishCommandRows(state)
    }
  }

  public func refreshCommandRows() {
    guard let store, ownsWorkspace(), ownershipGeneration == currentOwnershipGeneration(), resolve() === store else { return }
    publishCommandRows(store.state)
  }

  private func publishCommandRows(_ state: BrowserState) {
    let shortcuts = commandShortcuts()
    sources.removeCommandRows(except: Set(state.windows.keys))
    for window in state.windows.values {
      let url = state.activeTabId(window.id).flatMap { state.tabs[$0]?.url }
      sources.setActions(OmniboxCommandSources.actions(state: state, windowId: window.id,
        bookmarked: bookmarked(url, window.id), shortcuts: shortcuts), windowId: window.id)
    }
  }

  private static func affectsCommandRows(_ changes: ChangeSet) -> Bool {
    !changes.windows.isEmpty || !changes.tabs.isEmpty || !changes.profiles.isEmpty
      || !changes.groups.isEmpty || !changes.splits.isEmpty || !changes.parkedPins.isEmpty
      || changes.lists.contains("profileOrder") || !changes.settingsChanged.isEmpty || !changes.settingsRemoved.isEmpty
  }

  private func detach() {
    generation += 1
    if let listener { store?.unsubscribe(listener) }
    listener = nil
    store = nil
    revision = -1
    projection = nil
    sources.resetWorkspace()
  }
}

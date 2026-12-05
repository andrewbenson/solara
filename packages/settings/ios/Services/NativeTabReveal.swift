import AppKit
import SolaraCore
import SolaraShell
import SolaraStore
import SolaraUI
import Synchronization

@MainActor
enum NativeTabReveal {
  private static var lifecycle: Int?
  private static weak var store: Store?
  private static var observer: Int?

  static func install() {
    guard lifecycle == nil else { return }
    lifecycle = NativeStoreHandle.subscribeLifecycle { bind() }
  }

  private static func bind() {
    let next = NativeStoreHandle.ownsWorkspace ? NativeStoreHandle.store : nil
    guard next !== store else { return }
    if let observer { store?.unsubscribe(observer) }
    observer = nil
    store = next
    guard let next, let issuer = PageIssuer.shared, issuer.store === next else { return }
    let generation = NativeStoreHandle.ownershipGeneration
    observer = next.sequence {
      let previous = Mutex(next.state)
      let revision = next.rev
      return next.subscribe { [weak next] commit in
        guard commit.rev > revision else { return }
        let before = previous.withLock { state in
          defer { state = commit.state }
          return state
        }
        let windows = commit.changes.windows.upserted.filter { before.activeTabId($0) != commit.state.activeTabId($0) }
        guard let next, !windows.isEmpty else { return }
        let stamps = windows.reduce(into: [String: (focus: Int, selection: Int, foregroundSelection: Int)]()) {
          $0[$1] = next.workspaceActivationStamp($1)
        }
        let documents = windows.reduce(into: [String: PageIssuer.DocumentStamp]()) { documents, window in
          for tabId in [before.activeTabId(window), commit.state.activeTabId(window)].compactMap({ $0 }) {
            documents[tabId] = issuer.documentStamp(tabId: tabId)
          }
        }
        let placements = windows.reduce(into: [String: Int]()) { placements, window in
          for tabId in [before.activeTabId(window), commit.state.activeTabId(window)].compactMap({ $0 }) {
            placements[tabId] = next.pagePlacementRevision(tabId)
          }
        }
        let apply: @MainActor @Sendable () -> Void = { [weak next] in
          guard let next, next === store, generation == NativeStoreHandle.ownershipGeneration,
            !NativeStoreHandle.frozen else { return }
          let current = next.state
          for id in windows {
            let selected = current.activeTabId(id)
            guard let stamp = stamps[id], next.workspaceActivationStamp(id) == stamp,
              !next.memory.closingWindows.contains(id), current.windows[id]?.keptOnClose != true,
              let window = WindowHost.contentView(id)?.window, PageIssuer.shared === issuer,
              let source = before.activeTabId(id), selected == commit.state.activeTabId(id),
              current.windows[id]?.profileId == commit.state.windows[id]?.profileId,
              current.peeks[id] == commit.state.peeks[id],
              selected.map({ current.tabs[$0] == commit.state.tabs[$0] }) != false else { continue }
            next.sequence {
              guard let outgoing = page(source, in: window, issuer: issuer), let sourceDocument = documents[source],
                issuer.documentStamp(tabId: source) == sourceDocument, next.pagePlacementRevision(source) == placements[source] else { return }
              let sourceSlot = outgoing.superview
              let epoch = WindowHost.workspaceActivationEpoch
              let staysCurrent: (Bool) -> Bool = { [weak next, weak window, weak outgoing, weak sourceSlot] needsSourceSlot in
                guard let next, let window, let outgoing, let sourceSlot, next === store, PageIssuer.shared === issuer,
                  !NativeStoreHandle.frozen, generation == NativeStoreHandle.ownershipGeneration,
                  !next.memory.closingWindows.contains(id),
                  WindowHost.workspaceActivationEpoch == epoch, WindowHost.contentView(id)?.window === window,
                  next.workspaceActivationStamp(id) == stamp, next.state.activeTabId(id) == selected,
                  next.state.windows[id]?.profileId == current.windows[id]?.profileId,
                  next.state.peeks[id] == current.peeks[id], !needsSourceSlot || outgoing.superview === sourceSlot,
                  issuer.documentStamp(tabId: source) == sourceDocument, next.pagePlacementRevision(source) == placements[source] else { return false }
                return true
              }
              switch TabReveal.transition(windowId: id, before: before, after: current, sharing: NativeDisplayCapture.hasTabShare,
                runtime: { issuer.runtimeState(tabId: $0) }, scrolledDown: AutoHideHost.scrolledDown) {
              case .drop: outgoing.dropWindowReveals()
              case .tab(let tab):
                guard let incoming = page(tab, in: window, issuer: issuer), let document = documents[tab],
                  issuer.documentStamp(tabId: tab) == document, next.pagePlacementRevision(tab) == placements[tab] else { outgoing.dropWindowReveals(); return }
                let slot = incoming.superview
                incoming.reveal(from: outgoing, inlinePage: issuer.binding(tabId: tab)?.host == .reactNative, whileCurrent: { [weak incoming, weak slot] in
                  staysCurrent(true) && slot != nil && incoming?.superview === slot &&
                    issuer.documentStamp(tabId: tab) == document && next.pagePlacementRevision(tab) == placements[tab]
                })
              case .offered(let offer, _):
                guard let selected, let placement = placements[selected] else { return }
                let pooled = issuer.binding(tabId: source)?.host == .pooled
                outgoing.revealOffer(offer, target: selected, whileCurrent: {
                  staysCurrent(!pooled) && next.state.tabs[selected]?.adoptId == offer &&
                    next.matchesOfferedPagePlacement(selected, revision: placement)
                })
              case nil: break
              }
            }
          }
        }
        if Thread.isMainThread { MainActor.assumeIsolated { apply() } }
        else { DispatchQueue.main.async(execute: apply) }
      }
    }
  }

  private static func page(_ tabId: String, in window: NSWindow, issuer: PageIssuer) -> SolaraCoreWebView? {
    guard let binding = issuer.binding(tabId: tabId), issuer.isCurrent(binding),
      let view = NativeOmniboxExtensionActions.page(in: binding.host == .pooled
        ? TabPoolHost.shared.pageView(tabId) : binding.owner as? NSView),
      view.window === window, view.transferKey == tabId,
      let physical = issuer.nativePage(binding) as? NSView, physical.isDescendant(of: view) else { return nil }
    return view
  }

}

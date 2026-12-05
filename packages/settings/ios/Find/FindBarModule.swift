import AppKit
import ExpoModulesCore
import SolaraCore
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraUI

public class FindBarModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraFindBar")

    #if DEBUG
    AsyncFunction("devFindBar") { (windowId: String, tabId: String) -> String? in
      MainActor.assumeIsolated {
        guard SolaraCoreTestHooksAllowed(), let root = WindowHost.contentView(windowId),
          let state = NativeFindBarView.inspect(root, tabId: tabId),
          let data = try? JSONSerialization.data(withJSONObject: state) else { return nil }
        return String(decoding: data, as: UTF8.self)
      }
    }.runOnQueue(.main)
    #endif

    View(NativeFindBarView.self) {
      Prop("windowId") { (view: NativeFindBarView, id: String) in MainActor.assumeIsolated { view.windowId = id } }
      Prop("tabId") { (view: NativeFindBarView, id: String) in MainActor.assumeIsolated { view.tabId = id } }
      Prop("state") { (view: NativeFindBarView, v: String) in MainActor.assumeIsolated { view.setState(v) } }
    }
  }
}

final class NativeFindBarView: ExpoView {
  let bar = FindBarView(frame: .zero)
  var windowId = "" { didSet { if windowId != oldValue { surface = UUID() } } }
  var tabId = "" { didSet { if tabId != oldValue { surface = UUID() } } }
  private let initialFocusRequest = Int(Date().timeIntervalSince1970 * 1000)
  private var json = ""
  private var replacement = ""
  private var note: String?
  private var noteError = false
  private var noteTask: Task<Void, Never>?
  private var surface = UUID()

  override var isFlipped: Bool { true }

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    bar.autoresizingMask = [.width, .height]
    bar.frame = bounds
    bar.onEvent = { [weak self] event in self?.handle(event) }
    bar.allowsFocus = { [weak self] request in
      self?.context() != nil && NativeWorkspaceCommands.findFocusAllowed(request)
    }
    addSubview(bar)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    surface = UUID()
  }

  func setState(_ next: String) {
    guard next != json, var state = FindBarState.decode(next) else { return }
    json = next
    if state.focusRequest == 0 { state.focusRequest = initialFocusRequest }
    state.note = note
    state.noteError = noteError
    bar.update(state)
  }

  private func context() -> (Store, JSONObject)? {
    guard let window, WindowHost.window(id: windowId) === window, !isHiddenOrHasHiddenAncestor,
      let store = WorkspaceWrites.store, !store.memory.closingWindows.contains(windowId) else { return nil }
    let state = store.state
    let panes = Splits.visiblePaneIds(state, windowId: windowId)
    guard let find = PageMountProjection.openFind(state, windowId: windowId, tabId: tabId, paneTabIds: panes) else { return nil }
    return (store, find.json)
  }

  private func handle(_ event: FindBarEvent) {
    guard let (store, find) = context() else { return }
    let query = find["query"]?.string ?? ""
    switch event {
    case .query(let text):
      var patch: JSONObject = ["query": .string(text)]
      if text.isEmpty {
        patch["count"] = .null
        patch["active"] = 0
      }
      if write(patch, store: store) { issue(.find(text, true, false), store: store) }
    case .step(let backwards):
      if query.isEmpty { _ = write(["count": .null, "active": 0], store: store) }
      issue(.find(query, !backwards, true), store: store)
    case .close:
      guard write(["open": false, "count": .null, "active": 0], store: store) else { return }
      surface = UUID()
      issue(.stopFinding(false), store: store)
      NativeWorkspaceCommands.restoreContentFocus(windowId: windowId, store: store, tabId: tabId)
    case .replacement(let text):
      replacement = text
    case .replace(let all):
      replace(query, all: all, store: store)
    case .focused:
      if let request = bar.state?.focusRequest, find["focusRequest"]?.int == request {
        NativeWorkspaceCommands.findDidFocus(self, request: request)
      }
      if !query.isEmpty { issue(.find(query, true, false), store: store) }
    }
  }

  private func write(_ patch: JSONObject, store: Store) -> Bool {
    (try? store.dispatch(Command("setFind", [.string(tabId), .object(patch)]), origin: .native)) != nil
  }

  private func issue(_ command: PageCommand, store: Store) {
    guard let issuer = PageIssuer.shared, issuer.store === store else { return }
    store.sequence {
      guard let binding = issuer.binding(tabId: tabId), issuer.ensurePageEstablished(binding) else { return }
      issuer.issueInScope(tabId: tabId, identity: binding.identity, command: command) { _ in }
    }
  }

  private func replace(_ query: String, all: Bool, store: Store) {
    guard !query.isEmpty, let issuer = PageIssuer.shared, issuer.store === store else { return }
    let tab = tabId
    let receipt = surface
    let ownership = NativeStoreHandle.ownershipGeneration
    store.sequence {
      guard let binding = issuer.binding(tabId: tab), issuer.ensurePageEstablished(binding),
        let document = issuer.commandReceipt(tabId: tab) else { return }
      let script = FindEditingScript.replace(query: query, replacement: replacement, all: all)
      issuer.issueInScope(tabId: tab, identity: binding.identity, command: .evaluate(script)) { [weak self, weak issuer] result in
        guard let self, self.surface == receipt, self.tabId == tab, let issuer, PageIssuer.shared === issuer,
          NativeStoreHandle.ownershipGeneration == ownership, issuer.commandReceipt(tabId: tab) == document,
          let (current, find) = self.context(), issuer.store === current, find["query"]?.string == query else { return }
        guard case .success(let value) = result, let count = FindEditingScript.replacementCount(value) else {
          self.showNote("Not in a text field", error: true)
          return
        }
        if all || count == 0 { self.showNote(count == 0 ? "No matches" : "\(count) replaced", error: count == 0) }
        self.issue(.find(query, true, false), store: current)
      }
    }
  }

  #if DEBUG
  static func inspect(_ root: NSView, tabId: String) -> [String: Any]? {
    if let view = root as? NativeFindBarView, view.tabId == tabId, !view.isHiddenOrHasHiddenAncestor, let state = view.bar.state {
      return ["query": state.query, "count": state.count.map { $0 as Any } ?? NSNull(), "active": state.active,
        "dark": state.dark, "note": state.note.map { $0 as Any } ?? NSNull(), "noteError": state.noteError]
    }
    return root.subviews.lazy.compactMap { inspect($0, tabId: tabId) }.first
  }
  #endif

  private func showNote(_ text: String?, error: Bool) {
    noteTask?.cancel()
    note = text
    noteError = error
    if var state = bar.state {
      state.note = text
      state.noteError = error
      bar.update(state)
    }
    guard text != nil else { return }
    noteTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(2.2)) } catch { return }
      self?.showNote(nil, error: false)
    }
  }
}

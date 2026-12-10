import AppKit
import SolaraModel
import SolaraShell
import SolaraStore
import SolaraSyncAdapter
import SolaraUI
import SwiftUI

@MainActor
enum NativeSyncedWindows {
  private static let popover = NSPopover()

  static func show(_ window: String, store: Store) {
    guard let row = store.state.windows[window], let anchor = NativeWindowShell.host(window)?.shell,
      anchor.window != nil else { return }
    let profile = row.profileId
    let names = Dictionary((SyncModule.presentation?.list("devices") ?? []).compactMap(SyncAdapter.device).map { ($0.id, $0.name) },
      uniquingKeysWith: { first, _ in first })
    let list = store.state.primaryTabs[profile]
    let offers = store.state.windowOffers(profile, now: Date().timeIntervalSince1970 * 1000).filter { $0.origin != list?.objectDevice }
    popover.behavior = .transient
    popover.contentViewController = NSHostingController(rootView: SyncedWindowList(offers: offers, names: names, profile: profile) {
      [weak store] command, id, tab, asWindow in
      guard let store, store.state.windows[window]?.profileId == profile else { return }
      let before = store.state
      _ = try? store.dispatch(Command(command, [.string(window), JSONValue(id), .bool(asWindow), JSONValue(tab)]), origin: .native)
      NativeWorkspaceCommands.materializeChanges(before: before, after: store.state)
      FrameUpdates.flush()
      popover.performClose(nil)
    })
    let rect = NSRect(x: min(anchor.bounds.width - 20, 244), y: anchor.bounds.height - 32, width: 1, height: 1)
    popover.show(relativeTo: rect, of: anchor, preferredEdge: .maxX)
  }

  static func rename(_ window: String, store: Store) {
    guard let host = NativeWindowShell.host(window)?.shell.window,
      store.state.windowObject(window) != nil else { return }
    let alert = NSAlert()
    alert.messageText = "Rename Synced Window"
    let name = NSTextField.solaraPromptField(value: store.state.syncedWindowTitle(window) ?? "")
    name.frame.size = NSSize(width: 252, height: 24)
    alert.accessoryView = name
    alert.addButton(withTitle: "Rename")
    alert.addButton(withTitle: "Cancel")
    alert.beginSheetModal(for: host) { response in
      guard response == .alertFirstButtonReturn else { return }
      _ = try? store.dispatch(Command("renameSyncedWindow", [.string(window), .string(name.stringValue)]), origin: .native)
      FrameUpdates.flush()
    }
  }

  static func closeAlert(_ window: String, store: Store, workCount: Int) -> NSAlert? {
    guard store.state.windows[window] != nil, let name = store.state.syncedWindowTitle(window) else { return nil }
    let alert = NSAlert()
    alert.messageText = "Close “\(name)” on your other Macs too?"
    let work = workCount == 0 ? "" : "\n\n\(workCount) \(workCount == 1 ? "tab may have" : "tabs may have") unsaved changes."
    alert.informativeText = "This window is synced. Close Everywhere also closes it on your other Macs and removes it from Synced Windows. " +
      "Reopen Closed Window brings it back on each Mac as a window that isn’t synced." + work
    alert.addButton(withTitle: "Close on This Mac")
    alert.addButton(withTitle: "Close Everywhere")
    alert.addButton(withTitle: "Cancel")
    alert.showsSuppressionButton = true
    alert.suppressionButton?.title = "Don’t ask again"
    return alert
  }

  #if DEBUG
  static func closeAlertSnapshot(store: Store, directory: URL) -> Bool {
    guard let window = store.state.windowOrder.first(where: { WorkspaceClosePolicy.syncedWindowClose(windowId: $0, state: store.state) != nil })
    else { return false }
    return [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)].allSatisfy { name, appearanceName in
      guard let alert = closeAlert(window, store: store, workCount: 0), let view = alert.window.contentView,
        let appearance = NSAppearance(named: appearanceName) else { return false }
      alert.window.appearance = appearance
      alert.layout()
      view.layoutSubtreeIfNeeded()
      let bounds = view.bounds
      guard let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
      view.cacheDisplay(in: bounds, to: bitmap)
      let size = NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
      guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: bitmap.pixelsWide, pixelsHigh: bitmap.pixelsHigh,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: canvas) else { return false }
      var background = NSColor.windowBackgroundColor.cgColor
      appearance.performAsCurrentDrawingAppearance { background = NSColor.windowBackgroundColor.cgColor }
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = context
      context.cgContext.setFillColor(background)
      context.cgContext.fill(size)
      bitmap.draw(in: size, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
      NSGraphicsContext.restoreGraphicsState()
      guard let data = canvas.representation(using: .png, properties: [:]) else { return false }
      return (try? data.write(to: directory.appendingPathComponent("close-everywhere-\(name).png"), options: .atomic)) != nil
    }
  }

  static func snapshot(store: Store, directory: URL) -> Bool {
    let profile = Settings.defaultProfileID
    let offers = store.state.windowOffers(profile)
    guard let first = offers.first else { return false }
    let names = Dictionary((SyncModule.presentation?.list("devices") ?? []).compactMap(SyncAdapter.device).map { ($0.id, $0.name) },
      uniquingKeysWith: { first, _ in first })
    let list = SyncedWindowList(offers: offers, names: names, profile: profile, action: { _, _, _, _ in })
    return render(list, to: directory.appendingPathComponent("window-offers.png"))
      && render(SyncedWindowHoverCard(offer: first), to: directory.appendingPathComponent("window-offer-hover.png"))
  }

  private static func render<V: View>(_ view: V, to file: URL) -> Bool {
    let hosting = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark))
    let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.appearance = NSAppearance(named: .darkAqua)
    panel.contentView = hosting
    panel.setContentSize(hosting.fittingSize)
    hosting.layoutSubtreeIfNeeded()
    let bounds = hosting.bounds
    guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: bounds) else { return false }
    hosting.cacheDisplay(in: bounds, to: bitmap)
    guard let data = bitmap.representation(using: .png, properties: [:]) else { return false }
    return (try? data.write(to: file, options: .atomic)) != nil
  }
  #endif
}

private struct SyncedWindowList: View {
  let offers: [WindowObjectRecords.Offer]
  let names: [String: String]
  let profile: String
  let action: (String, String?, String?, Bool) -> Void
  @State private var search = ""
  @State private var expanded: Set<String> = []
  @State private var hovered: String?

  private var matches: [WindowObjectRecords.Offer] {
    guard !search.isEmpty else { return offers }
    return offers.filter { offer in
      offer.name.localizedCaseInsensitiveContains(search) || offer.tabs.contains {
        $0.customTitle?.localizedCaseInsensitiveContains(search) == true || $0.title.localizedCaseInsensitiveContains(search)
          || $0.url.localizedCaseInsensitiveContains(search)
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("Synced Windows", systemImage: "macwindow.on.rectangle").font(.headline)
        Spacer()
        Menu {
          Button("Open All as Tab Groups") { action("openSyncedWindow", nil, nil, false) }
          Button("Open All as Windows") { action("openSyncedWindow", nil, nil, true) }
        } label: {
          Text("Open All")
        } primaryAction: {
          action("openSyncedWindow", nil, nil, false)
        }
        .fixedSize()
        .disabled(offers.isEmpty)
      }
      TextField("Search windows, tabs, or URLs", text: $search)
        .textContentType(.solaraPlainText)
        .textFieldStyle(.roundedBorder)
      if matches.isEmpty {
        Text(search.isEmpty ? "No synced windows" : "No matching windows").foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 60)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(matches) { offer in
              row(offer)
            }
          }
        }
        .frame(height: min(390, CGFloat(matches.reduce(0) { height, offer in
          height + 76 + (expanded.contains(offer.id) ? offer.tabs.count * 22 : 0)
        })))
      }
    }
    .padding(14)
    .frame(width: 390)
  }

  private func row(_ offer: WindowObjectRecords.Offer) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .top, spacing: 9) {
        Button {
          if !expanded.insert(offer.id).inserted { expanded.remove(offer.id) }
        } label: {
          Image(systemName: expanded.contains(offer.id) ? "chevron.down" : "chevron.right")
            .font(.system(size: 9, weight: .semibold)).frame(width: 15, height: 22)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded.contains(offer.id) ? "Hide tabs" : "Show tabs")
        VStack(alignment: .leading, spacing: 4) {
          Button(offer.name) { action("openSyncedWindow", offer.id, nil, false) }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
          HStack(spacing: 4) {
            ForEach(Array(offer.tabs.prefix(6)), id: \.id) { entry in
              SyncedWindowFavicon(url: entry.url, profile: profile)
            }
            if offer.tabs.count > 6 {
              Text("+\(offer.tabs.count - 6)").monospacedDigit().foregroundStyle(.secondary)
            }
          }
          .font(.caption)
          let date = Date(timeIntervalSince1970: offer.lastUsed / 1000)
          let count = offer.tabs.count
          HStack(spacing: 4) {
            if let device = names[offer.origin] { Text("From \(device) ›") }
            Text("\(count) \(count == 1 ? "tab" : "tabs")")
            if offer.lastUsed > 0 {
              Text("·")
              Text(date, style: .relative)
            }
          }
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        }
        Spacer(minLength: 4)
        Menu {
          Button("Open as Tab Group") { action("openSyncedWindow", offer.id, nil, false) }
          Button("Open as Window") { action("openSyncedWindow", offer.id, nil, true) }
          Button("Move into Primary") { action("foldSyncedWindow", offer.id, nil, false) }
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Window actions")
      }
      .contentShape(Rectangle())
      .onHover { inside in
        if inside && !expanded.contains(offer.id) { hovered = offer.id }
        else if hovered == offer.id { hovered = nil }
      }
      .popover(isPresented: Binding(get: { hovered == offer.id }, set: { if !$0 && hovered == offer.id { hovered = nil } }), arrowEdge: .trailing) {
        SyncedWindowHoverCard(offer: offer)
      }
      if expanded.contains(offer.id) {
        ForEach(offer.tabs, id: \.id) { tab in
          Button {
            action("openSyncedWindow", offer.id, tab.id, false)
          } label: {
            HStack {
              SyncedWindowFavicon(url: tab.url, profile: profile)
              Text(tab.customTitle ?? (tab.title.isEmpty ? tab.url : tab.title)).lineLimit(1)
            }
          }
          .buttonStyle(.plain)
          .padding(.leading, 24)
        }
      }
    }
    .padding(8)
    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
  }
}

private struct SyncedWindowFavicon: View {
  let url: String
  let profile: String
  @Environment(\.colorScheme) private var scheme
  @State private var image: NSImage?

  var body: some View {
    Group {
      if let image {
        Image(nsImage: image).resizable().scaledToFit()
      } else {
        Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(.secondary)
      }
    }
    .frame(width: 15, height: 15)
    .accessibilityHidden(true)
    .task(id: url) { image = await NativeHistoryCatalog.favicon(page: url, profileId: profile, dark: scheme == .dark) }
  }
}

private struct SyncedWindowHoverCard: View {
  let offer: WindowObjectRecords.Offer

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(offer.name).font(.headline).lineLimit(1)
      ForEach(Array(offer.tabs.prefix(15).enumerated()), id: \.element.id) { index, tab in
        let group = tab.groups.compactMap { $0["n"]?.string }.joined(separator: " › ")
        let previous = index == 0 ? "" : offer.tabs[index - 1].groups.compactMap { $0["n"]?.string }.joined(separator: " › ")
        if !group.isEmpty && group != previous {
          Text(group).font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
        }
        HStack(spacing: 7) {
          Image(systemName: tab.id == offer.active ? "circle.fill" : "circle")
            .font(.system(size: 6)).foregroundStyle(tab.id == offer.active ? Color.accentColor : Color.secondary)
            .accessibilityLabel(tab.id == offer.active ? "Active tab" : "Tab")
          Text(tab.customTitle ?? (tab.title.isEmpty ? tab.url : tab.title)).lineLimit(1)
        }
        .padding(.leading, group.isEmpty ? 0 : 8)
      }
      if offer.tabs.count > 15 {
        Text("and \(offer.tabs.count - 15) more").font(.caption).foregroundStyle(.secondary)
      }
    }
    .padding(14)
    .frame(width: 310, alignment: .leading)
  }
}

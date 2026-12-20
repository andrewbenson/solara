import Foundation
import SolaraModel
import SolaraOmnibox
import SolaraStore

public enum EngineCommand {
  public struct Plan: Equatable, Sendable {
    public let tab: Tab
    public let source: String
    public let engine: String
    public var url: String { tab.url.isEmpty ? tab.navigation?.url ?? "" : tab.url }
    public var replacesPage: Bool { source != engine }
    public var canRemember: Bool { !Ids.isIncognitoProfile(tab.profileId) }
    public func current(tab: Tab?, engine: String) -> Bool {
      guard let tab else { return false }
      return tab.id == self.tab.id && tab.windowId == self.tab.windowId && tab.profileId == self.tab.profileId
        && tab.url == self.tab.url && tab.navigation == self.tab.navigation && tab.adoptId == self.tab.adoptId && engine == source
    }
  }

  public static func differentSite(from previous: String, to next: String) -> Bool {
    guard let next = site(next) else { return false }
    return next != site(previous)
  }

  public static func site(_ address: String) -> String? {
    guard let url = WhatwgURL(address), ["http:", "https:"].contains(url.protocol), !url.hostname.isEmpty else { return nil }
    return url.protocol + "//" + url.host
  }

  public static func plan(tab: Tab, currentEngine: String, destination: String) -> Plan? {
    let url = tab.url.isEmpty ? tab.navigation?.url ?? "" : tab.url
    guard ["chromium", "webkit"].contains(destination), url.range(of: "^(https?|file):", options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
    return Plan(tab: tab, source: currentEngine, engine: destination)
  }

  public static let unsavedWork = unsavedWorkProbe(forSleep: false)
  static let tabSleepWork = unsavedWorkProbe(forSleep: true)

  private static func unsavedWorkProbe(forSleep: Bool) -> String {
    let fields = forSleep ? """
      const ignored = new Set(["hidden", "submit", "button", "reset", "image", "search", "checkbox", "radio", "range", "color"]);
      for (const field of doc.querySelectorAll("input, textarea")) {
        if (field.type === "file" && field.files?.length) return true;
        if (field.disabled || field.readOnly || field.type === "file") continue;
        if (!ignored.has(field.type) && field.value !== field.defaultValue) return true;
      }
      """ : """
      const fields = doc.querySelectorAll('input:not([type=hidden]):not([type=password]):not([type=submit]):not([type=button]), textarea, select');
      for (const field of fields) {
        if (field.type === 'checkbox' || field.type === 'radio') {
          if (field.checked !== field.defaultChecked) return true;
        } else if (field.tagName === 'SELECT') {
          if (Array.from(field.options).some(option => option.selected !== option.defaultSelected)) return true;
        } else if (field.value !== field.defaultValue) {
          return true;
        }
      }
      """
    let editable = forSleep ? " && active.textContent.trim()" : ""
    let check = forSleep ? """
      let visited = 0;
      const frameHasWork = (frame, depth) => {
        if (depth >= 16 || ++visited >= 256) return true;
        let doc;
        try { doc = frame.document; } catch (error) { if (error.name !== "SecurityError") return true; }
        if (doc && (typeof frame.onbeforeunload === "function" || dirty(doc))) return true;
        for (let i = 0; i < frame.frames.length; i++) {
          if (frameHasWork(frame.frames[i], depth + 1)) return true;
        }
        return false;
      };
      const unsaved = frameHasWork(window, 0);
      """ : "const unsaved = dirty(document);"
    return """
    (() => {
      const dirty = doc => {
        \(fields)
        const active = doc.activeElement;
        return !!(active && active.isContentEditable\(editable));
      };
      \(check)
      post("result", JSON.stringify(unsaved));
    })()
    """
  }

  public static let windowCloseWork = """
    const hasBeforeUnload = frame => {
      try {
        if (typeof frame.onbeforeunload === 'function') return true;
        for (let i = 0; i < frame.frames.length; i++) {
          if (hasBeforeUnload(frame.frames[i])) return true;
        }
      } catch {}
      return false;
    };
    if (hasBeforeUnload(window)) post('result', 'true'); else { \(unsavedWork) }
    """
}

public struct EngineOfferThrottle: Sendable {
  private var started: [String: TimeInterval] = [:]

  public init() {}

  public mutating func begin(tabId: String, now: TimeInterval) -> Bool {
    if let last = started[tabId], now - last < 10 { return false }
    started[tabId] = now
    return true
  }

  public mutating func remove(tabId: String) { started[tabId] = nil }
}

public struct PageActionScope: Equatable, Sendable {
  public let identity: PageIdentity
  public let documentRevision: Int
  public let tab: Tab

  public init(identity: PageIdentity, documentRevision: Int, tab: Tab) {
    self.identity = identity
    self.documentRevision = documentRevision
    self.tab = tab
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.identity == rhs.identity && lhs.documentRevision == rhs.documentRevision &&
      lhs.tab.windowId == rhs.tab.windowId && lhs.tab.profileId == rhs.tab.profileId &&
      lhs.tab.createdAt == rhs.tab.createdAt && lhs.tab.url == rhs.tab.url && lhs.tab.navigation == rhs.tab.navigation && lhs.tab.adoptId == rhs.tab.adoptId
  }
}

import Foundation

public struct PanePasswordPrompt: Equatable, Sendable {
  public var origin: String
  public var username: String
  public var usernames: [String]
  public var update: Bool
  public var passwordLength: Int
  public var federation: String
  public var receipt: String
  public var presentation: String

  public init?(_ payload: [String: Any]) {
    guard let state = payload["state"] as? String, state == "save" || state == "update", let origin = payload["origin"] as? String,
      let receipt = payload["receipt"] as? String, !receipt.isEmpty, let presentation = payload["presentation"] as? String, !presentation.isEmpty
    else { return nil }
    self.origin = origin
    self.receipt = receipt
    self.presentation = presentation
    username = payload["username"] as? String ?? ""
    usernames = payload["usernames"] as? [String] ?? []
    update = state == "update"
    passwordLength = (payload["passwordLength"] as? NSNumber)?.intValue ?? 0
    federation = payload["federation"] as? String ?? ""
  }

  public var key: String { presentation }

  public static func closesOffer(_ action: String) -> Bool { ["dismiss", "never", "nope"].contains(action) }
}

public struct PaneAutofillPrompt: Equatable, Sendable {
  public struct Change: Equatable, Sendable {
    public var from: String
    public var to: String
  }

  public var receipt: String
  public var presentation: String
  public var kind: String
  public var origin: String
  public var title: String
  public var message: String
  public var accept: String
  public var decline: String
  public var footer: String
  public var lines: [String]
  public var changes: [Change]
  public var newLabel: String?
  public var oldLabel: String?

  public init?(_ payload: [String: Any]) {
    guard payload["closed"] as? Bool != true, let receipt = payload["receipt"] as? String, !receipt.isEmpty,
      let presentation = payload["presentation"] as? String, !presentation.isEmpty, let kind = payload["kind"] as? String else { return nil }
    self.receipt = receipt
    self.presentation = presentation
    self.kind = kind
    origin = payload["origin"] as? String ?? ""
    title = payload["title"] as? String ?? ""
    message = payload["message"] as? String ?? ""
    accept = payload["accept"] as? String ?? ""
    decline = payload["decline"] as? String ?? ""
    footer = payload["footer"] as? String ?? ""
    lines = payload["lines"] as? [String] ?? []
    changes = (payload["changes"] as? [[String: Any]] ?? []).map { Change(from: $0["from"] as? String ?? "", to: $0["to"] as? String ?? "") }
    newLabel = (payload["newLabel"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    oldLabel = payload["oldLabel"] as? String
  }

  public var key: String { presentation }

  public static func closesOffer(_ action: String) -> Bool { ["dismiss", "decline"].contains(action) }
}

public struct PaneExternalApp: Equatable, Sendable {
  public var id: String
  public var app: String?
  public var origin: String?
  public var icon: String?
  public var title: String
  public var message: String?
  public var remember: String?

  public init?(_ payload: [String: Any]) {
    guard let id = payload["id"] as? String, let title = payload["title"] as? String else { return nil }
    self.id = id
    self.title = title
    app = payload["app"] as? String
    origin = payload["origin"] as? String
    icon = payload["icon"] as? String
    message = payload["message"] as? String
    remember = payload["remember"] as? String
  }

  public var key: String { id }
}

public struct PaneBlockedPopup: Equatable, Sendable {
  public let id: String
  public let url: String
  public let origin: String

  public init?(_ payload: [String: Any]) {
    guard let id = payload["id"] as? String, let url = payload["url"] as? String,
      let origin = payload["origin"] as? String else { return nil }
    self.id = id
    self.url = url
    self.origin = origin
  }

  public var payload: [String: String] { ["id": id, "url": url, "origin": origin] }
}

public struct PanePromptPage: Equatable, Sendable {
  public var crashed = false
  public var unresponsive = false
  public var pageKey: String?
  public var password: PanePasswordPrompt?
  public var chosenUsername: String?
  public var autofill: PaneAutofillPrompt?
  public var externalApp: PaneExternalApp?
  public var alwaysOpen = false
  private var seenExternalApps: Set<String> = []
  public var popups: [PaneBlockedPopup] = []
  public var permissions: [PanePermissionRequest] = []
  public var chooser: PaneDeviceChooser?
  public var chooserSelected: Int?
  var newestChooserId = 0
  public var selection: PaneSelection?

  public init() {}

  public var sadMode: SadTabMode? { crashed ? .crashed : unresponsive ? .unresponsive : nil }

  public var shown: PanePromptPage {
    var page = self
    page.pageKey = nil
    page.seenExternalApps = []
    page.newestChooserId = 0
    return page
  }

  public mutating func take(_ name: String, _ payload: [String: Any]) -> Bool {
    let before = self
    switch name {
    case "onPageCreated", "onPageGone": self = PanePromptPage()
    case "onDocumentCommitted", "onDiscarded", "onWindowClose":
      clearPrompts()
    case "onCrashed":
      clearPrompts()
      crashed = true
      unresponsive = false
    case "onUnresponsive": unresponsive = true
    case "onResponsive": unresponsive = false
    case "onPasswordPrompt":
      if payload["state"] as? String == "retired" {
        guard let receipt = payload["receipt"] as? String, password?.receipt == receipt else { break }
        password = nil
        chosenUsername = nil
      } else {
        let next = PanePasswordPrompt(payload)
        if next?.receipt != password?.receipt { chosenUsername = nil }
        password = next
      }
    case "onAutofillPrompt":
      if let prompt = PaneAutofillPrompt(payload) {
        autofill = prompt
      } else if payload["closed"] as? Bool == true, let receipt = payload["receipt"] as? String, autofill?.receipt == receipt {
        autofill = nil
      }
    case "onPopupBlocked":
      if let popup = PaneBlockedPopup(payload), !popups.contains(where: { $0.id == popup.id }) {
        popups.append(popup)
      }
    case "onExternalApp":
      if payload["closed"] as? Bool == true {
        if let id = payload["id"] as? String {
          seenExternalApps.insert(id)
          if externalApp?.id == id { clearExternalApp() }
        }
      } else if let request = PaneExternalApp(payload), seenExternalApps.insert(request.id).inserted {
        externalApp = request
        alwaysOpen = false
      }
    case "onPageMessage":
      if payload["kind"] as? String == "selection" { selection = PaneSelection(payload["data"]) }
    case "onNavigationChange":
      guard let reported = payload["url"] as? String else { break }
      let blankInitial = payload["initialDocumentAccessed"] as? Bool == true && payload["committedInitial"] as? Bool == true
      let key = Self.pageKey(blankInitial ? "about:blank" : reported)
      if let pageKey, pageKey != key {
        crashed = false
        password = nil
        chosenUsername = nil
        permissions = []
        popups = []
        selection = nil
      }
      pageKey = key
    default: break
    }
    return self != before
  }

  public mutating func clearExternalApp() {
    externalApp = nil
    alwaysOpen = false
  }

  private mutating func clearPrompts() {
    clearExternalApp()
    _ = answerChooser()
    popups = []
    permissions = []
  }

  public static func pageKey(_ url: String) -> String {
    url.firstIndex(of: "#").map { String(url[..<$0]) } ?? url
  }

}

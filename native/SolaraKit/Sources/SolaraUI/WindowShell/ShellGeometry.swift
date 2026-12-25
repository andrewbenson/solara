import CoreGraphics
import SolaraModel
import SolaraStore

public struct SplitDivider: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    case root(index: Int)
    case stack
  }

  public var kind: Kind
  public var rect: CGRect
  public var vertical: Bool
}

public struct SplitGeometry: Equatable, Sendable {
  public var panes: [String: CGRect]
  public var dividers: [SplitDivider]
}

public struct ToolbarGeometry: Equatable, Sendable {
  public var sidebarButton: CGFloat?
  public var back: CGFloat
  public var forward: CGFloat
  public var reload: CGFloat
  public var urlLeft: CGFloat

  public static let none = ToolbarGeometry(sidebarButton: nil, back: 21, forward: 21, reload: 21, urlLeft: 8)

  public static func of(sidebarButton: Bool) -> ToolbarGeometry {
    let c = ShellMetrics.toolbarIconCenters
    if sidebarButton {
      return ToolbarGeometry(sidebarButton: c[0], back: c[1], forward: c[2], reload: c[3], urlLeft: ShellMetrics.breadcrumbX - 8)
    }
    let shift = c[1] - c[0]
    return ToolbarGeometry(sidebarButton: nil, back: c[1] - shift, forward: c[2] - shift, reload: c[3] - shift, urlLeft: ShellMetrics.breadcrumbX - 8 - shift)
  }
}

public enum ShellGeometry {
  static func cut(_ total: CGFloat, _ sizes: [Double], _ gap: CGFloat, fillLast: Bool) -> [(start: CGFloat, size: CGFloat)] {
    let free = max(0, total - gap * CGFloat(sizes.count - 1))
    var at: CGFloat = 0
    return sizes.enumerated().map { index, f in
      let size = fillLast && index == sizes.count - 1 ? max(0, total - at) : DockMotion.jsRound(free * CGFloat(f))
      defer { at += size + gap }
      return (at, size)
    }
  }

  public static func split(_ split: SplitView, width: CGFloat, height: CGFloat, gap: CGFloat = ShellMetrics.paneGap, fillLast: Bool = false) -> SplitGeometry {
    let horizontal = split.orientation == "horizontal"
    let slots = Splits.slotsOf(split)
    let sizes = split.sizes.count == slots.count ? split.sizes : slots.map { _ in 1 / Double(slots.count) }
    var panes: [String: CGRect] = [:]
    var dividers: [SplitDivider] = []
    let main = cut(horizontal ? width : height, sizes, gap, fillLast: fillLast)
    for (i, slot) in slots.enumerated() {
      let (start, size) = main[i]
      let slotRect = horizontal ? CGRect(x: start, y: 0, width: size, height: height) : CGRect(x: 0, y: start, width: width, height: size)
      if slot.count == 1 {
        panes[slot[0]] = slotRect
      } else {
        let inner = cut(horizontal ? slotRect.height : slotRect.width, split.stack?.sizes ?? [0.5, 0.5], gap, fillLast: fillLast)
        for (j, id) in slot.enumerated() where j < inner.count {
          let (s, z) = inner[j]
          panes[id] = horizontal
            ? CGRect(x: slotRect.minX, y: s, width: slotRect.width, height: z)
            : CGRect(x: s, y: slotRect.minY, width: z, height: slotRect.height)
        }
        let d = inner[0]
        dividers.append(
          SplitDivider(
            kind: .stack, rect: horizontal
              ? CGRect(x: slotRect.minX, y: d.size, width: slotRect.width, height: gap)
              : CGRect(x: d.size, y: slotRect.minY, width: gap, height: slotRect.height),
            vertical: !horizontal))
      }
      if i < slots.count - 1 {
        dividers.append(
          SplitDivider(
            kind: .root(index: i),
            rect: horizontal ? CGRect(x: start + size, y: 0, width: gap, height: height) : CGRect(x: 0, y: start + size, width: width, height: gap),
            vertical: horizontal))
      }
    }
    return SplitGeometry(panes: panes, dividers: dividers)
  }

  public static func resize(_ sizes: [Double], _ a: Int, delta: Double, total: Double, gap: Double = Double(ShellMetrics.paneGap)) -> [Double] {
    let free = max(1, total - gap * Double(sizes.count - 1))
    let px = sizes.map { $0 * free }
    let pair = px[a] + px[a + 1]
    let low = min(Double(ShellMetrics.minPane), px[a], px[a + 1])
    let left = min(max(px[a] + delta, low), pair - low)
    var next = px
    next[a] = left
    next[a + 1] = pair - left
    return next.map { $0 / free }
  }
}

public enum SidebarSide: String, Equatable, Sendable {
  case left
  case right

  public init(position: String) { self = position == "right" ? .right : .left }

  public func widthDelta(_ delta: CGFloat) -> CGFloat { self == .right ? -delta : delta }
}

public enum SidebarAttachment {
  public static func origin(anchor: CGRect, size: CGSize, visible: CGRect, side: SidebarSide, gap: CGFloat = 8, preferredY: CGFloat? = nil) -> CGPoint {
    let preferred = side == .right ? anchor.minX - size.width - gap : anchor.maxX + gap
    return CGPoint(
      x: max(visible.minX + 8, min(preferred, visible.maxX - size.width - 8)),
      y: max(visible.minY + 8, min(preferredY ?? (anchor.midY - size.height / 2), visible.maxY - size.height - 8)))
  }
}

public struct DockedLayoutInput: Equatable, Sendable {
  public var size: CGSize
  public var dock: CGFloat
  public var sidebarWidth: CGFloat
  public var topTabs: Bool
  public var fullscreen: Bool
  public var windowFullscreen: Bool
  public var peeking: Bool
  public var peekSlide: CGFloat
  public var addressBarInSidebar: Bool
  public var away: Bool
  public var sidePanel: CGFloat
  public var railProgress: CGFloat?
  public var sidebarSide: SidebarSide

  public init(
    size: CGSize, dock: CGFloat, sidebarWidth: CGFloat = ShellMetrics.sidebarWidth, topTabs: Bool = false, fullscreen: Bool = false,
    peeking: Bool = false, peekSlide: CGFloat = 0, addressBarInSidebar: Bool = false, away: Bool = false, sidePanel: CGFloat = 0, railProgress: CGFloat? = nil, sidebarSide: SidebarSide = .left, windowFullscreen: Bool = false
  ) {
    self.size = size
    self.dock = dock
    self.sidebarWidth = sidebarWidth
    self.topTabs = topTabs
    self.fullscreen = fullscreen
    self.windowFullscreen = windowFullscreen
    self.peeking = peeking
    self.peekSlide = peekSlide
    self.addressBarInSidebar = addressBarInSidebar
    self.away = away
    self.sidePanel = sidePanel
    self.railProgress = railProgress
    self.sidebarSide = sidebarSide
  }

  public static let reserveFullScreenCaptionSpace = false

  public var pageFrameFraction: CGFloat {
    if fullscreen { return 0 }
    return windowFullscreen ? min(1, max(0, dock)) : 1
  }

  var fillLastPane: Bool { !fullscreen && pageFrameFraction < 1 }

  public var chromeNavigationRow: Bool {
    addressBarInSidebar && !topTabs && !fullscreen && (windowFullscreen ? pageFrameFraction < 1 : dock == 0)
  }
  public var chromeCaptionRow: Bool { addressBarInSidebar && !topTabs && !fullscreen && sidebarSide == .right && dock > 0 }
  public var chromeToolbarRow: Bool { !topTabs && !fullscreen && !windowFullscreen && sidebarSide == .left && dock > 0 && railFraction > 0 }
  public var reservesCaption: Bool { !topTabs && !fullscreen && (sidebarSide == .right || dock < 1 || chromeToolbarRow || SidebarRail.contains(width: Double(sidebarWidth))) }

  public var inset: ShellInset {
    if topTabs { return .topTabs }
    var result = ShellInset.sidebar
    if chromeNavigationRow || chromeCaptionRow { result.top += ShellMetrics.toolbarHeight }
    return result
  }

  public func trafficLightsLeadingInset(at x: CGFloat, reveal: CGFloat = 0, reserve: Bool = Self.reserveFullScreenCaptionSpace) -> CGFloat {
    guard reservesCaption else { return 0 }
    let fraction: CGFloat = !windowFullscreen || reserve ? 1 : min(1, max(0, reveal))
    return max(0, ShellMetrics.railToolbarLeadingInset - x) * fraction
  }

  public var railFraction: CGFloat {
    guard !topTabs, !fullscreen, !windowFullscreen else { return 0 }
    return min(1, max(0, railProgress ?? (SidebarRail.contains(width: Double(sidebarWidth)) ? 1 : 0)))
  }

  public var toolbarHeight: CGFloat {
    ShellMetrics.toolbarHeight + (ShellMetrics.railToolbarHeight - ShellMetrics.toolbarHeight) * (addressBarInSidebar ? 0 : railFraction)
  }

  var wholePointFrames: Bool {
    let rail = railFraction
    return fullscreen || ((dock == 0 || dock == 1) && (rail == 0 || rail == 1) && (!peeking || peekSlide == 0 || peekSlide == 1))
  }

  func alignFrame(_ rect: CGRect) -> CGRect {
    guard wholePointFrames else { return rect }
    let left = rect.minX.rounded()
    let top = rect.minY.rounded()
    return CGRect(x: left, y: top, width: max(0, rect.maxX.rounded() - left), height: max(0, rect.maxY.rounded() - top))
  }
}

public struct DockedLayoutFrames: Equatable, Sendable {
  public var card: CGRect
  public var page: CGRect
  public var sidePanel: CGRect?
  public var sidebar: CGRect?
  public var sidebarShift: CGFloat
  public var topStrip: CGRect?
  public var lights: CGPoint?

  public func sidebarCoverage(in bounds: CGRect) -> CGRect? {
    guard let sidebar else { return nil }
    let visible = sidebar.offsetBy(dx: sidebarShift, dy: 0).intersection(bounds)
    return visible.isNull || visible.isEmpty ? nil : visible
  }

  public static func of(_ input: DockedLayoutInput) -> DockedLayoutFrames {
    if input.windowFullscreen, !input.fullscreen { return windowFullscreenFrames(input) }
    if input.sidebarSide == .right, !input.topTabs, !input.fullscreen { return rightFrames(input) }
    return leftFrames(input)
  }

  private static func windowFullscreenFrames(_ input: DockedLayoutInput) -> DockedLayoutFrames {
    let icon = !input.topTabs && SidebarRail.contains(width: Double(input.sidebarWidth))
    var base = input
    base.windowFullscreen = false
    base.railProgress = 0
    if icon { base.sidebarWidth = 56 }
    var result = of(base)
    let fraction = input.pageFrameFraction
    let edge = ShellMetrics.cardTop * fraction
    let column = (input.wholePointFrames ? base.sidebarWidth.rounded() : base.sidebarWidth) * fraction
    let left = !input.topTabs && input.sidebarSide == .left ? column : edge
    let right = !input.topTabs && input.sidebarSide == .right ? column : edge
    let navigation = input.addressBarInSidebar ? ShellMetrics.toolbarHeight : 0
    let top = input.topTabs ? ShellMetrics.topStripHeight * fraction
      : edge + navigation * (icon || input.sidebarSide == .right ? 1 : 1 - fraction)
    let room = max(0, input.sidePanel)
    result.card = input.alignFrame(CGRect(x: left, y: top, width: max(0, input.size.width - left - right - room), height: max(0, input.size.height - top - edge)))
    let pageTop = input.addressBarInSidebar ? 0 : min(ShellMetrics.toolbarHeight, result.card.height)
    result.page = CGRect(x: result.card.minX, y: result.card.minY + pageTop, width: result.card.width, height: max(0, result.card.height - pageTop))
    result.sidePanel = room > 0 ? CGRect(x: result.card.maxX, y: result.card.minY, width: room, height: result.card.height) : nil
    return result
  }

  private static func rightFrames(_ input: DockedLayoutInput) -> DockedLayoutFrames {
    var base = input
    base.sidePanel = 0
    base.sidebarSide = .left
    var result = leftFrames(base, insetOverride: input.inset)
    let reflect = { (rect: CGRect) in CGRect(x: input.size.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) }
    result.card = reflect(result.card)
    result.page = reflect(result.page)
    result.sidebar = result.sidebar.map(reflect)
    result.sidebarShift = -result.sidebarShift
    let available = max(0, result.page.width - ShellMetrics.minPane)
    let room = min(max(0, input.sidePanel), available)
    if room > 0 {
      let edge = min(result.card.maxX, result.page.maxX)
      result.sidePanel = input.alignFrame(CGRect(x: edge - room, y: result.card.minY, width: room, height: result.card.height))
      result.card.size.width = max(0, edge - room - result.card.minX)
      result.page.size.width = max(0, result.page.width - room)
    }
    result.lights = DockMotion.sidebarLightsCenter(input)
    return result
  }

  private static func leftFrames(_ input: DockedLayoutInput, insetOverride: ShellInset? = nil) -> DockedLayoutFrames {
    let size = input.size
    let inset = insetOverride ?? input.inset
    let dock = input.dock
    let rail = input.railFraction
    if input.fullscreen {
      let card = input.alignFrame(CGRect(origin: .zero, size: size))
      let top = min(ShellMetrics.toolbarHeight, card.height)
      let page = CGRect(x: 0, y: top, width: card.width, height: max(0, card.height - top))
      return DockedLayoutFrames(card: card, page: page, sidePanel: nil, sidebar: nil, sidebarShift: 0, topStrip: nil, lights: DockMotion.sidebarLightsCenter(input))
    }
    let width = input.wholePointFrames && rail == 1 ? min(input.sidebarWidth.rounded(), CGFloat(SidebarRail.width)) : input.sidebarWidth
    let top = input.topTabs ? ShellMetrics.cardTop + (inset.top - ShellMetrics.cardTop) * dock : inset.top
    let left = input.topTabs ? inset.left : inset.left + (input.sidebarWidth - inset.left) * dock * (1 - rail)
    let insetCard = CGRect(x: left, y: top, width: max(0, size.width - left - inset.right - max(0, input.sidePanel)), height: max(0, size.height - top - inset.bottom))
    let compactLeft = inset.left + (width - inset.left) * dock
    let compactTop = input.addressBarInSidebar ? inset.top : ShellMetrics.railToolbarTop
    let windowCard = CGRect(x: compactLeft, y: compactTop, width: max(0, size.width - compactLeft - inset.right - max(0, input.sidePanel)), height: max(0, size.height - compactTop - inset.bottom))
    let rawCard = input.topTabs ? insetCard : CGRect(
      x: insetCard.minX + (windowCard.minX - insetCard.minX) * rail,
      y: insetCard.minY + (windowCard.minY - insetCard.minY) * rail,
      width: insetCard.width + (windowCard.width - insetCard.width) * rail,
      height: insetCard.height + (windowCard.height - insetCard.height) * rail)
    let card = input.alignFrame(rawCard)
    let pageTop = input.addressBarInSidebar ? 0 : min(input.toolbarHeight, card.height)
    let visible = min(1, max(0, input.peeking ? input.peekSlide : dock))
    let page = input.alignFrame(CGRect(x: card.minX, y: card.minY + pageTop, width: card.width, height: max(0, card.height - pageTop)))
    let sidePanel = input.sidePanel > 0 ? input.alignFrame(CGRect(x: rawCard.maxX, y: rawCard.minY, width: input.sidePanel, height: rawCard.height)) : nil
    if input.topTabs {
      let strip = input.alignFrame(CGRect(x: 0, y: -inset.top * (1 - dock), width: size.width, height: inset.top))
      return DockedLayoutFrames(card: card, page: page, sidePanel: sidePanel, sidebar: nil, sidebarShift: 0, topStrip: strip, lights: nil)
    }
    let fullSidebar: CGRect
    if input.peeking {
      fullSidebar = CGRect(x: ShellMetrics.peekOrigin.x, y: ShellMetrics.peekOrigin.y, width: width, height: max(0, size.height - ShellMetrics.peekOrigin.y - ShellMetrics.peekBottom))
    } else {
      fullSidebar = CGRect(x: input.away ? -10_000 : 0, y: 0, width: width, height: size.height)
    }
    let railSidebar = CGRect(x: input.away ? -10_000 : 0, y: 0, width: width, height: size.height)
    let sidebar = input.alignFrame(CGRect(
      x: fullSidebar.minX + (railSidebar.minX - fullSidebar.minX) * rail,
      y: fullSidebar.minY + (railSidebar.minY - fullSidebar.minY) * rail,
      width: width, height: fullSidebar.height + (railSidebar.height - fullSidebar.height) * rail))
    let peekIn = input.peeking ? -12 + (width + 12) * input.peekSlide : 0
    let fullShift = -width * (1 - dock) + peekIn
    let railShift = -width * (1 - visible)
    let shift = fullShift + (railShift - fullShift) * rail
    return DockedLayoutFrames(
      card: card, page: page, sidePanel: sidePanel, sidebar: sidebar,
      sidebarShift: input.wholePointFrames ? shift.rounded() : shift,
      topStrip: nil, lights: DockMotion.sidebarLightsCenter(input))
  }
}

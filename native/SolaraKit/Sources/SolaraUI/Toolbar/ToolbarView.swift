import AppKit
import QuartzCore

@MainActor
public final class ToolbarView: NSView {
  static let buttonTop: CGFloat = 21.2 - 15
  static let bandEase = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94)

  public static var commandURLFocusAllowed: (Int, NSView) -> Bool = { _, _ in false }
  public static var commandURLDidFocus: (Int, NSView) -> Void = { _, _ in }

  public var onClick: (ToolbarClick) -> Void = { _ in }
  public var onAnchors: ([String: CGRect]) -> Void = { _ in }
  public var onHiddenOrDetached: () -> Void = {}
  public var onGeometryChange: () -> Void = {}
  public var onLayoutAnchorsChange: () -> Void = {}
  private var reportedLayoutAnchors: [String: CGRect] = [:]
  public private(set) var state: ToolbarState?

  private let surface = CALayer()
  private let under = CALayer()
  private let band = CALayer()
  private let stripes = DeveloperStripes()
  private let surfaceFade = CAGradientLayer()
  private let content = ToolbarContentView()
  private let hairline = CALayer()
  private let progress = CALayer()
  private var left: [ToolbarButtonView] = []
  private var right: [ToolbarButtonView] = []
  private var extensions: [ToolbarButtonView] = []
  private var reportedAnchors: [String: CGRect]?
  private var extensionAnchorRects: [String: CGRect] = [:]
  private var reportedFullScreenOffset: CGFloat = 0
  private var url = ToolbarUrlFieldView()
  public private(set) var bindingGeneration: UInt64 = 0
  private let updatePill = SidebarUpdatePill()
  static let updatePillHeight: CGFloat = 24
  static let updatePillPadding: CGFloat = 12
  static let updatePillGap: CGFloat = 6
  static let urlRoomBesideUpdate: CGFloat = 300
  static let urlRoomBesideShortUpdate: CGFloat = 120
  private var autoHideBackdrop = false
  private var bandColor: CGColor?
  private var shownProgress: Double?
  private var interactive = true
  private var autoHideScale: CGFloat = 1
  private var autoHideLift: CGFloat = 0

  public override var isFlipped: Bool { true }

  public var sitsOnWindowFrame: Bool {
    guard let shell = windowShell, shell.input.dock > 0, shell.railFraction > 0 else { return false }
    return superview is SplitPanesView || shell.toolbarSitsOnFrame(self)
  }

  public override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.addSublayer(surface)
    surface.addSublayer(under)
    surface.addSublayer(band)
    surfaceFade.startPoint = CGPoint(x: 0, y: 0.5)
    surfaceFade.endPoint = CGPoint(x: 1, y: 0.5)
    surface.addSublayer(stripes.layer)
    addSubview(content)
    content.addSubview(url)
    bindURL()
    updatePill.isHidden = true
    updatePill.onPress = { [weak self] in self?.onClick(ToolbarClick(id: "update", kind: .press)) }
    content.addSubview(updatePill)
    layer?.addSublayer(hairline)
    progress.anchorPoint = .zero
    layer?.addSublayer(progress)
  }

  required init?(coder: NSCoder) { fatalError() }

  private func bindURL() {
    let generation = bindingGeneration
    url.onClick = { [weak self] click in
      guard let self, self.bindingGeneration == generation else { return }
      self.onClick(click)
    }
  }

  private func replaceURLField() {
    url.removeFromSuperview()
    url = ToolbarUrlFieldView()
    content.addSubview(url)
    bindURL()
  }

  func resetForTabRebind() -> Bool {
    let reusable = url.editorView == nil
    url.retireEditing()
    onHiddenOrDetached()
    invalidateBinding()
    onHiddenOrDetached = {}
    onGeometryChange = {}
    onClick = { _ in }
    onAnchors = { _ in }
    onLayoutAnchorsChange = {}
    guard reusable else { return false }
    resetPresentation(reusingNavigationButtons: true)
    return true
  }

  private func invalidateBinding() {
    bindingGeneration &+= 1
    if let anchor = ToolbarInfoPopover.current?.anchorView, anchor.isDescendant(of: self) { ToolbarInfoPopover.close() }
  }

  private func resetPresentation(reusingNavigationButtons: Bool = false, hiding: Bool = true) {
    state = nil
    reportedAnchors = nil
    reportedLayoutAnchors = [:]
    extensionAnchorRects = [:]
    reportedFullScreenOffset = 0
    let retired = reusingNavigationButtons ? extensions : left + right + extensions
    for button in retired {
      button.cancelPress()
      button.onClick = { _ in }
      button.removeFromSuperview()
    }
    extensions = []
    if reusingNavigationButtons {
      for button in left + right {
        button.cancelPress()
        bindButton(button)
      }
    } else {
      left = []
      right = []
    }
    updatePill.isHidden = true
    if reusingNavigationButtons, url.editorView == nil {
      url.rebindIdlePresentation()
      bindURL()
    } else {
      replaceURLField()
    }
    stripes.show(nil)
    band.removeAllAnimations()
    progress.removeAllAnimations()
    progress.isHidden = true
    shownProgress = nil
    autoHideBackdrop = false
    setAutoHide(opacity: 1, scale: 1, lift: 0, interactive: true)
    if hiding {
      isHidden = true
    } else if !isHiddenOrHasHiddenAncestor {
      onHiddenOrDetached()
    }
    needsLayout = true
  }

  public func setAutoHideBackdrop(_ enabled: Bool) {
    guard autoHideBackdrop != enabled else { return }
    autoHideBackdrop = enabled
    applySurface(animated: false)
  }

  public func setAutoHide(opacity: CGFloat, scale: CGFloat, lift: CGFloat, interactive: Bool) {
    self.interactive = interactive
    alphaValue = opacity
    autoHideScale = scale
    autoHideLift = lift
    applyAutoHideTransform()
  }

  private func applyAutoHideTransform() {
    guard let layer else { return }
    let cx = bounds.midX, cy = bounds.midY
    var t = CATransform3DMakeTranslation(cx, cy - autoHideLift, 0)
    t = CATransform3DScale(t, autoHideScale, autoHideScale, 1)
    t = CATransform3DTranslate(t, -cx, -cy, 0)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.sublayerTransform = autoHideScale == 1 && autoHideLift == 0 ? CATransform3DIdentity : t
    CATransaction.commit()
  }

  public func placeBackdrop(_ backdrop: NSView) {
    if let strip = backdrop as? AutoHideStripView { strip.frameSurface = sitsOnWindowFrame }
    guard let parent = superview else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let height = min(frame.height, ShellMetrics.toolbarHeight)
    backdrop.frame = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
    backdrop.autoresizingMask = autoresizingMask.contains(.width) ? [.width] : []
    let index = parent.subviews.firstIndex(of: self)
    let belowToolbar = index.flatMap { $0 > 0 ? parent.subviews[$0 - 1] : nil }
    if backdrop.superview !== parent || belowToolbar !== backdrop {
      parent.addSubview(backdrop, positioned: .below, relativeTo: self)
    }
    backdrop.needsLayout = true
    backdrop.layoutSubtreeIfNeeded()
  }

  public override func hitTest(_ point: NSPoint) -> NSView? {
    guard interactive else { return nil }
    let hit = super.hitTest(point)
    return hit === self || hit === content ? nil : hit
  }

  public func clearPresentation(keepingPassiveControls: Bool = false) {
    retirePresentation(reusingNavigationButtons: keepingPassiveControls, hiding: true)
  }

  private func retirePresentation(reusingNavigationButtons: Bool, hiding: Bool) {
    guard state != nil else { return }
    state = nil
    url.retireEditing()
    invalidateBinding()
    resetPresentation(reusingNavigationButtons: reusingNavigationButtons, hiding: hiding)
  }

  public func update(_ next: ToolbarState) {
    if let state, state.tabId != next.tabId { retirePresentation(reusingNavigationButtons: true, hiding: false) }
    let previous = state
    state = next
    left = sync(left, next.left, next.palette)
    right = sync(right, next.right, next.palette)
    extensions = sync(extensions, next.extensions ?? [], next.palette)
    if let u = next.url {
      url.isHidden = false
      url.update(u, palette: next.palette)
    } else {
      url.isHidden = true
    }
    applySurface(animated: previous != nil)
    if previous?.focused != next.focused {
      let to: CGFloat = next.focused ? 1 : 0.5
      if previous == nil {
        content.alphaValue = to
      } else {
        NSAnimationContext.runAnimationGroup { ctx in
          ctx.duration = 0.16
          ctx.timingFunction = ToolbarView.bandEase
          content.animator().alphaValue = to
        }
      }
    }
    applyProgress(next.progress, color: toolbarColor(next.palette.background != nil ? next.palette.icon : next.accent))
    needsLayout = true
  }

  private func sync(_ views: [ToolbarButtonView], _ specs: [ToolbarButtonState], _ palette: ToolbarPaletteState) -> [ToolbarButtonView] {
    var out: [ToolbarButtonView] = []
    for (i, spec) in specs.enumerated() {
      if i < views.count, views[i].state.id == spec.id {
        views[i].state = spec
        views[i].palette = palette
        out.append(views[i])
      } else {
        let made = ToolbarButtonView(state: spec, palette: palette)
        bindButton(made)
        content.addSubview(made)
        out.append(made)
      }
    }
    for button in views where !out.contains(where: { $0 === button }) {
      button.cancelPress()
      button.onClick = { _ in }
      button.removeFromSuperview()
    }
    return out
  }

  private func bindButton(_ button: ToolbarButtonView) {
    let generation = bindingGeneration
    button.onClick = { [weak self, weak button] click in
      guard let self, self.bindingGeneration == generation else { return }
      if click.kind == .press, let button, let info = button.state.info {
        ToolbarInfoPopover.show(info, relativeTo: button) { [weak self] in
          guard let self, self.bindingGeneration == generation else { return }
          self.onClick(ToolbarClick(id: info.actionId, kind: .press))
        }
        return
      }
      self.onClick(click)
    }
  }

  private func applySurface(animated: Bool) {
    guard let state else { return }
    let frame = sitsOnWindowFrame
    let shown = !state.bare && !frame && !autoHideBackdrop
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    under.backgroundColor = frame || autoHideBackdrop ? nil : underColor
    hairline.isHidden = frame || autoHideBackdrop || !state.hairline
    hairline.backgroundColor = frame ? nil : toolbarColor(state.palette.divider)?.cgColor
    if frame { band.removeAnimation(forKey: "backgroundColor") }
    CATransaction.commit()
    applyBand(shown ? toolbarColor(state.palette.background)?.cgColor : nil, animated: animated && !frame)
    stripes.show(shown ? state.stripes : nil)
  }

  private func applyBand(_ color: CGColor?, animated: Bool) {
    guard color != bandColor else { return }
    let from = bandColor ?? color?.copy(alpha: 0)
    let to = color ?? bandColor?.copy(alpha: 0)
    bandColor = color
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    band.backgroundColor = color
    CATransaction.commit()
    guard animated, let from, let to else { return }
    let animation = CABasicAnimation(keyPath: "backgroundColor")
    animation.fromValue = from
    animation.toValue = to
    animation.duration = 0.18
    animation.timingFunction = ToolbarView.bandEase
    band.add(animation, forKey: "backgroundColor")
  }

  public var underColor: CGColor? {
    didSet {
      guard underColor != oldValue else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      under.backgroundColor = sitsOnWindowFrame ? nil : underColor
      CATransaction.commit()
    }
  }

  private func fadeSurface(rail: CGFloat) {
    let width = bounds.width
    guard rail > 0, width > 0 else {
      if surface.mask != nil { surface.mask = nil }
      return
    }
    let mask = ShellMetrics.railBandMask(width: width, edge: 1 - rail)
    surfaceFade.frame = surface.bounds
    surfaceFade.colors = mask.map { NSColor(white: 0, alpha: $0.alpha).cgColor }
    surfaceFade.locations = mask.map { NSNumber(value: Double($0.location / width)) }
    if surface.mask !== surfaceFade { surface.mask = surfaceFade }
  }

  private static let stripesSession: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 10
    configuration.timeoutIntervalForResource = 10
    return URLSession(configuration: configuration)
  }()

  static func localStripesImage(_ uri: String) -> NSImage? {
    let url = uri.hasPrefix("/") ? URL(fileURLWithPath: uri) : URL(string: uri)
    guard let url, url.isFileURL, let data = try? Data(contentsOf: url), let image = NSImage(data: data) else { return nil }
    return image
  }

  static func stripesImage(_ uri: String) async -> NSImage? {
    if let image = localStripesImage(uri) { return image }
    guard let url = URL(string: uri), url.scheme == "http" || url.scheme == "https" else { return nil }
    let request = URLRequest(url: url, timeoutInterval: 10)
    guard let (data, _) = try? await stripesSession.data(for: request), !Task.isCancelled, let image = NSImage(data: data) else { return nil }
    return image
  }

  public static func hasFocusedDeveloperURLEditor(in window: NSWindow) -> Bool {
    guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
      let field = editor.delegate as? DeveloperUrlField else { return false }
    return field.window === window && field.currentEditor() === editor
  }

  public func beginDeveloperEdit(_ request: Int, finish: @escaping (ToolbarClick.Kind, String) -> Void) -> Bool {
    url.beginNativeEdit(request, finish: finish)
  }

  @discardableResult
  public func endDeveloperEdit(_ request: Int) -> Bool {
    url.endNativeEdit(request)
  }

  public var urlEditView: NSView? { url.editorView }

  public var layoutAnchors: [String: CGRect] {
    let field = url.convert(url.bounds, to: self)
    var anchors = ["urlField": field, "url": CGRect(x: field.minX, y: 0, width: field.width, height: min(bounds.height, ShellMetrics.toolbarHeight))]
    for button in left + right + extensions where !button.isHidden {
      anchors["button:\(button.state.id)"] = button.convert(button.bounds, to: self)
    }
    return anchors
  }

  private func applyProgress(_ value: Double?, color: NSColor?) {
    guard let value else {
      progress.isHidden = true
      shownProgress = nil
      return
    }
    let to = max(value, 0.08)
    let width = bounds.width * to
    progress.isHidden = false
    progress.backgroundColor = color?.cgColor
    progress.opacity = 0.85
    let fromWidth = shownProgress.map { bounds.width * max($0, 0.08) } ?? width
    shownProgress = value
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    progress.bounds = CGRect(x: 0, y: 0, width: width, height: 1.5)
    CATransaction.commit()
    guard fromWidth != width else { return }
    let animation = CABasicAnimation(keyPath: "bounds.size.width")
    animation.fromValue = fromWidth
    animation.toValue = width
    animation.duration = 0.2
    animation.timingFunction = ToolbarView.bandEase
    progress.add(animation, forKey: "width")
  }

  public override func layout() {
    super.layout()
    guard let state else { return }
    applyAutoHideTransform()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    surface.frame = bounds
    under.frame = surface.bounds
    band.frame = surface.bounds
    layer?.masksToBounds = true
    let scale = window?.backingScaleFactor ?? 2
    stripes.fit(surface.bounds, scale: scale)
    let rail = (windowShell?.input.dock ?? 0) > 0 ? windowShell?.railFraction ?? 0 : 0
    applySurface(animated: false)
    let hairlineHeight = 1 / scale
    hairline.frame = CGRect(x: 0, y: bounds.height - hairlineHeight, width: bounds.width, height: hairlineHeight)
    hairline.opacity = Float(1 - rail)
    progress.position = CGPoint(x: 0, y: bounds.height - 1.5)
    if let shownProgress { progress.bounds.size.width = bounds.width * max(shownProgress, 0.08) }
    CATransaction.commit()
    let contentTop = max(0, bounds.height - ShellMetrics.toolbarHeight)
    content.frame = CGRect(x: 0, y: contentTop, width: bounds.width, height: bounds.height - contentTop)
    let px = { (v: CGFloat) in (v * scale).rounded() / scale }
    let controlsRail = windowShell?.railFraction ?? 0
    let controlTop = ToolbarView.buttonTop + (ShellMetrics.railToolbarHeight / 2 - 15 - ToolbarView.buttonTop) * controlsRail
    let controlCenter = controlTop + 15
    let top = px(controlTop)
    let reservation = windowShell?.trafficLightsLeadingInset(for: self) ?? 0
    let inset = max(CGFloat(state.leadingInset ?? 0), reservation)
    let g = state.geometry
    let centers = [g.sidebarButton, g.back, g.forward, g.reload]
    let ids = ["sidebar", "back", "forward", "reload"]
    for b in left {
      let center = ids.firstIndex(of: b.state.id).flatMap { centers[$0] } ?? nil
      guard let center else { continue }
      b.frame = CGRect(x: px(CGFloat(center) + inset - 15), y: top, width: 30, height: 30)
    }
    var x = bounds.width - CGFloat(state.rightInset)
    for b in right.reversed() {
      x -= b.box
      b.frame = CGRect(x: px(x), y: top, width: b.box, height: b.box)
      x += 2
    }
    url.frame = CGRect(x: CGFloat(g.urlLeft) + inset, y: controlTop, width: max(0, content.bounds.width - CGFloat(g.urlLeft) - inset - CGFloat(g.urlRight)), height: ToolbarUrlFieldView.height)
    for b in left + right + extensions { b.recheckHover() }
    var anchors: [String: CGRect] = [:]
    var trailingEdge = x
    if let extensionsRight = state.extensionsRight {
      var ex = bounds.width - CGFloat(extensionsRight)
      for b in extensions.reversed() {
        ex -= b.width
        b.frame = CGRect(x: px(ex), y: px(controlCenter - b.box / 2), width: b.width, height: b.box)
        if let slot = b.state.anchor { anchors[slot] = b.frame }
        ex -= 2
      }
      if extensions.isEmpty {
        anchors["*"] = CGRect(x: px(ex - 28), y: px(controlCenter - 14), width: 28, height: 28)
      }
      trailingEdge = min(trailingEdge, ex + 2)
      if extensions.contains(where: { $0.state.label != nil }), url.frame.maxX > trailingEdge - ToolbarView.updatePillGap {
        url.frame.size.width = max(0, trailingEdge - ToolbarView.updatePillGap - url.frame.minX)
      }
    }
    layoutUpdatePill(state, trailingEdge: trailingEdge, center: controlCenter, px: px)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fadeSurface(rail: rail)
    CATransaction.commit()
    extensionAnchorRects = anchors
    refreshFullScreenAnchors()
    let layoutAnchors = self.layoutAnchors
    if layoutAnchors != reportedLayoutAnchors {
      reportedLayoutAnchors = layoutAnchors
      onLayoutAnchorsChange()
    }
  }

  private func layoutUpdatePill(_ state: ToolbarState, trailingEdge: CGFloat, center: CGFloat, px: (CGFloat) -> CGFloat) {
    guard let update = state.update else {
      updatePill.isHidden = true
      return
    }
    let font = NSFont.systemFont(ofSize: SidebarUpdatePillMetrics.fontSize, weight: .medium)
    let measure = { (text: String) in ceil((text as NSString).size(withAttributes: [.font: font]).width) + ToolbarView.updatePillPadding * 2 }
    let right = trailingEdge - ToolbarView.updatePillGap
    let room = right - CGFloat(state.geometry.urlLeft) - ToolbarView.urlRoomBesideUpdate
    let long = measure(update.text)
    let short = measure(update.short)
    let fitsShort = short <= room + ToolbarView.urlRoomBesideUpdate - ToolbarView.urlRoomBesideShortUpdate
    guard long <= room || fitsShort else {
      updatePill.isHidden = true
      return
    }
    let text = long <= room ? update.text : update.short
    let width = text == update.text ? long : short
    let height = ToolbarView.updatePillHeight
    updatePill.set(SidebarUpdatePillState(text: text, tooltip: update.tooltip), color: toolbarColor(state.palette.text) ?? .labelColor, dark: ToolbarView.isLightInk(state.palette.text))
    updatePill.frame = CGRect(x: px(right - width), y: px(center - height / 2), width: width, height: height)
    updatePill.isHidden = false
    updatePill.recheckHover()
    let urlRight = updatePill.frame.minX - ToolbarView.updatePillGap
    if url.frame.maxX > urlRight { url.frame.size.width = max(0, urlRight - url.frame.minX) }
  }

  static func isLightInk(_ text: String) -> Bool {
    guard let color = toolbarColor(text)?.usingColorSpace(.sRGB) else { return true }
    return 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent > 0.5
  }

  public func refreshFullScreenAnchors() {
    var anchors = extensionAnchorRects.mapValues { windowRect($0) }
    if let state {
      let width = state.geometry.urlRight - (state.inSplit == true ? 68 : 12)
      anchors["toolbarExtensionsWidth"] = CGRect(x: 0, y: 0, width: width, height: 0)
    }
    if window != nil, anchors != reportedAnchors {
      reportedAnchors = anchors
      onAnchors(anchors)
    }
    let offset = windowShell?.fullScreenPresentationOffset(for: self) ?? 0
    if offset != reportedFullScreenOffset {
      reportedFullScreenOffset = offset
      ToolbarInfoPopover.refreshAnchor(in: self)
    }
  }

  public func extensionAnchor(_ extensionId: String, fallback: Bool) -> CGRect? {
    let rect = extensionAnchorRects[extensionId] ?? (fallback ? extensionAnchorRects["*"] : nil)
    return rect.map(windowRect)
  }

  public func describeExtensions() -> [[String: Any]] {
    extensions.map { b in
      let r = windowRect(b.frame)
      return ["id": b.state.id, "label": b.state.label as Any? ?? NSNull(), "frame": [r.minX, r.minY, r.width, r.height]]
    }
  }

  private func windowRect(_ local: CGRect) -> CGRect {
    guard let root = window?.contentView else { return local }
    let r = content.fullScreenRect(local, to: root)
    return root.isFlipped ? r : CGRect(x: r.minX, y: root.bounds.height - r.maxY, width: r.width, height: r.height)
  }

  public override func viewDidHide() {
    super.viewDidHide()
    onHiddenOrDetached()
  }

  public override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow !== window { onHiddenOrDetached() }
    super.viewWillMove(toWindow: newWindow)
  }

  public override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    reportedAnchors = nil
    needsLayout = true
  }

  public override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }
}

final class ToolbarContentView: NSView {
  override var isFlipped: Bool { true }
}

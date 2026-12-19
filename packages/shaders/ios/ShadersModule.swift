import AppKit
#if !SOLARA_NATIVE_ONLY
import ExpoModulesCore
#endif

public enum ShaderCapture {
  fileprivate static func captureSurfaces(_ dir: String) -> [[String: Any]] {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return MetalSurface.instances.enumerated().compactMap { index, view in
      guard let window = view.window, let content = window.contentView else { return nil }
      let name = String(describing: type(of: view))
      let path = (dir as NSString).appendingPathComponent("\(index)-\(name).png")
      let r = view.convert(view.bounds, to: nil)
      let top = content.bounds.height - r.maxY
      return [
        "file": path, "class": name, "ok": view.writeSnapshot(to: path), "window": window.windowNumber,
        "frame": [r.minX, top, r.width, r.height], "key": window.isKeyWindow, "main": window.isMainWindow,
        "hidden": view.isHiddenOrHasHiddenAncestor, "alpha": view.alphaValue,
      ]
    }
  }

  #if DEBUG
  @MainActor public static func driverCapture(_ directory: String) -> [[String: Any]] {
    captureSurfaces(directory)
  }
  #endif
}

#if !SOLARA_NATIVE_ONLY
public class AreaLightModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraAreaLight")

    AsyncFunction("debugSnapshot") { (dir: String) -> [[String: Any]] in
      ShaderCapture.captureSurfaces(dir)
    }.runOnQueue(.main)
  }

  #if DEBUG
  @MainActor public static func driverCapture(_ directory: String) -> [[String: Any]] {
    ShaderCapture.driverCapture(directory)
  }
  #endif
}

public class WindowBackdropModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraWindowBackdrop")

    AsyncFunction("holdKeyLook") { (on: Bool) in WindowTreatmentView.holdsKeyLook = on }.runOnQueue(.main)

    View(WindowBackdropHost.self) {
      Prop("colors") { (view: WindowBackdropHost, colors: [String]) in view.surface.setColors(colors) }
      Prop("vibrancy") { (view: WindowBackdropHost, on: Bool) in view.surface.setVibrancy(on) }
      Prop("tintColor") { (view: WindowBackdropHost, hex: String) in
        if let c = SIMD4<Float>(hex: hex) {
          view.surface.setTint { $0.color = NSColor(displayP3Red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1) }
        }
      }
      Prop("tintAlpha") { (view: WindowBackdropHost, v: Double) in view.surface.setTint { $0.alpha = v } }
      Prop("tintLightness") { (view: WindowBackdropHost, v: Double) in view.surface.setTint { $0.lightness = v } }
      Prop("angle") { (view: WindowBackdropHost, deg: Double) in view.surface.setAngle(deg) }
      Prop("grainOpacity") { (view: WindowBackdropHost, v: Double) in view.surface.set(\.grainOpacity, Float(v)) }
      Prop("grainScale") { (view: WindowBackdropHost, v: Double) in view.surface.set(\.grainScale, Float(v)) }
      Prop("themeColors") { (view: WindowBackdropHost, flat: [Double]) in view.surface.setCustom { $0.colors = ThemeGradient.parse(flat) } }
      Prop("themeOpacity") { (view: WindowBackdropHost, v: Double) in view.surface.setCustom { $0.opacity = v } }
      Prop("themeBaseAlpha") { (view: WindowBackdropHost, v: Double) in view.surface.setCustom { $0.baseAlpha = v } }
      Prop("themeGrain") { (view: WindowBackdropHost, v: Double) in view.surface.setCustom { $0.grain = v } }
      Prop("themeTexture") { (view: WindowBackdropHost, v: String) in view.surface.setCustom { $0.texture = v } }
      Prop("themeAppearance") { (view: WindowBackdropHost, v: String) in view.surface.setCustom { $0.appearance = v } }
      Prop("themeAngle") { (view: WindowBackdropHost, v: Double) in view.surface.setCustom { $0.angle = v } }
    }
  }
}

public class ThemeSwatchModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraThemeSwatch")

    View(ThemeSwatchView.self) {
      Prop("colors") { (view: ThemeSwatchView, flat: [Double]) in view.setColors(flat) }
      Prop("grain") { (view: ThemeSwatchView, v: Double) in view.setGrain(v) }
      Prop("texture") { (view: ThemeSwatchView, v: String) in view.setTexture(v) }
      Prop("padLightness") { (view: ThemeSwatchView, v: Double) in view.setPadLightness(v) }
      Prop("angle") { (view: ThemeSwatchView, v: Double) in view.setAngle(v) }
    }
  }
}

public class PowerUpModule: Module {
  public func definition() -> ModuleDefinition {
    Name("SolaraPowerUp")

    View(PowerUpHost.self) {
      Prop("palette") { (view: PowerUpHost, v: [String]) in view.surface.setPalette(v) }
      Prop("speed") { (view: PowerUpHost, v: Double) in view.surface.speed = Float(v) }
      Prop("origin") { (view: PowerUpHost, v: Double) in view.surface.origin = Float(v) }
      Prop("cornerRadius") { (view: PowerUpHost, v: Double) in view.surface.cornerRadius = Float(v) }
      Prop("haloFrame") { (view: PowerUpHost, v: [Double]) in
        view.surface.setHaloFrame(v.count == 4 && v[2] > 0 && v[3] > 0 ? CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) : nil)
      }
    }
  }
}

private final class WindowBackdropHost: MetalSurfaceHost<WindowBackdropView> {}
private final class PowerUpHost: MetalSurfaceHost<PowerUpView> {}

private class MetalSurfaceHost<Surface: MetalSurface>: ExpoView {
  let surface = Surface(frame: .zero)

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    surface.autoresizingMask = [.width, .height]
    surface.frame = bounds
    addSubview(surface)
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
#endif

import AppKit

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

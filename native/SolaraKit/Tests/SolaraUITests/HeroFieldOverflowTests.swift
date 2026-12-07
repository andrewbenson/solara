import AppKit
import Testing
@testable import SolaraUI

struct HeroFieldOverflowTests {
  private static let short = "https://url-focus.test/dashboard"
  private static let long = "https://url-focus.test/" + String(repeating: "segment/", count: 14) + "end?query=" + String(repeating: "x", count: 40)

  @MainActor private func editingField(_ text: String, clipInsets: NSEdgeInsets? = nil) throws -> (NSWindow, NSTextField, NSTextView, NSClipView) {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let field = NSTextField(frame: CGRect(x: 20, y: 30, width: 300, height: 24))
    field.isBezeled = false
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.cell?.wraps = false
    field.cell?.isScrollable = true
    field.lineBreakMode = .byClipping
    field.font = .systemFont(ofSize: 17)
    field.stringValue = text
    window.contentView?.addSubview(field)
    window.makeFirstResponder(field)
    let editor = try #require(field.currentEditor() as? NSTextView)
    let clip = try #require(editor.superview as? NSClipView)
    if let clipInsets {
      clip.automaticallyAdjustsContentInsets = false
      clip.contentInsets = clipInsets
    }
    editor.selectedRange = NSRange(location: 0, length: (text as NSString).length)
    HeroFieldCoordinator.scrollToStart(clip)
    return (window, field, editor, clip)
  }

  @MainActor private func textLeft(_ field: NSTextField, _ editor: NSTextView) throws -> CGFloat {
    let container = try #require(editor.textContainer)
    let glyph = try #require(HeroFieldCoordinator.firstGlyphLeft(editor, in: container))
    return field.convert(NSPoint(x: glyph + editor.textContainerOrigin.x, y: 0), from: editor).x
  }

  @MainActor private func restingLeft(_ field: NSTextField, _ editor: NSTextView) throws -> CGFloat {
    let cell = try #require(field.cell)
    let container = try #require(editor.textContainer)
    return cell.drawingRect(forBounds: field.bounds).minX + container.lineFragmentPadding
  }

  @Test @MainActor func measuringTheInsetKeepsTheFieldEditorOnTextKit2AndItsSelectionInRange() throws {
    for text in [Self.short, Self.long] {
      let (window, _, editor, clip) = try editingField(text)
      defer { window.close() }
      #expect(editor.textLayoutManager != nil, "scrollToStart must not switch the field editor to TextKit 1")
      editor.string = "ab"
      editor.selectedRange = NSRange(location: 0, length: 2)
      HeroFieldCoordinator.scrollToStart(clip)
      #expect(editor.textLayoutManager != nil)
      window.contentView?.layoutSubtreeIfNeeded()
      #expect(NSMaxRange(editor.selectedRange) <= (editor.string as NSString).length)
    }
  }

  @Test @MainActor func bothTextKitVersionsAlignTheFirstGlyphWithTheRestingField() throws {
    for size in [13, 17] as [CGFloat] {
      for left in [0, 2.5] as [CGFloat] {
        for usesTextKit1 in [false, true] {
          let (window, field, editor, clip) = try editingField(Self.long, clipInsets: NSEdgeInsets(top: 0, left: left, bottom: 0, right: 0))
          defer { window.close() }
          editor.font = .systemFont(ofSize: size)
          if usesTextKit1 { _ = editor.layoutManager }
          HeroFieldCoordinator.scrollToStart(clip)
          let actual = try textLeft(field, editor)
          let resting = try restingLeft(field, editor)
          #expect(abs(actual - resting) <= 0.5, "at \(size) pt, clip left \(left), actual \(actual), resting \(resting)")
          #expect((editor.textLayoutManager == nil) == usesTextKit1)
        }
      }
    }
  }

  @Test @MainActor func aShortURLNeedsNoInset() throws {
    let (window, field, editor, _) = try editingField(Self.short)
    defer { window.close() }
    #expect(editor.textContainerInset.width == 0)
    #expect(abs(try textLeft(field, editor) - restingLeft(field, editor)) <= 0.5)
  }

  @Test @MainActor func anOverflowingURLStartsWhereItRests() throws {
    let (window, field, editor, clip) = try editingField(Self.long)
    defer { window.close() }
    #expect(editor.frame.width > clip.bounds.width)
    #expect(abs(try textLeft(field, editor) - restingLeft(field, editor)) <= 0.5)
  }

  @Test @MainActor func theInsetFollowsTheClipViewsOwnInsets() throws {
    for left in [0, 2.5, 4] as [CGFloat] {
      let (window, field, editor, clip) = try editingField(Self.long, clipInsets: NSEdgeInsets(top: 2, left: left, bottom: 4, right: 1.5))
      defer { window.close() }
      #expect(editor.frame.width > clip.bounds.width)
      #expect(abs(try textLeft(field, editor) - restingLeft(field, editor)) <= 0.5, "clip left inset \(left)")
    }
  }
}

#import "SolaraCorePictureInPicture.h"
#import "SolaraCore-Swift.h"

#import "ACChromeWindow.h"
#import "SolaraCorePiPThrow.h"
#import "SolaraCorePiPZoom.h"
#import "SolaraCoreWebViewInternal.h"

#import <objc/message.h>
#import <objc/runtime.h>
#if DEBUG
#import <dlfcn.h>
#endif
#import <QuartzCore/QuartzCore.h>

#include <vector>

@interface NSWindow (ACPreventsActivation)
- (void)_setPreventsActivation:(BOOL)prevents;
- (void)setActivationIndependence:(BOOL)independence;
- (bool)activationIndependence;
- (BOOL)_preventsActivation;
- (NSInteger)_resizeDirectionForMouseLocation:(NSPoint)location;
@end

@interface SolaraCoreEngine (PictureInPictureChrome)
+ (BOOL)setNativePictureInPictureChrome:(NSWindow *)window enabled:(BOOL)enabled;
+ (nullable NSDictionary<NSString *, NSNumber *> *)nativePictureInPictureChromeState:(NSWindow *)window;
+ (BOOL)performNativePictureInPictureChromeAction:(NSString *)action window:(NSWindow *)window;
@end

namespace {

constexpr CGFloat kPeek = 28;
constexpr CGFloat kReturnMargin = 16;
constexpr CGFloat kButtonMargin = 12, kButtonSize = 28, kButtonGap = 6, kCloseButtonWidth = 29;
constexpr CGFloat kCornerRadius = 6;
constexpr CGFloat kRimAlpha = 0.17;
constexpr NSInteger kStandardWindowShadowStyle = 16;
#if DEBUG
constexpr CGEventField kTestCGWindowID = (CGEventField)51;
#endif

NSString *const kZoomDefault = @"ACPictureInPictureZoom";
NSString *const kThrowDefault = @"ACPictureInPictureThrow";
const void *const kControllerKey = &kControllerKey;
const void *const kZoomKey = &kZoomKey;

BOOL ShowsPage(NSView *view) {
  static Class page = NSClassFromString(@"RenderWidgetHostViewCocoa");
  if (page && [view isKindOfClass:page]) return YES;
  for (NSView *child in view.subviews)
    if (ShowsPage(child)) return YES;
  return NO;
}

BOOL IsChromeFloatingWindow(NSWindow *window) {
  static Class frameless = NSClassFromString(@"NativeWidgetMacFramelessNSWindow");
  return frameless && [window isKindOfClass:frameless] && window.visible && window.level >= NSFloatingWindowLevel &&
         (window.collectionBehavior & NSWindowCollectionBehaviorCanJoinAllSpaces);
}

BOOL IsChromeVideoPictureInPicture(NSWindow *window) {
  return IsChromeFloatingWindow(window) && !ShowsPage(window.contentView);
}

BOOL IsChromeDocumentPictureInPicture(NSWindow *window) {
  static Class frameless = NSClassFromString(@"NativeWidgetMacFramelessNSWindow");
  return frameless && [window isKindOfClass:frameless] && ShowsPage(window.contentView);
}

NSScreen *OverlappingScreen(NSRect frame) {
  NSScreen *best = nil;
  CGFloat bestArea = 0;
  for (NSScreen *screen in NSScreen.screens) {
    NSRect overlap = NSIntersectionRect(frame, screen.frame);
    CGFloat area = overlap.size.width * overlap.size.height;
    if (area > bestArea) best = screen, bestArea = area;
  }
  return best;
}

NSScreen *ScreenFor(NSRect frame) { return OverlappingScreen(frame) ?: NSScreen.mainScreen; }

NSString *SnapshotPictureInPictureWindow(NSWindow *window, NSString *name) {
  NSString *dir = [NSString stringWithUTF8String:getenv("SOLARA_DATA_DIR") ?: "/tmp"];
  NSView *content = ACWindowRootView(window);
  NSSize size = content.bounds.size;
  NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nil pixelsWide:size.width * 2 pixelsHigh:size.height * 2
                                                                bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
                                                               colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
  CGContextRef cg = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep].CGContext;
  CGContextSetRGBFillColor(cg, 0.36, 0.42, 0.5, 1);
  CGContextFillRect(cg, CGRectMake(0, 0, size.width * 2, size.height * 2));
  CGContextScaleCTM(cg, 2, 2);
  if (content.isFlipped) CGContextTranslateCTM(cg, 0, size.height), CGContextScaleCTM(cg, 1, -1);
  [content.layer renderInContext:cg];
  NSString *path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"pip-%@.png", name]];
  [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
  return path;
}

BOOL ScreenAt(CGFloat x, CGFloat y) {
  for (NSScreen *screen in NSScreen.screens)
    if (NSPointInRect(NSMakePoint(x, y), screen.frame)) return YES;
  return NO;
}

void PreventActivation(NSWindow *window) {
  if ([window respondsToSelector:@selector(_setPreventsActivation:)]) [window _setPreventsActivation:YES];
}

void ShowInFullScreenSpaces(NSWindow *window) {
  [SolaraPictureInPictureWindow configure:window];
  if ([window respondsToSelector:@selector(setActivationIndependence:)])
    [window setActivationIndependence:YES];
}

void UseStandardWindowShadow(NSWindow *window) {
  const SEL shadowStyle = NSSelectorFromString(@"setShadowStyle:");
  if (![window respondsToSelector:shadowStyle]) return;
  ((void (*)(id, SEL, NSInteger))objc_msgSend)(window, shadowStyle, kStandardWindowShadowStyle);
  [window invalidateShadow];
}

BOOL PreventsActivation(NSWindow *window) {
  return [window respondsToSelector:@selector(_preventsActivation)] && [window _preventsActivation];
}

NSInteger gActivations = 0;

void ActivateApp(NSString *why) {
  gActivations++;
  if (solaracore_host::Background()) return solaracore_host::LogActivation([@"activate (skipped in a test instance): " stringByAppendingString:why]);
  [NSApp activate];
}

BOOL ThrowEnabled() {
  id value = [NSUserDefaults.standardUserDefaults objectForKey:kThrowDefault];
  return value ? [value boolValue] : YES;
}

NSPoint PointerOf(NSEvent *event) {
  CGPoint point = CGEventGetLocation(event.CGEvent);
  return NSMakePoint(point.x, NSMaxY(NSScreen.screens.firstObject.frame) - point.y);
}

solaracore_pip_throw::Rect ThrowRect(NSRect r) { return {NSMinX(r), NSMinY(r), NSWidth(r), NSHeight(r)}; }

int ScreenIndex(NSScreen *screen) {
  const NSUInteger index = screen ? [NSScreen.screens indexOfObjectIdenticalTo:screen] : NSNotFound;
  return index == NSNotFound ? -1 : (int)index;
}

std::vector<solaracore_pip_throw::Screen> ThrowScreens() {
  std::vector<solaracore_pip_throw::Screen> screens;
  for (NSScreen *screen in NSScreen.screens) screens.push_back({ThrowRect(screen.frame), ThrowRect(screen.visibleFrame)});
  return screens;
}

NSString *CornerName(int corner) {
  switch (corner) {
    case solaracore_pip_throw::kTopLeft: return @"topLeft";
    case solaracore_pip_throw::kTopRight: return @"topRight";
    case solaracore_pip_throw::kBottomLeft: return @"bottomLeft";
    case solaracore_pip_throw::kBottomRight: return @"bottomRight";
    default: return @"none";
  }
}

}

typedef NS_ENUM(NSInteger, ACPiPEdge) { ACPiPEdgeNone = 0, ACPiPEdgeLeft = -1, ACPiPEdgeRight = 1 };

@class ACPiPController;

@interface ACPiPControl : NSView
@property (nonatomic, copy) void (^onClick)(void);
@property (nonatomic) BOOL hovered;
@end

@implementation ACPiPControl {
  NSEvent *_down;
  NSTrackingArea *_tracking;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (void)updateTrackingAreas {
  [super updateTrackingAreas];
  if (_tracking) [self removeTrackingArea:_tracking];
  _tracking = [[NSTrackingArea alloc]
      initWithRect:NSZeroRect
           options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect | NSTrackingCursorUpdate
             owner:self
          userInfo:nil];
  [self addTrackingArea:_tracking];
}

- (void)mouseEntered:(NSEvent *)event { self.hovered = YES; }
- (void)mouseExited:(NSEvent *)event { self.hovered = NO; }
- (void)cursorUpdate:(NSEvent *)event { [NSCursor.pointingHandCursor set]; }

- (void)mouseDown:(NSEvent *)event { _down = event; }

- (void)mouseDragged:(NSEvent *)event {
  if (!_down) return;
  NSPoint a = _down.locationInWindow, b = event.locationInWindow;
  if (hypot(b.x - a.x, b.y - a.y) < 3) return;
  NSEvent *down = _down;
  _down = nil;
  [self.window performWindowDragWithEvent:down];
}

- (void)mouseUp:(NSEvent *)event {
  if (!_down) return;
  _down = nil;
  if (self.onClick) self.onClick();
}

@end

@interface ACPiPHandle : ACPiPControl
@property (nonatomic) ACPiPEdge edge;
@end

@implementation ACPiPHandle {
  NSImageView *_chevron;
}

- (instancetype)initWithFrame:(NSRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.wantsLayer = YES;
    _chevron = [[NSImageView alloc] init];
    _chevron.contentTintColor = [NSColor colorWithWhite:1 alpha:0.95];
    _chevron.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightSemibold];
    [self addSubview:_chevron];
    self.toolTip = @"Show Picture in Picture";
    [self setHovered:NO];
  }
  return self;
}

- (void)setEdge:(ACPiPEdge)edge {
  _edge = edge;
  NSString *name = edge == ACPiPEdgeLeft ? @"chevron.compact.right" : @"chevron.compact.left";
  _chevron.image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:@"Show Picture in Picture"];
  self.needsLayout = YES;
}

- (void)setHovered:(BOOL)hovered {
  [super setHovered:hovered];
  self.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:hovered ? 0.7 : 0.5].CGColor;
}

- (void)layout {
  [super layout];
  NSSize size = NSMakeSize(16, 28);
  _chevron.frame = NSMakeRect(floor((NSWidth(self.bounds) - size.width) / 2), floor((NSHeight(self.bounds) - size.height) / 2),
                              size.width, size.height);
}

@end

@interface ACPiPOverlay : NSView
@property (nonatomic, readonly) ACPiPHandle *handle;
@property (nonatomic, strong) SolaraPictureInPictureChrome *chrome;
@end

@interface ACPiPController : NSObject
@property (nonatomic, readonly) NSWindow *window;
@property (nonatomic, weak) SolaraCoreWebView *view;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, readonly) ACPiPOverlay *overlay;
@property (nonatomic, readonly) ACPiPEdge stashedEdge;
- (void)roundCorners;
- (void)installChrome;
- (void)backToTab;
- (void)unstash;
- (NSMenu *)menu;
- (void)stopMotion;
- (void)abandonSwipe;
- (NSScreen *)gestureHome;
- (void)dragReleasedAt:(NSPoint)pointer velocity:(NSPoint)velocity;
+ (BOOL)handleSwipe:(NSEvent *)event;
+ (void)abandonSwipeOn:(NSWindow *)window;
- (NSDictionary *)throwInfo;
- (NSString *)devSwipe:(NSArray<NSString *> *)args;
- (void)devDrag:(NSArray<NSString *> *)args;
@end

@implementation ACPiPOverlay

- (instancetype)initWithFrame:(NSRect)frame {
  if ((self = [super initWithFrame:frame])) {
    self.wantsLayer = YES;
    self.layer.zPosition = 100;
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _handle = [[ACPiPHandle alloc] initWithFrame:NSZeroRect];
    _handle.hidden = YES;
    _handle.alphaValue = 0;
    [self addSubview:_handle];
  }
  return self;
}

- (BOOL)isFlipped { return YES; }

- (NSView *)hitTest:(NSPoint)point {
  NSPoint local = [self convertPoint:point fromView:self.superview];
  if (!_handle.hidden && NSPointInRect(local, _handle.frame)) return _handle;
  return [_chrome targetAt:local];
}

- (void)layout {
  [super layout];
  NSSize size = self.bounds.size;
  _handle.frame = _handle.edge == ACPiPEdgeLeft ? NSMakeRect(size.width - kPeek, 0, kPeek, size.height)
                                                 : NSMakeRect(0, 0, kPeek, size.height);
}

@end

@implementation ACPiPController {
  NSMutableArray *_observers;
  NSTimer *_slide;
  BOOL _animating;
  BOOL _sawDrag;
  BOOL _swiping;
  NSPoint _swipeGrab;
  NSPoint _swipeLastDelta;
  NSPoint _swipePointer;
  CFTimeInterval _swipeBeganAt;
  NSTimeInterval _swipeLastAt;
  NSRect _swipeStart;
  NSDictionary *_lastRelease;
  NSDictionary *_lastSwipe;
  NSMutableDictionary *_lastThrow;
  __weak NSScreen *_lastScreen;
  __weak NSScreen *_swipeHome;
  __weak NSScreen *_stashScreen;
  NSNumber *_stashDisplayID;
}

+ (instancetype)forWindow:(NSWindow *)window {
  return objc_getAssociatedObject(window, kControllerKey);
}

- (instancetype)initWithWindow:(NSWindow *)window {
  if ((self = [super init])) {
    _window = window;
    [SolaraPictureInPictureWindow configure:window];
    NSView *root = ACWindowRootView(window);
    _overlay = [[ACPiPOverlay alloc] initWithFrame:root.bounds];
    __weak ACPiPController *weakSelf = self;
    _overlay.handle.onClick = ^{ [weakSelf unstash]; };
    [root addSubview:_overlay];
    objc_setAssociatedObject(window, kControllerKey, self, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    _observers = [NSMutableArray array];
    for (NSNotificationName name in @[ NSWindowDidMoveNotification, NSWindowDidResizeNotification ]) {
      [_observers addObject:[center addObserverForName:name object:window queue:nil usingBlock:^(NSNotification *) {
                    [weakSelf windowMoved];
                  }]];
    }
    [_observers addObject:[center addObserverForName:NSWindowDidResizeNotification
                                              object:window
                                               queue:nil
                                          usingBlock:^(NSNotification *) { [weakSelf roundCorners]; }]];
    [_observers addObject:[center addObserverForName:NSWindowWillStartLiveResizeNotification
                                              object:window
                                               queue:nil
                                          usingBlock:^(NSNotification *) { [weakSelf stopMotion]; }]];
    [_observers addObject:[center addObserverForName:NSWindowWillCloseNotification
                                              object:window
                                               queue:nil
                                          usingBlock:^(NSNotification *) { [weakSelf detach]; }]];
    [_observers addObject:[center addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                              object:nil
                                               queue:nil
                                          usingBlock:^(NSNotification *) { [weakSelf screensChanged]; }]];
    ShowInFullScreenSpaces(_window);
  }
  return self;
}

- (void)installChrome {
  if (_overlay.chrome ||
      ![SolaraCoreEngine respondsToSelector:@selector(setNativePictureInPictureChrome:enabled:)] ||
      ![SolaraCoreEngine respondsToSelector:@selector(nativePictureInPictureChromeState:)] ||
      ![SolaraCoreEngine respondsToSelector:@selector(performNativePictureInPictureChromeAction:window:)] ||
      ![SolaraCoreEngine setNativePictureInPictureChrome:_window enabled:YES]) return;
  __weak NSWindow *weakWindow = _window;
  __weak ACPiPController *weakSelf = self;
  SolaraPictureInPictureChrome *chrome = [[SolaraPictureInPictureChrome alloc]
      initWithFrame:_overlay.bounds
          readState:^NSDictionary<NSString *, NSNumber *> *{
            NSWindow *window = weakWindow;
            return window.visible ? [SolaraCoreEngine nativePictureInPictureChromeState:window] : nil;
          }
      performAction:^BOOL(NSString *action) {
        NSWindow *window = weakWindow;
        if (!window.visible) return NO;
        if ([action isEqualToString:@"skipBack"] || [action isEqualToString:@"skipForward"]) {
          return [SolaraCoreEngine nativePictureInPictureChromeState:window] &&
                 [SolaraCoreEngine respondsToSelector:@selector(skipPictureInPicture:)] &&
                 [SolaraCoreEngine skipPictureInPicture:[action isEqualToString:@"skipForward"]];
        }
        if (![action isEqualToString:@"backToTab"])
          return [SolaraCoreEngine performNativePictureInPictureChromeAction:action window:window];
        ACPiPController *controller = weakSelf;
        if (!controller.view || ![SolaraCoreEngine nativePictureInPictureChromeState:window]) return NO;
        [controller backToTab];
        return YES;
      }];
  chrome.requestCaptions = ^BOOL(NSString *request, NSString *frame) {
    ACPiPController *controller = weakSelf;
    NSWindow *window = weakWindow;
    if (!window.visible || ![SolaraCoreEngine nativePictureInPictureChromeState:window]) return NO;
    return [controller.view requestPictureInPictureCaptions:request frame:frame];
  };
  chrome.seekVideo = ^BOOL(double fraction, NSString *frame) {
    NSWindow *window = weakWindow;
    if (!window.visible || ![SolaraCoreEngine nativePictureInPictureChromeState:window]) return NO;
    return [weakSelf.view seekPictureInPictureVideo:fraction frame:frame];
  };
  _overlay.chrome = chrome;
  [_overlay addSubview:chrome positioned:NSWindowBelow relativeTo:_overlay.handle];
  UseStandardWindowShadow(_window);
}

- (void)detach {
  [ACPiPController abandonSwipeOn:_window];
  for (id observer in _observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
  [_observers removeAllObjects];
  [NSObject cancelPreviousPerformRequestsWithTarget:self];
  [_slide invalidate];
  if (_overlay.chrome) [SolaraCoreEngine setNativePictureInPictureChrome:_window enabled:NO];
  [_overlay removeFromSuperview];
  objc_setAssociatedObject(_window, kControllerKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)roundCorners {
  NSView *content = _window.contentView;
  content.wantsLayer = YES;
  CALayer *layer = content.layer;
  const CGFloat radius = _overlay.chrome ? SolaraPictureInPictureChrome.videoCornerRadius : kCornerRadius;
  if (layer.cornerRadius != radius || !layer.masksToBounds) {
    layer.cornerRadius = radius;
    layer.cornerCurve = kCACornerCurveCircular;
    layer.masksToBounds = YES;
  }
  CALayer *rim = _overlay.layer;
  rim.cornerRadius = radius;
  rim.cornerCurve = kCACornerCurveCircular;
  rim.borderWidth = 1;
  rim.borderColor = [NSColor colorWithWhite:1 alpha:kRimAlpha].CGColor;
  _window.opaque = NO;
  _window.backgroundColor = NSColor.clearColor;
  dispatch_async(dispatch_get_main_queue(), ^{ [self->_window invalidateShadow]; });
}

- (NSMenu *)menu {
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
  NSMenuItem *back = [menu addItemWithTitle:@"Back to Tab" action:@selector(backToTabFromMenu:) keyEquivalent:@""];
  back.target = self;
  back.enabled = self.view != nil;
  return menu;
}

- (void)backToTabFromMenu:(id)sender { [self backToTab]; }

- (void)backToTab {
  SolaraCoreWebView *view = self.view;
  if (!view) return;
  ActivateApp(@"Back to Tab (menu)");
  [view emit:@"activateRequest" payload:@{@"reason" : @"pictureInPicture"}];
  [view exitPictureInPicture];
}

- (void)windowMoved {
  [self homeScreen];
  if (_animating || (_swiping && NSProcessInfo.processInfo.systemUptime - _swipeLastAt < 1)) return;
  if (_swiping) [ACPiPController abandonSwipeOn:_window];
  if (NSEvent.pressedMouseButtons & 1) _sawDrag = YES;
  [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(settle) object:nil];
  [self performSelector:@selector(settle) withObject:nil afterDelay:0.12];
}

- (NSScreen *)homeScreen {
  NSScreen *screen = OverlappingScreen(_window.frame);
  if (screen) _lastScreen = screen;
  return screen ?: _lastScreen ?: NSScreen.mainScreen;
}

- (ACPiPEdge)edgeBeyond {
  NSRect frame = _window.frame;
  NSRect visible = [self homeScreen].visibleFrame;
  CGFloat half = NSWidth(frame) / 2;
  if (NSMaxX(frame) - NSMaxX(visible) > half && !ScreenAt(NSMaxX(visible) + 1, NSMidY(frame))) return ACPiPEdgeRight;
  if (NSMinX(visible) - NSMinX(frame) > half && !ScreenAt(NSMinX(visible) - 1, NSMidY(frame))) return ACPiPEdgeLeft;
  return ACPiPEdgeNone;
}

- (void)settle {
  if (NSEvent.pressedMouseButtons & 1) {
    [self performSelector:@selector(settle) withObject:nil afterDelay:0.12];
    return;
  }
  BOOL dragged = _sawDrag;
  _sawDrag = NO;
  ACPiPEdge edge = [self edgeBeyond];
  if (edge != ACPiPEdgeNone) return [self stashAt:edge];
  if (_stashedEdge != ACPiPEdgeNone && !dragged) return [self stashAt:_stashedEdge];
  if (_stashedEdge != ACPiPEdgeNone) [self setStashedEdge:ACPiPEdgeNone];
  [self rescueIfLost];
}

- (NSScreen *)gestureHome {
  return _stashedEdge != ACPiPEdgeNone && _stashScreen ? _stashScreen : [self homeScreen];
}

- (void)rescueIfLost {
  if (_stashedEdge != ACPiPEdgeNone || _animating || _swiping || !_window.visible || [self edgeBeyond] != ACPiPEdgeNone) return;
  const auto screens = ThrowScreens();
  const auto landed = solaracore_pip_throw::Land(ThrowRect(_window.frame), screens.data(), (int)screens.size());
  const NSRect target = NSMakeRect(landed.x, landed.y, landed.w, landed.h);
  if (!NSEqualRects(target, _window.frame)) [self animateTo:target];
}

- (NSRect)frameStashedAt:(ACPiPEdge)edge {
  NSRect frame = _window.frame;
  NSRect visible = (_stashScreen ?: [self homeScreen]).visibleFrame;
  frame.origin.x = edge == ACPiPEdgeRight ? NSMaxX(visible) - kPeek : NSMinX(visible) - NSWidth(frame) + kPeek;
  frame.origin.y = MIN(MAX(NSMinY(frame), NSMinY(visible)), NSMaxY(visible) - NSHeight(frame));
  return frame;
}

- (void)screensChanged {
  [self stopMotion];
  [SolaraPictureInPictureWindow reconcileDisplay:_window];
  _stashScreen = nil;
  for (NSScreen *screen in NSScreen.screens)
    if ([screen.deviceDescription[@"NSScreenNumber"] isEqual:_stashDisplayID]) _stashScreen = screen;
  if (_stashedEdge != ACPiPEdgeNone && _stashScreen) {
    [self animateTo:[self frameStashedAt:_stashedEdge]];
    return;
  }
  if (_stashedEdge != ACPiPEdgeNone) [self setStashedEdge:ACPiPEdgeNone];
  [self rescueIfLost];
}

- (void)stashAt:(ACPiPEdge)edge {
  _stashScreen = [self homeScreen];
  _stashDisplayID = _stashScreen.deviceDescription[@"NSScreenNumber"];
  [self setStashedEdge:edge];
  [self animateTo:[self frameStashedAt:edge]];
}

- (void)unstash {
  ACPiPEdge edge = _stashedEdge;
  if (edge == ACPiPEdgeNone) return;
  NSRect frame = _window.frame;
  NSRect visible = [self homeScreen].visibleFrame;
  frame.origin.x = edge == ACPiPEdgeRight ? NSMaxX(visible) - NSWidth(frame) - kReturnMargin : NSMinX(visible) + kReturnMargin;
  [self setStashedEdge:ACPiPEdgeNone];
  [self animateTo:frame];
}

- (void)setStashedEdge:(ACPiPEdge)edge {
  _stashedEdge = edge;
  [_overlay.chrome setStashed:edge != ACPiPEdgeNone];
  ACPiPHandle *handle = _overlay.handle;
  if (edge != ACPiPEdgeNone) {
    handle.edge = edge;
    handle.hidden = NO;
    _overlay.needsLayout = YES;
  }
  [NSAnimationContext
      runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.25;
        handle.animator.alphaValue = edge != ACPiPEdgeNone ? 1 : 0;
      }
      completionHandler:^{
        if (self->_stashedEdge == ACPiPEdgeNone) handle.hidden = YES;
      }];
}

- (void)animateTo:(NSRect)target {
  [_slide invalidate];
  NSRect from = _window.frame;
  if (NSEqualRects(from, target)) return;
  _animating = YES;
  CFTimeInterval start = CACurrentMediaTime();
  __weak ACPiPController *weakSelf = self;
  _slide = [NSTimer scheduledTimerWithTimeInterval:1.0 / 120 repeats:YES block:^(NSTimer *timer) {
    ACPiPController *strongSelf = weakSelf;
    double t = MIN((CACurrentMediaTime() - start) / 0.25, 1);
    double eased = 1 - pow(1 - t, 3);
    NSRect frame = NSMakeRect(round(NSMinX(from) + (NSMinX(target) - NSMinX(from)) * eased),
                              round(NSMinY(from) + (NSMinY(target) - NSMinY(from)) * eased), NSWidth(target), NSHeight(target));
    [strongSelf.window setFrame:t < 1 ? frame : target display:YES];
    if (t < 1 && strongSelf) return;
    [timer invalidate];
    if (strongSelf) strongSelf->_animating = NO, strongSelf->_sawDrag = NO;
    [strongSelf rescueIfLost];
  }];
  [NSRunLoop.currentRunLoop addTimer:_slide forMode:NSRunLoopCommonModes];
}

- (void)stopMotion {
  [_slide invalidate];
  _slide = nil;
  _animating = NO;
}

- (BOOL)throwFrom:(NSPoint)grab velocity:(NSPoint)velocity {
  NSRect frame = _window.frame;
  NSScreen *screen = [self homeScreen];
  solaracore_pip_throw::Corner corner =
      solaracore_pip_throw::PickCorner({grab.x, grab.y}, {velocity.x, velocity.y}, ThrowRect(screen.frame));
  if (corner == solaracore_pip_throw::kNoCorner) return NO;
  solaracore_pip_throw::Rect target =
      solaracore_pip_throw::CornerFrame(corner, NSWidth(frame), NSHeight(frame), ThrowRect(screen.visibleFrame));
  [self throwTo:NSMakeRect(target.x, target.y, target.w, target.h) velocity:velocity corner:corner];
  return YES;
}

- (void)throwTo:(NSRect)target velocity:(NSPoint)velocity corner:(int)corner {
  [self stopMotion];
  [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(settle) object:nil];
  _sawDrag = NO;
  if (_stashedEdge != ACPiPEdgeNone) [self setStashedEdge:ACPiPEdgeNone];
  const NSRect from = _window.frame;
  NSMutableArray *trace = [NSMutableArray array];
  NSMutableDictionary *record = [@{
    @"corner" : CornerName(corner),
    @"from" : NSStringFromRect(from),
    @"target" : NSStringFromRect(target),
    @"velocity" : NSStringFromPoint(velocity),
    @"frames" : trace,
  } mutableCopy];
  _lastThrow = record;
  _animating = YES;
  const CFTimeInterval start = CACurrentMediaTime();
  __weak ACPiPController *weakSelf = self;
  _slide = [NSTimer scheduledTimerWithTimeInterval:1.0 / 120 repeats:YES block:^(NSTimer *timer) {
    ACPiPController *strongSelf = weakSelf;
    NSWindow *window = strongSelf.window;
    if (!strongSelf || !window.visible) {
      [timer invalidate];
      if (strongSelf) strongSelf->_animating = NO;
      return;
    }
    const double t = CACurrentMediaTime() - start;
    const auto x = solaracore_pip_throw::SpringAt(NSMinX(from) - NSMinX(target), velocity.x, t);
    const auto y = solaracore_pip_throw::SpringAt(NSMinY(from) - NSMinY(target), velocity.y, t);
    const BOOL done = solaracore_pip_throw::Resolved(x, y);
    const NSPoint origin = done ? target.origin : NSMakePoint(round(NSMinX(target) + x.offset), round(NSMinY(target) + y.offset));
    if (!NSEqualPoints(origin, window.frame.origin)) {
      [window setFrameOrigin:origin];
      if (trace.count < 1200) [trace addObject:@[ @(round(t * 10000) / 10000), @(origin.x), @(origin.y) ]];
    }
    if (!done) return;
    [timer invalidate];
    strongSelf->_animating = NO;
    record[@"settledAfter"] = @(t);
    [strongSelf rescueIfLost];
  }];
  [NSRunLoop.currentRunLoop addTimer:_slide forMode:NSRunLoopCommonModes];
}

- (void)dragReleasedAt:(NSPoint)pointer velocity:(NSPoint)velocity {
  const BOOL reduceMotion = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
  const BOOL flings = ThrowEnabled() && !reduceMotion && solaracore_pip_throw::DragFlings({velocity.x, velocity.y}) &&
                      [self edgeBeyond] == ACPiPEdgeNone;
  const BOOL thrown = flings && [self throwFrom:pointer velocity:velocity];
  _lastRelease = @{
    @"pointer" : NSStringFromPoint(pointer),
    @"velocity" : NSStringFromPoint(velocity),
    @"flings" : @(flings),
    @"thrown" : @(thrown),
    @"frame" : NSStringFromRect(_window.frame),
  };
  if (!thrown) [self rescueIfLost];
}

- (void)swipeBegan:(NSEvent *)event {
  [self stopMotion];
  [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(settle) object:nil];
  _swiping = YES;
  _swipeStart = _window.frame;
  _swipeHome = [self gestureHome];
  const NSPoint pointer = PointerOf(event);
  _swipeGrab = NSMakePoint(MIN(MAX(pointer.x - NSMinX(_swipeStart), 0), NSWidth(_swipeStart)),
                           MIN(MAX(pointer.y - NSMinY(_swipeStart), 0), NSHeight(_swipeStart)));
  _swipePointer = NSEvent.mouseLocation;
  _swipeBeganAt = CACurrentMediaTime();
  _swipeLastDelta = NSZeroPoint;
  if (!solaracore_host::Background()) [NSCursor setHiddenUntilMouseMoves:YES];
  [self swipeMoved:event];
}

- (void)moveBy:(solaracore_pip_throw::Point)delta {
  if (delta.x == 0 && delta.y == 0) return;
  const auto screens = ThrowScreens();
  const auto next =
      solaracore_pip_throw::SwipeStep(ThrowRect(_window.frame), delta, screens.data(), (int)screens.size(), ScreenIndex(_swipeHome));
  const NSPoint origin = NSMakePoint(next.x, next.y);
  if (!NSEqualPoints(origin, _window.frame.origin)) [_window setFrameOrigin:origin];
}

- (void)abandonSwipe {
  if (!_swiping) return;
  _swiping = NO;
  if (!solaracore_host::Background()) [NSCursor setHiddenUntilMouseMoves:NO];
}

- (void)swipeMoved:(NSEvent *)event {
  const auto delta = solaracore_pip_throw::FingerDelta(event.scrollingDeltaX, event.scrollingDeltaY, event.isDirectionInvertedFromDevice);
  _swipeLastDelta = NSMakePoint(delta.x, delta.y);
  _swipeLastAt = NSProcessInfo.processInfo.systemUptime;
  [self moveBy:delta];
}

- (void)swipeEnded:(NSEvent *)event cancelled:(BOOL)cancelled {
  [self moveBy:solaracore_pip_throw::FingerDelta(event.scrollingDeltaX, event.scrollingDeltaY, event.isDirectionInvertedFromDevice)];
  _swiping = NO;
  const NSPoint last = _swipeLastDelta;
  const BOOL fresh = NSProcessInfo.processInfo.systemUptime - _swipeLastAt <= solaracore_pip_throw::kVelocityWindow;
  const BOOL flings = !cancelled && fresh && !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion &&
                      solaracore_pip_throw::SwipeFlings({last.x, last.y});
  const NSRect frame = _window.frame;
  const NSPoint grab = NSMakePoint(NSMinX(frame) + _swipeGrab.x, NSMinY(frame) + _swipeGrab.y);
  const ACPiPEdge edge = [self edgeBeyond];
  BOOL thrown = NO;
  NSRect destination = frame;
  if (edge != ACPiPEdgeNone) {
    destination = [self frameStashedAt:edge];
    [self stashAt:edge];
  } else {
    if (_stashedEdge != ACPiPEdgeNone) [self setStashedEdge:ACPiPEdgeNone];
    const auto velocity = solaracore_pip_throw::SwipeVelocity({last.x, last.y});
    thrown = flings && [self throwFrom:grab velocity:NSMakePoint(velocity.x, velocity.y)];
    if (thrown) destination = NSRectFromString(_lastThrow[@"target"]);
  }
  const NSPoint landing = NSMakePoint(NSMinX(destination) + _swipeGrab.x, NSMinY(destination) + _swipeGrab.y);
  const BOOL unmoved = NSEqualPoints(NSEvent.mouseLocation, _swipePointer);
  const BOOL warp = edge == ACPiPEdgeNone && unmoved && (!thrown || CACurrentMediaTime() - _swipeBeganAt >= 0.15);
  if (!solaracore_host::Background()) {
    if (warp) {
      CGWarpMouseCursorPosition(CGPointMake(landing.x, NSMaxY(NSScreen.screens.firstObject.frame) - landing.y));
      [NSCursor setHiddenUntilMouseMoves:YES];
    } else {
      [NSCursor setHiddenUntilMouseMoves:NO];
    }
  }
  _lastSwipe = @{
    @"start" : NSStringFromRect(_swipeStart),
    @"released" : NSStringFromRect(frame),
    @"lastDelta" : NSStringFromPoint(last),
    @"fresh" : @(fresh),
    @"cancelled" : @(cancelled),
    @"flings" : @(flings),
    @"thrown" : @(thrown),
    @"stashed" : @(edge),
    @"warp" : warp ? NSStringFromPoint(landing) : @"",
  };
  [self rescueIfLost];
}

- (NSDictionary *)throwInfo {
  return @{@"lastThrow" : _lastThrow ?: @{}, @"lastSwipe" : _lastSwipe ?: @{}, @"lastRelease" : _lastRelease ?: @{}, @"swiping" : @(_swiping)};
}

static __weak NSWindow *gSwipeWindow;
static __weak NSWindow *gSwipeMomentum;

+ (void)abandonSwipeOn:(NSWindow *)window {
  if (!window) return;
  if (gSwipeWindow == window) gSwipeWindow = nil;
  [[self forWindow:window] abandonSwipe];
}

+ (ACPiPController *)swipeTargetFor:(NSEvent *)event {
  NSWindow *window = event.window;
  if (!window) {
    const NSPoint point = PointerOf(event);
    for (NSWindow *candidate in NSApp.orderedWindows)
      if (candidate.visible && NSPointInRect(point, candidate.frame)) {
        window = candidate;
        break;
      }
  }
  ACPiPController *controller = window ? [self forWindow:window] : nil;
  return controller && window.visible ? controller : nil;
}

+ (BOOL)handleSwipe:(NSEvent *)event {
  if (event.type != NSEventTypeScrollWheel) return NO;
  const NSEventPhase phase = event.phase, momentum = event.momentumPhase;
  if (momentum != NSEventPhaseNone) {
    const BOOL ours = gSwipeMomentum != nil;
    if (momentum & (NSEventPhaseEnded | NSEventPhaseCancelled)) gSwipeMomentum = nil;
    return ours;
  }
  if (phase == NSEventPhaseNone) return NO;
  if (phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) {
    gSwipeMomentum = nil;
    [self abandonSwipeOn:gSwipeWindow];
    if (phase != NSEventPhaseBegan || !ThrowEnabled() || !event.hasPreciseScrollingDeltas ||
        (event.modifierFlags & NSEventModifierFlagCommand))
      return NO;
    ACPiPController *controller = [self swipeTargetFor:event];
    if (!controller) return NO;
    gSwipeWindow = controller.window;
    [controller swipeBegan:event];
    return YES;
  }
  NSWindow *window = gSwipeWindow;
  ACPiPController *controller = window ? [self forWindow:window] : nil;
  if (!controller) return NO;
  if (phase & (NSEventPhaseEnded | NSEventPhaseCancelled)) {
    gSwipeWindow = nil;
    gSwipeMomentum = window;
    [controller swipeEnded:event cancelled:(phase & NSEventPhaseCancelled) != 0];
  } else {
    [controller swipeMoved:event];
  }
  return YES;
}

- (NSString *)devSwipe:(NSArray<NSString *> *)args {
  const double fx = args.count > 0 ? args[0].doubleValue : 0, fy = args.count > 1 ? args[1].doubleValue : 0;
  const int steps = MAX(1, args.count > 2 ? args[2].intValue : 10);
  NSString *mode = args.count > 3 ? args[3] : @"trackpad";
  const BOOL wheel = [mode isEqual:@"wheel"], command = [mode isEqual:@"command"];
  BOOL targeted = NO;
#if DEBUG
  targeted = solaracore_host::Background() && [mode isEqual:@"window"];
#endif
  const double pause = targeted || [mode isEqual:@"pause"] ? 0.3 : 0;
  NSWindow *window = _window;
  NSEvent * (^make)(CGScrollPhase, CGMomentumScrollPhase, double, double) =
      ^NSEvent *(CGScrollPhase phase, CGMomentumScrollPhase momentum, double fdx, double fdy) {
        CGEventRef cg = CGEventCreateScrollWheelEvent2(nullptr, kCGScrollEventUnitPixel, 2, 0, 0, 0);
        const NSRect f = window.frame;
        CGEventSetLocation(cg, CGPointMake(NSMidX(f), NSMaxY(NSScreen.screens.firstObject.frame) - NSMidY(f)));
#if DEBUG
        if (targeted) CGEventSetIntegerValueField(cg, kTestCGWindowID, window.windowNumber);
#endif
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventIsContinuous, wheel ? 0 : 1);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventScrollPhase, wheel ? 0 : phase);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventMomentumPhase, momentum);
        CGEventSetFlags(cg, command ? kCGEventFlagMaskCommand : 0);
        const BOOL inverted = [NSEvent eventWithCGEvent:cg].isDirectionInvertedFromDevice;
        const double sdx = inverted ? fdx : -fdx, sdy = inverted ? -fdy : fdy;
        if (wheel) {
          CGEventSetIntegerValueField(cg, kCGScrollWheelEventDeltaAxis1, lround(sdy / 10));
          CGEventSetIntegerValueField(cg, kCGScrollWheelEventDeltaAxis2, lround(sdx / 10));
        } else {
          CGEventSetIntegerValueField(cg, kCGScrollWheelEventPointDeltaAxis1, lround(sdy));
          CGEventSetIntegerValueField(cg, kCGScrollWheelEventPointDeltaAxis2, lround(sdx));
          CGEventSetDoubleValueField(cg, kCGScrollWheelEventFixedPtDeltaAxis1, sdy);
          CGEventSetDoubleValueField(cg, kCGScrollWheelEventFixedPtDeltaAxis2, sdx);
        }
        NSEvent *event = [NSEvent eventWithCGEvent:cg];
        CFRelease(cg);
        return event;
      };
  auto post = [=](double seconds, CGScrollPhase phase, CGMomentumScrollPhase momentum, double fdx, double fdy) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [NSApp postEvent:make(phase, momentum, fdx, fdy) atStart:NO];
    });
  };
  const double interval = 1.0 / 120;
  post(0, kCGScrollPhaseBegan, kCGMomentumScrollPhaseNone, 0, 0);
  for (int i = 1; i <= steps; i++) post(i * interval, kCGScrollPhaseChanged, kCGMomentumScrollPhaseNone, fx / steps, fy / steps);
  const double end = (steps + 1) * interval + pause;
  post(end, kCGScrollPhaseEnded, kCGMomentumScrollPhaseNone, 0, 0);
  if ([mode isEqual:@"momentum"]) {
    post(end + interval, (CGScrollPhase)0, kCGMomentumScrollPhaseBegin, fx / steps, fy / steps);
    for (int i = 2; i <= 6; i++) post(end + i * interval, (CGScrollPhase)0, kCGMomentumScrollPhaseContinue, fx / steps / i, fy / steps / i);
    post(end + 7 * interval, (CGScrollPhase)0, kCGMomentumScrollPhaseEnd, 0, 0);
  }
#if DEBUG
  if (targeted) {
    NSEvent *began = make(kCGScrollPhaseBegan, kCGMomentumScrollPhaseNone, 0, 0);
    NSEvent *changed = make(kCGScrollPhaseChanged, kCGMomentumScrollPhaseNone, fx / steps, fy / steps);
    NSEvent *ended = make(kCGScrollPhaseEnded, kCGMomentumScrollPhaseNone, 0, 0);
    NSDictionary *input = @{
      @"phases" : @[@(began.phase), @(changed.phase), @(ended.phase)],
      @"precise" : @(began.hasPreciseScrollingDeltas && changed.hasPreciseScrollingDeltas && ended.hasPreciseScrollingDeltas),
      @"cgBacked" : @(began.CGEvent && changed.CGEvent && ended.CGEvent),
      @"target" : @(began.windowNumber),
      @"dx" : @(changed.scrollingDeltaX),
      @"dy" : @(changed.scrollingDeltaY),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:input options:0 error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"";
  }
#endif
  return @"started";
}

- (void)devDrag:(NSArray<NSString *> *)args {
  const double fx = args.count > 0 ? args[0].doubleValue : 0, fy = args.count > 1 ? args[1].doubleValue : 0;
  const int steps = MAX(1, args.count > 2 ? args[2].intValue : 10);
  const double interval = (args.count > 3 ? args[3].doubleValue : 8) / 1000, pause = (args.count > 4 ? args[4].doubleValue : 0) / 1000;
  NSWindow *window = _window;
  const NSRect frame = window.frame;
  const NSPoint grab = NSMakePoint(NSWidth(frame) * 0.5, NSHeight(frame) * 0.3);
  const NSPoint start = NSMakePoint(NSMinX(frame) + grab.x, NSMinY(frame) + grab.y);
  auto post = [=](double seconds, NSEventType type, NSPoint screen) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      const NSPoint local = NSMakePoint(screen.x - NSMinX(window.frame), screen.y - NSMinY(window.frame));
      [NSApp postEvent:[NSEvent mouseEventWithType:type location:local modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                      windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1
                                          pressure:type == NSEventTypeLeftMouseUp ? 0 : 1]
               atStart:NO];
    });
  };
  post(0, NSEventTypeLeftMouseDown, start);
  for (int i = 1; i <= steps; i++)
    post(i * interval, NSEventTypeLeftMouseDragged, NSMakePoint(start.x + fx * i / steps, start.y + fy * i / steps));
  post(steps * interval + pause + 0.004, NSEventTypeLeftMouseUp, NSMakePoint(start.x + fx, start.y + fy));
}

- (NSString *)snapshot:(NSString *)name {
  return SnapshotPictureInPictureWindow(_window, name);
}

- (void)runSelfTest {
  NSMutableArray *steps = [NSMutableArray array];
  NSWindow *window = _window;
  NSRect start = window.frame;
  auto outermost = [=](BOOL right) {
    NSScreen *pick = ScreenFor(start);
    for (NSScreen *screen in NSScreen.screens) {
      const NSRect f = screen.frame;
      if (NSMidY(start) < NSMinY(f) || NSMidY(start) >= NSMaxY(f)) continue;
      if (right ? NSMaxX(f) > NSMaxX(pick.frame) : NSMinX(f) < NSMinX(pick.frame)) pick = screen;
    }
    return pick.visibleFrame;
  };
  const NSRect visibleRight = outermost(YES), visibleLeft = outermost(NO);
  auto record = [=](NSString *name, BOOL pass, NSDictionary *extra) {
    NSMutableDictionary *step = [@{@"step" : name, @"pass" : @(pass), @"frame" : NSStringFromRect(window.frame)} mutableCopy];
    [step addEntriesFromDictionary:extra ?: @{}];
    [steps addObject:step];
    NSLog(@"[pip-selftest] %@ %@ %@", name, pass ? @"PASS" : @"FAIL", step);
  };
  NSString *dir = [NSString stringWithUTF8String:getenv("SOLARA_DATA_DIR") ?: "/tmp"];
  auto snapshot = [=](NSString *name) { [self snapshot:name]; };
  auto write = [=] {
    NSString *path = [dir stringByAppendingPathComponent:@"pip-selftest.json"];
    NSDictionary *result = @{@"windowNumber" : @(window.windowNumber), @"host" : self.host ?: @"", @"steps" : steps};
    [[NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted error:nil] writeToFile:path atomically:YES];
  };
  auto after = [](double seconds, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
  };
  auto rounded = [=] {
    CALayer *layer = window.contentView.layer;
    const CGFloat expected = self.overlay.chrome ? SolaraPictureInPictureChrome.videoCornerRadius : kCornerRadius;
    return layer.cornerRadius == expected && layer.masksToBounds && !window.opaque && window.hasShadow &&
           self.overlay.layer.borderWidth == 1;
  };
  auto dragTo = [=](CGFloat x) {
    self->_sawDrag = YES;
    [window setFrameOrigin:NSMakePoint(x, NSMinY(window.frame))];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(settle) object:nil];
    [self settle];
  };

  record(@"attached", self.overlay.superview == ACWindowRootView(window) && [ACWindowRootView(window).subviews.lastObject isEqual:self.overlay],
         @{@"level" : @(window.level), @"shadow" : @(window.hasShadow)});
  after(0.6, ^{
    record(@"nothing of ours at rest", self.overlay.handle.hidden && [self.overlay hitTest:NSMakePoint(20, 20)] == nil, nil);
    record(@"rounded corners", rounded(), @{
      @"cornerRadius" : @(window.contentView.layer.cornerRadius),
      @"masksToBounds" : @(window.contentView.layer.masksToBounds),
      @"opaque" : @(window.opaque),
      @"shadow" : @(window.hasShadow),
      @"rim" : @(self.overlay.layer.borderWidth),
    });
    snapshot(@"rest");
    dragTo(NSMaxX(visibleRight) - NSWidth(window.frame) * 0.3);
  });
  after(2.2, ^{
    record(@"drag past right edge stashes", self.stashedEdge == ACPiPEdgeRight &&
                                                 fabs(NSMinX(window.frame) - (NSMaxX(visibleRight) - kPeek)) < 0.5 &&
                                                 !self.overlay.handle.hidden && self.overlay.handle.alphaValue > 0.99,
           @{@"handle" : NSStringFromRect(self.overlay.handle.frame)});
    snapshot(@"stashed-right");
    [window setFrameOrigin:NSMakePoint(NSMaxX(visibleRight) - NSWidth(window.frame) - 40, NSMinY(window.frame))];
  });
  after(3.4, ^{
    record(@"Chrome's move re-stashes", self.stashedEdge == ACPiPEdgeRight && fabs(NSMinX(window.frame) - (NSMaxX(visibleRight) - kPeek)) < 0.5, nil);
    self.overlay.handle.onClick();
  });
  after(4.6, ^{
    record(@"handle click brings it back", self.stashedEdge == ACPiPEdgeNone && self.overlay.handle.hidden &&
                                                fabs(NSMaxX(window.frame) - (NSMaxX(visibleRight) - kReturnMargin)) < 0.5,
           nil);
    dragTo(NSMinX(visibleLeft) - NSWidth(window.frame) * 0.7);
  });
  after(5.8, ^{
    record(@"drag past left edge stashes", self.stashedEdge == ACPiPEdgeLeft &&
                                                fabs(NSMaxX(window.frame) - (NSMinX(visibleLeft) + kPeek)) < 0.5 &&
                                                NSMinX(self.overlay.handle.frame) == NSWidth(self.overlay.bounds) - kPeek,
           @{@"handle" : NSStringFromRect(self.overlay.handle.frame)});
    snapshot(@"stashed-left");
    dragTo(NSMinX(visibleLeft) + 100);
  });
  after(7.0, ^{
    record(@"drag out of the stash", self.stashedEdge == ACPiPEdgeNone && fabs(NSMinX(window.frame) - (NSMinX(visibleLeft) + 100)) < 0.5, nil);
    NSArray *saved = [NSArray arrayWithContentsOfFile:[dir stringByAppendingPathComponent:@"Chromium/SolaraPictureInPicture.plist"]];
    NSRect frame = window.frame;
    CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame) - NSMaxY(frame);
    record(@"Chrome remembers where it was left",
           saved.count == 4 && [saved[0] intValue] == (int)NSMinX(frame) && [saved[1] intValue] == (int)top &&
               [saved[2] intValue] == (int)NSWidth(frame) && [saved[3] intValue] == (int)NSHeight(frame),
           @{@"saved" : saved ?: @[]});
    NSArray<NSString *> *titles = [[self menu].itemArray valueForKey:@"title"];
    record(@"the menu holds Back to Tab and floats the window", [titles isEqual:@[ @"Back to Tab" ]] && window.level == NSFloatingWindowLevel,
           @{@"menu" : titles, @"level" : @(window.level)});
    [window setFrame:NSInsetRect(start, 40, 22.5) display:YES];
  });
  after(7.6, ^{
    record(@"still rounded after a resize", rounded(), nil);
    [window setFrame:start display:YES];
  });
  after(8.2, ^{
    record(@"menu: Back to Tab", self.view != nil, nil);
    [self backToTab];
  });
  after(9.7, ^{
    record(@"PiP closed after Back to Tab", !window.visible, nil);
    write();
  });
}

- (void)runButtonSelfTest:(NSString *)button {
  NSWindow *window = _window;
  NSString *dir = [NSString stringWithUTF8String:getenv("SOLARA_DATA_DIR") ?: "/tmp"];
  const CGFloat width = NSWidth(window.frame);
  const CGFloat margin = width >= 400 ? kButtonMargin : width >= 280 ? 10 : 8;
  const CGFloat edge = margin + kButtonSize / 2;
  const CGFloat x = [button isEqual:@"close"]      ? width - edge
                    : [button isEqual:@"minimize"] ? width - margin - kCloseButtonWidth - kButtonGap - kButtonSize / 2
                                                   : edge;
  const BOOL onVideo = [@[ @"skipBack", @"skipForward", @"nudge" ] containsObject:button];
  const CGFloat videoX = [button isEqual:@"skipForward"] ? width * 5 / 6 : width / 6;
  NSPoint point = onVideo ? NSMakePoint(videoX, NSHeight(window.frame) / 2) : NSMakePoint(x, NSHeight(window.frame) - edge);
  if (!onVideo) {
    if (NSValue *glassPoint = [_overlay.chrome centerOfControl:button]) point = glassPoint.pointValue;
  }
  auto eventAt = [=](NSEventType type, NSPoint at) {
    return [NSEvent mouseEventWithType:type location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                          windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:type != NSEventTypeLeftMouseUp];
  };
  auto event = [=](NSEventType type) { return eventAt(type, point); };
  auto after = [](double seconds, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
  };
  after(1.5, ^{ [window.contentView mouseMoved:event(NSEventTypeMouseMoved)]; });
  after(2.1, ^{
    const BOOL prevents = PreventsActivation(window);
    const NSInteger activations = gActivations;
    const NSRect frameBefore = window.frame;
    [NSApp postEvent:event(NSEventTypeLeftMouseDown) atStart:NO];
    if ([button isEqual:@"nudge"]) [NSApp postEvent:eventAt(NSEventTypeLeftMouseDragged, NSMakePoint(point.x + 5, point.y)) atStart:NO];
    [NSApp postEvent:[button isEqual:@"nudge"] ? eventAt(NSEventTypeLeftMouseUp, NSMakePoint(point.x + 5, point.y)) : event(NSEventTypeLeftMouseUp)
             atStart:NO];
    after(1, ^{
      NSDictionary *result = @{
        @"button" : button,
        @"moved" : @(!NSEqualRects(frameBefore, window.frame)),
        @"closed" : @(!window.visible),
        @"point" : NSStringFromPoint(point),
        @"preventsActivation" : @(prevents),
        @"activations" : @(gActivations - activations),
        @"appActive" : @(NSApp.isActive),
      };
      NSLog(@"[pip-selftest] %@", result);
      [[NSJSONSerialization dataWithJSONObject:result options:0 error:nil]
          writeToFile:[dir stringByAppendingPathComponent:@"pip-button-selftest.json"]
           atomically:YES];
    });
  });
}

- (void)runHoverSelfTest {
  NSWindow *window = _window;
  NSString *dir = [NSString stringWithUTF8String:getenv("SOLARA_DATA_DIR") ?: "/tmp"];
  NSString *where = NSProcessInfo.processInfo.environment[@"SOLARA_PIP_HOVER"];
  CGFloat center = kButtonMargin + kButtonSize / 2;
  NSSize size = window.frame.size;
  NSPoint point = [where isEqual:@"close"]  ? NSMakePoint(size.width - center, size.height - center)
                  : [where isEqual:@"back"] ? NSMakePoint(center, size.height - center)
                                            : NSMakePoint(size.width / 2, size.height * 0.7);
  __weak NSWindow *weakWindow = window;
  NSTimer *timer = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) {
    NSWindow *strongWindow = weakWindow;
    if (!strongWindow.visible) return [t invalidate];
    NSEvent *move = [NSEvent mouseEventWithType:NSEventTypeMouseMoved location:point modifierFlags:0
                                      timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:strongWindow.windowNumber
                                        context:nil eventNumber:0 clickCount:0 pressure:0];
    [strongWindow.contentView mouseMoved:move];
  }];
  [NSRunLoop.currentRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
  NSDictionary *result = @{
    @"windowNumber" : @(window.windowNumber),
    @"frame" : NSStringFromRect(window.frame),
    @"hover" : where ?: @"video",
    @"cornerRadius" : @(window.contentView.layer.cornerRadius),
    @"masksToBounds" : @(window.contentView.layer.masksToBounds),
    @"opaque" : @(window.opaque),
  };
  [[NSJSONSerialization dataWithJSONObject:result options:0 error:nil] writeToFile:[dir stringByAppendingPathComponent:@"pip-hover.json"]
                                                                       atomically:YES];
}

@end

#if DEBUG
static const void *kZoomTestHitKey = &kZoomTestHitKey;
constexpr CGEventType kZoomTestGestureEvent = (CGEventType)29;
constexpr CGEventField kZoomTestHIDType = (CGEventField)110;
constexpr CGEventField kZoomTestMagnification = (CGEventField)113;
constexpr CGEventField kZoomTestPhase = (CGEventField)132;
constexpr int64_t kZoomTestHIDZoom = 8;

@interface ACPiPZoomTestEvent : NSEvent
@property (nonatomic, weak) NSWindow *testWindow;
@property (nonatomic) NSPoint testPoint;
@property (nonatomic) NSEventType testType;
@property (nonatomic) NSEventPhase testPhase;
@property (nonatomic) CGFloat testMagnification;
@property (nonatomic) CGFloat testDelta;
@property (nonatomic) NSEventModifierFlags testModifiers;
@property (nonatomic) NSInteger testHit;
@end

@implementation ACPiPZoomTestEvent
- (NSEventType)type { return _testType; }
- (NSWindow *)window { return _testWindow; }
- (NSInteger)windowNumber { return _testWindow.windowNumber; }
- (NSPoint)locationInWindow { return _testWindow ? [_testWindow convertPointFromScreen:_testPoint] : _testPoint; }
- (NSEventPhase)phase { return _testPhase; }
- (NSEventPhase)momentumPhase { return NSEventPhaseNone; }
- (CGFloat)magnification { return _testMagnification; }
- (CGFloat)scrollingDeltaY { return _testDelta; }
- (BOOL)hasPreciseScrollingDeltas { return YES; }
- (NSEventModifierFlags)modifierFlags { return _testModifiers; }
- (NSTimeInterval)timestamp { return NSProcessInfo.processInfo.systemUptime; }
@end
#endif

@interface ACPiPZoom : NSObject <NSGestureRecognizerDelegate>
+ (BOOL)handle:(NSEvent *)event;
+ (void)handleGlobal:(NSEvent *)event;
+ (void)installOn:(NSWindow *)window;
+ (BOOL)zooms:(NSWindow *)window;
+ (BOOL)enabled;
+ (instancetype)forWindow:(NSWindow *)window;
+ (NSPoint)screenPoint:(NSEvent *)event;
+ (NSInteger)hitFor:(NSEvent *)event point:(NSPoint)point;
+ (BOOL)route:(NSEvent *)event;
+ (BOOL)route:(NSEvent *)event source:(solaracore_pip_zoom::InputSource)source point:(NSPoint)point hit:(NSInteger)hit;
- (void)detach;
- (void)magnified:(NSMagnificationGestureRecognizer *)recognizer;
- (void)zoomBy:(double)factor at:(NSPoint)pointer ease:(BOOL)ease;
- (solaracore_pip_zoom::Size)minSize;
- (solaracore_pip_zoom::Size)maxSize;
- (solaracore_pip_zoom::Rect)visible;
#if DEBUG
+ (void)devCheckOnWindow:(NSWindow *)window kind:(NSString *)kind;
#endif
@end

@implementation ACPiPZoom {
  __weak NSWindow *_window;
  NSRect _last;
  double _width;
  double _aspect;
  double _target;
  NSPoint _pointer;
  NSTimer *_ease;
  NSMagnificationGestureRecognizer *_magnify;
  id _closeObserver;
#if DEBUG
  NSMutableArray *_testAttempts;
  NSMutableArray *_testActions;
#endif
}

static __weak NSWindow *gZoomGesture;
static solaracore_pip_zoom::ScrollSession gZoomScroll;

static NSView *ZoomEventRoot(NSWindow *window) {
  NSView *root = window.contentView;
  while (root.superview) root = root.superview;
  return root;
}

+ (BOOL)zooms:(NSWindow *)window {
  return [self zoomRefusal:window] == nil;
}

+ (NSString *)zoomRefusal:(NSWindow *)window {
  if (!window) return @"no window";
  if (!window.visible) return @"not visible";
  if (!(window.styleMask & NSWindowStyleMaskResizable)) return @"not resizable";
  ACPiPController *controller = [ACPiPController forWindow:window];
  if (controller) return controller.stashedEdge == ACPiPEdgeNone ? nil : @"stashed";
  if (IsChromeVideoPictureInPicture(window) || (IsChromeDocumentPictureInPicture(window) && IsChromeFloatingWindow(window))) return nil;
  return @"not a PiP window";
}

+ (BOOL)traces {
  static BOOL trace = getenv("SOLARA_PIP_ZOOM_TRACE") != nullptr;
  return trace;
}

+ (instancetype)forWindow:(NSWindow *)window {
  ACPiPZoom *zoom = objc_getAssociatedObject(window, kZoomKey);
  if (!zoom) {
    zoom = [[ACPiPZoom alloc] init];
    zoom->_window = window;
    objc_setAssociatedObject(window, kZoomKey, zoom, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak ACPiPZoom *weakZoom = zoom;
    zoom->_closeObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification
                                                                        object:window queue:nil
                                                                    usingBlock:^(NSNotification *) { [weakZoom detach]; }];
  }
  return zoom;
}

+ (void)installOn:(NSWindow *)window {
  ACPiPZoom *zoom = [self forWindow:window];
  if (!zoom->_magnify) {
    zoom->_magnify = [[NSMagnificationGestureRecognizer alloc] initWithTarget:zoom action:@selector(magnified:)];
    zoom->_magnify.delegate = zoom;
  }
  NSView *root = ZoomEventRoot(window);
  if (zoom->_magnify.view != root) {
    [zoom->_magnify.view removeGestureRecognizer:zoom->_magnify];
    [root addGestureRecognizer:zoom->_magnify];
  }
}

- (void)detach {
  [_ease invalidate];
  _ease = nil;
  [_magnify.view removeGestureRecognizer:_magnify];
  _magnify.delegate = nil;
  _magnify.target = nil;
  [NSNotificationCenter.defaultCenter removeObserver:_closeObserver];
  _closeObserver = nil;
  if (gZoomGesture == _window) {
    gZoomGesture = nil;
    gZoomScroll.Clear();
  }
  objc_setAssociatedObject(_window, kZoomKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (BOOL)gestureRecognizer:(NSGestureRecognizer *)recognizer shouldAttemptToRecognizeWithEvent:(NSEvent *)event {
  const NSPoint point = [ACPiPZoom screenPoint:event];
  const BOOL ownsHit = event.type == NSEventTypeDirectTouch || [ACPiPZoom hitFor:event point:point] == _window.windowNumber;
  const BOOL allowed = solaracore_pip_zoom::RoutesToPiP(solaracore_pip_zoom::InputSource::View, [ACPiPZoom enabled],
                                                      [ACPiPZoom zooms:_window], event.window == _window && ownsHit, false);
  if ([ACPiPZoom traces]) {
    const NSInteger hit = event.type == NSEventTypeDirectTouch ? _window.windowNumber : [ACPiPZoom hitFor:event point:point];
    NSWindow *hitWindow = hit > 0 ? [NSApp windowWithWindowNumber:hit] : nil;
    NSLog(@"[pip-zoom] recognizer type %lu phase %lu window %ld hit %ld (%@) enabled %d -> %@%@", (unsigned long)event.type,
          (unsigned long)(event.type == NSEventTypeMagnify || event.type == NSEventTypeScrollWheel ? event.phase : 0), (long)event.windowNumber,
          (long)hit, hitWindow ? hitWindow.className : @"another app's window", [ACPiPZoom enabled], allowed ? @"allowed" : @"refused",
          allowed ? @"" : [@": " stringByAppendingString:![ACPiPZoom enabled] ? @"zoom is off" : [ACPiPZoom zoomRefusal:_window] ?: (event.window != _window ? @"another window's event" : @"the hit is another window")]);
  }
#if DEBUG
  if (_testAttempts) {
    const NSEventPhase phase = event.type == NSEventTypeMagnify || event.type == NSEventTypeScrollWheel ? event.phase : NSEventPhaseNone;
    [_testAttempts addObject:@{@"type" : @(event.type), @"phase" : @(phase), @"windowNumber" : @(event.windowNumber),
                              @"allowed" : @(allowed)}];
  }
#endif
  return allowed;
}

- (BOOL)gestureRecognizerShouldBegin:(NSGestureRecognizer *)recognizer {
  return [ACPiPZoom enabled] && [ACPiPZoom zooms:_window];
}

- (void)magnified:(NSMagnificationGestureRecognizer *)recognizer {
  const double magnification = recognizer.magnification;
#if DEBUG
  [_testActions addObject:@{@"state" : @(recognizer.state), @"magnification" : @(magnification)}];
#endif
  recognizer.magnification = 0;
  if (recognizer.state == NSGestureRecognizerStateCancelled || recognizer.state == NSGestureRecognizerStateFailed ||
      ![ACPiPZoom enabled] || ![ACPiPZoom zooms:_window] || !std::isfinite(magnification)) return;
  [self zoomBy:solaracore_pip_zoom::MagnifyFactor(magnification)
            at:[_window convertPointToScreen:[recognizer locationInView:nil]] ease:NO];
}

+ (BOOL)handle:(NSEvent *)event {
  BOOL handled = [self route:event];
  if ([self traces])
    NSLog(@"[pip-zoom] type %lu window %ld (%@) cmd %d phase %lu/%lu dy %.2f precise %d mag %.3f -> %@ %@", (unsigned long)event.type,
          (long)event.windowNumber, event.window.className, (event.modifierFlags & NSEventModifierFlagCommand) != 0,
          (unsigned long)(event.type == NSEventTypeScrollWheel ? event.phase : 0),
          (unsigned long)(event.type == NSEventTypeScrollWheel ? event.momentumPhase : 0),
          event.type == NSEventTypeScrollWheel ? event.scrollingDeltaY : 0,
          event.type == NSEventTypeScrollWheel ? event.hasPreciseScrollingDeltas : 0,
          event.type == NSEventTypeMagnify ? event.magnification : 0, handled ? @"zoomed" : @"passed",
          NSStringFromRect(event.window.frame));
  return handled;
}

+ (NSInteger)hitFor:(NSEvent *)event point:(NSPoint)point {
#if DEBUG
  if (solaracore_host::Background()) {
    NSNumber *hit = objc_getAssociatedObject(event, kZoomTestHitKey);
    if (hit) return hit.integerValue;
    if ([event isKindOfClass:ACPiPZoomTestEvent.class]) return ((ACPiPZoomTestEvent *)event).testHit;
  }
#endif
  return [NSWindow windowNumberAtPoint:point belowWindowWithWindowNumber:0];
}

+ (void)handleGlobal:(NSEvent *)event {
  const NSPoint point = event.locationInWindow;
  const NSInteger hit = [self hitFor:event point:point];
  [self route:event source:solaracore_pip_zoom::InputSource::Global point:point hit:hit];
}

+ (BOOL)route:(NSEvent *)event {
  const NSPoint point = [self screenPoint:event];
  const NSInteger hit = [self hitFor:event point:point];
  return [self route:event source:solaracore_pip_zoom::InputSource::Local point:point hit:hit];
}

+ (BOOL)route:(NSEvent *)event source:(solaracore_pip_zoom::InputSource)source point:(NSPoint)point hit:(NSInteger)hit {
  if (event.type != NSEventTypeScrollWheel && event.type != NSEventTypeMagnify) return NO;
  NSWindow *window = hit > 0 ? [NSApp windowWithWindowNumber:hit] : nil;
  const BOOL eligible = [self zooms:window];
  const BOOL target = solaracore_pip_zoom::RoutesToPiP(source, [self enabled], eligible, event.window == window,
                                                     window && window.windowNumber == hit);
  if (event.type == NSEventTypeScrollWheel) {
    const NSEventPhase phase = event.phase, momentum = event.momentumPhase;
    using solaracore_pip_zoom::ScrollKind;
    ScrollKind kind = ScrollKind::Change;
    if ((phase & NSEventPhaseCancelled) || (momentum & NSEventPhaseCancelled)) kind = ScrollKind::Cancel;
    else if (momentum & NSEventPhaseEnded) kind = ScrollKind::MomentumEnd;
    else if (momentum & NSEventPhaseBegan) kind = ScrollKind::MomentumBegin;
    else if (momentum != NSEventPhaseNone) kind = ScrollKind::MomentumChange;
    else if (phase & (NSEventPhaseBegan | NSEventPhaseMayBegin)) kind = ScrollKind::Begin;
    else if (phase & NSEventPhaseEnded) kind = ScrollKind::End;
    else if (phase == NSEventPhaseNone) kind = ScrollKind::Wheel;
    if (kind == ScrollKind::Begin || kind == ScrollKind::Wheel) gZoomGesture = target ? window : nil;
    const BOOL command = (event.modifierFlags & NSEventModifierFlagCommand) != 0;
    if (!gZoomScroll.Handle(kind, target && gZoomGesture == window, command, event.timestamp)) {
      if (!target || kind == ScrollKind::Cancel || kind == ScrollKind::MomentumEnd) gZoomGesture = nil;
      return NO;
    }
    if (kind == ScrollKind::Cancel || kind == ScrollKind::MomentumEnd || kind == ScrollKind::Wheel) gZoomGesture = nil;
    if (event.scrollingDeltaY != 0)
      [[self forWindow:window] zoomBy:solaracore_pip_zoom::ScrollFactor(event.scrollingDeltaY, event.hasPreciseScrollingDeltas)
                                   at:point ease:!event.hasPreciseScrollingDeltas];
    return YES;
  }
  if (!target) return NO;
  if (source == solaracore_pip_zoom::InputSource::Local && event.window == window) [self installOn:window];
  ACPiPZoom *zoom = [self forWindow:window];
  if (source == solaracore_pip_zoom::InputSource::Local && event.window == window && zoom->_magnify.view)
    return NO;
  if (std::isfinite(event.magnification))
    [zoom zoomBy:solaracore_pip_zoom::MagnifyFactor(event.magnification) at:point ease:NO];
  return YES;
}

+ (NSPoint)screenPoint:(NSEvent *)event {
  return event.window ? [event.window convertPointToScreen:event.locationInWindow] : event.locationInWindow;
}

+ (BOOL)enabled {
  id value = [NSUserDefaults.standardUserDefaults objectForKey:kZoomDefault];
  return value ? [value boolValue] : YES;
}

#if DEBUG
+ (void)devCheckOnWindow:(NSWindow *)window kind:(NSString *)kind {
  if (!solaracore_host::Background()) return;
  NSString *path = [[NSString stringWithUTF8String:getenv("SOLARA_DATA_DIR")]
      stringByAppendingPathComponent:[NSString stringWithFormat:@"pip-zoom-%@.json", kind]];
  ACPiPZoom *zoom = objc_getAssociatedObject(window, kZoomKey);
  NSMutableArray *steps = [NSMutableArray array];
  NSMutableArray *windowEvents = [NSMutableArray array];
  NSMutableDictionary *limits = [NSMutableDictionary dictionary];
  if (zoom) {
    zoom->_testAttempts = [NSMutableArray array];
    zoom->_testActions = [NSMutableArray array];
  }
  const NSRect original = window.frame;
  const NSInteger activations = gActivations;
  id preference = [NSUserDefaults.standardUserDefaults objectForKey:kZoomDefault];
  void (^record)(NSString *, BOOL) = ^(NSString *name, BOOL pass) {
    [steps addObject:@{@"step" : name, @"pass" : @(pass && !NSRunningApplication.currentApplication.active && gActivations == activations),
                       @"frame" : NSStringFromRect(window.frame), @"systemAppActive" : @(NSRunningApplication.currentApplication.active)}];
  };
  void (^finish)(void) = ^{
    [window setFrame:original display:NO];
    if (preference) [NSUserDefaults.standardUserDefaults setObject:preference forKey:kZoomDefault];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:kZoomDefault];
    NSDictionary *result = @{@"inactive" : @(!NSRunningApplication.currentApplication.active), @"steps" : steps,
      @"inputPaths" : @[@"NSWindow.sendEvent (CGEvent-backed magnify; began/changed/ended; injected hit window)", @"global routing boundary (simulated topmost hit)"],
      @"initialFrame" : NSStringFromRect(original), @"restoredFrame" : NSStringFromRect(window.frame),
      @"activationAttempts" : @(gActivations - activations), @"simulationOnly" : @YES,
      @"windowEvents" : windowEvents, @"recognizerAttempts" : zoom ? zoom->_testAttempts : @[],
      @"recognizerActions" : zoom ? zoom->_testActions : @[], @"expectedLimits" : limits};
    if (zoom) {
      zoom->_testAttempts = nil;
      zoom->_testActions = nil;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted error:nil];
    [json writeToFile:path atomically:YES];
  };
  record(@"recognizer installed by PiP entry", zoom && zoom->_magnify.view == ZoomEventRoot(window));
  if (!zoom || !zoom->_magnify.view) return finish();
  [NSUserDefaults.standardUserDefaults setBool:YES forKey:kZoomDefault];
  const NSRect visible = ScreenFor(window.frame).visibleFrame;
  const double aspect = NSWidth(original) / MAX(NSHeight(original), 1);
  double low, high;
  solaracore_pip_zoom::WidthLimits(aspect, [zoom minSize], [zoom maxSize], [zoom visible], &low, &high);
  limits[@"originalAspect"] = @(aspect);
  limits[@"originalLow"] = @(low);
  limits[@"originalHigh"] = @(high);
  const double width = low + (high - low) * 0.3;
  NSRect initial = NSMakeRect(NSMidX(visible) - width / 2, NSMidY(visible) - width / aspect / 2, width, width / aspect);
  [window setFrame:initial display:NO];
  initial = window.frame;
  const NSPoint point = NSMakePoint(NSMinX(initial) + NSWidth(initial) * 0.35, NSMinY(initial) + NSHeight(initial) * 0.6);
  ACPiPZoomTestEvent *(^event)(NSEventType, NSEventPhase, double, BOOL, NSInteger) =
      ^ACPiPZoomTestEvent *(NSEventType type, NSEventPhase phase, double value, BOOL command, NSInteger hit) {
        ACPiPZoomTestEvent *item = [[ACPiPZoomTestEvent alloc] init];
        item.testWindow = type == NSEventTypeMagnify ? window : nil;
        item.testPoint = point;
        item.testType = type;
        item.testPhase = phase;
        item.testMagnification = value;
        item.testDelta = value;
        item.testModifiers = command ? NSEventModifierFlagCommand : 0;
        item.testHit = hit;
        return item;
      };
  void (^sendMagnify)(NSEventPhase, double) = ^(NSEventPhase phase, double magnification) {
    CGEventRef cg = CGEventCreate(nullptr);
    if (!cg) return record(@"native magnify event created", NO);
    const int64_t cgPhase = phase == NSEventPhaseBegan ? 1 : phase == NSEventPhaseChanged ? 2 : 4;
    CGEventSetType(cg, kZoomTestGestureEvent);
    CGEventSetIntegerValueField(cg, kZoomTestHIDType, kZoomTestHIDZoom);
    CGEventSetIntegerValueField(cg, kZoomTestPhase, cgPhase);
    CGEventSetDoubleValueField(cg, kZoomTestMagnification, magnification);
    CGEventSetIntegerValueField(cg, kTestCGWindowID, window.windowNumber);
    CGEventSetTimestamp(cg, (CGEventTimestamp)(NSProcessInfo.processInfo.systemUptime * NSEC_PER_SEC));
    CGEventSetLocation(cg, CGPointMake(point.x, NSMaxY(NSScreen.screens.firstObject.frame) - point.y));
    static auto setWindowLocation = (void (*)(CGEventRef, CGPoint))dlsym(RTLD_DEFAULT, "CGEventSetWindowLocation");
    const NSPoint local = [window convertPointFromScreen:point];
    if (setWindowLocation) setWindowLocation(cg, CGPointMake(local.x, NSHeight(window.frame) - local.y));
    NSEvent *item = [NSEvent eventWithCGEvent:cg];
    const CGEventType actualCGType = CGEventGetType(cg);
    const int64_t actualHIDType = CGEventGetIntegerValueField(cg, kZoomTestHIDType);
    const int64_t actualCGPhase = CGEventGetIntegerValueField(cg, kZoomTestPhase);
    const double actualCGMagnification = CGEventGetDoubleValueField(cg, kZoomTestMagnification);
    const BOOL nativeFields = actualCGType == kZoomTestGestureEvent && actualHIDType == kZoomTestHIDZoom &&
        actualCGPhase == cgPhase && fabs(actualCGMagnification - magnification) < 0.00001;
    CFRelease(cg);
    const NSEventPhase actualPhase = item.type == NSEventTypeMagnify ? item.phase : NSEventPhaseNone;
    const CGFloat actualMagnification = item.type == NSEventTypeMagnify ? item.magnification : 0;
    const BOOL valid = nativeFields && item.CGEvent && item.type == NSEventTypeMagnify && item.window == window &&
        actualPhase == phase && fabs(actualMagnification - magnification) < 0.00001 &&
        hypot(item.locationInWindow.x - local.x, item.locationInWindow.y - local.y) < 0.1;
    BOOL handled = NO;
    if (valid) {
      objc_setAssociatedObject(item, kZoomTestHitKey, @(window.windowNumber), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
      handled = [self handle:item];
    }
    NSView *hitRoot = ZoomEventRoot(window);
    const NSPoint hitPoint = hitRoot.superview ? [hitRoot.superview convertPoint:item.locationInWindow fromView:nil] : item.locationInWindow;
    NSView *hit = [hitRoot hitTest:hitPoint];
    const BOOL ancestor = hit && (hit == zoom->_magnify.view || [hit isDescendantOf:zoom->_magnify.view]);
    NSMutableDictionary *dispatch = [@{@"type" : @(item.type), @"phase" : @(actualPhase),
      @"magnification" : @(actualMagnification),
      @"windowNumber" : @(item.windowNumber), @"expectedWindowNumber" : @(window.windowNumber),
      @"locationInWindow" : NSStringFromPoint(item.locationInWindow), @"expectedLocationInWindow" : NSStringFromPoint(local),
      @"cgBacked" : @(item.CGEvent != nullptr), @"nativeFields" : @(nativeFields), @"valid" : @(valid),
      @"cgType" : @(actualCGType), @"hidType" : @(actualHIDType), @"cgPhase" : @(actualCGPhase),
      @"cgMagnification" : @(actualCGMagnification), @"expectedPhase" : @(phase), @"expectedMagnification" : @(magnification),
      @"hitRoot" : hitRoot.className ?: @"", @"hitView" : hit.className ?: @"", @"recognizerView" : zoom->_magnify.view.className ?: @"",
      @"recognizerAncestor" : @(ancestor), @"localMonitorConsumed" : @(handled),
      @"attemptsBefore" : @(zoom->_testAttempts.count), @"actionsBefore" : @(zoom->_testActions.count),
      @"stateBefore" : @(zoom->_magnify.state)} mutableCopy];
    [windowEvents addObject:dispatch];
    if (windowEvents.count == 1) {
      NSMutableArray *hierarchy = [NSMutableArray array];
      NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:hitRoot];
      for (NSUInteger index = 0; index < views.count && index < 64; ++index) {
        NSView *view = views[index];
        const NSUInteger parent = [views indexOfObjectIdenticalTo:view.superview];
        [hierarchy addObject:@{@"class" : view.className, @"frame" : NSStringFromRect(view.frame),
                              @"parent" : @(parent == NSNotFound ? -1 : (NSInteger)parent), @"hidden" : @(view.hidden),
                              @"hit" : @(view == hit), @"recognizer" : @(view == zoom->_magnify.view)}];
        [views addObjectsFromArray:view.subviews];
      }
      dispatch[@"hierarchy"] = hierarchy;
    }
    if (valid && !handled) [window sendEvent:item];
    dispatch[@"attemptsAfter"] = @(zoom->_testAttempts.count);
    dispatch[@"actionsAfter"] = @(zoom->_testActions.count);
    dispatch[@"stateAfter"] = @(zoom->_magnify.state);
    record(@"native magnify targets PiP hit view", valid && ancestor && !handled);
  };
  NSMutableArray<dispatch_block_t> *operations = [NSMutableArray array];
  auto enqueue = [operations](dispatch_block_t block) { [operations addObject:[block copy]]; };
  enqueue(^{
    record(@"local monitor delegates to installed recognizer", ![self handle:event(NSEventTypeMagnify, NSEventPhaseChanged, -0.12, NO, window.windowNumber)]);
    sendMagnify(NSEventPhaseBegan, 0);
  });
  enqueue(^{ sendMagnify(NSEventPhaseChanged, -0.12); });
  enqueue(^{ sendMagnify(NSEventPhaseEnded, 0); });
  __block NSRect shrunk;
  enqueue(^{
    shrunk = window.frame;
    record(@"window magnify reaches installed recognizer", zoom->_testAttempts.count > 0 && zoom->_testActions.count > 0);
    record(@"inactive window pinch shrinks once", fabs(NSWidth(shrunk) - NSWidth(initial) * 0.88) <= 1);
    record(@"pinch keeps the pointer anchor", fabs((point.x - NSMinX(shrunk)) / NSWidth(shrunk) - 0.35) < 0.01 &&
           fabs((point.y - NSMinY(shrunk)) / NSHeight(shrunk) - 0.6) < 0.01);
  });
  __block NSUInteger recoveryAttempts, recoveryActions;
  enqueue(^{
    recoveryAttempts = zoom->_testAttempts.count;
    recoveryActions = zoom->_testActions.count;
    [zoom->_magnify.view removeGestureRecognizer:zoom->_magnify];
    sendMagnify(NSEventPhaseBegan, 0);
    record(@"local monitor restores detached recognizer before dispatch", zoom->_magnify.view == ZoomEventRoot(window));
  });
  enqueue(^{ sendMagnify(NSEventPhaseChanged, 0.15); });
  enqueue(^{ sendMagnify(NSEventPhaseEnded, 0); });
  enqueue(^{
    record(@"restored recognizer receives spread callbacks", zoom->_testAttempts.count > recoveryAttempts && zoom->_testActions.count > recoveryActions);
    record(@"inactive window spread grows", NSWidth(window.frame) > NSWidth(shrunk));
    NSRect before = window.frame;
    ACPiPZoomTestEvent *magnify = event(NSEventTypeMagnify, NSEventPhaseChanged, -0.08, NO, window.windowNumber);
    magnify.testWindow = nil;
    [self handleGlobal:magnify];
    record(@"global inactive pinch routes to topmost PiP", NSWidth(window.frame) < NSWidth(before));
    before = window.frame;
    magnify.testHit = NSIntegerMax;
    [self handleGlobal:magnify];
    record(@"foreign topmost window passes through", NSEqualRects(before, window.frame));
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kZoomDefault];
    magnify.testHit = window.windowNumber;
    [self handleGlobal:magnify];
    record(@"disabled zoom passes through", NSEqualRects(before, window.frame));
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:kZoomDefault];
    [self handleGlobal:event(NSEventTypeScrollWheel, NSEventPhaseBegan, 0, YES, window.windowNumber)];
    [self handleGlobal:event(NSEventTypeScrollWheel, NSEventPhaseChanged, 12, NO, window.windowNumber)];
    [self handleGlobal:event(NSEventTypeScrollWheel, NSEventPhaseEnded, 0, NO, window.windowNumber)];
    record(@"inactive command-scroll grows after modifier release", NSWidth(window.frame) > NSWidth(before));
    before = window.frame;
    [self handleGlobal:event(NSEventTypeScrollWheel, NSEventPhaseChanged, 12, NO, window.windowNumber)];
    record(@"ended scroll does not own a later gesture", NSEqualRects(before, window.frame));
    const double currentAspect = zoom->_aspect;
    double currentLow, currentHigh;
    solaracore_pip_zoom::WidthLimits(currentAspect, [zoom minSize], [zoom maxSize], [zoom visible], &currentLow, &currentHigh);
    limits[@"initialAspect"] = @(NSWidth(initial) / MAX(NSHeight(initial), 1));
    limits[@"aspect"] = @(currentAspect);
    limits[@"low"] = @(currentLow);
    limits[@"high"] = @(currentHigh);
    const solaracore_pip_zoom::Rect currentVisible = [zoom visible];
    limits[@"visible"] = NSStringFromRect(NSMakeRect(currentVisible.x, currentVisible.y, currentVisible.w, currentVisible.h));
    limits[@"minSize"] = NSStringFromSize(window.contentMinSize);
    limits[@"maxSize"] = NSStringFromSize(window.contentMaxSize);
    ACPiPZoomTestEvent *limit = event(NSEventTypeMagnify, NSEventPhaseChanged, -100, NO, window.windowNumber);
    limit.testWindow = nil;
    [self handleGlobal:limit];
    record(@"pinch clamps to existing minimum", fabs(NSWidth(window.frame) - ceil(currentLow)) <= 1);
    limit.testMagnification = 1000;
    [self handleGlobal:limit];
    record(@"spread clamps to existing maximum", fabs(NSWidth(window.frame) - floor(currentHigh)) <= 1);
    gZoomGesture = nil;
    gZoomScroll.Clear();
    finish();
  });
  __block NSUInteger index = 0;
  __block dispatch_block_t advance;
  advance = ^{
    if (index == operations.count) { advance = nil; return; }
    dispatch_block_t operation = operations[index++];
    operation();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), advance);
  };
  dispatch_async(dispatch_get_main_queue(), advance);
}
#endif

- (void)zoomBy:(double)factor at:(NSPoint)pointer ease:(BOOL)ease {
  NSWindow *window = _window;
  [[ACPiPController forWindow:window] stopMotion];
  NSRect frame = window.frame;
  if (!NSEqualRects(frame, _last) || _width <= 0) {
    double aspect = NSWidth(frame) / MAX(NSHeight(frame), 1);
    if (!(_aspect > 0 && fabs(NSWidth(frame) / _aspect - NSHeight(frame)) <= 1)) _aspect = aspect;
    _width = NSWidth(frame), _target = 0;
    [_ease invalidate], _ease = nil;
  }
  _pointer = pointer;
  if (!ease) {
    [_ease invalidate], _ease = nil, _target = 0;
    return [self step:factor];
  }
  double low, high;
  solaracore_pip_zoom::WidthLimits(_aspect, [self minSize], [self maxSize], [self visible], &low, &high);
  _target = MIN(MAX((_target > 0 ? _target : _width) * factor, low), high);
  if (_ease) return;
  __weak ACPiPZoom *weakSelf = self;
  _ease = [NSTimer timerWithTimeInterval:1.0 / 120 repeats:YES block:^(NSTimer *timer) {
    ACPiPZoom *strongSelf = weakSelf;
    if (!strongSelf || !strongSelf->_window.visible || !NSEqualRects(strongSelf->_window.frame, strongSelf->_last)) {
      if (strongSelf) strongSelf->_ease = nil, strongSelf->_target = 0;
      return [timer invalidate];
    }
    double width = strongSelf->_width, target = strongSelf->_target;
    BOOL done = fabs(target - width) < 0.25;
    [strongSelf step:(done ? target : width + (target - width) * 0.25) / width];
    if (!done) return;
    strongSelf->_ease = nil, strongSelf->_target = 0;
    [timer invalidate];
  }];
  [NSRunLoop.currentRunLoop addTimer:_ease forMode:NSRunLoopCommonModes];
  _last = frame;
}

- (solaracore_pip_zoom::Size)minSize {
  NSSize size = _window.contentMinSize;
  return {size.width, size.height};
}

- (solaracore_pip_zoom::Size)maxSize {
  NSSize size = _window.contentMaxSize;
  return {size.width > 0 ? size.width : CGFLOAT_MAX, size.height > 0 ? size.height : CGFLOAT_MAX};
}

- (solaracore_pip_zoom::Rect)visible {
  NSRect visible = ScreenFor(_window.frame).visibleFrame;
  return {NSMinX(visible), NSMinY(visible), NSWidth(visible), NSHeight(visible)};
}

- (void)step:(double)factor {
  NSWindow *window = _window;
  NSRect frame = window.frame;
  solaracore_pip_zoom::Result result = solaracore_pip_zoom::Zoom(
      {NSMinX(frame), NSMinY(frame), NSWidth(frame), NSHeight(frame)}, _width, _aspect, factor, {_pointer.x, _pointer.y},
      [self visible], [self minSize], [self maxSize]);
  _width = result.width;
  NSRect next = NSMakeRect(result.frame.x, result.frame.y, result.frame.w, result.frame.h);
  if (!NSEqualRects(next, frame)) [window setFrame:next display:YES];
  _last = window.frame;
}

@end

namespace solaracore_pip {

namespace {

void InstallMenuMonitor() {
  static id monitor;
  if (monitor) return;
  monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRightMouseDown
                                                  handler:^NSEvent *(NSEvent *event) {
                                                    ACPiPController *controller =
                                                        event.window ? [ACPiPController forWindow:event.window] : nil;
                                                    if (!controller) return event;
                                                    [NSMenu popUpContextMenu:[controller menu] withEvent:event forView:controller.overlay];
                                                    return nil;
                                                  }];
}

NSPoint ScreenLocation(NSEvent *event) {
  CGPoint point = CGEventGetLocation(event.CGEvent);
  return NSMakePoint(point.x, NSMaxY(NSScreen.screens.firstObject.frame) - point.y);
}

BOOL InResizeZone(NSWindow *window, NSEvent *event) {
  return [window respondsToSelector:@selector(_resizeDirectionForMouseLocation:)] &&
         [window _resizeDirectionForMouseLocation:event.locationInWindow] != -1;
}

NSView *ChromeControlAt(NSWindow *window, NSEvent *event) {
  ACPiPOverlay *overlay = window ? [ACPiPController forWindow:window].overlay : nil;
  if (!overlay.chrome || InResizeZone(window, event)) return nil;
  return [overlay.chrome targetAt:[overlay convertPoint:event.locationInWindow fromView:nil]];
}

BOOL GrabsWindowBackground(NSWindow *window, NSEvent *event) {
  if (!window || ![ACPiPController forWindow:window] || (event.modifierFlags & NSEventModifierFlagControl)) return NO;
  if (event.clickCount > 1 && !solaracore_pip_throw::InSideThird(event.locationInWindow.x, NSWidth(window.frame))) return NO;
  if (InResizeZone(window, event)) return NO;
  NSView *frameView = window.contentView.superview;
  return frameView && [frameView hitTest:event.locationInWindow] == frameView;
}

__weak NSWindow *gDragged;
__weak NSView *gPressedChrome;
NSPoint gLastMouse;
NSPoint gPressMouse;
NSTimeInterval gPressTime = 0;
double gMovedSincePress = 0;
CGFloat gPressWindowX = 0;
NSPoint gGrabLocal;
__weak NSScreen *gDragHome;
std::vector<solaracore_pip_throw::Sample> gDragSamples;

void SampleDrag(NSEvent *event, NSPoint mouse) {
  if (gDragSamples.size() >= 64) gDragSamples.erase(gDragSamples.begin(), gDragSamples.begin() + 32);
  gDragSamples.push_back({event.timestamp, mouse.x, mouse.y});
}

void InstallDragMonitor() {
  static id monitor;
  if (monitor) return;
  monitor = [NSEvent
      addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp
                                   handler:^NSEvent *(NSEvent *event) {
                                     if (event.type == NSEventTypeLeftMouseDown) {
                                       NSWindow *window = event.window;
                                       gPressedChrome = ChromeControlAt(window, event);
                                       if (NSView *control = gPressedChrome) {
                                         gDragged = nil;
                                         [control mouseDown:event];
                                         return nil;
                                       }
                                       gDragged = GrabsWindowBackground(window, event) ? window : nil;
                                       if (!gDragged) return event;
                                       [ACPiPController abandonSwipeOn:window];
                                       [[ACPiPController forWindow:window] stopMotion];
                                       NSPoint mouse = ScreenLocation(event);
                                       gLastMouse = mouse;
                                       gPressMouse = mouse;
                                       gPressTime = event.timestamp;
                                       gPressWindowX = event.locationInWindow.x;
                                       gMovedSincePress = 0;
                                       gGrabLocal = NSMakePoint(mouse.x - NSMinX(window.frame), mouse.y - NSMinY(window.frame));
                                       gDragHome = [[ACPiPController forWindow:window] gestureHome];
                                       gDragSamples.clear();
                                       SampleDrag(event, mouse);
                                       return nil;
                                     }
                                     if (NSView *control = gPressedChrome) {
                                       if (event.type == NSEventTypeLeftMouseUp) {
                                         gPressedChrome = nil;
                                         [control mouseUp:event];
                                       } else {
                                         [control mouseDragged:event];
                                       }
                                       return nil;
                                     }
                                     NSWindow *window = gDragged;
                                     if (!window) return event;
                                     if (event.type == NSEventTypeLeftMouseUp) {
                                       gDragged = nil;
                                       const auto skip = solaracore_pip_throw::ClickSkip(gPressWindowX, NSWidth(window.frame), gMovedSincePress,
                                                                                         event.timestamp - gPressTime);
                                       if (skip != solaracore_pip_throw::kNoSkip) {
                                         gDragSamples.clear();
                                         if ([SolaraCoreEngine respondsToSelector:@selector(skipPictureInPicture:)])
                                           [SolaraCoreEngine skipPictureInPicture:skip == solaracore_pip_throw::kSkipForward];
                                         return nil;
                                       }
                                       const NSPoint grabbed = NSMakePoint(NSMinX(window.frame) + gGrabLocal.x, NSMinY(window.frame) + gGrabLocal.y);
                                       const auto velocity = solaracore_pip_throw::ReleaseVelocity(
                                           gDragSamples.data(), (int)gDragSamples.size(), event.timestamp);
                                       gDragSamples.clear();
                                       [[ACPiPController forWindow:window] dragReleasedAt:grabbed
                                                                                 velocity:NSMakePoint(velocity.x, velocity.y)];
                                       return nil;
                                     }
                                     NSPoint mouse = ScreenLocation(event);
                                     SampleDrag(event, mouse);
                                     gMovedSincePress = std::max(gMovedSincePress, std::hypot(mouse.x - gPressMouse.x, mouse.y - gPressMouse.y));
                                     if (gMovedSincePress < solaracore_pip_throw::kClickSlop) return nil;
                                     const auto screens = ThrowScreens();
                                     const auto next = solaracore_pip_throw::DragStep(
                                         ThrowRect(window.frame), {mouse.x - gLastMouse.x, mouse.y - gLastMouse.y}, screens.data(),
                                         (int)screens.size(), ScreenIndex(gDragHome));
                                     gLastMouse = mouse;
                                     [window setFrameOrigin:NSMakePoint(next.x, next.y)];
                                     return nil;
                                   }];
}

void InstallZoomMonitor() {
  static id monitor, globalMonitor;
  if (!monitor)
    monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel | NSEventMaskMagnify
                                                   handler:^NSEvent *(NSEvent *event) {
                                                     return [ACPiPController handleSwipe:event] || [ACPiPZoom handle:event] ? nil : event;
                                                   }];
  if (!globalMonitor)
    globalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskScrollWheel | NSEventMaskMagnify
                                                         handler:^(NSEvent *event) { [ACPiPZoom handleGlobal:event]; }];
}

bool Attach(SolaraCoreWebView *view, NSString *host) {
  for (NSWindow *window in NSApp.windows) {
    ACPiPController *controller = [ACPiPController forWindow:window];
    if (!IsChromeVideoPictureInPicture(window) && !(controller && window.visible)) continue;
    if (!window.hasShadow) continue;
    if (controller.view && controller.view.browserId != view.browserId) continue;
    BOOL fresh = !controller;
    if (fresh) controller = [[ACPiPController alloc] initWithWindow:window];
    controller.view = view;
    controller.host = host;
    [controller installChrome];
    [controller roundCorners];
    PreventActivation(window);
    ShowInFullScreenSpaces(window);
    if (solaracore_host::Background()) {
      if (!getenv("SOLARA_DRAW_WINDOWS")) window.alphaValue = 0;
      window.ignoresMouseEvents = YES;
    }
    InstallMenuMonitor();
    InstallDragMonitor();
    InstallZoomMonitor();
    [ACPiPZoom installOn:window];
    NSString *selfTest = NSProcessInfo.processInfo.environment[@"SOLARA_PIP_SELFTEST"];
    if (fresh && [@[ @"close", @"minimize", @"backToTab", @"skipBack", @"skipForward", @"nudge" ] containsObject:selfTest]) [controller runButtonSelfTest:selfTest];
    else if (fresh && [selfTest isEqual:@"hover"]) [controller runHoverSelfTest];
    else if (fresh && selfTest) [controller runSelfTest];
    return true;
  }
  return false;
}

}

static SolaraPictureInPictureChrome *CaptionChrome(SolaraCoreWebView *view) {
  for (NSWindow *window in NSApp.windows) {
    ACPiPController *controller = [ACPiPController forWindow:window];
    if (controller.view == view && window.visible) return controller.overlay.chrome;
  }
  return nil;
}

void ClearCaptions(SolaraCoreWebView *view) {
  [CaptionChrome(view) clearCaptions];
}

void CaptionReceived(SolaraCoreWebView *view, NSString *text, BOOL enabled, NSString *request, NSString *frame, double position, double duration) {
  [CaptionChrome(view) receiveCaption:text enabled:enabled request:request frame:frame position:position duration:duration];
}

void WatchZoom() { InstallZoomMonitor(); }

void DocumentEntered() {
  InstallZoomMonitor();
  __block int tries = 0;
  __block int found = 0;
  __block void (^look)(void);
  look = ^{
    for (NSWindow *window in NSApp.windows) {
      if (!IsChromeDocumentPictureInPicture(window) || !IsChromeFloatingWindow(window)) continue;
      ShowInFullScreenSpaces(window);
      [ACPiPZoom installOn:window];
      ++found;
    }
    if (found || ++tries >= 20) {
      look = nil;
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), look);
  };
  look();
}

namespace {

BOOL UserActedOnDocumentPictureInPicture() {
  NSEvent *event = NSApp.currentEvent;
  if (event.type != NSEventTypeLeftMouseUp && event.type != NSEventTypeKeyDown) return NO;
  return event.window && IsChromeDocumentPictureInPicture(event.window);
}

}

void TabRequestedActivation(SolaraCoreWebView *view, NSString *reason) {
  for (NSWindow *window in NSApp.windows)
    if ([ACPiPController forWindow:window].view == view && window.visible && !window.hasShadow)
      return ActivateApp(@"Back to Tab (Chrome's button)");
  if ([reason isEqual:@"pictureInPicture"] && UserActedOnDocumentPictureInPicture())
    ActivateApp(@"Back to Tab (document Picture in Picture)");
}

void VideoEntered(SolaraCoreWebView *view, NSString *host) {
  __block int tries = 0;
  __block void (^look)(void);
  __weak SolaraCoreWebView *weakView = view;
  look = ^{
    SolaraCoreWebView *strongView = weakView;
    if (!strongView || Attach(strongView, host) || ++tries >= 20) {
      look = nil;
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), look);
  };
  look();
}

}

namespace {

id FindBackToTabButton(id element, int depth) {
  if (!element || depth > 12) return nil;
  if ([element respondsToSelector:@selector(accessibilityRole)] && [[element accessibilityRole] isEqual:NSAccessibilityButtonRole]) {
    NSString *name = [[NSString stringWithFormat:@"%@ %@ %@", [element accessibilityLabel] ?: @"", [element accessibilityTitle] ?: @"",
                                                 [element accessibilityHelp] ?: @""] lowercaseString];
    if ([name containsString:@"back to tab"]) return element;
  }
  if (![element respondsToSelector:@selector(accessibilityChildren)]) return nil;
  for (id child in [element accessibilityChildren])
    if (id found = FindBackToTabButton(child, depth + 1)) return found;
  return nil;
}

NSDictionary *CheckPictureInPicturePlacement(NSWindow *window) {
  NSMutableArray *steps = [NSMutableArray array];
  NSArray<NSScreen *> *screens = NSScreen.screens;
  NSScreen *target = screens.count > 1 ? screens[1] : screens.firstObject;
  if (!target) return @{@"steps" : @[@{@"step" : @"connected display", @"pass" : @NO}], @"secondDisplay" : @NO};
  const NSRect initial = window.frame;
  NSRect placed = initial;
  placed.origin = NSMakePoint(NSMidX(target.visibleFrame) - NSWidth(placed) / 2,
                             NSMidY(target.visibleFrame) - NSHeight(placed) / 2);
  [window setFrame:placed display:NO];
  placed = window.frame;
  const NSNumber *displayID = target.deviceDescription[@"NSScreenNumber"];
  const NSInteger level = window.level;
  const NSWindowCollectionBehavior behavior = window.collectionBehavior;
  const NSInteger activations = gActivations;
  auto record = [&](NSString *name) {
    NSNumber *actual = ScreenFor(window.frame).deviceDescription[@"NSScreenNumber"];
    const BOOL pass = NSEqualRects(window.frame, placed) && [actual isEqual:displayID] &&
                      window.level == level && window.collectionBehavior == behavior &&
                      !NSRunningApplication.currentApplication.active && activations == gActivations;
    [steps addObject:@{@"step" : name, @"pass" : @(pass), @"frame" : NSStringFromRect(window.frame),
                       @"screenID" : actual ?: @0, @"level" : @(window.level),
                       @"systemAppActive" : @(NSRunningApplication.currentApplication.active),
                       @"activationAttempts" : @(gActivations - activations),
                       @"collectionBehavior" : @(window.collectionBehavior)}];
  };
  record(@"moved to chosen display");
  [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidChangeScreenNotification object:window];
  record(@"window screen change notification");
  [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
  record(@"simulated Space change");
  [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:NSApp];
  record(@"simulated application activation notification");
  [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidChangeScreenParametersNotification object:NSApp];
  record(@"unchanged display configuration notification");
  return @{@"steps" : steps, @"secondDisplay" : @(screens.count > 1), @"displayCount" : @(screens.count),
           @"chosenScreenID" : displayID ?: @0, @"initialFrame" : NSStringFromRect(initial),
           @"placedFrame" : NSStringFromRect(placed), @"simulationOnly" : @YES};
}

NSString *ClickDocumentBackToTab() {
  NSWindow *window = nil;
  for (NSWindow *candidate in NSApp.windows)
    if (candidate.visible && IsChromeDocumentPictureInPicture(candidate)) window = candidate;
  if (!window) return @"no document window";
  id button = FindBackToTabButton(window, 0);
  if (!button) return @"no Back to Tab button";
  const NSRect frame = [window convertRectFromScreen:[button accessibilityFrame]];
  const NSPoint point = NSMakePoint(NSMidX(frame), NSMidY(frame));
  auto event = [=](NSEventType type) {
    return [NSEvent mouseEventWithType:type location:point modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                          windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:type == NSEventTypeLeftMouseDown];
  };
  [window.contentView mouseMoved:event(NSEventTypeMouseMoved)];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    [NSApp postEvent:event(NSEventTypeLeftMouseDown) atStart:NO];
    [NSApp postEvent:event(NSEventTypeLeftMouseUp) atStart:NO];
  });
  return [@"started " stringByAppendingString:NSStringFromPoint(point)];
}

}

@implementation SolaraCoreWebView (PictureInPictureDev)

+ (NSArray<NSDictionary<NSString *, id> *> *)devPictureInPicture {
  NSMutableArray *list = [NSMutableArray array];
  for (NSWindow *window in NSApp.windows) {
    ACPiPController *controller = [ACPiPController forWindow:window];
    if (!controller && !(window.visible && window.level >= NSFloatingWindowLevel) && !IsChromeDocumentPictureInPicture(window))
      continue;
    CALayer *content = window.contentView.layer;
    NSMutableDictionary *entry = [@{
      @"window" : @(window.windowNumber),
      @"class" : NSStringFromClass(window.class),
      @"title" : window.title ?: @"",
      @"video" : @(IsChromeVideoPictureInPicture(window) || (controller && window.visible && !ShowsPage(window.contentView))),
      @"document" : @(IsChromeDocumentPictureInPicture(window)),
      @"fullScreenAuxiliary" : @((window.collectionBehavior & NSWindowCollectionBehaviorFullScreenAuxiliary) != 0),
      @"allSpaces" : @((window.collectionBehavior & NSWindowCollectionBehaviorCanJoinAllSpaces) != 0),
      @"activationIndependent" : @([window respondsToSelector:@selector(activationIndependence)] && [window activationIndependence]),
      @"canJoinAllApplications" : @((window.collectionBehavior & NSWindowCollectionBehaviorCanJoinAllApplications) != 0),
      @"stationary" : @((window.collectionBehavior & NSWindowCollectionBehaviorStationary) != 0),
      @"disallowsTiling" : @((window.collectionBehavior & NSWindowCollectionBehaviorFullScreenDisallowsTiling) != 0),
      @"collectionBehavior" : @(window.collectionBehavior),
      @"excludesWindowsMenu" : @(window.excludedFromWindowsMenu),
      @"role" : window.accessibilityRole ?: @"",
      @"subrole" : window.accessibilitySubrole ?: @"",
      @"positionWritable" : @([window accessibilityIsAttributeSettable:NSAccessibilityPositionAttribute]),
      @"sizeWritable" : @([window accessibilityIsAttributeSettable:NSAccessibilitySizeAttribute]),
      @"screenID" : ScreenFor(window.frame).deviceDescription[@"NSScreenNumber"] ?: @0,
      @"screenFrame" : NSStringFromRect(ScreenFor(window.frame).frame),
      @"frame" : NSStringFromRect(window.frame),
      @"visible" : @(window.visible),
      @"alpha" : @(window.alphaValue),
      @"ignoresMouseEvents" : @(window.ignoresMouseEvents),
      @"level" : @(window.level),
      @"styled" : @(controller != nil),
      @"rounded" : @(content.cornerRadius > 0 && content.masksToBounds && !window.opaque),
      @"rim" : @(controller.overlay.layer.borderWidth),
      @"stashed" : @(controller.stashedEdge),
      @"host" : controller.host ?: @"",
      @"backToTab" : @(controller.view != nil),
      @"minSize" : NSStringFromSize(window.contentMinSize),
      @"maxSize" : NSStringFromSize(window.contentMaxSize),
      @"resizable" : @((window.styleMask & NSWindowStyleMaskResizable) != 0),
      @"visibleFrame" : NSStringFromRect(ScreenFor(window.frame).visibleFrame),
    } mutableCopy];
#if DEBUG
    for (NSString *key in @[ @"_shadowRadius", @"_shadowOffset" ])
      if ([window respondsToSelector:NSSelectorFromString(key)])
        entry[[key substringFromIndex:1]] = NSStringFromSize([[window valueForKey:key] sizeValue]);
#endif
    [list addObject:entry];
  }
  return list;
}

+ (NSString *)devPictureInPictureAction:(NSString *)action {
#if DEBUG
  if ([action hasPrefix:@"zoom:"] && solaracore_host::Background()) {
    NSString *kind = [action substringFromIndex:5];
    const BOOL document = [kind isEqual:@"document"];
    for (NSWindow *window in NSApp.windows) {
      const BOOL video = IsChromeVideoPictureInPicture(window) || ([ACPiPController forWindow:window] && !ShowsPage(window.contentView));
      if (!window.visible || (document ? !IsChromeDocumentPictureInPicture(window) : !video)) continue;
      [ACPiPZoom devCheckOnWindow:window kind:kind];
      return @"started";
    }
    return @"";
  }
#endif
  if ([action hasPrefix:@"placement:"]) {
    const BOOL document = [[action substringFromIndex:10] isEqual:@"document"];
    for (NSWindow *window in NSApp.windows) {
      if (!window.visible || (document ? !IsChromeDocumentPictureInPicture(window) : ![ACPiPController forWindow:window])) continue;
      NSData *json = [NSJSONSerialization dataWithJSONObject:CheckPictureInPicturePlacement(window) options:0 error:nil];
      return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"";
    }
    return @"";
  }
  if ([action isEqual:@"documentBackToTab"]) return ClickDocumentBackToTab();
  if ([action hasPrefix:@"documentSnapshot:"]) {
    for (NSWindow *window in NSApp.windows)
      if (window.visible && IsChromeDocumentPictureInPicture(window)) return SnapshotPictureInPictureWindow(window, [action substringFromIndex:17]);
    return @"";
  }
  ACPiPController *controller = nil;
  for (NSWindow *window in NSApp.windows)
    if ([ACPiPController forWindow:window] && window.visible) controller = [ACPiPController forWindow:window];
  if (!controller) return @"";
#if DEBUG
  if (solaracore_host::Background() && ([action isEqualToString:@"chrome"] || [action hasPrefix:@"chrome:"])) {
    SolaraPictureInPictureChrome *chrome = controller.overlay.chrome;
    if (!chrome) return @"";
    NSString *const pressPrefix = @"chrome:press:";
    if ([action hasPrefix:pressPrefix]) {
      NSValue *value = [chrome centerOfControl:[action substringFromIndex:pressPrefix.length]];
      NSWindow *window = controller.window;
      if (!value || [controller.overlay hitTest:[controller.overlay.superview convertPoint:value.pointValue fromView:nil]] == nil) {
        NSData *json = [NSJSONSerialization dataWithJSONObject:[chrome inspect:@""] ?: @{} options:0 error:nil];
        return [NSString stringWithFormat:@"%@ %@", value ? @"missed" : @"hidden", [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]];
      }
      for (NSNumber *type in @[@(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp)]) {
        NSEvent *event = [NSEvent mouseEventWithType:(NSEventType)type.unsignedIntegerValue
                                          location:value.pointValue
                                     modifierFlags:0
                                         timestamp:NSProcessInfo.processInfo.systemUptime
                                      windowNumber:window.windowNumber
                                           context:nil eventNumber:0 clickCount:1
                                          pressure:type.unsignedIntegerValue == NSEventTypeLeftMouseDown ? 1 : 0];
        [NSApp postEvent:event atStart:NO];
      }
      return @"clicked";
    }
    NSArray<NSString *> *parts = [action componentsSeparatedByString:@":"];
    if (parts.count == 3 && ([parts[1] isEqual:@"scrub"] || [parts[1] isEqual:@"video"])) {
      NSWindow *window = controller.window;
      NSMutableArray<NSValue *> *points = [NSMutableArray array];
      if ([parts[1] isEqual:@"scrub"]) {
        for (NSString *value in [parts[2] componentsSeparatedByString:@","]) {
          NSValue *point = [chrome seekPoint:value.doubleValue];
          if (!point) return @"hidden";
          [points addObject:point];
        }
      } else {
        CGFloat fraction = [parts[2] isEqual:@"left"] ? 1.0 / 6 : 5.0 / 6;
        [points addObject:[NSValue valueWithPoint:NSMakePoint(NSWidth(window.frame) * fraction, NSHeight(window.frame) / 2)]];
      }
      for (NSUInteger index = 0; index <= points.count; ++index) {
        NSEventType type = index == 0 ? NSEventTypeLeftMouseDown :
            index == points.count ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDragged;
        NSEvent *event = [NSEvent mouseEventWithType:type
                                          location:points[MIN(index, points.count - 1)].pointValue
                                     modifierFlags:0
                                         timestamp:NSProcessInfo.processInfo.systemUptime
                                      windowNumber:window.windowNumber
                                           context:nil eventNumber:0 clickCount:1 pressure:type != NSEventTypeLeftMouseUp];
        [NSApp postEvent:event atStart:NO];
      }
      return @"clicked";
    }
    NSDictionary *state = [chrome inspect:action.length > 6 ? [action substringFromIndex:7] : @""];
    NSData *json = state ? [NSJSONSerialization dataWithJSONObject:state options:0 error:nil] : nil;
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"";
  }
  if ([action hasPrefix:@"swipeFocus"] && solaracore_host::Background()) {
    if ([action hasPrefix:@"swipeFocus:"]) {
      const NSInteger number = [action substringFromIndex:11].integerValue;
      NSWindow *requested = number ? [NSApp windowWithWindowNumber:number] : nil;
      if (number && !requested) return @"";
      solaracore_host::SetAppActive(requested != nil);
      [requested makeKeyWindow];
    }
    NSDictionary *state = @{
      @"appActive" : @(NSApp.isActive),
      @"systemActive" : @(NSRunningApplication.currentApplication.active),
      @"pipKey" : @(controller.window.isKeyWindow),
      @"keyWindow" : @(NSApp.keyWindow.windowNumber),
      @"canBecomeKey" : @(controller.window.canBecomeKeyWindow),
      @"throwEnabled" : @(ThrowEnabled()),
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"";
  }
#endif
  if ([action isEqual:@"selftest"]) [controller runSelfTest];
  else if ([@[ @"close", @"minimize", @"backToTab", @"skipBack", @"skipForward", @"nudge" ] containsObject:action]) [controller runButtonSelfTest:action];
  else if ([action isEqual:@"menu"]) return [[controller.menu.itemArray valueForKey:@"title"] componentsJoinedByString:@"|"];
  else if ([action hasPrefix:@"snapshot:"]) return [controller snapshot:[action substringFromIndex:9]];
  else if ([action hasPrefix:@"frame:"]) [controller.window setFrame:NSRectFromString([action substringFromIndex:6]) display:YES];
  else if ([action hasPrefix:@"swipe:"]) return [controller devSwipe:[[action substringFromIndex:6] componentsSeparatedByString:@","]];
  else if ([action hasPrefix:@"drag:"]) [controller devDrag:[[action substringFromIndex:5] componentsSeparatedByString:@","]];
  else if ([action isEqual:@"throw"]) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:[controller throwInfo] options:0 error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"";
  }
  else return @"";
  return @"started";
}

@end

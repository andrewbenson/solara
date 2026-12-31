#import "ACChromeWindow.h"
#import "SolaraCoreEarlyWindow.h"
#import "SolaraCoreEscapeKey.h"
#import "SolaraCoreKeyPrecedence.h"
#import "SolaraCorePopupSpace.h"
#import "SolaraCoreInternal.h"
#import "SolaraCoreWebView.h"
#import "SolaraCoreWebViewInternal.h"
#import "SolaraCoreServices.h"
#import "SolaraCoreTabParking.h"
#import "SolaraCoreTabInsertion.h"
#import "SolaraCoreWindowRecovery.h"
#import "SolaraCoreWindowSight.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <initializer_list>
#include <optional>

#if DEBUG
@interface ACDragCarryDestinationInfo : NSObject <NSDraggingInfo>
@property(nonatomic, strong) NSDraggingSession *session;
@property(nonatomic, strong) NSView<NSDraggingSource> *source;
@property(nonatomic, strong) NSWindow *sourceWindow;
@property(nonatomic, strong) NSPasteboard *originalPasteboard;
@property(nonatomic) NSInteger originalChangeCount;
@property(nonatomic) NSDragOperation sourceMask;
@property(nonatomic) NSPoint location;
@property NSDraggingFormation draggingFormation;
@property BOOL animatesToDestination;
@property NSInteger numberOfValidItemsForDrop;
@property(nonatomic) NSUInteger springResets;
@property(nonatomic, weak) NSView *enteredDestination;
@property(nonatomic, weak) NSView *springDestination;
@property(nonatomic) NSTimeInterval springEnteredAt;
@property(nonatomic) BOOL attempted;
@property(nonatomic) BOOL accepted;
@end

@implementation ACDragCarryDestinationInfo
- (NSWindow *)draggingDestinationWindow { return self.sourceWindow; }
- (NSDragOperation)draggingSourceOperationMask { return self.sourceMask; }
- (NSPoint)draggingLocation { return self.location; }
- (NSPoint)draggedImageLocation { return self.location; }
- (NSImage *)draggedImage { return nil; }
- (NSPasteboard *)draggingPasteboard { return self.session.draggingPasteboard; }
- (id)draggingSource { return self.source; }
- (NSInteger)draggingSequenceNumber { return self.session.draggingSequenceNumber; }
- (NSSpringLoadingHighlight)springLoadingHighlight { return NSSpringLoadingHighlightNone; }
- (void)resetSpringLoading { self.springResets += 1; self.springEnteredAt = NSProcessInfo.processInfo.systemUptime; }
- (void)slideDraggedImageTo:(NSPoint)point {}
- (NSArray<NSString *> *)namesOfPromisedFilesDroppedAtDestination:(NSURL *)destination { return nil; }
- (void)enumerateDraggingItemsWithOptions:(NSDraggingItemEnumerationOptions)options forView:(NSView *)view classes:(NSArray<Class> *)classes searchOptions:(NSDictionary<NSPasteboardReadingOptionKey, id> *)search usingBlock:(void (^)(NSDraggingItem *, NSInteger, BOOL *))block {
  [self.session enumerateDraggingItemsWithOptions:options forView:view classes:classes searchOptions:search usingBlock:block];
}
@end

static ACDragCarryDestinationInfo *gCarryDestinationInfo;
static NSDictionary *gCarryDestinationEnd;

static BOOL ACDragCarryDestinationAllowed() {
  return solaracore_host::TestHooksAllowed() && [NSProcessInfo.processInfo.environment[@"SOLARA_DRAG_CARRY_DESTINATION_PROBE"] isEqualToString:@"1"];
}

static void ACDragCarryDestinationBegan(NSView *source, NSDraggingSession *session) {
  if (!ACDragCarryDestinationAllowed() || !source.window || ![source conformsToProtocol:@protocol(NSDraggingSource)]) return;
  ACDragCarryDestinationInfo *info = [ACDragCarryDestinationInfo new];
  info.session = session;
  info.source = (NSView<NSDraggingSource> *)source;
  info.sourceWindow = source.window;
  info.originalPasteboard = session.draggingPasteboard;
  info.originalChangeCount = session.draggingPasteboard.changeCount;
  info.sourceMask = [info.source draggingSession:session sourceOperationMaskForDraggingContext:NSDraggingContextWithinApplication];
  gCarryDestinationInfo = info;
  gCarryDestinationEnd = nil;
}

static void ACDragCarryDestinationEnded(NSDraggingSession *session, NSDragOperation operation) {
  if (gCarryDestinationInfo.session != session) return;
  gCarryDestinationEnd = @{@"sequence": @(session.draggingSequenceNumber), @"operation": @(operation), @"attempted": @(gCarryDestinationInfo.attempted), @"accepted": @(gCarryDestinationInfo.accepted), @"time": @(NSProcessInfo.processInfo.systemUptime)};
  gCarryDestinationInfo = nil;
}

static NSView *ACDragCarryDestinationAt(NSWindow *window, NSPoint location, BOOL spring) {
  NSView *frame = window.contentView.superview ?: window.contentView;
  NSView *hit = [frame hitTest:location];
  Class pageClass = NSClassFromString(@"WebContentsViewCocoa");
  for (NSView *view = hit; view; view = view.superview) {
    if (view.window != window || view.isHiddenOrHasHiddenAncestor || !NSPointInRect([view convertPoint:location fromView:nil], view.bounds)) continue;
    if (spring ? [view conformsToProtocol:@protocol(NSSpringLoadingDestination)] : (pageClass && [view isKindOfClass:pageClass])) return view;
  }
  return nil;
}

static NSString *ACDragCarryDestinationAction(NSString *action, NSWindow *window) {
  if (![action hasPrefix:@"dragCarry:native:"]) return nil;
  NSMutableDictionary *receipt = [NSMutableDictionary dictionary];
  receipt[@"adapter"] = @"original-session-native-destination";
  receipt[@"time"] = @(NSProcessInfo.processInfo.systemUptime);
  if (!ACDragCarryDestinationAllowed()) {
    receipt[@"error"] = @"isolated destination probe only";
  } else {
    NSData *data = [[action substringFromIndex:@"dragCarry:native:".length] dataUsingEncoding:NSUTF8StringEncoding];
    id request = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    ACDragCarryDestinationInfo *info = gCarryDestinationInfo;
    id op = [request isKindOfClass:NSDictionary.class] ? request[@"op"] : nil;
    id x = [request isKindOfClass:NSDictionary.class] ? request[@"x"] : nil;
    id y = [request isKindOfClass:NSDictionary.class] ? request[@"y"] : nil;
    receipt[@"live"] = @(info != nil);
    if (gCarryDestinationEnd) receipt[@"ended"] = gCarryDestinationEnd;
    if (![op isKindOfClass:NSString.class] ||
        (![op isEqualToString:@"state"] && (![x isKindOfClass:NSNumber.class] || ![y isKindOfClass:NSNumber.class] ||
                                           !isfinite([x doubleValue]) || !isfinite([y doubleValue])))) {
      receipt[@"error"] = @"malformed destination request";
    } else if (!info || info.sourceWindow != window) {
      receipt[@"error"] = @"no live source in requested window";
    } else {
      receipt[@"sequence"] = @(info.session.draggingSequenceNumber);
      receipt[@"attempted"] = @(info.attempted);
      receipt[@"accepted"] = @(info.accepted);
      receipt[@"pasteboard"] = info.session.draggingPasteboard.name;
      receipt[@"changeCount"] = @(info.session.draggingPasteboard.changeCount);
      receipt[@"originalChangeCount"] = @(info.originalChangeCount);
      receipt[@"types"] = info.session.draggingPasteboard.types;
      receipt[@"source"] = [NSString stringWithFormat:@"%p", info.source];
      receipt[@"sourceClass"] = NSStringFromClass(info.source.class);
      receipt[@"sourceWindow"] = @(info.sourceWindow.windowNumber);
      receipt[@"sourceMask"] = @(info.sourceMask);
      if (info.originalPasteboard != info.session.draggingPasteboard || info.originalChangeCount != info.session.draggingPasteboard.changeCount) {
        receipt[@"error"] = @"source pasteboard changed";
      } else if (![op isEqualToString:@"state"]) {
        info.location = NSMakePoint([x doubleValue], NSHeight(window.contentView.bounds) - [y doubleValue]);
        receipt[@"location"] = @[@(info.location.x), @(info.location.y)];
        BOOL spring = [op hasPrefix:@"spring"];
        NSView *target = ACDragCarryDestinationAt(window, info.location, spring);
        if (!target) {
          receipt[@"error"] = @"no live native destination under point";
        } else {
          receipt[@"destination"] = [NSString stringWithFormat:@"%p", target];
          receipt[@"destinationClass"] = NSStringFromClass(target.class);
          receipt[@"destinationWindow"] = @(target.window.windowNumber);
          id<NSDraggingDestination> destination = (id<NSDraggingDestination>)target;
          if ([op isEqualToString:@"enter"]) {
            if (info.enteredDestination && info.enteredDestination != target) [(id<NSDraggingDestination>)info.enteredDestination draggingExited:info];
            info.enteredDestination = target;
            receipt[@"operation"] = @([destination draggingEntered:info]);
          } else if ([op isEqualToString:@"update"] && info.enteredDestination == target) {
            receipt[@"operation"] = @([destination draggingUpdated:info]);
          } else if ([op isEqualToString:@"drop"] && info.enteredDestination == target && !info.attempted) {
            NSDragOperation operation = [destination draggingUpdated:info];
            receipt[@"operation"] = @(operation);
            BOOL prepared = operation != NSDragOperationNone && (![target respondsToSelector:@selector(prepareForDragOperation:)] || [destination prepareForDragOperation:info]);
            receipt[@"prepared"] = @(prepared);
            if (prepared) {
              info.attempted = YES;
              info.accepted = [destination performDragOperation:info];
              receipt[@"attempted"] = @YES;
              receipt[@"accepted"] = @(info.accepted);
            }
          } else if ([op isEqualToString:@"exit"] && info.enteredDestination == target) {
            [destination draggingExited:info];
            info.enteredDestination = nil;
          } else if ([op isEqualToString:@"springEnter"]) {
            info.springDestination = target;
            info.springEnteredAt = NSProcessInfo.processInfo.systemUptime;
            if ([target respondsToSelector:@selector(draggingEntered:)]) receipt[@"operation"] = @([destination draggingEntered:info]);
            id<NSSpringLoadingDestination> springTarget = (id<NSSpringLoadingDestination>)target;
            receipt[@"springOptions"] = @([target respondsToSelector:@selector(springLoadingEntered:)] ? [springTarget springLoadingEntered:info] : [springTarget springLoadingUpdated:info]);
          } else if ([op isEqualToString:@"springActivate"] && info.springDestination == target) {
            id<NSSpringLoadingDestination> springTarget = (id<NSSpringLoadingDestination>)target;
            NSSpringLoadingOptions options = [target respondsToSelector:@selector(springLoadingUpdated:)] ? [springTarget springLoadingUpdated:info] : [springTarget springLoadingEntered:info];
            NSTimeInterval dwell = NSProcessInfo.processInfo.systemUptime - info.springEnteredAt;
            receipt[@"springOptions"] = @(options);
            receipt[@"dwell"] = @(dwell);
            if ((options & NSSpringLoadingEnabled) && dwell >= 0.65) {
              [springTarget springLoadingActivated:YES draggingInfo:info];
              receipt[@"activated"] = @YES;
            }
          } else {
            receipt[@"error"] = @"invalid destination operation or replaced target";
          }
          receipt[@"springResets"] = @(info.springResets);
        }
      }
    }
  }
  NSData *json = [NSJSONSerialization dataWithJSONObject:receipt options:0 error:nil];
  return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
}
#endif

@protocol ACWindowCaptionLayout
+ (void)configureWindow:(NSWindow *)window;
+ (void)positionInWindow:(NSWindow *)window center:(NSPoint)center;
@end

namespace {

BOOL (^gShouldClose)(NSWindow *);
BOOL (^gRefusesUnhandledKey)(NSWindow *, NSEvent *);
NSString *(^gKeyPrecedence)(NSMenuItem *);
BOOL (^gFocusClaimedElsewhere)(NSWindow *, NSView *);
void (^gSwapped)(NSWindow *, NSWindow *);

NSMapTable<NSWindow *, SolaraCoreWindowController *> *Controllers() {
  static NSMapTable *controllers = [NSMapTable weakToStrongObjectsMapTable];
  return controllers;
}

NSColor *WindowColor() {
  return [NSColor colorWithName:nil
                dynamicProvider:^NSColor *(NSAppearance *appearance) {
                  const bool dark = [[appearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameDarkAqua, NSAppearanceNameAqua ]]
                      isEqualToString:NSAppearanceNameDarkAqua];
                  return dark ? [NSColor colorWithSRGBRed:0.17 green:0.12 blue:0.14 alpha:1]
                              : [NSColor colorWithSRGBRed:0.93 green:0.91 blue:0.90 alpha:1];
                }];
}

constexpr CGFloat kTrafficLightInsetX = 18;
constexpr CGFloat kTrafficLightTop = 20;
const void *kInsetLightsKey = &kInsetLightsKey;
const void *kLightsCenterKey = &kLightsCenterKey;
const void *kProfileSelectionKey = &kProfileSelectionKey;
const void *kProfileSelectionClosedKey = &kProfileSelectionClosedKey;

const void *kLoggedKey = &kLoggedKey;
NSFileHandle *gLightsLog;

NSString *LightsState(NSWindow *window) {
  NSMutableString *state = [NSMutableString string];
  BOOL hidden = NO;
  CGFloat alpha = 1;
  for (NSWindowButton kind : {NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton}) {
    NSButton *button = [window standardWindowButton:kind];
    if (!button) return @"no buttons";
    const NSRect r = [button convertRect:button.bounds toView:nil];
    [state appendFormat:@"%@=(%.1f,%.1f) ", kind == NSWindowCloseButton ? @"close" : kind == NSWindowZoomButton ? @"zoom" : @"mini",
                        NSMinX(r), NSHeight(window.frame) - NSMaxY(r)];
    hidden |= button.hiddenOrHasHiddenAncestor;
    CGFloat opacity = 1;
    for (NSView *view = button; view && view != window.contentView.superview; view = view.superview) opacity *= view.alphaValue;
    alpha = MIN(alpha, opacity);
  }
  [state appendFormat:@"hidden=%d alpha=%.2f", hidden, alpha];
  return state;
}

void LogLights(NSWindow *window, NSString *what) {
  if (!gLightsLog || !window) return;
  NSArray<NSString *> *stack = NSThread.callStackSymbols;
  NSMutableArray<NSString *> *callers = [NSMutableArray array];
  for (NSUInteger i = 2; i < stack.count && callers.count < 8; i++) {
    NSString *frame = stack[i];
    const NSRange at = [frame rangeOfString:@"0x"];
    NSString *symbol = at.location == NSNotFound ? frame : [frame substringFromIndex:at.location];
    const NSRange space = [symbol rangeOfString:@" "];
    [callers addObject:space.location == NSNotFound ? symbol : [symbol substringFromIndex:space.location + 1]];
  }
  NSString *line = [NSString stringWithFormat:@"%.3f window=%ld %@ -> %@ | %@\n", NSProcessInfo.processInfo.systemUptime,
                                              (long)window.windowNumber, what, LightsState(window),
                                              [callers componentsJoinedByString:@" < "]];
  if (![gLightsLog writeData:[line dataUsingEncoding:NSUTF8StringEncoding] error:nil]) gLightsLog = nil;
}

void Swizzle(Class cls, SEL sel, id (^make)(IMP original)) {
  Method method = class_getInstanceMethod(cls, sel);
  IMP original = method_getImplementation(method);
  method_setImplementation(method, imp_implementationWithBlock(make(original)));
}

#if DEBUG
NSInteger gDragCarryWindow;
NSMutableArray<NSDictionary *> *gDragCarryEvents;
NSMutableSet<NSString *> *gDragCarryRequests;

void TraceDragCarryEvent(NSString *stage, NSEvent *event) {
  if (!gDragCarryWindow || !event || gDragCarryEvents.count >= 4096) return;
  if (event.type != NSEventTypeKeyDown && event.type != NSEventTypeKeyUp && event.type != NSEventTypeFlagsChanged &&
      event.type != NSEventTypeScrollWheel && event.type != NSEventTypeSwipe) return;
  const BOOL key = event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp;
  [gDragCarryEvents addObject:@{
    @"stage" : stage,
    @"type" : @(event.type),
    @"key" : key ? (event.charactersIgnoringModifiers ?: @"") : @"",
    @"keyCode" : key || event.type == NSEventTypeFlagsChanged ? @(event.keyCode) : @0,
    @"modifiers" : @(event.modifierFlags),
    @"window" : @(event.windowNumber),
    @"mode" : NSRunLoop.currentRunLoop.currentMode ?: @"",
    @"time" : @(NSProcessInfo.processInfo.systemUptime),
    @"eventTime" : @(event.timestamp),
  }];
}

void TraceDragCarryRequest(NSEventMask mask, NSRunLoopMode mode, BOOL dequeue) {
  if (!gDragCarryWindow || !dequeue || gDragCarryEvents.count >= 4096) return;
  NSString *request = [NSString stringWithFormat:@"%llu:%@", (unsigned long long)mask, mode];
  if ([gDragCarryRequests containsObject:request]) return;
  [gDragCarryRequests addObject:request];
  [gDragCarryEvents addObject:@{
    @"stage" : @"app.nextEvent.request",
    @"mask" : @((unsigned long long)mask),
    @"requestedMode" : mode ?: @"",
    @"mode" : NSRunLoop.currentRunLoop.currentMode ?: @"",
    @"time" : @(NSProcessInfo.processInfo.systemUptime),
  }];
}

void InstallDragCarryMethod(Class cls, SEL selector, id (^make)(IMP)) {
  NSString *key = [@"SolaraDragCarry:" stringByAppendingString:NSStringFromSelector(selector)];
  if ([objc_getAssociatedObject(cls, (const void *)sel_registerName(key.UTF8String)) boolValue]) return;
  Method method = class_getInstanceMethod(cls, selector);
  if (!method) return;
  IMP replacement = imp_implementationWithBlock(make(method_getImplementation(method)));
  if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
  objc_setAssociatedObject(cls, (const void *)sel_registerName(key.UTF8String), @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void StartDragCarryTrace(NSWindow *window) {
  static dispatch_once_t inputOnce;
  dispatch_once(&inputOnce, ^{
    [NSNotificationCenter.defaultCenter addObserverForName:@"SolaraDragCarryInput" object:nil queue:nil usingBlock:^(NSNotification *note) {
      NSEvent *event = [note.object isKindOfClass:NSEvent.class] ? note.object : nil;
      TraceDragCarryEvent([note.userInfo[@"handled"] boolValue] ? @"localMonitor.handled" : @"localMonitor.received", event);
    }];
  });
  gDragCarryWindow = window.windowNumber;
  gDragCarryEvents = [NSMutableArray array];
  gDragCarryRequests = [NSMutableSet set];
  InstallDragCarryMethod(NSApp.class, @selector(sendEvent:), ^id(IMP original) {
    return ^(NSApplication *app, NSEvent *event) {
      TraceDragCarryEvent(@"app.sendEvent", event);
      ((void (*)(id, SEL, NSEvent *))original)(app, @selector(sendEvent:), event);
    };
  });
  InstallDragCarryMethod(NSApp.class, @selector(nextEventMatchingMask:untilDate:inMode:dequeue:), ^id(IMP original) {
    return ^NSEvent *(NSApplication *app, NSEventMask mask, NSDate *date, NSRunLoopMode mode, BOOL dequeue) {
      TraceDragCarryRequest(mask, mode, dequeue);
      NSEvent *event = ((NSEvent *(*)(id, SEL, NSEventMask, NSDate *, NSRunLoopMode, BOOL))original)(app, @selector(nextEventMatchingMask:untilDate:inMode:dequeue:), mask, date, mode, dequeue);
      if (dequeue) TraceDragCarryEvent(@"app.nextEvent", event);
      return event;
    };
  });
  InstallDragCarryMethod(NSApp.mainMenu.class, @selector(performKeyEquivalent:), ^id(IMP original) {
    return ^BOOL(NSMenu *menu, NSEvent *event) {
      if (menu == NSApp.mainMenu) TraceDragCarryEvent(@"menu.performKeyEquivalent", event);
      BOOL handled = ((BOOL (*)(id, SEL, NSEvent *))original)(menu, @selector(performKeyEquivalent:), event);
      if (menu == NSApp.mainMenu) TraceDragCarryEvent(handled ? @"menu.keyEquivalent.handled" : @"menu.keyEquivalent.unhandled", event);
      return handled;
    };
  });
  InstallDragCarryMethod(window.class, @selector(performKeyEquivalent:), ^id(IMP original) {
    return ^BOOL(NSWindow *target, NSEvent *event) {
      TraceDragCarryEvent(@"window.performKeyEquivalent", event);
      BOOL handled = ((BOOL (*)(id, SEL, NSEvent *))original)(target, @selector(performKeyEquivalent:), event);
      TraceDragCarryEvent(handled ? @"window.keyEquivalent.handled" : @"window.keyEquivalent.unhandled", event);
      return handled;
    };
  });
}
#endif

char kDragCarrySourceWindow;
__weak NSWindow *gDragCarryInputWindow;
NSInteger gDragCarryInputSequence;

void InstallDragCarryInput() {
  Class cls = NSApp.class;
  SEL selector = @selector(nextEventMatchingMask:untilDate:inMode:dequeue:);
  Method method = class_getInstanceMethod(cls, selector);
  if (!method) return;
  IMP original = method_getImplementation(method);
  IMP replacement = imp_implementationWithBlock(^NSEvent *(NSApplication *app, NSEventMask mask, NSDate *date, NSRunLoopMode mode, BOOL dequeue) {
    for (;;) {
      NSEvent *event = ((NSEvent *(*)(id, SEL, NSEventMask, NSDate *, NSRunLoopMode, BOOL))original)(app, selector, mask, date, mode, dequeue);
      NSWindow *window = gDragCarryInputWindow;
      if (!event || !dequeue || !window || !NSThread.isMainThread) return event;
      NSEventType type = event.type;
      BOOL eligible = type == NSEventTypeKeyDown || type == NSEventTypeKeyUp || type == NSEventTypeSwipe ||
                      (type == NSEventTypeScrollWheel && event.phase != NSEventPhaseNone);
      if (!eligible || (event.windowNumber && event.windowNumber != window.windowNumber)) return event;
      NSMutableDictionary *reply = [NSMutableDictionary dictionaryWithObject:@NO forKey:@"handled"];
      [NSNotificationCenter.defaultCenter postNotificationName:@"SolaraDragCarryRouteInput" object:event
                                                     userInfo:@{@"sequence": @(gDragCarryInputSequence), @"reply": reply}];
      BOOL handled = [reply[@"handled"] boolValue];
#if DEBUG
      TraceDragCarryEvent(handled ? @"dragLoop.handled" : @"dragLoop.received", event);
#endif
      if (!handled) return event;
    }
  });
  if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
}

void InstallDragCarryLifecycle() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class cls = NSClassFromString(@"WebContentsViewCocoa");
    if (!cls || !class_getInstanceMethod(cls, @selector(draggingSession:willBeginAtPoint:)) ||
        !class_getInstanceMethod(cls, @selector(draggingSession:endedAtPoint:operation:))) return;
    InstallDragCarryInput();
    Swizzle(cls, @selector(draggingSession:willBeginAtPoint:), ^id(IMP original) {
      return ^(NSView *source, NSDraggingSession *session, NSPoint point) {
        objc_setAssociatedObject(session, &kDragCarrySourceWindow, source.window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if DEBUG
        ACDragCarryDestinationBegan(source, session);
#endif
        ((void (*)(id, SEL, NSDraggingSession *, NSPoint))original)(source, @selector(draggingSession:willBeginAtPoint:), session, point);
#if DEBUG
        if (gDragCarryWindow && gDragCarryEvents.count < 4096) [gDragCarryEvents addObject:@{@"stage": @"source.dragBegan", @"window": @(source.window.windowNumber), @"sequence": @(session.draggingSequenceNumber), @"time": @(NSProcessInfo.processInfo.systemUptime)}];
#endif
        gDragCarryInputWindow = source.window;
        gDragCarryInputSequence = session.draggingSequenceNumber;
        if (source.window) [NSNotificationCenter.defaultCenter postNotificationName:@"SolaraDragCarryBegan" object:source.window userInfo:@{@"sequence": @(session.draggingSequenceNumber)}];
      };
    });
    Swizzle(cls, @selector(draggingSession:endedAtPoint:operation:), ^id(IMP original) {
      return ^(NSView *source, NSDraggingSession *session, NSPoint point, NSDragOperation operation) {
        NSWindow *window = objc_getAssociatedObject(session, &kDragCarrySourceWindow);
        objc_setAssociatedObject(session, &kDragCarrySourceWindow, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (gDragCarryInputWindow == window && gDragCarryInputSequence == session.draggingSequenceNumber) gDragCarryInputWindow = nil;
#if DEBUG
        ACDragCarryDestinationEnded(session, operation);
#endif
        ((void (*)(id, SEL, NSDraggingSession *, NSPoint, NSDragOperation))original)(source, @selector(draggingSession:endedAtPoint:operation:), session, point, operation);
#if DEBUG
        if (gDragCarryWindow && gDragCarryEvents.count < 4096) [gDragCarryEvents addObject:@{@"stage": @"source.dragEnded", @"window": @(window.windowNumber), @"sequence": @(session.draggingSequenceNumber), @"operation": @(operation), @"time": @(NSProcessInfo.processInfo.systemUptime)}];
#endif
        if (window) [NSNotificationCenter.defaultCenter postNotificationName:@"SolaraDragCarryEnded" object:window userInfo:@{@"sequence": @(session.draggingSequenceNumber), @"operation": @(operation)}];
      };
    });
  });
}

void InstallTrafficLightsLog() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSString *path = NSProcessInfo.processInfo.environment[@"SOLARA_TRAFFIC_LIGHTS_LOG"];
    if (!path.length) return;
    [NSFileManager.defaultManager createFileAtPath:path contents:nil attributes:nil];
    gLightsLog = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!gLightsLog || ![gLightsLog seekToEndReturningOffset:nil error:nil]) {
      gLightsLog = nil;
      return;
    }
    auto logged = ^NSWindow *(NSView *view) { return objc_getAssociatedObject(view, kLoggedKey) ? view.window : nil; };
    Swizzle(NSView.class, @selector(setFrameOrigin:), ^id(IMP original) {
      return ^(NSView *self, NSPoint origin) {
        const NSRect before = self.frame;
        ((void (*)(id, SEL, NSPoint))original)(self, @selector(setFrameOrigin:), origin);
        if (NSWindow *window = logged(self); window && !NSEqualRects(before, self.frame))
          LogLights(window, [NSString stringWithFormat:@"%@ setFrameOrigin %@", self.className, NSStringFromPoint(origin)]);
      };
    });
    Swizzle(NSView.class, @selector(setFrameSize:), ^id(IMP original) {
      return ^(NSView *self, NSSize size) {
        const NSRect before = self.frame;
        ((void (*)(id, SEL, NSSize))original)(self, @selector(setFrameSize:), size);
        if (NSWindow *window = logged(self); window && !NSEqualRects(before, self.frame))
          LogLights(window, [NSString stringWithFormat:@"%@ setFrameSize %@", self.className, NSStringFromSize(size)]);
      };
    });
    Swizzle(NSView.class, @selector(setFrame:), ^id(IMP original) {
      return ^(NSView *self, NSRect frame) {
        const NSRect before = self.frame;
        ((void (*)(id, SEL, NSRect))original)(self, @selector(setFrame:), frame);
        if (NSWindow *window = logged(self); window && !NSEqualRects(before, self.frame))
          LogLights(window, [NSString stringWithFormat:@"%@ setFrame %@", self.className, NSStringFromRect(frame)]);
      };
    });
    Swizzle(NSView.class, @selector(setHidden:), ^id(IMP original) {
      return ^(NSView *self, BOOL hidden) {
        const BOOL before = self.hidden;
        ((void (*)(id, SEL, BOOL))original)(self, @selector(setHidden:), hidden);
        if (NSWindow *window = logged(self); window && before != hidden)
          LogLights(window, [NSString stringWithFormat:@"%@ setHidden %d", self.className, hidden]);
      };
    });
    Swizzle(NSView.class, @selector(setAlphaValue:), ^id(IMP original) {
      return ^(NSView *self, CGFloat alpha) {
        const CGFloat before = self.alphaValue;
        ((void (*)(id, SEL, CGFloat))original)(self, @selector(setAlphaValue:), alpha);
        if (NSWindow *window = logged(self); window && before != alpha)
          LogLights(window, [NSString stringWithFormat:@"%@ setAlphaValue %.2f", self.className, alpha]);
      };
    });
    const SEL layout = NSSelectorFromString(@"_updateButtonPositions");
    if (Class themeFrame = NSClassFromString(@"NSThemeFrame"); class_getInstanceMethod(themeFrame, layout))
      Swizzle(themeFrame, layout, ^id(IMP original) {
        return ^(NSView *self) {
          ((void (*)(id, SEL))original)(self, layout);
          if (objc_getAssociatedObject(self.window, kLoggedKey)) LogLights(self.window, @"layout");
        };
      });
    Swizzle(NSWindow.class, @selector(setStyleMask:), ^id(IMP original) {
      return ^(NSWindow *self, NSWindowStyleMask mask) {
        const NSWindowStyleMask before = self.styleMask;
        ((void (*)(id, SEL, NSWindowStyleMask))original)(self, @selector(setStyleMask:), mask);
        if (objc_getAssociatedObject(self, kLoggedKey) && before != mask)
          LogLights(self, [NSString stringWithFormat:@"setStyleMask %#llx -> %#llx", (unsigned long long)before, (unsigned long long)mask]);
      };
    });
  });
}

void LogTrafficLightsOf(NSWindow *window) {
  if (!gLightsLog || !window) return;
  objc_setAssociatedObject(window, kLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  for (NSWindowButton kind : {NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton})
    for (NSView *view = [window standardWindowButton:kind]; view && view != window.contentView.superview; view = view.superview)
      objc_setAssociatedObject(view, kLoggedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void PositionTrafficLights(NSWindow *window);

void InstallTrafficLightsOrigin(Class frameClass) {
  static NSMutableSet<Class> *installed = [NSMutableSet set];
  if (!frameClass || [installed containsObject:frameClass]) return;
  [installed addObject:frameClass];
  const SEL sel = NSSelectorFromString(@"_closeButtonOrigin");
  Method method = class_getInstanceMethod(frameClass, sel);
  if (!method) return;
  const IMP standard = method_getImplementation(method);
  const IMP ours = imp_implementationWithBlock(^NSPoint(NSView *frameView) {
    NSWindow *window = frameView.window;
    if (!window || !objc_getAssociatedObject(window, kInsetLightsKey) || (window.styleMask & NSWindowStyleMaskFullScreen))
      return ((NSPoint (*)(id, SEL))standard)(frameView, sel);
    NSButton *close = [window standardWindowButton:NSWindowCloseButton];
    const NSSize size = close ? close.frame.size : NSMakeSize(14, 14);
    const CGFloat height = NSHeight(frameView.bounds);
    if (NSValue *center = objc_getAssociatedObject(window, kLightsCenterKey))
      return NSMakePoint(center.pointValue.x - size.width / 2, height - center.pointValue.y - size.height / 2);
    return NSMakePoint(kTrafficLightInsetX, height - kTrafficLightTop - size.height);
  });
  if (!class_addMethod(frameClass, sel, ours, method_getTypeEncoding(method))) method_setImplementation(method, ours);
  const SEL update = NSSelectorFromString(@"_updateButtonPositions");
  Method positions = class_getInstanceMethod(frameClass, update);
  if (!positions) return;
  const IMP standardPositions = method_getImplementation(positions);
  const IMP positioned = imp_implementationWithBlock(^(NSView *frameView) {
    ((void (*)(id, SEL))standardPositions)(frameView, update);
    if (NSWindow *window = frameView.window; window && objc_getAssociatedObject(window, kInsetLightsKey)) PositionTrafficLights(window);
  });
  if (!class_addMethod(frameClass, update, positioned, method_getTypeEncoding(positions))) method_setImplementation(positions, positioned);
}

const void *kSharingIndicatorTuckedKey = &kSharingIndicatorTuckedKey;

void KeepSharingIndicatorInWindow(NSView *frameView, CGFloat dx) {
  const SEL sel = NSSelectorFromString(@"sharingIndicator");
  NSView *indicator = [frameView respondsToSelector:sel] ? ((NSView * (*)(id, SEL))objc_msgSend)(frameView, sel) : nil;
  if (![indicator isKindOfClass:NSView.class]) return;
  if (indicator.layer && (dx != 0 || indicator.layer.affineTransform.tx != 0))
    indicator.layer.affineTransform = CGAffineTransformMakeTranslation(dx, 0);
  const NSRect shown = NSOffsetRect([indicator convertRect:indicator.bounds toView:frameView], dx, 0);
  const BOOL outside = !NSContainsRect(frameView.bounds, shown);
  if (outside == (objc_getAssociatedObject(indicator, kSharingIndicatorTuckedKey) != nil)) return;
  objc_setAssociatedObject(indicator, kSharingIndicatorTuckedKey, outside ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  indicator.hidden = outside;
}

void InstallSharingIndicatorBounds(Class frameClass) {
  static NSMutableSet<Class> *installed = [NSMutableSet set];
  if (!frameClass || [installed containsObject:frameClass]) return;
  [installed addObject:frameClass];
  const SEL sel = NSSelectorFromString(@"_positionSharingIndicator");
  Method method = class_getInstanceMethod(frameClass, sel);
  if (!method) return;
  const IMP standard = method_getImplementation(method);
  const IMP ours = imp_implementationWithBlock(^(NSView *frameView) {
    ((void (*)(id, SEL))standard)(frameView, sel);
    NSButton *close = [frameView.window standardWindowButton:NSWindowCloseButton];
    KeepSharingIndicatorInWindow(frameView, close.layer ? close.layer.affineTransform.tx : 0);
  });
  if (!class_addMethod(frameClass, sel, ours, method_getTypeEncoding(method))) method_setImplementation(method, ours);
}

const void *kSharingWindowPlacedKey = &kSharingWindowPlacedKey;
const void *kSharingWindowShiftKey = &kSharingWindowShiftKey;
const void *kSharingWindowTuckedKey = &kSharingWindowTuckedKey;

void TuckSharingWindow(NSWindow *pill, BOOL outside) {
  NSDictionary *tucked = objc_getAssociatedObject(pill, kSharingWindowTuckedKey);
  if (outside) {
    if (!tucked)
      objc_setAssociatedObject(pill, kSharingWindowTuckedKey, @{@"alpha" : @(pill.alphaValue), @"ignores" : @(pill.ignoresMouseEvents)},
                               OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    pill.alphaValue = 0;
    pill.ignoresMouseEvents = YES;
    return;
  }
  if (!tucked) return;
  objc_setAssociatedObject(pill, kSharingWindowTuckedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  pill.alphaValue = [tucked[@"alpha"] doubleValue];
  pill.ignoresMouseEvents = [tucked[@"ignores"] boolValue];
}

void KeepSharingWindowOnHost(NSWindow *pill) {
  const SEL hostSel = NSSelectorFromString(@"hostWindow");
  NSWindow *host = [pill respondsToSelector:hostSel] ? ((NSWindow * (*)(id, SEL))objc_msgSend)(pill, hostSel) : nil;
  NSPoint origin = pill.frame.origin;
  NSValue *placed = objc_getAssociatedObject(pill, kSharingWindowPlacedKey);
  if (placed && NSEqualPoints(origin, placed.pointValue))
    origin.x -= [objc_getAssociatedObject(pill, kSharingWindowShiftKey) doubleValue];
  const BOOL follows = [host isKindOfClass:NSWindow.class] && objc_getAssociatedObject(host, kInsetLightsKey) &&
                       !(host.styleMask & NSWindowStyleMaskFullScreen);
  NSButton *close = follows ? [host standardWindowButton:NSWindowCloseButton] : nil;
  const CGFloat dx = close.layer ? close.layer.affineTransform.tx : 0;
  const NSPoint target = NSMakePoint(origin.x + dx, origin.y);
  if (!NSEqualPoints(target, pill.frame.origin)) [pill setFrameOrigin:target];
  objc_setAssociatedObject(pill, kSharingWindowPlacedKey, [NSValue valueWithPoint:target], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(pill, kSharingWindowShiftKey, @(dx), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  TuckSharingWindow(pill, follows && !NSContainsRect(host.frame, pill.frame));
}

void InstallSharingWindowBounds() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class pillClass = NSClassFromString(@"NSLocalWindowSharingWindow");
    const SEL sel = NSSelectorFromString(@"_syncToWindowControls");
    Method method = pillClass ? class_getInstanceMethod(pillClass, sel) : nullptr;
    if (!method) return;
    const IMP standard = method_getImplementation(method);
    const IMP ours = imp_implementationWithBlock(^(NSWindow *pill) {
      ((void (*)(id, SEL))standard)(pill, sel);
      KeepSharingWindowOnHost(pill);
    });
    if (!class_addMethod(pillClass, sel, ours, method_getTypeEncoding(method))) method_setImplementation(method, ours);
  });
}

void SyncSharingWindows(NSWindow *window) {
  Class pillClass = NSClassFromString(@"NSLocalWindowSharingWindow");
  const SEL sel = NSSelectorFromString(@"_syncToWindowControls");
  for (NSWindow *child in window.childWindows)
    if ([child isKindOfClass:pillClass] && [child respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(child, sel);
}

void PositionTrafficLights(NSWindow *window) {
  NSButton *close = [window standardWindowButton:NSWindowCloseButton];
  const NSSize size = close ? close.frame.size : NSMakeSize(14, 14);
  NSValue *given = objc_getAssociatedObject(window, kLightsCenterKey);
  const NSPoint center = given ? given.pointValue : NSMakePoint(kTrafficLightInsetX + size.width / 2, kTrafficLightTop + size.height / 2);
  Class<ACWindowCaptionLayout> layout = NSClassFromString(@"SolaraWindowCaptionLayout");
  [layout positionInWindow:window center:center];
}

void RetileTrafficLights(NSWindow *window) {
  NSView *frameView = window.contentView.superview;
  for (NSString *name in @[ @"_updateButtonPositions", @"_positionSharingIndicator" ]) {
    const SEL sel = NSSelectorFromString(name);
    if ([frameView respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(frameView, sel);
  }
  PositionTrafficLights(window);
  SyncSharingWindows(window);
}

const void *kLightsShownKey = &kLightsShownKey;
const void *kLightsMoveKey = &kLightsMoveKey;
constexpr int64_t kLightsSettle = 50 * NSEC_PER_MSEC;

NSArray<NSButton *> *TrafficLightButtons(NSWindow *window) {
  NSMutableArray *buttons = [NSMutableArray array];
  for (NSWindowButton kind : {NSWindowCloseButton, NSWindowMiniaturizeButton, NSWindowZoomButton})
    if (NSButton *button = [window standardWindowButton:kind]) [buttons addObject:button];
  return buttons;
}

NSPoint LightsCenter(NSValue *center, NSSize size) {
  return center ? center.pointValue : NSMakePoint(kTrafficLightInsetX + size.width / 2, kTrafficLightTop + size.height / 2);
}

void TranslateTrafficLights(NSWindow *window, CGFloat dx) {
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  for (NSButton *button in TrafficLightButtons(window)) button.layer.affineTransform = CGAffineTransformMakeTranslation(dx, 0);
  KeepSharingIndicatorInWindow(window.contentView.superview, dx);
  SyncSharingWindows(window);
  [CATransaction commit];
}

void SettleTrafficLights(NSWindow *window) {
  id shown = objc_getAssociatedObject(window, kLightsShownKey);
  if (!shown) return;
  objc_setAssociatedObject(window, kLightsShownKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(window, kLightsCenterKey, shown == NSNull.null ? nil : shown, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  TranslateTrafficLights(window, 0);
  RetileTrafficLights(window);
  [CATransaction commit];
}

bool MoveTrafficLights(NSWindow *window, NSValue *center) {
  NSArray<NSButton *> *buttons = TrafficLightButtons(window);
  if (!buttons.count || !objc_getAssociatedObject(window, kInsetLightsKey) || (window.styleMask & NSWindowStyleMaskFullScreen))
    return false;
  for (NSButton *button in buttons)
    if (!button.layer) return false;
  const NSSize size = buttons[0].frame.size;
  const NSPoint laidOut = LightsCenter(objc_getAssociatedObject(window, kLightsCenterKey), size), to = LightsCenter(center, size);
  if (to.y != laidOut.y) return false;
  TranslateTrafficLights(window, to.x - laidOut.x);
  if (to.x == laidOut.x) {
    objc_setAssociatedObject(window, kLightsShownKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, kLightsMoveKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return true;
  }
  objc_setAssociatedObject(window, kLightsShownKey, center ?: NSNull.null, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  NSObject *move = [[NSObject alloc] init];
  objc_setAssociatedObject(window, kLightsMoveKey, move, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  __weak NSWindow *weakWindow = window;
  __weak NSObject *weakMove = move;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kLightsSettle), dispatch_get_main_queue(), ^{
    if (NSWindow *w = weakWindow; w && weakMove) SettleTrafficLights(w);
  });
  return true;
}

void InsetTrafficLights(NSWindow *window) {
  objc_setAssociatedObject(window, kInsetLightsKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  InstallTrafficLightsOrigin(object_getClass(window.contentView.superview));
  InstallSharingIndicatorBounds(object_getClass(window.contentView.superview));
  InstallSharingWindowBounds();
  RetileTrafficLights(window);
  LogTrafficLightsOf(window);
}

void WatchFullScreenLights(NSWindow *window);

NSEvent *PresentedPageEvent(NSView *page, NSEvent *event) {
  NSWindow *window = page.window;
  if (!window || window != event.window || window.inLiveResize || ![Controllers() objectForKey:window]) return event;
  CALayer *layer = page.layer;
  CALayer *shown = layer.presentationLayer;
  if (!shown || !shown.superlayer || CGRectIsEmpty(shown.bounds)) return event;
  CGRect model = [layer convertRect:layer.bounds toLayer:nil];
  CGRect drawn = [shown convertRect:shown.bounds toLayer:nil];
  NSPoint point = event.locationInWindow;
  if (!CGRectContainsPoint(drawn, point)) return event;
  CGFloat dx = CGRectGetMinX(model) - CGRectGetMinX(drawn);
  CGFloat dy = CGRectGetMaxY(model) - CGRectGetMaxY(drawn);
  if (fabs(dx) < 0.5 && fabs(dy) < 0.5) return event;
  point.x += dx;
  point.y += dy;
  if (!CGRectContainsPoint(model, point)) return event;
  return [NSEvent mouseEventWithType:event.type location:point modifierFlags:event.modifierFlags timestamp:event.timestamp
                        windowNumber:window.windowNumber context:nil eventNumber:event.eventNumber clickCount:event.clickCount pressure:event.pressure] ?: event;
}

void InstallPageInputHooks() {
  Class cls = NSClassFromString(@"RenderWidgetHostViewCocoa");
  if (!cls) return;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    const SEL mouseEvent = NSSelectorFromString(@"mouseEvent:");
    for (SEL selector : {@selector(mouseDown:), @selector(mouseUp:), @selector(rightMouseDown:), @selector(rightMouseUp:),
                         mouseEvent, @selector(scrollWheel:)}) {
      Method method = class_getInstanceMethod(cls, selector);
      if (!method) continue;
      IMP original = method_getImplementation(method);
      IMP replacement = imp_implementationWithBlock(^(NSView *page, NSEvent *event) {
        if (selector == mouseEvent || selector == @selector(scrollWheel:)) {
          NSPoint point = event.locationInWindow;
          if (!isfinite(point.x) || !isfinite(point.y)) return;
        } else {
          event = PresentedPageEvent(page, event);
        }
        ((void (*)(id, SEL, NSEvent *))original)(page, selector, event);
      });
      if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
    }
  });
}

void ConfigureWindow(NSWindow *window) {
  InstallPageInputHooks();
  InstallDragCarryLifecycle();
  InstallTrafficLightsLog();
  Class<ACWindowCaptionLayout> layout = NSClassFromString(@"SolaraWindowCaptionLayout");
  [layout configureWindow:window];
  window.title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"] ?: @"Solara";
  window.minSize = NSMakeSize(720, 460);
  window.backgroundColor = WindowColor();
  window.releasedWhenClosed = NO;
  window.tabbingMode = NSWindowTabbingModeDisallowed;
  InsetTrafficLights(window);
  WatchFullScreenLights(window);
}

NSSet<NSString *> *ReservedIdentifiers() {
  static NSSet<NSString *> *reserved = [NSSet setWithArray:@[
    @"solara.command.newTab", @"solara.command.reopenClosedTab", @"solara.command.closeTab", @"solara.command.newWindow",
    @"solara.command.newIncognitoWindow", @"solara.command.tabSwitcher", @"solara.command.nextTab", @"solara.command.previousTab",
    @"solara.shortcut.std:closeWindow:", @"solara.shortcut.std:quit:"
  ]];
  return reserved;
}

NSMenuItem *MenuItemMatching(NSMenu *menu, NSString *key, NSEventModifierFlags mods, BOOL (^accepts)(NSMenuItem *)) {
  const NSEventModifierFlags relevant = NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagOption | NSEventModifierFlagControl;
  for (NSMenuItem *item in menu.itemArray) {
    if (item.submenu) {
      if (item.submenu == NSApp.servicesMenu) continue;
      if (NSMenuItem *found = MenuItemMatching(item.submenu, key, mods, accepts)) return found;
      continue;
    }
    if (!item.identifier || !item.keyEquivalent.length) continue;
    if (item.isHidden && !item.allowsKeyEquivalentWhenHidden) continue;
    NSEventModifierFlags itemMods = item.keyEquivalentModifierMask & relevant;
    if (![item.keyEquivalent isEqualToString:item.keyEquivalent.lowercaseString]) itemMods |= NSEventModifierFlagShift;
    if (itemMods == (mods & relevant) && [item.keyEquivalent.lowercaseString isEqualToString:key] && accepts(item)) return item;
  }
  return nil;
}

using solaracore_keys::KeyPrecedence;

KeyPrecedence StandardKeyPrecedence(NSMenuItem *item) {
  if ([ReservedIdentifiers() containsObject:item.identifier]) return KeyPrecedence::Solara;
  if ([item.identifier isEqualToString:@"solara.command.focusCommandBar"]) return KeyPrecedence::Solara;
  if ([item.identifier isEqualToString:@"solara.command.toggleSidebar"]) return KeyPrecedence::Both;
  return KeyPrecedence::Website;
}

KeyPrecedence KeyPrecedenceOf(NSMenuItem *item) {
  if ([ReservedIdentifiers() containsObject:item.identifier]) return KeyPrecedence::Solara;
  NSString *chosen = gKeyPrecedence ? gKeyPrecedence(item) : nil;
  return solaracore_keys::KeyPrecedenceNamed(chosen, StandardKeyPrecedence(item));
}

bool IsSolaraShortcut(NSMenuItem *item) {
  return [item.identifier hasPrefix:@"solara."];
}

bool MovesShortcutFocus(NSMenuItem *item) {
  static NSSet<NSString *> *identifiers = [NSSet setWithArray:@[
    @"solara.command.newTab", @"solara.command.focusCommandBar", @"solara.command.findInPage"
  ]];
  return item.identifier && [identifiers containsObject:item.identifier];
}

const void *kFocusShortcutAtKey = &kFocusShortcutAtKey;

void NoteFocusShortcut(NSWindow *window, NSEvent *event) {
  NSNumber *latest = objc_getAssociatedObject(window, kFocusShortcutAtKey);
  objc_setAssociatedObject(window, kFocusShortcutAtKey, @(MAX(latest.doubleValue, event.timestamp)), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

const short kDeferredFocusSubtype = 0x5346;

bool DefersFocusShortcut(NSMenuItem *item) {
  return [item.identifier isEqualToString:@"solara.command.focusCommandBar"];
}

bool ShortcutIsEnabled(NSMenuItem *item) {
  if (item.isHidden && !item.allowsKeyEquivalentWhenHidden) return false;
  id target = item.target;
  if ([target respondsToSelector:@selector(validateMenuItem:)]) return [target validateMenuItem:item];
  return item.isEnabled;
}

BOOL (^const kSolaraShortcut)(NSMenuItem *) = ^BOOL(NSMenuItem *item) {
  return IsSolaraShortcut(item);
};

BOOL (^const kSolaraFirstShortcut)(NSMenuItem *) = ^BOOL(NSMenuItem *item) {
  return IsSolaraShortcut(item) && KeyPrecedenceOf(item) == KeyPrecedence::Solara;
};

NSMenuItem *ReservedMenuItem(NSMenu *menu, NSString *key, NSEventModifierFlags mods) {
  return MenuItemMatching(menu, key, mods, kSolaraFirstShortcut);
}

NSMenuItem *MenuItemForEvent(NSEvent *event, BOOL (^accepts)(NSMenuItem *)) {
  const NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
  NSString *key = event.charactersIgnoringModifiers.lowercaseString;
  const unichar first = key.length ? [key characterAtIndex:0] : 0;
  const bool functionKey = first >= NSF1FunctionKey && first <= NSF35FunctionKey;
  if (!functionKey && !(mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) return nil;
  if ([key isEqualToString:@"\x19"]) key = @"\t";
  if (NSMenuItem *item = MenuItemMatching(NSApp.mainMenu, key, mods, accepts)) return item;
  NSString *unshifted = [event charactersByApplyingModifiers:0].lowercaseString;
  if (!unshifted.length || [unshifted isEqualToString:key]) return nil;
  return MenuItemMatching(NSApp.mainMenu, unshifted, mods, accepts);
}

NSMenuItem *ReservedMenuItemForEvent(NSEvent *event) {
  return MenuItemForEvent(event, kSolaraFirstShortcut);
}

NSMenuItem *ShortcutMenuItemForEvent(NSEvent *event) {
  return event.type == NSEventTypeKeyDown ? MenuItemForEvent(event, kSolaraShortcut) : nil;
}

bool IsReservedKey(NSEvent *event) {
  return ReservedMenuItemForEvent(event) != nil;
}

NSString *SharedShortcutName(NSMenuItem *item) {
  return [NSString stringWithFormat:@"%@|%@|%lu", item.identifier, item.keyEquivalent, (unsigned long)item.keyEquivalentModifierMask];
}

solaracore_keys::SharedShortcutPresses gSharedShortcutPresses;

bool PerformsShortcutBeforePage(NSEvent *event, NSMenuItem *item, BOOL (^perform)(void)) {
  switch (KeyPrecedenceOf(item)) {
    case KeyPrecedence::Solara: return perform();
    case KeyPrecedence::Website: return false;
    case KeyPrecedence::Both: {
      const auto first = gSharedShortcutPresses.TakeSecondPress(SharedShortcutName(item), event.windowNumber, event.timestamp,
                                                                event.isARepeat, NSEvent.doubleClickInterval);
      if (!first || !perform()) return false;
      gSharedShortcutPresses.NoteAnswered(*first, event.timestamp);
      return true;
    }
  }
}

bool IsTypingInPage(NSWindow *window) {
  NSResponder *focused = window.firstResponder;
  const SEL textInputType = NSSelectorFromString(@"textInputType");
  return [NSStringFromClass(focused.class) isEqualToString:@"RenderWidgetHostViewCocoa"] && [focused respondsToSelector:textInputType] &&
         ((int (*)(id, SEL))objc_msgSend)(focused, textInputType) != 0;
}

bool KeepsUnhandledSharedKeyInPage(NSWindow *window, NSEvent *event) {
  NSMenuItem *item = ShortcutMenuItemForEvent(event);
  if (!item || KeyPrecedenceOf(item) != KeyPrecedence::Both) return false;
  NSString *name = SharedShortcutName(item);
  if (gSharedShortcutPresses.WasAnsweredBySecondPress(name, event.windowNumber, event.timestamp)) return true;
  if ([item.identifier isEqualToString:@"solara.command.toggleSidebar"] && IsTypingInPage(window)) return true;
  gSharedShortcutPresses.ForgetFirstPress(name, event.windowNumber, event.timestamp);
  return false;
}

}

namespace {

const void *kActedFullScreenKey = &kActedFullScreenKey;
const void *kActingKey = &kActingKey;
const void *kWindowFullScreenKey = &kWindowFullScreenKey;

BOOL IsWindowFullScreen(NSWindow *window) {
  return window && ((window.styleMask & NSWindowStyleMaskFullScreen) || objc_getAssociatedObject(window, kActedFullScreenKey));
}

const void *kActedOcclusionKey = &kActedOcclusionKey;
#if DEBUG
const void *kActedSpaceKey = &kActedSpaceKey;
bool gActedScreenLocked = false;
#endif

void ActOcclusion(NSWindow *window, NSNumber *visible) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Method m = class_getInstanceMethod(NSWindow.class, @selector(occlusionState));
    auto original = (NSWindowOcclusionState(*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^NSWindowOcclusionState(NSWindow *w) {
      NSNumber *acted = objc_getAssociatedObject(w, kActedOcclusionKey);
      return acted ? (acted.boolValue ? NSWindowOcclusionStateVisible : 0) : original(w, @selector(occlusionState));
    }));
  });
  objc_setAssociatedObject(window, kActedOcclusionKey, visible, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (getenv("SOLARA_TRACE_VISIBILITY")) NSLog(@"[solaracore-vis] window %ld acted occlusion %@", (long)window.windowNumber, visible ?: @"off");
  [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidChangeOcclusionStateNotification object:window];
}

NSTimeInterval gActedOcclusionGap = NAN;
const void *kActedOcclusionTurnKey = &kActedOcclusionTurnKey;
const void *kActedRestoreFrameKey = &kActedRestoreFrameKey;

void ActWindowFullScreen(SolaraCoreWindow *coreWindow, BOOL enter, NSTimeInterval seconds) {
  NSWindow *window = coreWindow.window;
  if (!window || objc_getAssociatedObject(window, kActingKey)) return;
  __weak NSWindow *weakWindow = window;
  __weak SolaraCoreWindow *weakCore = coreWindow;
  void (^set)(BOOL) = ^(BOOL on) {
    if (NSWindow *w = weakWindow) objc_setAssociatedObject(w, kActedFullScreenKey, on ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SolaraCoreWindow *c = weakCore;
    if ([c respondsToSelector:@selector(setActedFullScreen:)]) c.actedFullScreen = on;
  };
  NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
  const BOOL trace = getenv("SOLARA_TRACE_VISIBILITY") != nullptr;
  if (trace) NSLog(@"[solaracore-vis] window %ld acted %@", (long)window.windowNumber, enter ? @"willEnterFullScreen" : @"willExitFullScreen");
  [center postNotificationName:enter ? NSWindowWillEnterFullScreenNotification : NSWindowWillExitFullScreenNotification object:window];
  if (enter) set(YES);
  if (enter) {
    objc_setAssociatedObject(window, kActedRestoreFrameKey, [NSValue valueWithRect:window.frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (NSScreen *screen = window.screen ?: NSScreen.mainScreen) [window setFrame:screen.frame display:YES];
  } else if (NSValue *restore = objc_getAssociatedObject(window, kActedRestoreFrameKey)) {
    objc_setAssociatedObject(window, kActedRestoreFrameKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [window setFrame:restore.rectValue display:YES];
  }
  objc_setAssociatedObject(window, kActingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  const NSTimeInterval gap = gActedOcclusionGap;
  if (!isnan(gap)) {
    NSObject *turn = [NSObject new];
    objc_setAssociatedObject(window, kActedOcclusionTurnKey, turn, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ActOcclusion(window, @NO);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, seconds + gap) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      NSWindow *w = weakWindow;
      if (w && objc_getAssociatedObject(w, kActedOcclusionTurnKey) == turn) ActOcclusion(w, @YES);
    });
  }
  void (^finish)(void) = ^{
    NSWindow *w = weakWindow;
    if (!w) return;
    objc_setAssociatedObject(w, kActingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!enter) set(NO);
    if (trace) NSLog(@"[solaracore-vis] window %ld acted %@", (long)w.windowNumber, enter ? @"didEnterFullScreen" : @"didExitFullScreen");
    [center postNotificationName:enter ? NSWindowDidEnterFullScreenNotification : NSWindowDidExitFullScreenNotification object:w];
  };
  if (seconds > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), finish);
  else finish();
}

NSTimeInterval &ActedTransition() {
  static NSTimeInterval seconds = NSProcessInfo.processInfo.environment[@"SOLARA_FAKE_FULLSCREEN_MS"].doubleValue / 1000;
  return seconds;
}

void ToggleWindowFullScreen(SolaraCoreWindow *coreWindow) {
  NSWindow *window = coreWindow.window;
  if (!solaracore_host::Background()) return [window toggleFullScreen:nil];
  const BOOL enter = !IsWindowFullScreen(window);
  solaracore_host::LogActivation(enter ? @"toggleFullScreen: (page full screen; acted out)" : @"toggleFullScreen: (page left full screen; acted out)");
  ActWindowFullScreen(coreWindow, enter, ActedTransition());
}

}

NSNotificationName const SolaraCoreWindowSeenDidChange = @"SolaraCoreWindowSeenDidChange";

static const NSTimeInterval kPageDrawWait = 0.4;

@interface ACPageDrawWait : NSObject
@end

@implementation ACPageDrawWait {
  __weak SolaraCoreTab *_tab;
  NSInteger (^_test)(BOOL fullScreen, BOOL fills);
  void (^_done)(void);
}

+ (void)tab:(SolaraCoreTab *)tab draws:(NSInteger (^)(BOOL fullScreen, BOOL fills))test then:(void (^)(void))done {
  NSView *page = tab.view;
  if (!page.window || page.isHiddenOrHasHiddenAncestor || ![tab respondsToSelector:@selector(evaluate:completion:)]) return done();
  ACPageDrawWait *wait = [ACPageDrawWait new];
  wait->_tab = tab;
  wait->_test = test;
  wait->_done = done;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPageDrawWait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    if (wait->_done && getenv("SOLARA_TRACE_VISIBILITY")) NSLog(@"[solaracore-vis] full screen: the page didn't draw in time");
    [wait finish];
  });
  [wait ask];
}

- (void)finish {
  void (^done)(void) = _done;
  _done = nil;
  if (done) done();
}

- (void)ask {
  SolaraCoreTab *tab = _tab;
  NSView *page = tab.view;
  if (!_done) return;
  if (!page.window) return [self finish];
  const NSSize asked = [page convertRect:page.bounds toView:nil].size;
  __weak ACPageDrawWait *weakSelf = self;
  [tab evaluate:@"requestAnimationFrame(() => requestAnimationFrame(() => post('result', JSON.stringify("
                @"[innerWidth * devicePixelRatio, innerHeight * devicePixelRatio, !!document.fullscreenElement]))))"
     completion:^(NSString *json) {
       [weakSelf answered:json asked:asked];
     }];
}

- (void)answered:(NSString *)json asked:(NSSize)asked {
  if (!_done) return;
  NSView *page = _tab.view;
  NSWindow *window = page.window;
  if (!window || !json) return [self finish];
  NSArray *drawn = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
  if (![drawn isKindOfClass:NSArray.class] || drawn.count != 3 || ![drawn[0] isKindOfClass:NSNumber.class] ||
      ![drawn[1] isKindOfClass:NSNumber.class] || ![drawn[2] isKindOfClass:NSNumber.class])
    return [self finish];
  const NSSize now = [page convertRect:page.bounds toView:nil].size, pixels = [page convertSizeToBacking:page.bounds.size];
  const NSSize content = window.contentView.bounds.size;
  const BOOL fills = fabs(now.width - content.width) < 1 && fabs(now.height - content.height) < 1;
  const BOOL sized = NSEqualSizes(asked, now) && fabs([drawn[0] doubleValue] - pixels.width) <= 2 &&
                     fabs([drawn[1] doubleValue] - pixels.height) <= 2;
  const NSInteger drew = sized ? _test([drawn[2] boolValue], fills) : 0;
  if (getenv("SOLARA_TRACE_VISIBILITY"))
    NSLog(@"[solaracore-vis] full screen: page drew %@, its view %@ (fills=%d) -> %ld", json, NSStringFromSize(pixels), fills, (long)drew);
  if (drew) return [self finish];
  [self ask];
}

@end

static const NSTimeInterval kPageCoverPicture = 0.25;
static const NSTimeInterval kPageCoverLimit = 4;
static BOOL gPageCoverOff = NO;

@interface ACPageCover : NSView
@property(readonly, weak) SolaraCoreTab *tab;
@end

@implementation ACPageCover {
  CGImageRef _picture;
  NSSize _pictured;
}

+ (void)coverTabs:(NSArray<SolaraCoreTab *> *)tabs then:(void (^)(NSArray<ACPageCover *> *covers))then {
  NSMutableArray<ACPageCover *> *covers = [NSMutableArray array];
  __block NSUInteger waiting = tabs.count + 1;
  void (^one)(ACPageCover *) = ^(ACPageCover *cover) {
    if (cover) [covers addObject:cover];
    if (--waiting == 0) then(covers);
  };
  for (SolaraCoreTab *tab in tabs) [self coverTab:tab then:one];
  one(nil);
}

+ (void)coverTab:(SolaraCoreTab *)tab then:(void (^)(ACPageCover *cover))then {
  NSView *page = tab.view;
  if (gPageCoverOff || !page.window || page.isHiddenOrHasHiddenAncestor ||
      ![tab respondsToSelector:@selector(copyPicture:completion:)])
    return then(nil);
  __weak SolaraCoreTab *weakTab = tab;
  __weak NSWindow *weakWindow = page.window;
  __weak NSView *weakHost = page.superview;
  const NSSize pictured = page.bounds.size;
  [tab copyPicture:kPageCoverPicture
        completion:^(CGImageRef picture) {
          SolaraCoreTab *t = weakTab;
          NSView *now = t.view;
          if (!picture || !now.window || now.window != weakWindow || now.superview != weakHost) return then(nil);
          ACPageCover *cover = [[ACPageCover alloc] initWithFrame:now.bounds picture:picture];
          cover->_tab = t;
          cover->_pictured = pictured;
          [now addSubview:cover];
          [cover displayIfNeeded];
          cover.layer.contents = (__bridge id)cover->_picture;
          then(cover);
        }];
}

- (instancetype)initWithFrame:(NSRect)frame picture:(CGImageRef)picture {
  if ((self = [super initWithFrame:frame])) {
    _picture = CGImageRetain(picture);
    self.wantsLayer = YES;
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    __weak ACPageCover *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPageCoverLimit * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [weakSelf uncover:NO];
    });
  }
  return self;
}

- (void)dealloc {
  CGImageRelease(_picture);
}

- (BOOL)wantsUpdateLayer {
  return YES;
}

- (void)updateLayer {
  self.layer.contents = (__bridge id)_picture;
  self.layer.contentsGravity = kCAGravityResize;
}

- (NSView *)hitTest:(NSPoint)point {
  return nil;
}

- (BOOL)isAccessibilityElement {
  return NO;
}

- (void)repicture {
  SolaraCoreTab *tab = _tab;
  NSView *page = tab.view;
  if (!self.superview || !page) return;
  __weak ACPageCover *weakSelf = self;
  const NSSize before = _pictured;
  [ACPageDrawWait tab:tab
                draws:^NSInteger(BOOL, BOOL) { return NSEqualSizes(page.bounds.size, before) ? 0 : 1; }
                 then:^{
                   ACPageCover *me = weakSelf;
                   SolaraCoreTab *t = me.tab;
                   const NSSize now = t.view.bounds.size;
                   if (!me.superview || !t || NSEqualSizes(now, before)) return;
                   [t copyPicture:kPageCoverPicture
                       completion:^(CGImageRef picture) {
                         ACPageCover *again = weakSelf;
                         if (!picture || !again.superview) return;
                         CGImageRelease(again->_picture);
                         again->_picture = CGImageRetain(picture);
                         again->_pictured = now;
                         again.layer.contents = (__bridge id)again->_picture;
                       }];
                 }];
}

- (void)uncover:(BOOL)fade {
  if (!self.superview) return;
  if (!fade) return [self removeFromSuperview];
  [NSAnimationContext
      runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.1;
        self.animator.alphaValue = 0;
      }
      completionHandler:^{
        [self removeFromSuperview];
      }];
}

@end

@interface ACWindowFullScreen : NSObject
- (SolaraCoreTab *)probedTab;
- (BOOL)covered;
- (NSInteger)covers;
- (BOOL)transitioning;
- (BOOL)pageFullScreen;
- (BOOL)enteredForPage;
@end

namespace {

const void *kFullScreenLightsKey = &kFullScreenLightsKey;
const void *kFullScreenLightsWatchKey = &kFullScreenLightsWatchKey;
const void *kFullScreenWindowedButtonsKey = &kFullScreenWindowedButtonsKey;

}

@protocol ACFullScreenIslandSurface
- (void)updateFullscreen:(BOOL)fullscreen page:(BOOL)page reveal:(CGFloat)reveal menuBottom:(CGFloat)menuBottom closeCenter:(NSPoint)closeCenter windowedButtons:(NSArray<NSValue *> *)windowedButtons;
@end

@class ACTitlebarRevealWatch;

@interface ACTitlebarRevealFrame : NSObject
@property(nonatomic, weak) ACTitlebarRevealWatch *watch;
- (void)step:(CADisplayLink *)link;
@end

@interface ACTitlebarRevealWatch : NSObject
@property(nonatomic, weak, readonly) NSWindow *bar;
- (instancetype)initWithWindow:(NSWindow *)window findBar:(NSWindow * (^)(NSWindow *))findBar changed:(void (^)(void))changed;
- (void)refresh;
- (void)tick;
- (void)stop;
@end

@implementation ACTitlebarRevealFrame

- (void)step:(CADisplayLink *)link {
  ACTitlebarRevealWatch *watch = self.watch;
  if (watch) [watch tick];
  else [link invalidate];
}

@end

@implementation ACTitlebarRevealWatch {
  __weak NSWindow *_window;
  NSWindow * (^_findBar)(NSWindow *);
  void (^_changed)(void);
  NSArray *_windowObservers;
  NSArray *_barObservers;
  NSArray *_screenObservers;
  CADisplayLink *_link;
  BOOL _stopped;
  CGFloat _barFrameAlpha;
  BOOL _barIgnoresMouseEvents;
}

- (instancetype)initWithWindow:(NSWindow *)window findBar:(NSWindow * (^)(NSWindow *))findBar changed:(void (^)(void))changed {
  if ((self = [super init])) {
    _window = window;
    _findBar = [findBar copy];
    _changed = [changed copy];
    _windowObservers = [self observe:@[ NSWindowDidChangeScreenNotification, NSWindowDidMoveNotification, NSWindowDidResizeNotification, NSWindowDidChangeOcclusionStateNotification, NSWindowWillCloseNotification ] of:window];
    _screenObservers = [self observe:@[ NSApplicationDidChangeScreenParametersNotification ] of:nil];
  }
  return self;
}

- (NSArray *)observe:(NSArray<NSNotificationName> *)names of:(NSWindow *)object {
  __weak ACTitlebarRevealWatch *weakSelf = self;
  NSMutableArray *observers = [NSMutableArray array];
  for (NSNotificationName name in names)
    [observers addObject:[NSNotificationCenter.defaultCenter addObserverForName:name
                                                                         object:object
                                                                          queue:nil
                                                                     usingBlock:^(NSNotification *note) {
                                                                       if ([note.name isEqualToString:NSWindowWillCloseNotification]) [weakSelf stop];
                                                                       else [weakSelf refresh];
                                                                     }]];
  return observers;
}

- (void)forget:(NSArray *)observers {
  for (id observer in observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
}

- (void)restoreBar {
  if (!_bar) return;
  _bar.contentView.superview.alphaValue = _barFrameAlpha;
  _bar.ignoresMouseEvents = _barIgnoresMouseEvents;
}

- (void)bind {
  NSWindow *window = _window;
  NSWindow *bar = window ? _findBar(window) : nil;
  if (bar == _bar && (bar || !_barObservers.count)) return;
  [self restoreBar];
  [self forget:_barObservers];
  _barObservers = nil;
  _bar = bar;
  _barFrameAlpha = bar.contentView.superview.alphaValue;
  _barIgnoresMouseEvents = bar.ignoresMouseEvents;
  if (bar)
    _barObservers = [self observe:@[ NSWindowDidMoveNotification, NSWindowDidResizeNotification, NSWindowDidChangeOcclusionStateNotification ] of:bar];
}

- (void)tick {
  if (_stopped) return;
  if (!_window.contentView || !(_window.styleMask & NSWindowStyleMaskFullScreen)) return [self stop];
  [self bind];
  _bar.contentView.superview.alphaValue = 0;
  _bar.ignoresMouseEvents = YES;
  _changed();
}

- (void)refresh {
  if (_stopped) return;
  [self tick];
  if (_stopped || _link) return;
  ACTitlebarRevealFrame *target = [ACTitlebarRevealFrame new];
  target.watch = self;
  _link = [_window.contentView displayLinkWithTarget:target selector:@selector(step:)];
  [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stop {
  if (_stopped) return;
  _stopped = YES;
  [_link invalidate];
  _link = nil;
  [self restoreBar];
  _bar = nil;
  [self forget:_windowObservers];
  [self forget:_barObservers];
  [self forget:_screenObservers];
  _screenObservers = nil;
  _windowObservers = nil;
  _barObservers = nil;
}

- (void)dealloc {
  [self stop];
}

@end

namespace {

const void *kTitlebarRevealWatchKey = &kTitlebarRevealWatchKey;

NSWindow *FullScreenTitlebarWindow(NSWindow *window) {
  NSWindow *bar = [window standardWindowButton:NSWindowCloseButton].window;
  return bar != window ? bar : nil;
}

BOOL FullScreenTitlebarRevealed(NSWindow *window) {
  ACTitlebarRevealWatch *watch = window ? objc_getAssociatedObject(window, kTitlebarRevealWatchKey) : nil;
  NSWindow *bar = watch.bar;
  if (!bar || !(window.styleMask & NSWindowStyleMaskFullScreen) || !bar.isVisible || bar.alphaValue <= 0) return NO;
  return NSHeight(NSIntersectionRect(bar.frame, window.screen.frame)) > 0;
}

CGFloat FullScreenTitlebarProgress(NSWindow *window) {
  ACTitlebarRevealWatch *watch = window ? objc_getAssociatedObject(window, kTitlebarRevealWatchKey) : nil;
  NSWindow *bar = watch.bar;
  if (!FullScreenTitlebarRevealed(window) || NSHeight(bar.frame) <= 0) return 0;
  return MIN(1, MAX(0, NSHeight(NSIntersectionRect(bar.frame, window.screen.frame)) / NSHeight(bar.frame)));
}

NSArray<NSValue *> *WindowedTrafficLightFrames(NSWindow *window) {
  if (NSArray *saved = objc_getAssociatedObject(window, kFullScreenWindowedButtonsKey)) return saved;
  NSMutableArray *frames = [NSMutableArray array];
  NSArray<NSButton *> *buttons = TrafficLightButtons(window);
  NSButton *close = buttons.firstObject;
  const NSSize size = close ? close.frame.size : NSMakeSize(14, 14);
  const NSPoint center = LightsCenter(objc_getAssociatedObject(window, kLightsCenterKey), size);
  for (NSButton *button in buttons)
    [frames addObject:[NSValue valueWithRect:NSMakeRect(center.x - size.width / 2 + NSMinX(button.frame) - NSMinX(close.frame),
                                                      center.y - size.height / 2, NSWidth(button.frame), NSHeight(button.frame))]];
  return frames;
}

void CaptureWindowedTrafficLights(NSWindow *window) {
  SettleTrafficLights(window);
  NSView *frameView = window.contentView.superview;
  NSMutableArray *frames = [NSMutableArray array];
  for (NSButton *button in TrafficLightButtons(window)) {
    const NSRect rect = [button convertRect:button.bounds toView:frameView];
    const CGFloat top = frameView.isFlipped ? NSMinY(rect) - NSMinY(frameView.bounds) : NSMaxY(frameView.bounds) - NSMaxY(rect);
    [frames addObject:[NSValue valueWithRect:NSMakeRect(NSMinX(rect) - NSMinX(frameView.bounds), top, NSWidth(rect), NSHeight(rect))]];
  }
  objc_setAssociatedObject(window, kFullScreenWindowedButtonsKey, frames, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void PlaceFullScreenLights(NSWindow *window) {
  NSView<ACFullScreenIslandSurface> *lights = window ? objc_getAssociatedObject(window, kFullScreenLightsKey) : nil;
  NSView *frameView = window.contentView.superview;
  if (!lights || !frameView) return;
  ACWindowFullScreen *state = objc_getAssociatedObject(window, kWindowFullScreenKey);
  NSScreen *screen = window.screen;
  const CGFloat menuHeight = MAX(MAX(NSApp.mainMenu.menuBarHeight, NSStatusBar.systemStatusBar.thickness),
                                 screen.safeAreaInsets.top);
  const NSPoint menuEdge = [frameView convertPoint:[window convertPointFromScreen:NSMakePoint(NSMinX(screen.frame), NSMaxY(screen.frame) - menuHeight)] fromView:nil];
  const CGFloat menuBottom = MAX(0, frameView.isFlipped ? menuEdge.y - NSMinY(frameView.bounds) : NSMaxY(frameView.bounds) - menuEdge.y);
  NSArray<NSValue *> *windowedButtons = WindowedTrafficLightFrames(window);
  const NSSize buttonSize = windowedButtons.count ? windowedButtons.firstObject.rectValue.size : NSMakeSize(14, 14);
  [lights updateFullscreen:IsWindowFullScreen(window)
                      page:state.pageFullScreen
                    reveal:FullScreenTitlebarProgress(window)
                menuBottom:menuBottom
               closeCenter:LightsCenter(objc_getAssociatedObject(window, kLightsCenterKey), buttonSize)
           windowedButtons:windowedButtons];
}

void ShowFullScreenLights(NSWindow *window, BOOL show) {
  NSView *lights = objc_getAssociatedObject(window, kFullScreenLightsKey);
  if (!show) {
    [lights removeFromSuperview];
    objc_setAssociatedObject(window, kFullScreenLightsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return;
  }
  NSView *frameView = window.contentView.superview;
  if (lights || !frameView) return;
  Class islandClass = NSClassFromString(@"SolaraFullScreenIsland");
  if (!islandClass) return;
  lights = [[islandClass alloc] initWithFrame:NSZeroRect];
  objc_setAssociatedObject(window, kFullScreenLightsKey, lights, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [frameView addSubview:lights positioned:NSWindowAbove relativeTo:nil];
  PlaceFullScreenLights(window);
}

void HideStandardLights(NSWindow *window, BOOL hide) {
  for (NSButton *button in TrafficLightButtons(window)) button.hidden = hide;
}

void ShowLightsForReveal(NSWindow *window) {
  if (!objc_getAssociatedObject(window, kFullScreenLightsKey)) return;
  HideStandardLights(window, YES);
  PlaceFullScreenLights(window);
}

void WatchTitlebarReveal(NSWindow *window) {
  if (!(window.styleMask & NSWindowStyleMaskFullScreen)) return;
  ACTitlebarRevealWatch *watch = objc_getAssociatedObject(window, kTitlebarRevealWatchKey);
  if (!watch) {
    __weak NSWindow *weakWindow = window;
    watch = [[ACTitlebarRevealWatch alloc] initWithWindow:window
                                                  findBar:^NSWindow *(NSWindow *w) { return FullScreenTitlebarWindow(w); }
                                                  changed:^{
                                                    if (NSWindow *w = weakWindow) ShowLightsForReveal(w);
                                                  }];
    objc_setAssociatedObject(window, kTitlebarRevealWatchKey, watch, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  [watch refresh];
}

void LogFullScreenTitlebar(NSWindow *window) {
  ACTitlebarRevealWatch *watch = objc_getAssociatedObject(window, kTitlebarRevealWatchKey);
  NSWindow *bar = FullScreenTitlebarWindow(window);
  NSLog(@"[solaracore-fullscreen] window %ld entered: toolbar window %@ frame %@ visible %d alpha %.2f level %ld frameHidden %d; "
        @"screen %@; reveal watch %d revealed %d",
        (long)window.windowNumber, bar ? @"found" : @"none", bar ? NSStringFromRect(bar.frame) : @"-", bar.isVisible, bar.alphaValue,
        (long)bar.level, bar.contentView.superview.hidden, NSStringFromRect(window.screen.frame), watch != nil, FullScreenTitlebarRevealed(window));
}

void UnwatchTitlebarReveal(NSWindow *window) {
  ACTitlebarRevealWatch *watch = objc_getAssociatedObject(window, kTitlebarRevealWatchKey);
  if (!watch) return;
  [watch stop];
  objc_setAssociatedObject(window, kTitlebarRevealWatchKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

}

@interface ACFullScreenLightsWatch : NSObject
@end

@implementation ACFullScreenLightsWatch {
  __weak NSWindow *_window;
}

+ (void)watchWindow:(NSWindow *)window {
  if (!window || objc_getAssociatedObject(window, kFullScreenLightsWatchKey)) return;
  ACFullScreenLightsWatch *watch = [[ACFullScreenLightsWatch alloc] init];
  watch->_window = window;
  NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
  [center addObserver:watch selector:@selector(willEnter) name:NSWindowWillEnterFullScreenNotification object:window];
  [center addObserver:watch selector:@selector(didEnter) name:NSWindowDidEnterFullScreenNotification object:window];
  [center addObserver:watch selector:@selector(didExit) name:NSWindowDidExitFullScreenNotification object:window];
  for (NSNotificationName name in @[ NSWindowDidResizeNotification, NSWindowDidUpdateNotification, NSWindowDidChangeBackingPropertiesNotification ])
    [center addObserver:watch selector:@selector(refreshWindowed) name:name object:window];
  objc_setAssociatedObject(window, kFullScreenLightsWatchKey, watch, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)willEnter {
  NSWindow *window = _window;
  if (!window) return;
  CaptureWindowedTrafficLights(window);
}

- (void)refreshWindowed {
  NSWindow *window = _window;
  if (!window || (window.styleMask & NSWindowStyleMaskFullScreen)) return;
  PositionTrafficLights(window);
}

- (void)didEnter {
  NSWindow *window = _window;
  if (!window) return;
  ShowFullScreenLights(window, YES);
  HideStandardLights(window, YES);
  WatchTitlebarReveal(window);
  ShowLightsForReveal(window);
  LogFullScreenTitlebar(window);
}

- (void)didExit {
  NSWindow *window = _window;
  if (!window) return;
  UnwatchTitlebarReveal(window);
  HideStandardLights(window, NO);
  ShowFullScreenLights(window, NO);
  objc_setAssociatedObject(window, kFullScreenWindowedButtonsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  RetileTrafficLights(window);
}

@end

namespace {

void WatchFullScreenLights(NSWindow *window) {
  [ACFullScreenLightsWatch watchWindow:window];
}

}

static BOOL displaysAsleep;
static BOOL systemAsleep;
static NSMapTable<SolaraCoreTab *, dispatch_block_t> *pausedDepartures;
static bool ScreenLocked();
static NSString *const SightResumed = @"SolaraCoreSightResumed";

static void WatchWindowSession() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    [NSNotificationCenter.defaultCenter addObserverForName:SightResumed object:nil queue:nil usingBlock:^(NSNotification *) {
      if (!pausedDepartures) return;
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (ScreenLocked()) return;
        NSMapTable *waiting = pausedDepartures;
        pausedDepartures = nil;
        for (dispatch_block_t depart in waiting.objectEnumerator) depart();
      });
    }];
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    for (NSString *name in @[ NSWorkspaceWillSleepNotification, NSWorkspaceScreensDidSleepNotification,
                             NSWorkspaceDidWakeNotification, NSWorkspaceScreensDidWakeNotification, NSWorkspaceSessionDidBecomeActiveNotification ]) {
      [workspace addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if ([name isEqual:NSWorkspaceWillSleepNotification]) systemAsleep = YES;
        if ([name isEqual:NSWorkspaceScreensDidSleepNotification]) displaysAsleep = YES;
        if ([name isEqual:NSWorkspaceDidWakeNotification]) systemAsleep = NO;
        if ([name isEqual:NSWorkspaceScreensDidWakeNotification]) displaysAsleep = NO;
        if (systemAsleep || displaysAsleep) return;
        [NSNotificationCenter.defaultCenter postNotificationName:SightResumed object:nil];
      }];
    }
    [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.screenIsUnlocked" object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *) {
      [NSNotificationCenter.defaultCenter postNotificationName:SightResumed object:nil];
    }];
  });
}

static bool ScreenLocked() {
#if DEBUG
  if (gActedScreenLocked) return true;
#endif
  if (solaracore_host::Background() && !getenv("SOLARA_ALLOW_OCCLUSION")) return false;
  if (systemAsleep || displaysAsleep) return true;
  NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
  return ![session[@"kCGSSessionOnConsoleKey"] boolValue] || [session[@"CGSSessionScreenIsLocked"] boolValue];
}

static void ReadWindowList(void (^reply)(NSArray *)) {
  static NSMutableArray *waiting;
  if (waiting) return [waiting addObject:[reply copy]];
  waiting = [NSMutableArray arrayWithObject:[reply copy]];
  dispatch_async(dispatch_get_main_queue(), ^{
    NSArray *batch = waiting;
    waiting = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(
          kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
      dispatch_async(dispatch_get_main_queue(), ^{
        for (void (^deliver)(NSArray *) in batch) deliver(list);
      });
    });
  });
}

static solaracore_host::WindowSight WindowSightFor(NSWindow *window, BOOL visible, NSArray *windows) {
  solaracore_host::WindowSight sight{NSApp.hidden || window.miniaturized, !!visible, !![window isOnActiveSpace], std::nullopt, false};
  if (windows.count) sight.onScreen = false;
  for (NSDictionary *info in windows) {
    if ([info[(id)kCGWindowNumber] integerValue] == window.windowNumber) sight.onScreen = true;
    NSInteger layer = [info[(id)kCGWindowLayer] integerValue];
    NSString *owner = info[(id)kCGWindowOwnerName];
    if (layer == 18 && [owner isEqual:@"Dock"]) {
      CGRect bounds;
      if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &bounds)) continue;
      for (NSScreen *screen in NSScreen.screens) {
        CGRect display = CGDisplayBounds([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue]);
        if (CGRectContainsPoint(bounds, CGPointMake(CGRectGetMidX(display), CGRectGetMidY(display))) &&
            bounds.size.width >= display.size.width * 0.9 && bounds.size.height >= display.size.height * 0.9) sight.overview = true;
      }
    }
  }
  return sight;
}

@implementation ACWindowFullScreen {
  __weak SolaraCoreWindow *_coreWindow;
  __weak SolaraCoreTab *_tab;
  BOOL _entered;
  NSInteger _asked;
  BOOL _transitioning;
  BOOL _ours;
  BOOL _settling;
  NSUInteger _sightTurn;
  NSUInteger _sampleTurn;
  NSMapTable<SolaraCoreTab *, dispatch_block_t> *_departures;
  id _spaceObserver;
  BOOL _seen;
  BOOL _closed;
  NSArray *_observers;
  __weak SolaraCoreTab *_leftTab;
  NSInteger _waitingFor;
  NSUInteger _wait;
  BOOL _askedWait;
  BOOL _drew;
  NSInteger _telling;
  NSArray<ACPageCover *> *_covers;
  __weak SolaraCoreTab *_lastTab;
  NSUInteger _coverTurn;
  BOOL _picturing;
}

+ (instancetype)ofWindow:(SolaraCoreWindow *)coreWindow create:(BOOL)create {
  NSWindow *window = coreWindow.window;
  if (!window) return nil;
  ACWindowFullScreen *state = objc_getAssociatedObject(window, kWindowFullScreenKey);
  if (state && state->_coreWindow == coreWindow) return state;
  if (!create) return nil;
  state = [[ACWindowFullScreen alloc] initWithCoreWindow:coreWindow];
  objc_setAssociatedObject(window, kWindowFullScreenKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return state;
}

- (instancetype)initWithCoreWindow:(SolaraCoreWindow *)coreWindow {
  if ((self = [super init])) {
    WatchWindowSession();
    _coreWindow = coreWindow;
    _seen = YES;
    __weak ACWindowFullScreen *weakSelf = self;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    NSMutableArray *observers = [NSMutableArray array];
    for (NSNotificationName name in @[
           NSWindowWillEnterFullScreenNotification, NSWindowWillExitFullScreenNotification, NSWindowDidEnterFullScreenNotification,
           NSWindowDidExitFullScreenNotification, NSWindowDidChangeOcclusionStateNotification, NSWindowWillCloseNotification,
           NSWindowDidChangeScreenNotification, NSWindowDidMiniaturizeNotification, NSWindowDidDeminiaturizeNotification, NSWindowDidBecomeKeyNotification
         ]) {
      [observers addObject:[center addObserverForName:name
                                               object:coreWindow.window
                                                queue:nil
                                           usingBlock:^(NSNotification *note) {
                                             [weakSelf windowDid:note.name];
                                           }]];
    }
    for (NSNotificationName name in @[ NSApplicationDidHideNotification, NSApplicationDidUnhideNotification, NSApplicationDidChangeScreenParametersNotification, SightResumed ]) {
      [observers addObject:[center addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
        [weakSelf windowDid:note.name];
      }]];
    }
    _spaceObserver = [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { [weakSelf windowDid:note.name]; }];
    _observers = observers;
    [self checkSight];
  }
  return self;
}

- (void)dealloc {
  if (_spaceObserver) [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:_spaceObserver];
  for (id observer in _observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
}

- (BOOL)occlusionActed {
  return solaracore_host::Background() && (!getenv("SOLARA_ALLOW_OCCLUSION") || objc_getAssociatedObject(_coreWindow.window, kActedOcclusionKey));
}

- (BOOL)windowVisible {
  NSWindow *window = _coreWindow.window;
  if (!window) return NO;
  if ([self occlusionActed] && !objc_getAssociatedObject(window, kActedOcclusionKey)) return YES;
  return (window.occlusionState & NSWindowOcclusionStateVisible) != 0;
}

- (void)windowDid:(NSNotificationName)name {
  if ([name isEqualToString:NSWindowWillCloseNotification]) {
    _closed = YES;
    _departures = nil;
    for (ACPageCover *cover in _covers) [cover uncover:NO];
    _covers = nil;
    return;
  }
  const BOOL will = [name isEqualToString:NSWindowWillEnterFullScreenNotification] || [name isEqualToString:NSWindowWillExitFullScreenNotification];
  const BOOL did = [name isEqualToString:NSWindowDidEnterFullScreenNotification] || [name isEqualToString:NSWindowDidExitFullScreenNotification];
  const BOOL entering = [name isEqualToString:NSWindowWillEnterFullScreenNotification] || [name isEqualToString:NSWindowDidEnterFullScreenNotification];
  if (will) {
    _transitioning = _settling = YES;
    _ours = _asked == (entering ? 1 : -1);
    _asked = 0;
    for (ACPageCover *cover in _covers) [cover repicture];
  }
  if (did) _transitioning = NO;
  if ([name isEqual:NSWindowDidChangeOcclusionStateNotification] && !_settling && !_departures && _seen == [self windowVisible]) return;
  [self checkSight];
  if (!did) return;
  [self uncoverWhenDrawn];
  const BOOL ours = _ours;
  _ours = NO;
  __weak ACWindowFullScreen *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf settled:entering ours:ours]; });
}

- (void)checkSight {
  const NSUInteger turn = ++_sightTurn;
  if (_closed || _transitioning) return;
  if (!_seen && [self windowVisible]) [self sampleSight:turn settled:NO retry:NO];
  __weak ACWindowFullScreen *weakSelf = self;
  const int delay = solaracore_host::WindowSight::delay(_settling);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    [weakSelf sampleSight:turn settled:YES retry:YES];
  });
}

- (void)sampleSight:(NSUInteger)turn settled:(BOOL)settled retry:(BOOL)retry {
  NSWindow *window = _coreWindow.window;
  if (!window || _closed || _transitioning || _sightTurn != turn ||
      objc_getAssociatedObject(window, kWindowFullScreenKey) != self) return;
  __weak ACWindowFullScreen *weakSelf = self;
  const NSUInteger sample = ++_sampleTurn;
  void (^read)(NSArray *) = ^(NSArray *list) {
    ACWindowFullScreen *state = weakSelf;
    if (!state || state->_sightTurn != turn || state->_sampleTurn != sample || state->_closed || state->_coreWindow.window != window ||
        objc_getAssociatedObject(window, kWindowFullScreenKey) != state) return;
    if (settled) state->_settling = NO;
    const BOOL visible = [state windowVisible];
    auto sight = [state occlusionActed] ? solaracore_host::WindowSight{false, !!visible, true, std::nullopt, false}
                                        : WindowSightFor(window, visible, list);
#if DEBUG
    if (NSString *space = objc_getAssociatedObject(window, kActedSpaceKey)) {
      sight.onActiveSpace = [space isEqual:@"here"];
      sight.onScreen = sight.onActiveSpace || [space isEqual:@"otherDisplay"];
      sight.overview = [space isEqual:@"overview"];
    }
#endif
    if (sight.overview || ScreenLocked()) {
      if (retry) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [weakSelf sampleSight:turn settled:YES retry:NO];
      });
      return;
    }
    [state applySight:sight settled:settled];
  };
  if ([self occlusionActed]) read(nil);
  else ReadWindowList(read);
}

- (void)applySight:(solaracore_host::WindowSight)sight settled:(BOOL)settled {
  const BOOL seen = sight.seen(_seen);
  if (!seen && !settled) return;
  if (getenv("SOLARA_TRACE_VISIBILITY"))
    NSLog(@"[solaracore-vis] window %ld seen=%d (transitioning=%d settling=%d)", (long)_coreWindow.window.windowNumber, seen, _transitioning, _settling);
  NSMapTable *departures = _departures;
  _departures = nil;
  if (seen != _seen) {
    _seen = seen;
    [NSNotificationCenter.defaultCenter postNotificationName:SolaraCoreWindowSeenDidChange object:_coreWindow.window];
  }
  if (!seen)
    for (dispatch_block_t depart in departures.objectEnumerator) depart();
}

- (void)confirmDeparture:(SolaraCoreTab *)tab then:(dispatch_block_t)depart {
  if (_closed || _seen || !_coreWindow.window) return;
  if (!_departures) _departures = [NSMapTable weakToStrongObjectsMapTable];
  [_departures setObject:depart forKey:tab];
  if (!_transitioning && !_settling) [self sampleSight:_sightTurn settled:YES retry:YES];
}

- (BOOL)seen {
  return _seen;
}

- (void)settled:(BOOL)entered ours:(BOOL)ours {
  if (!entered && !ours) {
    _entered = NO;
    SolaraCoreTab *tab = _tab;
    if (tab && [tab respondsToSelector:@selector(exitFullscreen)]) return [tab exitFullscreen];
  }
  [self sync];
}

static NSMapTable<SolaraCoreTab *, NSNumber *> *FullScreenChanges() {
  static NSMapTable *changes = [NSMapTable weakToStrongObjectsMapTable];
  return changes;
}

- (void)tab:(SolaraCoreTab *)tab fullScreen:(BOOL)fullScreen tell:(void (^)(void))tell {
  const NSUInteger change = [FullScreenChanges() objectForKey:tab].unsignedIntegerValue;
  _waitingFor = 0;
  _coverTurn++;
  _picturing = NO;
  if (fullScreen) {
    _tab = _lastTab = tab;
  } else if (_tab == tab || !_tab) {
    if (_tab) _leftTab = _tab;
    _tab = nil;
  }
  PlaceFullScreenLights(_coreWindow.window);
  _telling++;
  __weak ACWindowFullScreen *weakSelf = self;
  __weak SolaraCoreTab *weakTab = tab;
  [ACPageDrawWait tab:tab
                draws:^NSInteger(BOOL drawnFullScreen, BOOL) {
                  if (fullScreen) return drawnFullScreen ? 1 : 0;
                  return drawnFullScreen ? -1 : 1;
                }
                 then:^{
                   ACWindowFullScreen *me = weakSelf;
                   if (me) me->_telling--;
                   SolaraCoreTab *t = weakTab;
                   if (t && [FullScreenChanges() objectForKey:t].unsignedIntegerValue == change) tell();
                   [me sync];
                 }];
}

- (void)sync {
  SolaraCoreWindow *coreWindow = _coreWindow;
  NSWindow *window = coreWindow.window;
  if (!window || _closed || _transitioning) return;
  const BOOL full = IsWindowFullScreen(window), page = _tab != nil;
  const NSInteger toggle = page && !full && !_entered ? 1 : !page && full && _entered ? -1 : 0;
  if (toggle != _waitingFor) {
    _waitingFor = toggle;
    _drew = _askedWait = NO;
    _wait++;
  }
  if (toggle == 1) {
    if (_telling > 0 || _picturing || ![self pageDrew:_tab entering:YES]) return;
    [self coverThenToggle:_tab entering:YES];
  } else if (toggle == -1) {
    if (_telling > 0 || _picturing || ![self pageDrew:_leftTab entering:NO]) return;
    [self coverThenToggle:_leftTab entering:NO];
  } else if (!page) {
    _entered = NO;
  }
}

- (NSArray<SolaraCoreTab *> *)shownTabs:(SolaraCoreTab *)tab entering:(BOOL)entering {
  SolaraCoreWindow *coreWindow = _coreWindow;
  NSWindow *window = coreWindow.window;
  NSMutableArray<SolaraCoreTab *> *tabs = [NSMutableArray array];
  if (tab) [tabs addObject:tab];
  if (entering || !coreWindow.activeProfile) return tabs;
  for (SolaraCoreTab *other in [coreWindow tabsForProfile:coreWindow.activeProfile]) {
    NSView *page = other.view;
    SolaraCoreWebView *view = [SolaraCoreTabs viewForTab:other];
    if (other == tab || page.window != window || page.isHiddenOrHasHiddenAncestor || !view || view.alphaValue < 0.5) continue;
    [tabs addObject:other];
  }
  return tabs;
}

- (void)coverThenToggle:(SolaraCoreTab *)tab entering:(BOOL)entering {
  _picturing = YES;
  const NSUInteger turn = ++_coverTurn;
  __weak ACWindowFullScreen *weakSelf = self;
  [ACPageCover coverTabs:[self shownTabs:tab entering:entering]
                    then:^(NSArray<ACPageCover *> *covers) {
                      ACWindowFullScreen *me = weakSelf;
                      if (!me || me->_coverTurn != turn) {
                        for (ACPageCover *cover in covers) [cover uncover:NO];
                        return;
                      }
                      me->_picturing = NO;
                      for (ACPageCover *cover in me->_covers) [cover uncover:NO];
                      me->_covers = covers;
                      [me toggle:entering];
                    }];
}

- (void)toggle:(BOOL)entering {
  SolaraCoreWindow *coreWindow = _coreWindow;
  NSWindow *window = coreWindow.window;
  const BOOL wanted = window && !_closed && !_transitioning && IsWindowFullScreen(window) != entering &&
                      (entering ? _tab && !_entered : !_tab && _entered);
  if (!wanted) {
    for (ACPageCover *cover in _covers) [cover uncover:NO];
    _covers = nil;
    return [self sync];
  }
  _entered = entering;
  _asked = entering ? 1 : -1;
  if (!entering) _leftTab = nil;
  [CATransaction flush];
  ToggleWindowFullScreen(coreWindow);
  NSArray *covers = _covers;
  if (!covers.count) return;
  __weak ACWindowFullScreen *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    ACWindowFullScreen *me = weakSelf;
    if (me && me->_covers == covers && !me->_transitioning) [me uncoverWhenDrawn];
  });
}

- (SolaraCoreTab *)probedTab {
  return _tab ?: _leftTab ?: _lastTab;
}

- (NSInteger)covers {
  NSInteger covers = 0;
  NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObject:_coreWindow.window.contentView ?: [NSView new]];
  while (views.count) {
    NSView *view = views.lastObject;
    [views removeLastObject];
    if ([view isKindOfClass:ACPageCover.class]) covers++;
    [views addObjectsFromArray:view.subviews];
  }
  return covers;
}

- (BOOL)covered {
  return self.covers > 0;
}

- (BOOL)transitioning {
  return _transitioning;
}

- (BOOL)pageFullScreen {
  return _tab != nil;
}

- (BOOL)enteredForPage {
  return _entered;
}

- (void)uncoverWhenDrawn {
  NSArray<ACPageCover *> *covers = _covers;
  _covers = nil;
  for (ACPageCover *cover in covers) {
    SolaraCoreTab *tab = cover.tab;
    if (!tab) {
      [cover uncover:NO];
      continue;
    }
    [ACPageDrawWait tab:tab
                  draws:^NSInteger(BOOL, BOOL) { return 1; }
                   then:^{
                     dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.034 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                       [cover uncover:YES];
                     });
                   }];
  }
}

- (BOOL)pageDrew:(SolaraCoreTab *)tab entering:(BOOL)entering {
  if (_drew) {
    _drew = _askedWait = NO;
    _waitingFor = 0;
    _wait++;
    return YES;
  }
  if (_askedWait) return NO;
  _askedWait = YES;
  const NSUInteger wait = _wait;
  __weak ACWindowFullScreen *weakSelf = self;
  __block BOOL now = YES;
  [ACPageDrawWait tab:tab
                draws:^NSInteger(BOOL fullScreen, BOOL fills) { return fullScreen == entering && fills == entering; }
                 then:^{
                   ACWindowFullScreen *me = weakSelf;
                   if (!me || me->_wait != wait) return;
                   me->_drew = YES;
                   if (!now) [me sync];
                 }];
  now = NO;
  if (!_drew) return NO;
  _drew = _askedWait = NO;
  _waitingFor = 0;
  _wait++;
  return YES;
}

- (NSDictionary *)state {
  NSWindow *window = _coreWindow.window;
  SolaraCoreTab *tab = _tab;
  return @{
    @"page" : tab ? @(solaracore_host::BrowserId(tab)) : NSNull.null,
    @"entered" : @(_entered),
    @"asked" : @(_asked),
    @"waitingForPage" : @(_waitingFor),
    @"telling" : @(_telling),
    @"picturing" : @(_picturing),
    @"covered" : @([self covered]),
    @"transitioning" : @(_transitioning),
    @"ours" : @(_ours),
    @"settling" : @(_settling),
    @"seen" : @(_seen),
#if DEBUG
    @"sightSamples" : @(_sampleTurn),
    @"pendingDepartures" : @(_departures.count),
#endif
    @"fullScreen" : @(IsWindowFullScreen(window)),
  };
}

@end

namespace {

void AnnounceStrayTab(SolaraCoreTab *tab, int tries) {
  if (tab.closed) return;
  NSString *url = tab.url;
  if ((!url.length || [url isEqualToString:@"about:blank"]) && tries < 20) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ AnnounceStrayTab(tab, tries + 1); });
    return;
  }
  if (!SolaraCoreServices.extensionTabsHandler) return;
  SolaraCoreServices.extensionTabsHandler(@{
    @"action" : @"open", @"url" : url ?: @"", @"profile" : solaracore_host::ProfileName(tab.profile),
    @"incognito" : @(tab.profile.offTheRecord), @"active" : @YES,
    @"window" : NSNull.null, @"extensionId" : @"", @"adoptId" : [SolaraCoreTabs offerTab:tab prefix:@"tab"]
  });
}

void HandOffTab(SolaraCoreTab *tab) {
  SolaraCoreProfile *profile = tab.profile;
  if (!profile) return (void)dispatch_async(dispatch_get_main_queue(), ^{ [tab closeNow]; });
  SolaraCoreWebView *view = [SolaraCoreWindowController hostingViewForProfile:profile];
  if (view || !profile.offTheRecord) {
    if (view && ([view.profile isEqualToString:solaracore_host::ProfileName(profile)] ||
                 solaracore_host::IsOffTheRecordOf(profile, view.profile)))
      [view openedTab:tab adoptId:[SolaraCoreTabs offerTab:tab prefix:@"tab"] disposition:@"foreground"];
    else
      AnnounceStrayTab(tab, 0);
    return;
  }
  if (!(view = [SolaraCoreWindowController hostingViewForProfile:nil])) return;
  [view openedTab:tab adoptId:[SolaraCoreTabs offerTab:tab prefix:@"tab"] disposition:@"incognito"];
}

}

void solaracore_host::ConfirmDeparture(NSWindow *window, SolaraCoreTab *tab, dispatch_block_t depart) {
  if (window) {
    ACWindowFullScreen *state = objc_getAssociatedObject(window, kWindowFullScreenKey);
    [state confirmDeparture:tab then:depart];
  } else if (ScreenLocked()) {
    WatchWindowSession();
    if (!pausedDepartures) pausedDepartures = [NSMapTable weakToStrongObjectsMapTable];
    [pausedDepartures setObject:depart forKey:tab];
  } else {
    depart();
  }
}

@implementation SolaraCoreWindowController {
  NSHashTable<SolaraCoreTab *> *_closing;
  NSString *_chromeToken;
  BOOL _awaitingApp;
  BOOL _showInactive;
  BOOL _announced;
  BOOL _appCloseInFlight;
  id _closeObserver;
  __weak SolaraCoreTab *_chromeActive;
  void (^_revealCancelledClose)(void);
  NSString *_deferredFocusShortcut;
  NSEvent *_deferredFocusEvent;
  BOOL _deferredFocusWasKey;
  NSInteger _deferredFocusGeneration;
}

+ (BOOL)userSees:(NSWindow *)window {
  SolaraCoreWindowController *controller = [self forNSWindow:window];
  if (!controller || controller.stray || controller.standalone) return YES;
  return [[ACWindowFullScreen ofWindow:controller.coreWindow create:YES] seen];
}

+ (instancetype)strayWindowForProfile:(SolaraCoreProfile *)profile {
  SolaraCoreWindow *coreWindow = [[SolaraCoreWindow alloc] initWithContentRect:NSMakeRect(0, 0, 800, 600)];
  if (!coreWindow.window) return nil;
  SolaraCoreWindowController *controller = [[SolaraCoreWindowController alloc] initWithCoreWindow:coreWindow];
  controller->_stray = YES;
  [Controllers() setObject:controller forKey:coreWindow.window];
  return controller;
}

NSMapTable<SolaraCoreProfile *, SolaraCoreWindowController *> *KeeperWindows() {
  static NSMapTable *windows = [NSMapTable weakToStrongObjectsMapTable];
  return windows;
}

+ (instancetype)keeperWindowForProfile:(SolaraCoreProfile *)profile {
  SolaraCoreWindowController *keeper = [KeeperWindows() objectForKey:profile];
  if (keeper.coreWindow && !keeper.coreWindow.closing) return keeper;
  keeper = [self strayWindowForProfile:profile];
  if (keeper) [KeeperWindows() setObject:keeper forKey:profile];
  return keeper;
}

NSMutableDictionary<NSString *, SolaraCoreWindowController *> *ChromeMadeWindows() {
  static NSMutableDictionary *windows = [NSMutableDictionary dictionary];
  return windows;
}

+ (instancetype)chromeMadeWindowForProfile:(SolaraCoreProfile *)profile {
  SolaraCoreWindow *coreWindow = [[SolaraCoreWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1360, 860)];
  NSWindow *window = coreWindow.window;
  if (!window) return nil;
  ConfigureWindow(window);
  SolaraCoreWindowController *controller = [[SolaraCoreWindowController alloc] initWithCoreWindow:coreWindow];
  controller->_chromeToken = NSUUID.UUID.UUIDString;
  controller->_awaitingApp = YES;
  [Controllers() setObject:controller forKey:window];
  ChromeMadeWindows()[controller->_chromeToken] = controller;
  __weak SolaraCoreWindowController *weakController = controller;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    [weakController stopAwaitingApp];
  });
  return controller;
}

+ (instancetype)claimChromeMadeWindow:(NSString *)token {
  SolaraCoreWindowController *controller = token.length ? ChromeMadeWindows()[token] : nil;
  if (!controller) return nil;
  [ChromeMadeWindows() removeObjectForKey:token];
  if (!controller->_awaitingApp || !controller.coreWindow.window) return nil;
  controller->_awaitingApp = NO;
  controller->_revealCancelledClose = nil;
  return controller;
}

+ (void)rejectCancelledChromeWindow:(NSString *)token {
  SolaraCoreWindowController *controller = ChromeMadeWindows()[token];
  if (!controller) return;
  void (^reveal)(void) = controller->_revealCancelledClose;
  if (reveal) reveal();
}

- (void)showAfterCancelledClose {
  SolaraCoreWindow *coreWindow = self.coreWindow;
  NSWindow *window = coreWindow.window;
  if (!window || coreWindow.closing) return;
  if (!self.root) {
    NSMutableArray *profiles = [solaracore_host::LoadedProfiles() mutableCopy];
    if (coreWindow.activeProfile) [profiles insertObject:coreWindow.activeProfile atIndex:0];
    SolaraCoreTab *tab = nil;
    for (SolaraCoreProfile *profile in profiles) {
      for (SolaraCoreTab *candidate in [coreWindow tabsForProfile:profile]) {
        if (!candidate.closed && !candidate.closingWithWindow) {
          tab = candidate;
          break;
        }
      }
      if (tab) break;
    }
    if (tab) {
      NSView *page = tab.view;
      NSView *host = coreWindow.hostView;
      if (page.superview != host) {
        [page removeFromSuperview];
        page.frame = host.bounds;
        page.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [host addSubview:page];
      }
      [coreWindow activateTab:tab];
    }
  }
  if (solaracore_host::Background()) {
    [coreWindow showInactive];
    if (!window.isVisible) [window orderFront:nil];
  } else {
    [window makeKeyAndOrderFront:nil];
  }
}

- (void)stopAwaitingApp {
  if (!_awaitingApp) return;
  _awaitingApp = NO;
  [ChromeMadeWindows() removeObjectForKey:_chromeToken];
  _stray = YES;
  NSArray<SolaraCoreTab *> *tabs = @[];
  for (SolaraCoreProfile *profile in solaracore_host::LoadedProfiles())
    tabs = [tabs arrayByAddingObjectsFromArray:[_coreWindow tabsForProfile:profile]];
  if (!tabs.count) return [_coreWindow close];
  for (SolaraCoreTab *tab in tabs)
    if (![SolaraCoreTabs viewForTab:tab]) HandOffTab(tab);
}

- (void)announceChromeMadeTab:(SolaraCoreTab *)tab tries:(int)tries {
  if (_stray || tab.closed || ![[_coreWindow tabsForProfile:tab.profile] containsObject:tab]) return;
  NSString *moving = [SolaraCoreTabs viewForTab:tab].transferKey;
  NSString *url = tab.url;
  const BOOL blank = !moving.length && (!url.length || [url isEqualToString:@"about:blank"]);
  if ((blank && tries < 20) || (!SolaraCoreServices.extensionTabsHandler && tries < 400)) {
    __weak SolaraCoreWindowController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      [weakSelf announceChromeMadeTab:tab tries:tries + 1];
    });
    return;
  }
  if (!SolaraCoreServices.extensionTabsHandler) return;
  NSMutableDictionary *request = [@{
    @"action" : @"open", @"url" : url ?: @"", @"profile" : solaracore_host::ProfileName(tab.profile),
    @"incognito" : @(tab.profile.offTheRecord),
    @"active" : @(!_chromeActive || _chromeActive == tab), @"window" : NSNull.null, @"extensionId" : @"",
    @"chromeWindow" : _chromeToken, @"focused" : @(!_showInactive)
  } mutableCopy];
  if (moving.length) request[@"tabKey"] = moving;
  else if ([SolaraCoreTabs viewForTab:tab]) return;
  else request[@"adoptId"] = [SolaraCoreTabs offerTab:tab prefix:@"tab"];
  _announced = YES;
  SolaraCoreServices.extensionTabsHandler(request);
}

- (void)window:(SolaraCoreWindow *)window showRequestedActive:(BOOL)active {
  if (_awaitingApp) _showInactive = !active;
}

NSMapTable<SolaraCoreProfile *, SolaraCoreWindowController *> *StandaloneWindows() {
  static NSMapTable *windows = [NSMapTable weakToStrongObjectsMapTable];
  return windows;
}

+ (instancetype)standaloneWindowForProfile:(SolaraCoreProfile *)profile {
  NSMapTable<SolaraCoreProfile *, SolaraCoreWindowController *> *windows = StandaloneWindows();
  SolaraCoreWindowController *controller = [windows objectForKey:profile];
  if (controller && controller.coreWindow.window) return controller;
  SolaraCoreWindow *coreWindow = [[SolaraCoreWindow alloc] initWithContentRect:NSMakeRect(0, 0, 800, 600)];
  if (!coreWindow.window) return nil;
  if ([coreWindow respondsToSelector:@selector(setInternal:)]) coreWindow.internal = YES;
  controller = [[SolaraCoreWindowController alloc] initWithCoreWindow:coreWindow];
  controller->_standalone = YES;
  [Controllers() setObject:controller forKey:coreWindow.window];
  [windows setObject:controller forKey:profile];
  return controller;
}

+ (SolaraCoreWebView *)hostingViewForProfile:(SolaraCoreProfile *)profile {
  SolaraCoreWebView *any = nil;
  for (NSWindow *window in NSApp.orderedWindows) {
    SolaraCoreWindowController *c = [Controllers() objectForKey:window];
    if (!c || c.stray || c.standalone) continue;
    if (SolaraCoreWebView *view = profile ? [c anyShownViewForProfile:profile] : nil) return view;
    any = any ?: [c anyView];
  }
  return profile.offTheRecord ? nil : any;
}

+ (instancetype)holding:(SolaraCoreTab *)tab {
  SolaraCoreProfile *profile = tab.profile;
  if (!profile) return nil;
  for (SolaraCoreWindowController *c in Controllers().objectEnumerator)
    if ([[c.coreWindow tabsForProfile:profile] containsObject:tab]) return c;
  return nil;
}

- (void)noteClosing:(SolaraCoreTab *)tab {
  if (!_closing) _closing = [NSHashTable weakObjectsHashTable];
  [_closing addObject:tab];
  __weak SolaraCoreWindowController *weakSelf = self;
  __weak SolaraCoreTab *weakTab = tab;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    SolaraCoreWindowController *c = weakSelf;
    SolaraCoreTab *t = weakTab;
    if (c && t) [c->_closing removeObject:t];
  });
}

- (BOOL)appChanging {
  return _hostChanges > 0 || _closing.count > 0;
}

+ (instancetype)forNSWindow:(NSWindow *)window {
  return window ? [Controllers() objectForKey:window] : nil;
}

+ (NSArray<SolaraCoreWindowController *> *)all {
  return Controllers().objectEnumerator.allObjects;
}

- (instancetype)initWithCoreWindow:(SolaraCoreWindow *)coreWindow {
  if ((self = [super init])) {
    _coreWindow = coreWindow;
    coreWindow.delegate = self;
    __weak SolaraCoreWindowController *weakSelf = self;
    _closeObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification
                                                                      object:coreWindow.window
                                                                       queue:nil
                                                                  usingBlock:^(NSNotification *note) {
      [weakSelf didCloseWindow:note.object];
    }];
  }
  return self;
}

- (void)dealloc {
  if (_closeObserver) [NSNotificationCenter.defaultCenter removeObserver:_closeObserver];
}

- (void)didCloseWindow:(NSWindow *)window {
  if (_closeObserver) [NSNotificationCenter.defaultCenter removeObserver:_closeObserver];
  _closeObserver = nil;
  objc_setAssociatedObject(self, kProfileSelectionClosedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  objc_setAssociatedObject(self, kProfileSelectionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  [SolaraCoreTabStrip windowClosed:self];
  if (self.appWindowId.length && SolaraCoreServices.extensionTabsHandler)
    SolaraCoreServices.extensionTabsHandler(@{
      @"action" : @"windowCloseCommitted", @"appWindow" : self.appWindowId,
      @"chromeWindow" : _chromeToken ?: @""
    });
  __weak NSWindow *closedWindow = window;
  dispatch_async(dispatch_get_main_queue(), ^{
    NSWindow *closed = closedWindow;
    if (!closed || [SolaraCoreWindowController forNSWindow:closed] != self) return;
    [self.root removeFromSuperview];
    self.root = nil;
    [Controllers() removeObjectForKey:closed];
  });
}

- (SolaraCoreWebView *)viewFor:(SolaraCoreTab *)tab {
  return tab ? [SolaraCoreTabs viewForTab:tab] : nil;
}

- (SolaraCoreWebView *)anyShownViewForProfile:(SolaraCoreProfile *)profile {
  for (SolaraCoreTab *tab in [_coreWindow tabsForProfile:profile]) {
    SolaraCoreWebView *view = [SolaraCoreTabs viewForTab:tab];
    if (view.visible) return view;
  }
  return nil;
}

- (SolaraCoreWebView *)anyView {
  for (SolaraCoreProfile *profile in solaracore_host::LoadedProfiles())
    for (SolaraCoreTab *tab in [_coreWindow tabsForProfile:profile])
      if (SolaraCoreWebView *view = [SolaraCoreTabs viewForTab:tab]) return view;
  return nil;
}

- (void)window:(SolaraCoreWindow *)window didInsertTab:(SolaraCoreTab *)tab opener:(SolaraCoreTab *)opener disposition:(NSString *)disposition {
  [SolaraCoreTabStrip changedInWindow:self profile:tab.profile];
  if (_hostChanges > 0) return;
  if (solaracore_tabs::ShouldAnnounceInsertedTab(_awaitingApp, disposition)) {
    __weak SolaraCoreWindowController *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf announceChromeMadeTab:tab tries:0]; });
    return;
  }
  if ([SolaraCoreTabs viewForTab:tab]) return;
  if (_stray) return HandOffTab(tab);
  SolaraCoreWebView *openerView = [self viewFor:opener];
  if ([disposition isEqualToString:@"popup"] && [tab respondsToSelector:@selector(popupFeatures)]) {
    return solaracore_host::OpenPopupWindow(tab, openerView);
  }
  if (openerView) {
    [openerView openedTab:tab adoptId:[SolaraCoreTabs offerTab:tab] disposition:solaracore_host::AppDisposition(disposition)];
  } else if (SolaraCoreWebView *view = [self anyShownViewForProfile:tab.profile]) {
    [view openedTab:tab adoptId:[SolaraCoreTabs offerTab:tab prefix:@"tab"] disposition:@"foreground"];
  } else {
    HandOffTab(tab);
  }
}

- (void)window:(SolaraCoreWindow *)window didRemoveTab:(SolaraCoreTab *)tab {
  [SolaraCoreTabStrip removed:tab fromWindow:self];
  if (SolaraCoreProfile *profile = tab.profile) [SolaraCoreTabStrip changedInWindow:self profile:profile];
  [[self viewFor:tab] tabRemovedFromWindow:window];
  const BOOL claimedChromeClose = _chromeToken.length && self.appWindowId.length && tab.closingWithWindow;
  if (_stray || _standalone || _awaitingApp || claimedChromeClose) {
    __weak SolaraCoreWindowController *weakSelf = self;
    SolaraCoreProfile *removedProfile = tab.profile;
    dispatch_async(dispatch_get_main_queue(), ^{
      SolaraCoreWindowController *c = weakSelf;
      if (!c) return;
      NSMutableArray<SolaraCoreProfile *> *profiles = [solaracore_host::LoadedProfiles() mutableCopy];
      if (removedProfile) [profiles addObject:removedProfile];
      for (SolaraCoreProfile *p in profiles)
        if ([c.coreWindow tabsForProfile:p].count) return;
      if (c->_awaitingApp) {
        c->_awaitingApp = NO;
        [ChromeMadeWindows() removeObjectForKey:c->_chromeToken];
        if (c->_announced && SolaraCoreServices.extensionTabsHandler)
          SolaraCoreServices.extensionTabsHandler(@{@"action" : @"closeWindow", @"chromeWindow" : c->_chromeToken});
      } else if (!c.stray && !c.standalone && !claimedChromeClose) {
        return;
      }
      for (SolaraCoreProfile *p in KeeperWindows().keyEnumerator.allObjects)
        if ([KeeperWindows() objectForKey:p] == c) [KeeperWindows() removeObjectForKey:p];
      if (c.standalone) {
        NSMapTable<SolaraCoreProfile *, SolaraCoreWindowController *> *windows = StandaloneWindows();
        for (SolaraCoreProfile *p in windows.keyEnumerator.allObjects)
          if ([windows objectForKey:p] == c) [windows removeObjectForKey:p];
      }
      [c.coreWindow close];
    });
  }
  dispatch_async(dispatch_get_main_queue(), ^{ [self->_closing removeObject:tab]; });
}

- (void)window:(SolaraCoreWindow *)window didActivateTab:(SolaraCoreTab *)tab {
  if (_awaitingApp) _chromeActive = tab;
  [SolaraCoreTabStrip activated:tab inWindow:self];
  [SolaraCoreTabStrip changedInWindow:self profile:tab.profile];
  [[self viewFor:tab] tabActivatedByChrome:!self.appChanging];
}

- (void)window:(SolaraCoreWindow *)window devToolsDidChangeForTab:(SolaraCoreTab *)tab view:(NSView *)devToolsView {
  [[self viewFor:tab] devToolsChanged:devToolsView];
}

- (void)window:(SolaraCoreWindow *)window tab:(SolaraCoreTab *)tab didChangeFullscreen:(BOOL)fullscreen {
  [self viewFor:tab].pageFullscreen = fullscreen;
  [FullScreenChanges() setObject:@([FullScreenChanges() objectForKey:tab].unsignedIntegerValue + 1) forKey:tab];
  __weak SolaraCoreWindowController *weakSelf = self;
  __weak SolaraCoreTab *weakTab = tab;
  void (^tell)(void) = ^{
    SolaraCoreTab *t = weakTab;
    if (t) [[weakSelf viewFor:t] emit:@"fullscreen" payload:@{@"fullscreen" : @(fullscreen)}];
  };
  if (_stray || _standalone) return tell();
  [[ACWindowFullScreen ofWindow:window create:YES] tab:tab fullScreen:fullscreen tell:tell];
}

- (void)window:(SolaraCoreWindow *)window passwordPrompt:(NSDictionary<NSString *, id> *)prompt forTab:(SolaraCoreTab *)tab {
  [[self viewFor:tab] emitPasswordPrompt:prompt source:tab];
}

- (void)window:(SolaraCoreWindow *)window autofillPrompt:(NSDictionary<NSString *, id> *)prompt forTab:(SolaraCoreTab *)tab {
  [[self viewFor:tab] emitAutofillPrompt:prompt];
}

- (BOOL)windowShouldClose:(SolaraCoreWindow *)window {
  return [ACChromeWindowHost windowShouldClose:window.window];
}

- (NSArray<SolaraCoreTab *> *)window:(SolaraCoreWindow *)window tabsToKeepOnClose:(NSArray<SolaraCoreTab *> *)tabs closedByChrome:(BOOL)closedByChrome {
  return [SolaraCoreWebView tabsToKeep:tabs closingWindow:window.window closedByChrome:closedByChrome];
}

- (void)window:(SolaraCoreWindow *)window moveKeptTabs:(NSArray<SolaraCoreTab *> *)tabs {
  [SolaraCoreWebView moveKeptTabs:tabs closingWindow:window.window];
}

- (void)beginAppClose {
  _appCloseInFlight = YES;
  if (self.appWindowId.length && SolaraCoreServices.extensionTabsHandler)
    SolaraCoreServices.extensionTabsHandler(@{@"action" : @"windowCloseStarted", @"appWindow" : self.appWindowId});
}

- (void)windowDidCancelClose:(SolaraCoreWindow *)window {
  NSLog(@"[solaracore] window close cancelled");
  __weak SolaraCoreWindowController *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{
    SolaraCoreWindowController *controller = weakSelf;
    SolaraCoreWindow *coreWindow = controller.coreWindow;
    NSWindow *nsWindow = coreWindow.window;
    if (!controller || !coreWindow || !nsWindow) return;
    const BOOL appClose = controller->_appCloseInFlight;
    controller->_appCloseInFlight = NO;
    if (!solaracore_windows::ShouldRecoverCancelledClose(nsWindow.isVisible && !appClose, coreWindow.closing,
                                                         controller->_awaitingApp, controller.root != nil && !appClose)) return;
    if (!SolaraCoreServices.extensionTabsHandler) return [controller showAfterCancelledClose];
    NSString *token = NSUUID.UUID.UUIDString;
    NSString *offerPrefix = [@"tab:" stringByAppendingString:token];
    NSMutableArray<NSDictionary<NSString *, id> *> *tabs = [NSMutableArray array];
    for (SolaraCoreProfile *profile in solaracore_host::LoadedProfiles()) {
      for (SolaraCoreTab *tab in [coreWindow tabsForProfile:profile]) {
        if (tab.closed || tab.closingWithWindow) continue;
        [tabs addObject:@{
          @"adoptId" : [SolaraCoreTabs offerTab:tab prefix:offerPrefix],
          @"url" : tab.url ?: @"",
          @"title" : tab.title ?: @"",
          @"profile" : solaracore_host::ProfileName(tab.profile),
          @"incognito" : @(tab.profile.offTheRecord),
          @"storeTabId" : [SolaraCoreTabs viewForTab:tab].transferKey ?: @"",
          @"browserId" : @(solaracore_host::BrowserId(tab)),
        }];
      }
    }
    NSString *previousToken = controller->_chromeToken;
    const BOOL previousAnnounced = controller->_announced;
    const BOOL previousShowInactive = controller->_showInactive;
    controller->_chromeToken = token;
    controller->_awaitingApp = YES;
    controller->_announced = YES;
    controller->_showInactive = NO;
    ChromeMadeWindows()[token] = controller;
    NSArray<NSString *> *offers = [tabs valueForKey:@"adoptId"];
    controller->_revealCancelledClose = ^{
      SolaraCoreWindowController *waiting = weakSelf;
      if (!waiting || !waiting->_awaitingApp || ![waiting->_chromeToken isEqualToString:token]) return;
      [ChromeMadeWindows() removeObjectForKey:token];
      waiting->_awaitingApp = NO;
      waiting->_revealCancelledClose = nil;
      waiting->_chromeToken = previousToken;
      waiting->_announced = previousAnnounced;
      waiting->_showInactive = previousShowInactive;
      for (NSString *offer in offers) [SolaraCoreTabs takeOffered:offer];
      [waiting showAfterCancelledClose];
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      [SolaraCoreWindowController rejectCancelledChromeWindow:token];
      for (NSString *offer in offers) [SolaraCoreTabs takeOffered:offer];
    });
    NSDictionary *request = @{
      @"action" : @"closeCancelled", @"chromeWindow" : token, @"appWindow" : controller.appWindowId ?: @"",
      @"focused" : @YES, @"tabs" : tabs,
    };
    if (SolaraCoreServices.extensionTabsHandler) SolaraCoreServices.extensionTabsHandler(request);
  });
}

- (void)window:(SolaraCoreWindow *)window confirmCloseWithDownloads:(int)count completion:(void (^)(BOOL))completion {
  completion(YES);
}

- (BOOL)window:(SolaraCoreWindow *)window preHandleKeyEvent:(NSEvent *)event {
#if DEBUG
  TraceDragCarryEvent(@"solara.preHandleKeyEvent", event);
#endif
  NSMenuItem *item = ShortcutMenuItemForEvent(event);
  if (_deferredFocusShortcut && [item.identifier isEqualToString:_deferredFocusShortcut]) return YES;
  if (DefersFocusShortcut(item) && KeyPrecedenceOf(item) == KeyPrecedence::Solara && ShortcutIsEnabled(item)) {
    [self deferFocusShortcut:item event:event window:window.window];
    return YES;
  }
  const BOOL handled = item && PerformsShortcutBeforePage(event, item, ^BOOL {
           return [NSApp.mainMenu performKeyEquivalent:event];
         });
  if (handled && MovesShortcutFocus(item)) NoteFocusShortcut(window.window, event);
  return handled;
}

+ (void)installDeferredFocusMonitor {
  static id monitor;
  if (monitor) return;
  monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskApplicationDefined handler:^NSEvent *(NSEvent *marker) {
    if (marker.subtype != kDeferredFocusSubtype) return marker;
    NSWindow *window = [NSApp windowWithWindowNumber:marker.data1];
    return [[SolaraCoreWindowController forNSWindow:window] runDeferredFocusShortcut:marker.data2] ? nil : marker;
  }];
}

- (void)deferFocusShortcut:(NSMenuItem *)item event:(NSEvent *)event window:(NSWindow *)nsWindow {
  [SolaraCoreWindowController installDeferredFocusMonitor];
  _deferredFocusShortcut = item.identifier;
  _deferredFocusEvent = event;
  _deferredFocusWasKey = nsWindow.isKeyWindow;
  const NSInteger generation = ++_deferredFocusGeneration;
  NoteFocusShortcut(nsWindow, event);
  NSEvent *marker = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:event.timestamp
                                   windowNumber:nsWindow.windowNumber context:nil subtype:kDeferredFocusSubtype data1:nsWindow.windowNumber data2:generation];
#if DEBUG
  if (!getenv("SOLARA_SHELL_DROP_FOCUS_MARKER")) [NSApp postEvent:marker atStart:YES];
#else
  [NSApp postEvent:marker atStart:YES];
#endif
  [self performSelector:@selector(runDeferredFocusFallback:) withObject:@(generation) afterDelay:1 inModes:@[ NSDefaultRunLoopMode ]];
}

- (void)runDeferredFocusFallback:(NSNumber *)generation {
  if ([self runDeferredFocusShortcut:generation.integerValue]) NSLog(@"[solaracore] focus shortcut marker never arrived; ran it from the fallback");
}

- (BOOL)runDeferredFocusShortcut:(NSInteger)generation {
  if (!_deferredFocusShortcut || generation != _deferredFocusGeneration) return NO;
  NSEvent *event = _deferredFocusEvent;
  NSWindow *target = self.coreWindow.window;
  const BOOL wasKey = _deferredFocusWasKey;
  _deferredFocusShortcut = nil;
  _deferredFocusEvent = nil;
  NSWindow *key = NSApp.keyWindow;
  const BOOL live = target && target.isVisible && !self.coreWindow.closing && (key == target || (!wasKey && !key));
  if (live) [NSApp.mainMenu performKeyEquivalent:event];
  return YES;
}

- (BOOL)window:(SolaraCoreWindow *)window handleKeyEvent:(NSEvent *)event {
  if (KeepsUnhandledSharedKeyInPage(window.window, event)) return YES;
  NSNumber *latestFocus = objc_getAssociatedObject(window.window, kFocusShortcutAtKey);
  if (latestFocus.doubleValue > event.timestamp && MovesShortcutFocus(ShortcutMenuItemForEvent(event))) return YES;
  if (solaracore_keys::IsPlainEscape(event)) {
    NSResponder *focused = window.window.firstResponder;
    SolaraCoreWebView *target = nil;
    for (SolaraCoreProfile *profile in solaracore_host::LoadedProfiles()) {
      for (SolaraCoreTab *tab in [window tabsForProfile:profile]) {
        SolaraCoreWebView *view = [SolaraCoreTabs viewForTab:tab];
        if (view.visible && [focused isKindOfClass:NSView.class] && [(NSView *)focused isDescendantOf:tab.view]) target = view;
      }
      if (target) break;
    }
    [target emit:@"command" payload:@{@"command" : @"escape", @"text" : @""}];
  }
  if (solaracore_keys::KeepsUnhandledEscapeFromWindow(event, IsWindowFullScreen(window.window))) return YES;
  return gRefusesUnhandledKey && gRefusesUnhandledKey(window.window, event);
}

@end

@interface SolaraCorePopupWindow : NSObject <SolaraCoreWindowDelegate, SolaraCoreTabDelegate>
@property(nonatomic, readonly) SolaraCoreTab *tab;
@property(nonatomic, readonly) SolaraCoreWindow *coreWindow;
- (void)askPermission:(NSDictionary *)request;
- (BOOL)dropPermission:(NSString *)requestId;
- (NSDictionary *)originState;
@end

@interface SolaraCorePopupOriginStrip : NSView
- (void)showURL:(NSString *)url security:(NSString *)level;
- (NSDictionary *)originState;
@end

namespace {

constexpr CGFloat kPopupOriginStripHeight = 28;
constexpr double kPermissionInputDelay = 0.5;

NSMutableSet<SolaraCorePopupWindow *> *PopupWindows() {
  static NSMutableSet *windows = [NSMutableSet set];
  return windows;
}

NSString *HostAndPort(NSURLComponents *parts) {
  NSString *host = parts.encodedHost.lowercaseString ?: @"";
  return parts.port ? [NSString stringWithFormat:@"%@:%@", host, parts.port] : host;
}

NSString *PopupOriginText(NSString *url) {
  if (!url.length) return @"about:blank";
  NSURLComponents *parts = [NSURLComponents componentsWithString:url];
  NSString *scheme = parts.scheme.lowercaseString;
  if (!scheme.length) {
    const NSRange colon = [url rangeOfString:@":"];
    return colon.location == NSNotFound ? url : [url substringToIndex:colon.location + 1];
  }
  if ([scheme isEqualToString:@"blob"] || [scheme isEqualToString:@"filesystem"]) {
    NSURLComponents *inner = [NSURLComponents componentsWithString:parts.percentEncodedPath ?: @""];
    NSString *origin = inner.scheme.length && inner.encodedHost.length
                           ? [NSString stringWithFormat:@"%@://%@", inner.scheme.lowercaseString, HostAndPort(inner)]
                           : @"";
    return [NSString stringWithFormat:@"%@:%@", scheme, origin];
  }
  if (parts.encodedHost.length) {
    NSString *hostAndPort = HostAndPort(parts);
    return [scheme isEqualToString:@"https"] ? hostAndPort : [NSString stringWithFormat:@"%@://%@", scheme, hostAndPort];
  }
  if ([scheme isEqualToString:@"about"]) return [@"about:" stringByAppendingString:parts.path ?: @""];
  if ([scheme isEqualToString:@"file"]) return [@"file://" stringByAppendingString:parts.path ?: @""];
  return [scheme stringByAppendingString:@":"];
}

NSDictionary<NSString *, NSArray<NSString *> *> *PermissionKinds() {
  static NSDictionary *kinds = @{
    @"camera" : @[ @"video", @"camera" ],
    @"microphone" : @[ @"mic", @"microphone" ],
    @"cameraPanTiltZoom" : @[ @"video", @"camera's pan, tilt and zoom" ],
    @"screen" : @[ @"rectangle.on.rectangle", @"", @"Allow %@ to share your screen?" ],
    @"location" : @[ @"location", @"location" ],
    @"notifications" : @[ @"bell", @"", @"Allow %@ to send you notifications?" ],
    @"clipboard" : @[ @"doc.on.clipboard", @"clipboard" ],
    @"midi" : @[ @"pianokeys", @"MIDI devices" ],
    @"multipleDownloads" : @[ @"arrow.down.circle", @"", @"Allow %@ to download multiple files?" ],
    @"localFonts" : @[ @"textformat", @"fonts" ],
    @"idleDetection" : @[ @"person.crop.circle.badge.clock", @"", @"Allow %@ to know when you're actively using this device?" ],
    @"storageAccess" : @[ @"externaldrive", @"", @"Allow %@ to use cookies and site data while embedded?" ],
    @"diskQuota" : @[ @"internaldrive", @"", @"Allow %@ to store files on your device?" ],
    @"windowManagement" : @[ @"macwindow.on.rectangle", @"displays to open and place windows" ],
    @"fileSystem" : @[ @"folder", @"files" ],
    @"protectedMedia" : @[ @"lock.shield", @"", @"Allow %@ to play protected content?" ],
    @"widevineInstall" : @[ @"arrow.down.circle", @"", @"Install Widevine so %@ can play protected content?" ],
    @"keyboardLock" : @[ @"keyboard", @"keyboard" ],
    @"pointerLock" : @[ @"cursorarrow", @"mouse pointer" ],
    @"protocolHandler" : @[ @"envelope", @"", @"Make %@ your default mail app?" ],
    @"sensors" : @[ @"gyroscope", @"motion sensors" ],
    @"localNetwork" : @[ @"network", @"devices on your local network" ],
    @"vr" : @[ @"visionpro", @"virtual reality devices" ],
    @"ar" : @[ @"visionpro", @"augmented reality data" ],
    @"handTracking" : @[ @"hand.raised", @"hand tracking" ],
    @"identityProvider" : @[ @"person.badge.key", @"", @"Allow %@ to sign you in with an identity provider?" ],
    @"webAppInstallation" : @[ @"app.badge", @"", @"Allow %@ to install web apps?" ],
    @"capturedSurfaceControl" : @[ @"rectangle.on.rectangle", @"", @"Allow %@ to scroll and zoom the tab you share?" ],
  };
  return kinds;
}

NSString *ListOf(NSArray<NSString *> *words) {
  if (words.count < 2) return words.firstObject ?: @"";
  NSString *head = [[words subarrayWithRange:NSMakeRange(0, words.count - 1)] componentsJoinedByString:@", "];
  return [NSString stringWithFormat:@"%@ and %@", head, words.lastObject];
}

NSString *OriginForSecurityDisplay(NSString *origin) {
  NSURLComponents *parts = [NSURLComponents componentsWithString:origin ?: @""];
  NSString *scheme = parts.scheme.lowercaseString, *host = parts.host;
  if (!scheme.length || !host.length) return origin ?: @"";
  NSString *port = parts.port ? [NSString stringWithFormat:@":%@", parts.port] : @"";
  if ([scheme isEqualToString:@"https"]) return [host stringByAppendingString:port];
  return [NSString stringWithFormat:@"%@://%@%@", scheme, host, port];
}

NSString *PermissionQuestion(NSDictionary *request) {
  NSString *origin = [request[@"origin"] isKindOfClass:NSString.class] ? request[@"origin"] : @"";
  NSString *site = OriginForSecurityDisplay(origin);
  NSArray<NSString *> *kinds = [request[@"permissions"] isKindOfClass:NSArray.class] ? request[@"permissions"] : @[];
  if (kinds.count == 1 && PermissionKinds()[kinds[0]].count > 2)
    return [NSString stringWithFormat:PermissionKinds()[kinds[0]][2], site];
  NSMutableArray<NSString *> *nouns = [NSMutableArray array];
  BOOL allNouns = YES;
  for (NSString *kind in kinds) {
    NSString *noun = PermissionKinds()[kind][1] ?: kind;
    allNouns &= noun.length > 0;
    [nouns addObject:noun.length ? noun : kind];
  }
  return allNouns ? [NSString stringWithFormat:@"Allow %@ to access your %@?", site, ListOf(nouns)]
                  : [NSString stringWithFormat:@"Allow %@ to use %@?", site, ListOf(nouns)];
}

NSImage *_Nullable PermissionIcon(NSDictionary *request) {
  NSArray<NSString *> *kinds = [request[@"permissions"] isKindOfClass:NSArray.class] ? request[@"permissions"] : @[];
  NSString *symbol = PermissionKinds()[kinds.firstObject ?: @""].firstObject ?: @"questionmark.circle";
  NSImageSymbolConfiguration *config = [NSImageSymbolConfiguration configurationWithPointSize:32 weight:NSFontWeightRegular];
  return [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] imageWithSymbolConfiguration:config];
}

}

@implementation SolaraCorePopupOriginStrip {
  NSImageView *_glyph;
  NSTextField *_origin;
  NSString *_symbol;
}

- (instancetype)initWithFrame:(NSRect)frame {
  if (!(self = [super initWithFrame:frame])) return nil;
  _glyph = [[NSImageView alloc] initWithFrame:NSZeroRect];
  _glyph.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightMedium];
  _origin = [NSTextField labelWithString:@""];
  _origin.font = [NSFont systemFontOfSize:12];
  _origin.textColor = NSColor.labelColor;
  _origin.lineBreakMode = NSLineBreakByTruncatingHead;
  [self addSubview:_glyph];
  [self addSubview:_origin];
  self.clipsToBounds = YES;
  [self setFrameSize:frame.size];
  return self;
}

- (BOOL)isOpaque {
  return YES;
}

- (NSDictionary *)originState {
  return @{
    @"origin" : _origin.stringValue ?: @"",
    @"symbol" : _symbol ?: @"",
    @"description" : _glyph.image.accessibilityDescription ?: @"",
  };
}

- (BOOL)mouseDownCanMoveWindow {
  return YES;
}

- (void)setFrameSize:(NSSize)size {
  [super setFrameSize:size];
  const CGFloat inset = 10, glyph = 16, gap = 5;
  const CGFloat text = ceil(_origin.intrinsicContentSize.height);
  _glyph.frame = NSMakeRect(inset, floor((size.height - glyph) / 2), glyph, glyph);
  const CGFloat left = inset + glyph + gap;
  _origin.frame = NSMakeRect(left, floor((size.height - text) / 2), MAX(size.width - left - inset, 0), text);
}

- (void)drawRect:(NSRect)dirtyRect {
  [NSColor.windowBackgroundColor setFill];
  NSRectFill(NSIntersectionRect(dirtyRect, self.bounds));
  [NSColor.separatorColor setFill];
  NSRectFillUsingOperation(NSMakeRect(0, 0, NSWidth(self.bounds), 1 / MAX(self.window.backingScaleFactor, 1)),
                           NSCompositingOperationSourceOver);
}

- (void)showURL:(NSString *)url security:(NSString *)level {
  _origin.stringValue = PopupOriginText(url);
  NSString *scheme = [NSURLComponents componentsWithString:url].scheme.lowercaseString;
  const bool secureScheme = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"wss"];
  NSString *symbol = @"info.circle", *description = secureScheme ? @"Connection security unknown" : @"Local or internal page";
  NSColor *tint = NSColor.secondaryLabelColor;
  if ([level isEqualToString:@"secure"]) {
    symbol = @"lock.fill";
    description = @"Connection is secure";
  } else if ([level isEqualToString:@"warning"] || [level isEqualToString:@"dangerous"]) {
    symbol = @"lock.open.trianglebadge.exclamationmark.fill";
    description = @"Connection is not secure";
    if ([level isEqualToString:@"dangerous"]) tint = [NSColor colorWithSRGBRed:1 green:0x5F / 255.0 blue:0x57 / 255.0 alpha:1];
  }
  _symbol = symbol;
  _glyph.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:description];
  _glyph.contentTintColor = tint;
}

@end

@implementation SolaraCorePopupWindow {
  SolaraCoreWindow *_coreWindow;
  SolaraCoreTab *_tab;
  __weak SolaraCoreWebView *_opener;
  SolaraCorePopupOriginStrip *_strip;
  id _closeObserver;
  BOOL _adopting;
  std::optional<NSWindowCollectionBehavior> _collectionBehaviorToRestore;
  NSMutableArray<NSDictionary *> *_permissionQueue;
  NSDictionary *_shownPermission;
  NSAlert *_permissionAlert;
  NSButton *_permissionAllow;
  NSUInteger _permissionArming;
  NSArray<id> *_permissionWakeObservers;
}

- (SolaraCoreTab *)tab {
  return _tab;
}

- (SolaraCoreWindow *)coreWindow {
  return _coreWindow;
}

- (void)askPermission:(NSDictionary *)request {
  [_permissionQueue addObject:request];
  [self showNextPermission];
}

- (void)showNextPermission {
  NSWindow *window = _coreWindow.window;
  if (_shownPermission || !_permissionQueue.count || !window) return;
  NSDictionary *request = _permissionQueue.firstObject;
  [_permissionQueue removeObjectAtIndex:0];
  _shownPermission = request;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = PermissionQuestion(request);
  alert.informativeText = @"";
  if (NSImage *icon = PermissionIcon(request)) alert.icon = icon;
  NSButton *allow = [alert addButtonWithTitle:@"Allow"];
  allow.keyEquivalent = @"";
  NSButton *deny = [alert addButtonWithTitle:@"Don't Allow"];
  deny.keyEquivalent = @"\e";
  alert.window.initialFirstResponder = deny;
  _permissionAlert = alert;
  _permissionAllow = allow;
  [self armPermissionAllow];
  __weak SolaraCorePopupWindow *weakSelf = self;
  _permissionWakeObservers = @[
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification
                                                    object:window
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *) { [weakSelf armPermissionAllow]; }],
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification
                                                    object:alert.window
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *) { [weakSelf armPermissionAllow]; }],
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidMoveNotification
                                                    object:window
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *) { [weakSelf armPermissionAllow]; }],
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResizeNotification
                                                    object:window
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *) { [weakSelf armPermissionAllow]; }],
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidChangeOcclusionStateNotification
                                                    object:window
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *) { [weakSelf armPermissionAllow]; }],
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *) { [weakSelf armPermissionAllow]; }],
  ];
  NSString *requestId = request[@"id"];
  [alert beginSheetModalForWindow:window
                completionHandler:^(NSModalResponse response) {
                  [weakSelf permission:requestId answered:response];
                }];
}

- (void)armPermissionAllow {
  NSButton *allow = _permissionAllow;
  if (!allow) return;
  allow.enabled = NO;
  const NSUInteger arming = ++_permissionArming;
  __weak SolaraCorePopupWindow *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPermissionInputDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    SolaraCorePopupWindow *me = weakSelf;
    if (me && me->_permissionAllow == allow && me->_permissionArming == arming) allow.enabled = YES;
  });
}

- (void)forgetShownPermission {
  for (id observer in _permissionWakeObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
  _permissionWakeObservers = nil;
  _permissionAllow = nil;
  _shownPermission = nil;
  _permissionAlert = nil;
}

- (NSDictionary *)permissionState {
  if (!_shownPermission) return nil;
  NSButton *allow = _permissionAllow;
  const NSRect frame = allow ? [allow convertRect:allow.bounds toView:nil] : NSZeroRect;
  const CGFloat height = _permissionAlert.window.contentView.superview.bounds.size.height;
  return @{
    @"question" : _permissionAlert.messageText ?: @"",
    @"allowEnabled" : @(allow.enabled),
    @"allowAt" : @[ @(NSMidX(frame)), @(height - NSMidY(frame)) ],
    @"sheetWindow" : @(_permissionAlert.window.windowNumber),
  };
}

- (void)permission:(NSString *)requestId answered:(NSModalResponse)response {
  if (![_shownPermission[@"id"] isEqual:requestId]) return;
  [self forgetShownPermission];
  if (response == NSAlertFirstButtonReturn) [SolaraCoreHost resolvePermission:requestId result:@"accept" remember:YES];
  else if (response == NSAlertSecondButtonReturn) [SolaraCoreHost resolvePermission:requestId result:@"deny" remember:YES];
  [self showNextPermission];
}

- (BOOL)dropPermission:(NSString *)requestId {
  NSUInteger queued = [_permissionQueue indexOfObjectPassingTest:^BOOL(NSDictionary *request, NSUInteger, BOOL *) {
    return [request[@"id"] isEqual:requestId];
  }];
  if (queued != NSNotFound) {
    [_permissionQueue removeObjectAtIndex:queued];
    return YES;
  }
  if (![_shownPermission[@"id"] isEqual:requestId]) return NO;
  NSAlert *alert = _permissionAlert;
  [self forgetShownPermission];
  if (alert.window.sheetParent) [alert.window.sheetParent endSheet:alert.window returnCode:NSModalResponseAbort];
  [self showNextPermission];
  return YES;
}

- (instancetype)initWithTab:(SolaraCoreTab *)tab opener:(SolaraCoreWebView *)opener {
  if (!(self = [super init])) return nil;
  _tab = tab;
  _opener = opener;
  _permissionQueue = [NSMutableArray array];
  NSDictionary<NSString *, NSNumber *> *features = tab.popupFeatures ?: @{};
  const NSSize size = NSMakeSize(MAX(features[@"width"] ? features[@"width"].doubleValue : 500, 200),
                                 MAX(features[@"height"] ? features[@"height"].doubleValue : 600, 150) + kPopupOriginStripHeight);
  _coreWindow = [[SolaraCoreWindow alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)];
  NSWindow *window = _coreWindow.window;
  if (!window) return nil;
  _coreWindow.delegate = self;
  window.styleMask |= NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                      NSWindowStyleMaskResizable;
  window.releasedWhenClosed = NO;
  window.tabbingMode = NSWindowTabbingModeDisallowed;
  window.collectionBehavior = solaracore_popup::CollectionBehavior(window.collectionBehavior);
  window.minSize = NSMakeSize(200, 150);
  [window setContentSize:size];
  [self placeWithFeatures:features];
  __weak SolaraCorePopupWindow *weakSelf = self;
  _closeObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowWillCloseNotification
                                                                   object:window
                                                                    queue:nil
                                                               usingBlock:^(NSNotification *) { [weakSelf windowWillClose]; }];
  return self;
}

- (void)placeWithFeatures:(NSDictionary<NSString *, NSNumber *> *)features {
  NSWindow *window = _coreWindow.window;
  NSWindow *parent = _opener.window;
  NSScreen *screen = parent.screen ?: NSScreen.mainScreen;
  const NSRect visible = screen.visibleFrame;
  NSRect frame = window.frame;
  if (!NSIsEmptyRect(visible))
    frame.size = NSMakeSize(MIN(NSWidth(frame), NSWidth(visible)), MIN(NSHeight(frame), NSHeight(visible)));
  if (features[@"x"] || features[@"y"]) {
    const NSRect primary = NSScreen.screens.firstObject.frame;
    const NSRect content = [window contentRectForFrameRect:frame];
    const CGFloat left = features[@"x"] ? features[@"x"].doubleValue : NSMidX(parent.frame) - NSWidth(frame) / 2;
    const CGFloat top = features[@"y"] ? features[@"y"].doubleValue : NSMaxY(primary) - NSMaxY(parent.frame) + 60;
    frame.origin = NSMakePoint(left, NSMaxY(primary) - top - NSHeight(content));
  } else if (parent) {
    frame.origin = NSMakePoint(NSMidX(parent.frame) - NSWidth(frame) / 2, NSMaxY(parent.frame) - NSHeight(frame) - 60);
  } else {
    [window center];
    frame.origin = window.frame.origin;
  }
  frame.origin.x = MAX(NSMinX(visible), MIN(NSMinX(frame), NSMaxX(visible) - NSWidth(frame)));
  frame.origin.y = MAX(NSMinY(visible), MIN(NSMinY(frame), NSMaxY(visible) - NSHeight(frame)));
  [window setFrame:frame display:NO];
}

- (void)takeTab {
  if (_tab.closed) return [_coreWindow close];
  _adopting = YES;
  [_coreWindow adoptTab:_tab];
  _adopting = NO;
  if (SolaraCoreProfile *profile = _tab.profile) _coreWindow.activeProfile = profile;
  _tab.delegate = self;
  NSView *page = _tab.view, *host = _coreWindow.hostView;
  [page removeFromSuperview];
  const NSRect bounds = host.bounds;
  const CGFloat pageHeight = MAX(NSHeight(bounds) - kPopupOriginStripHeight, 0);
  const BOOL flipped = host.isFlipped;
  page.frame = NSMakeRect(0, flipped ? kPopupOriginStripHeight : 0, NSWidth(bounds), pageHeight);
  page.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [host addSubview:page];
  _strip = [[SolaraCorePopupOriginStrip alloc]
      initWithFrame:NSMakeRect(0, flipped ? 0 : pageHeight, NSWidth(bounds), kPopupOriginStripHeight)];
  _strip.autoresizingMask = NSViewWidthSizable | (flipped ? NSViewMaxYMargin : NSViewMinYMargin);
  [host addSubview:_strip positioned:NSWindowAbove relativeTo:page];
  [self updateTitle];
  [self updateOrigin];
  [self show];
  [_tab focus];
}

- (void)restoreCollectionBehavior {
  if (!_collectionBehaviorToRestore) return;
  _coreWindow.window.collectionBehavior = *_collectionBehaviorToRestore;
  _collectionBehaviorToRestore.reset();
}

- (void)show {
  if (solaracore_host::Background()) return [_coreWindow showInactive];
  [self restoreCollectionBehavior];
  NSWindow *window = _coreWindow.window;
  const auto behavior = solaracore_popup::MoveToActiveSpace(window.collectionBehavior);
  _collectionBehaviorToRestore = behavior.restore;
  window.collectionBehavior = behavior.temporary;
  [window orderFrontRegardless];
  [window makeKeyAndOrderFront:nil];
  NSWindow *parent = _opener.window;
  if (parent.visible) [window orderWindow:NSWindowAbove relativeTo:parent.windowNumber];
  __weak SolaraCorePopupWindow *weakSelf = self;
  dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf restoreCollectionBehavior]; });
}

- (void)updateTitle {
  NSString *url = _tab.url ?: @"", *title = _tab.title;
  _coreWindow.window.title = title.length && ![title isEqualToString:url] ? title : PopupOriginText(url);
}

- (NSDictionary *)originState {
  NSMutableDictionary *state = [[_strip originState] mutableCopy];
  state[@"window"] = @(_coreWindow.window.windowNumber);
  if (NSDictionary *permission = [self permissionState]) state[@"permission"] = permission;
  return state;
}

- (void)updateOrigin {
  id level = [_tab respondsToSelector:@selector(securityInfo)] ? _tab.securityInfo[@"chromium"] : nil;
  [_strip showURL:_tab.url ?: @"" security:[level isKindOfClass:NSString.class] ? level : nil];
}

- (void)windowWillClose {
  [self restoreCollectionBehavior];
  if (_closeObserver) [NSNotificationCenter.defaultCenter removeObserver:_closeObserver];
  _closeObserver = nil;
  [_permissionQueue removeAllObjects];
  NSAlert *alert = _permissionAlert;
  [self forgetShownPermission];
  if (alert.window.sheetParent) [alert.window.sheetParent endSheet:alert.window returnCode:NSModalResponseAbort];
  if (_tab.delegate == self) _tab.delegate = nil;
  SolaraCorePopupWindow *me = self;
  dispatch_async(dispatch_get_main_queue(), ^{ [PopupWindows() removeObject:me]; });
}

- (void)tabDidChangeTitle:(SolaraCoreTab *)tab {
  [self updateTitle];
}

- (void)tabDidChangeURL:(SolaraCoreTab *)tab {
  [self updateTitle];
  [self updateOrigin];
}

- (void)tabDidChangeSecurity:(SolaraCoreTab *)tab {
  [self updateOrigin];
}

- (void)tab:(SolaraCoreTab *)tab requestsActivation:(NSString *)reason {
  if (!solaracore_host::Background()) [self show];
}

- (void)tab:(SolaraCoreTab *)tab externalAppRequest:(NSDictionary<NSString *, id> *)request {
  id<SolaraCoreTabDelegate> opener = (id<SolaraCoreTabDelegate>)_opener;
  if ([opener respondsToSelector:@selector(tab:externalAppRequest:)]) [opener tab:tab externalAppRequest:request];
}

- (void)window:(SolaraCoreWindow *)window didInsertTab:(SolaraCoreTab *)tab opener:(SolaraCoreTab *)opener disposition:(NSString *)disposition {
  if (_adopting || tab == _tab) return;
  if ([disposition isEqualToString:@"popup"]) return solaracore_host::OpenPopupWindow(tab, _opener);
  SolaraCoreWebView *view = _opener ?: [SolaraCoreWindowController hostingViewForProfile:tab.profile];
  if (view) [view openedTab:tab adoptId:[SolaraCoreTabs offerTab:tab] disposition:solaracore_host::AppDisposition(disposition)];
  else [tab closeNow];
}

- (void)window:(SolaraCoreWindow *)window passwordPrompt:(NSDictionary<NSString *, id> *)prompt forTab:(SolaraCoreTab *)tab {
  SolaraCoreWebView *opener = _opener;
  if (tab != _tab) return;
  if (!opener) {
    NSLog(@"[solaracore] dropped a popup's password prompt: its opener is gone");
    return;
  }
  [opener emitPasswordPrompt:prompt source:tab];
}

- (void)window:(SolaraCoreWindow *)window didRemoveTab:(SolaraCoreTab *)tab {
  if (tab != _tab) return;
  __weak SolaraCoreWindow *coreWindow = _coreWindow;
  dispatch_async(dispatch_get_main_queue(), ^{ [coreWindow close]; });
}

- (BOOL)performShortcut:(NSMenuItem *)item event:(NSEvent *)event {
  if ([item.identifier isEqualToString:@"solara.command.closeTab"]) {
    [_coreWindow close];
    return YES;
  }
  return [NSApp.mainMenu performKeyEquivalent:event];
}

- (BOOL)window:(SolaraCoreWindow *)window preHandleKeyEvent:(NSEvent *)event {
#if DEBUG
  TraceDragCarryEvent(@"solara.preHandleKeyEvent", event);
#endif
  NSMenuItem *item = ShortcutMenuItemForEvent(event);
  __weak SolaraCorePopupWindow *weakSelf = self;
  return item && PerformsShortcutBeforePage(event, item, ^BOOL {
           return [weakSelf performShortcut:item event:event];
         });
}

- (BOOL)window:(SolaraCoreWindow *)window handleKeyEvent:(NSEvent *)event {
  NSMenuItem *item = ShortcutMenuItemForEvent(event);
  if (!item) return NO;
  if (KeepsUnhandledSharedKeyInPage(window.window, event)) return YES;
  if (![item.identifier isEqualToString:@"solara.command.closeTab"]) return NO;
  [_coreWindow close];
  return YES;
}

@end

namespace {

SolaraCoreWindow *CoreWindowForNSWindow(NSWindow *window) {
  if (!window) return nil;
  if (SolaraCoreWindow *coreWindow = [SolaraCoreWindowController forNSWindow:window].coreWindow) return coreWindow;
#if DEBUG
  for (SolaraCorePopupWindow *popup in PopupWindows())
    if (popup.coreWindow.window == window) return popup.coreWindow;
#endif
  return nil;
}

#if DEBUG
NSDictionary *ViewState(NSView *view) {
  NSMutableArray *children = [NSMutableArray array];
  for (NSView *child in view.subviews) [children addObject:ViewState(child)];
  return @{
    @"class" : NSStringFromClass(view.class),
    @"frame" : NSStringFromRect(view.frame),
    @"hidden" : @(view.hidden),
    @"hiddenOrAncestor" : @(view.isHiddenOrHasHiddenAncestor),
    @"layer" : @(view.layer != nil),
    @"children" : children,
  };
}
#endif

}

namespace solaracore_host {

bool IsReservedKeyEvent(NSEvent *event) {
  return IsReservedKey(event);
}

bool IsReservedBinding(NSString *key, NSString *unshiftedKey, NSEventModifierFlags modifiers) {
  if (key.length && ReservedMenuItem(NSApp.mainMenu, key.lowercaseString, modifiers)) return true;
  return unshiftedKey.length && ReservedMenuItem(NSApp.mainMenu, unshiftedKey.lowercaseString, modifiers);
}

void OpenPopupWindow(SolaraCoreTab *tab, SolaraCoreWebView *opener) {
  SolaraCorePopupWindow *popup = [[SolaraCorePopupWindow alloc] initWithTab:tab opener:opener];
  if (!popup) {
    if (opener) [opener openedTab:tab adoptId:[SolaraCoreTabs offerTab:tab] disposition:@"foreground"];
    return;
  }
  [PopupWindows() addObject:popup];
  __weak SolaraCorePopupWindow *weakPopup = popup;
  dispatch_async(dispatch_get_main_queue(), ^{ [weakPopup takeTab]; });
}

NSUInteger PopupWindowCount() {
  return PopupWindows().count;
}

NSArray<NSDictionary *> *PopupOrigins() {
  NSMutableArray *list = [NSMutableArray array];
  for (SolaraCorePopupWindow *popup in PopupWindows()) [list addObject:[popup originState]];
  return list;
}

bool AskPermissionInPopupWindow(SolaraCoreTab *tab, NSDictionary *request) {
  for (SolaraCorePopupWindow *popup in PopupWindows()) {
    if (popup.tab != tab) continue;
    [popup askPermission:request];
    return true;
  }
  return false;
}

void DropPopupWindowPermission(NSString *requestId) {
  for (SolaraCorePopupWindow *popup in PopupWindows().allObjects)
    if ([popup dropPermission:requestId]) return;
}

void ActToggleFullScreen(NSWindow *window) {
  LogActivation(@"toggleFullScreen: (acted out)");
  if (SolaraCoreWindow *coreWindow = CoreWindowForNSWindow(window))
    ActWindowFullScreen(coreWindow, !IsWindowFullScreen(window), ActedTransition());
}

}

NSValue *ACTrafficLightsCenter(NSWindow *window) {
  return window ? objc_getAssociatedObject(window, kLightsCenterKey) : nil;
}

NSView *ACWindowRootView(NSWindow *window) {
  return [ACChromeWindowHost rootViewOfWindow:window] ?: window.contentView;
}

@implementation ACChromeWindowHost

+ (NSWindow *)makeWindowForProfile:(NSString *)profile {
  if (!SolaraCoreHost.isStarted) return nil;
  SolaraCoreWindow *coreWindow = [[SolaraCoreWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1360, 860)];
  NSWindow *window = coreWindow.window;
  if (!window) return nil;
  ConfigureWindow(window);
  SolaraCoreWindowController *controller = [[SolaraCoreWindowController alloc] initWithCoreWindow:coreWindow];
  [Controllers() setObject:controller forKey:window];
  [self showProfile:profile ?: @"" inWindow:window];
  return window;
}

+ (NSWindow *)makeWindowForProfile:(NSString *)profile chromeWindow:(NSString *)chromeWindow {
  SolaraCoreWindowController *made = [SolaraCoreWindowController claimChromeMadeWindow:chromeWindow];
  if (!made) return [self makeWindowForProfile:profile];
  NSWindow *window = made.coreWindow.window;
  [self showProfile:profile ?: @"" inWindow:window];
  return window;
}

+ (NSWindow *)makeWindowForProfile:(NSString *)profile chromeWindow:(NSString *)chromeWindow appWindow:(NSString *)appWindow {
  const BOOL link = [appWindow hasPrefix:@"link:"];
  NSWindow *window = chromeWindow.length ? nil
                     : link ? [SolaraCoreEarlyWindow claimLittleWindowForLink:appWindow profile:profile]
                            : [SolaraCoreEarlyWindow claimForAppWindow:appWindow profile:profile];
  if (window) [self showProfile:profile ?: @"" inWindow:window];
  else window = [self makeWindowForProfile:profile chromeWindow:chromeWindow];
  if (window && appWindow.length && !link) [SolaraCoreWindowController forNSWindow:window].appWindowId = appWindow;
  return window;
}

+ (void)recordLaunchLayout {
  [SolaraCoreEarlyWindow recordNow];
}

+ (void)forgetLaunchPictures {
  [SolaraCoreEarlyWindow forgetPicturesNow];
}

+ (void)noteLittleWindowOpening {
  [SolaraCoreTabParking noteLittleWindowOpening];
}

+ (BOOL)takeDismissedAppWindow:(NSString *)appWindow {
  return [SolaraCoreEarlyWindow takeDismissed:appWindow];
}

+ (void)showProfile:(NSString *)profile inWindow:(NSWindow *)window {
  SolaraCoreWindowController *controller = [SolaraCoreWindowController forNSWindow:window];
  if (!controller || [objc_getAssociatedObject(controller, kProfileSelectionClosedKey) boolValue]) return;
  NSString *name = profile ?: @"";
  NSDictionary *previous = objc_getAssociatedObject(controller, kProfileSelectionKey);
  if ([previous[@"pending"] boolValue] && [previous[@"profile"] isEqualToString:name]) return;
  NSMutableDictionary *selection = [@{@"profile": name, @"pending": @YES} mutableCopy];
  objc_setAssociatedObject(controller, kProfileSelectionKey, selection, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  __weak SolaraCoreWindow *coreWindow = controller.coreWindow;
  __weak NSWindow *requestedWindow = window;
  __weak SolaraCoreWindowController *weakController = controller;
  solaracore_host::WithProfile(name, ^(SolaraCoreProfile *p) {
    SolaraCoreWindowController *shown = weakController;
    SolaraCoreWindow *shownCore = coreWindow;
    NSWindow *shownWindow = requestedWindow;
    if (!shown || objc_getAssociatedObject(shown, kProfileSelectionKey) != selection) return;
    selection[@"pending"] = @NO;
    if (!SolaraCoreHost.isStarted || !p || p.destroyed || !shownCore || !shownWindow ||
        shown.coreWindow != shownCore || shownCore.window != shownWindow ||
        [SolaraCoreWindowController forNSWindow:shownWindow] != shown ||
        [objc_getAssociatedObject(shown, kProfileSelectionClosedKey) boolValue] ||
        solaracore_host::IsDeletedProfile(name) || solaracore_host::IsDeletedProfile(solaracore_host::OriginalProfileName(name))) return;
    shownCore.activeProfile = p;
    if (objc_getAssociatedObject(shown, kProfileSelectionKey) != selection || p.destroyed) return;
    SolaraCoreTab *tab = [SolaraCoreTabStrip activeTabInWindow:shown profile:p];
    SolaraCoreWebView *view = tab ? [SolaraCoreTabs viewForTab:tab] : nil;
    if (view && view.window == shownWindow && [[shownCore tabsForProfile:p] containsObject:tab])
      [view requestFocusRestoreIn:shownWindow];
  });
}

+ (void)prepareProfiles:(NSArray<NSString *> *)profiles forWindow:(NSWindow *)window {
  if (!SolaraCoreHost.isStarted) return;
  SolaraCoreWindowController *controller = [SolaraCoreWindowController forNSWindow:window];
  if (!controller || ![controller.coreWindow respondsToSelector:@selector(prepareProfile:)]) return;
  __weak SolaraCoreWindow *coreWindow = controller.coreWindow;
  for (NSString *profile in profiles) {
    SolaraCoreProfile *p = solaracore_host::IsDeletedProfile(profile) ? nil : solaracore_host::LoadedProfile(profile);
    if (p && coreWindow) [coreWindow prepareProfile:p];
  }
}

+ (void)setTrafficLightsCenter:(NSValue *)center inWindow:(NSWindow *)window {
  if (objc_getAssociatedObject(window, kLightsShownKey)) {
    objc_setAssociatedObject(window, kLightsShownKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(window, kLightsMoveKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    TranslateTrafficLights(window, 0);
  }
  NSValue *current = objc_getAssociatedObject(window, kLightsCenterKey);
  if (current == center || [current isEqual:center]) {
    PositionTrafficLights(window);
    return;
  }
  objc_setAssociatedObject(window, kLightsCenterKey, center, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  RetileTrafficLights(window);
  PlaceFullScreenLights(window);
}

+ (void)moveTrafficLightsCenter:(NSValue *)center inWindow:(NSWindow *)window {
  id shown = objc_getAssociatedObject(window, kLightsShownKey);
  NSValue *current = shown ? (shown == NSNull.null ? nil : shown) : objc_getAssociatedObject(window, kLightsCenterKey);
  if (current == center || [current isEqual:center]) {
    PositionTrafficLights(window);
    return;
  }
  if (!MoveTrafficLights(window, center)) [self setTrafficLightsCenter:center inWindow:window];
}

+ (void)setSwappedHandler:(void (^)(NSWindow *, NSWindow *))handler {
  gSwapped = [handler copy];
}

+ (void (^)(NSWindow *, NSWindow *))swappedHandler {
  return gSwapped;
}

+ (void)rejectCancelledChromeWindow:(NSString *)token {
  [SolaraCoreWindowController rejectCancelledChromeWindow:token];
}

+ (void)orderOutForLittleClose:(NSWindow *)window {
  solaracore_host::WithoutCloseFocus(^{ [window orderOut:nil]; });
}

+ (void)closeLittleWindow:(NSWindow *)window appWindow:(NSString *)appWindow {
  solaracore_host::WithoutCloseFocus(^{ [self closeWindow:window appWindow:appWindow]; });
}

+ (void)closeWindow:(NSWindow *)window {
  [self closeWindow:window appWindow:nil];
}

+ (void)closeWindow:(NSWindow *)window appWindow:(NSString *)appWindow {
  SolaraCoreWindowController *controller = [SolaraCoreWindowController forNSWindow:window];
  if (appWindow.length) controller.appWindowId = appWindow;
  [controller beginAppClose];
  [SolaraCoreWebView keepTransfersOfWindow:window];
  if (controller) [controller.coreWindow close];
  else [window close];
}

+ (BOOL)windowFullScreenIsForPage:(NSWindow *)window {
  return [objc_getAssociatedObject(window, kWindowFullScreenKey) enteredForPage];
}

+ (void)setShouldCloseHandler:(BOOL (^)(NSWindow *))handler {
  gShouldClose = [handler copy];
}

+ (BOOL (^)(NSWindow *))shouldCloseHandler {
  return gShouldClose;
}

+ (BOOL)windowShouldClose:(NSWindow *)window {
  return gShouldClose ? gShouldClose(window) : YES;
}

+ (void)setRefusesUnhandledKeyHandler:(BOOL (^)(NSWindow *, NSEvent *))handler {
  gRefusesUnhandledKey = [handler copy];
}

+ (BOOL (^)(NSWindow *, NSEvent *))refusesUnhandledKeyHandler {
  return gRefusesUnhandledKey;
}

+ (void)setKeyPrecedenceHandler:(NSString *(^)(NSMenuItem *))handler {
  gKeyPrecedence = [handler copy];
}

+ (NSString *(^)(NSMenuItem *))keyPrecedenceHandler {
  return gKeyPrecedence;
}

+ (void)setFocusClaimedElsewhereHandler:(BOOL (^)(NSWindow *, NSView *))handler {
  gFocusClaimedElsewhere = [handler copy];
}

+ (BOOL (^)(NSWindow *, NSView *))focusClaimedElsewhereHandler {
  return gFocusClaimedElsewhere;
}

+ (void)embedRootView:(NSView *)root inWindow:(NSWindow *)window {
  SolaraCoreWindowController *controller = [SolaraCoreWindowController forNSWindow:window];
  if (!controller) return;
  NSView *host = controller.coreWindow.hostView;
  root.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  root.frame = host.bounds;
  NSView *cover = [SolaraCoreEarlyWindow coverInWindow:window];
  if (cover.superview == host) [host addSubview:root positioned:NSWindowBelow relativeTo:cover];
  else [host addSubview:root];
  controller.root = root;
  [SolaraCoreEarlyWindow rootEmbedded:root inWindow:window];
}

+ (NSView *)rootViewOfWindow:(NSWindow *)window {
  return [SolaraCoreWindowController forNSWindow:window].root;
}

+ (void)removeRootViewOfWindow:(NSWindow *)window {
  SolaraCoreWindowController *controller = [SolaraCoreWindowController forNSWindow:window];
  [controller.root removeFromSuperview];
  controller.root = nil;
}

@end

namespace {

NSString *Describe(NSView *view) {
  if (view && ![view isKindOfClass:NSView.class]) return NSStringFromClass([(id)view class]);
  NSMutableArray *chain = [NSMutableArray array];
  for (NSView *v = view; v && chain.count < 6; v = v.superview) [chain addObject:NSStringFromClass(v.class)];
  return [chain componentsJoinedByString:@" < "];
}

NSPoint WindowPoint(NSWindow *window, NSString *spec) {
  NSArray<NSString *> *n = [spec componentsSeparatedByString:@","];
  if (n.count < 2) return NSMakePoint(-1, -1);
  CGFloat height = window.contentView.superview.bounds.size.height;
  return NSMakePoint(n[0].doubleValue, height - n[1].doubleValue);
}

NSEvent *Mouse(NSWindow *window, NSEventType type, NSPoint at) {
  return [NSEvent mouseEventWithType:type location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                        windowNumber:window.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
}

NSEvent *Key(NSWindow *window, NSEventType type, NSEventModifierFlags flags, NSString *chars, unsigned short code) {
  return [NSEvent keyEventWithType:type location:NSZeroPoint modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime
                      windowNumber:window.windowNumber context:nil characters:chars charactersIgnoringModifiers:chars
                         isARepeat:NO keyCode:code];
}

}

namespace {

NSData *RenderContentLayer(NSWindow *window, CGFloat scale, size_t *width, size_t *height) {
  NSView *content = window.contentView;
  CALayer *layer = content.layer;
  if (!layer) return nil;
  const NSSize size = content.bounds.size;
  const size_t w = MAX(1, (size_t)ceil(size.width * scale)), h = MAX(1, (size_t)ceil(size.height * scale));
  NSMutableData *pixels = [NSMutableData dataWithLength:w * h * 4];
  CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, w, h, 8, w * 4, space,
                                               (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(space);
  if (!context) return nil;
  CGContextScaleCTM(context, scale, scale);
  if (content.isFlipped || layer.geometryFlipped) {
    CGContextTranslateCTM(context, 0, size.height);
    CGContextScaleCTM(context, 1, -1);
  }
  [layer renderInContext:context];
  CGContextRelease(context);
  *width = w;
  *height = h;
  return pixels;
}

NSDictionary *PixelGrid(NSData *pixels, size_t w, long x0, long y0, long x1, long y1) {
  const uint8_t *p = (const uint8_t *)pixels.bytes;
  NSMutableDictionary<NSNumber *, NSNumber *> *counts = [NSMutableDictionary dictionary];
  double sums[6][8][3] = {};
  long cells[6][8] = {}, n = 0, most = 0;
  for (long y = y0; y < y1; y++) {
    for (long x = x0; x < x1; x++) {
      const uint8_t *px = p + (y * w + x) * 4;
      NSNumber *key = @(((px[0] >> 3) << 10) | ((px[1] >> 3) << 5) | (px[2] >> 3));
      const long c = counts[key].longValue + 1;
      counts[key] = @(c);
      most = MAX(most, c);
      const long gy = (y - y0) * 6 / (y1 - y0), gx = (x - x0) * 8 / (x1 - x0);
      for (int k = 0; k < 3; k++) sums[gy][gx][k] += px[k];
      cells[gy][gx]++;
      n++;
    }
  }
  NSMutableArray *grid = [NSMutableArray array];
  for (int gy = 0; gy < 6; gy++)
    for (int gx = 0; gx < 8; gx++) {
      const long c = MAX(1, cells[gy][gx]);
      [grid addObject:[NSString stringWithFormat:@"%02x%02x%02x", (int)(sums[gy][gx][0] / c), (int)(sums[gy][gx][1] / c),
                                                 (int)(sums[gy][gx][2] / c)]];
    }
  return @{@"uniform" : @(round((double)most / n * 1000) / 1000), @"grid" : grid};
}

#if DEBUG
NSDictionary *PopupPagePixels(NSWindow *window, NSView *page) {
  NSView *content = window.contentView;
  if (!page || page.window != window) return @{@"error" : @"the page isn't in this window"};
  const CGFloat scale = 0.25;
  size_t w = 0, h = 0;
  NSData *pixels = RenderContentLayer(window, scale, &w, &h);
  if (!pixels) return @{@"error" : @"no layer"};
  const NSRect r = [page convertRect:page.bounds toView:content];
  const CGFloat top = content.isFlipped ? NSMinY(r) : NSHeight(content.bounds) - NSMaxY(r);
  const long x0 = MAX(0L, lround(NSMinX(r) * scale)), y0 = MAX(0L, lround(top * scale));
  const long x1 = MIN((long)w, lround(NSMaxX(r) * scale)), y1 = MIN((long)h, lround((top + NSHeight(r)) * scale));
  if (x1 - x0 < 8 || y1 - y0 < 6) return @{@"error" : @"the page is too small"};
  NSMutableDictionary *out = [PixelGrid(pixels, w, x0, y0, x1, y1) mutableCopy];
  out[@"page"] = @[ @(NSMinX(r)), @(top), @(NSWidth(r)), @(NSHeight(r)) ];
  return out;
}
#endif

NSDictionary *ProbeFrame(NSWindow *window, ACWindowFullScreen *state, CFTimeInterval start, NSSize before) {
  NSView *content = window.contentView;
  const CGFloat scale = 0.125;
  const NSSize size = content.bounds.size;
  size_t w = 0, h = 0;
  NSData *pixels = RenderContentLayer(window, scale, &w, &h);
  if (!pixels) return nil;
  NSMutableDictionary *frame = [@{
    @"t" : @(round((CACurrentMediaTime() - start) * 1000)),
    @"size" : @[ @(size.width), @(size.height) ],
    @"cover" : @(state.covered),
    @"covers" : @(state.covers),
    @"transitioning" : @(state.transitioning),
  } mutableCopy];
  if (!NSEqualSizes(before, NSZeroSize) && !NSEqualSizes(before, size)) {
    NSMutableArray<NSView *> *views = [NSMutableArray arrayWithArray:content.subviews];
    for (NSUInteger i = 0; i < views.count && i < 64; i++) {
      if (NSEqualSizes(views[i].frame.size, before)) {
        frame[@"relayout"] = @YES;
        break;
      }
      [views addObjectsFromArray:views[i].subviews];
    }
  }
  NSView *page = state.probedTab.view;
  if (!page.window || page.window != window) return frame;
  const NSRect r = [page convertRect:page.bounds toView:content];
  const CGFloat top = content.isFlipped ? NSMinY(r) : size.height - NSMaxY(r);
  frame[@"page"] = @[ @(NSMinX(r)), @(top), @(NSWidth(r)), @(NSHeight(r)) ];
  const long x0 = lround(NSMinX(r) * scale), y0 = lround(top * scale);
  const long x1 = MIN((long)w, lround(NSMaxX(r) * scale)), y1 = MIN((long)h, lround((top + NSHeight(r)) * scale));
  if (x1 - x0 < 8 || y1 - y0 < 6) return frame;
  [frame addEntriesFromDictionary:PixelGrid(pixels, w, x0, y0, x1, y1)];
  return frame;
}

}

@implementation ACChromeWindowHost (Dev)

+ (NSString *)devAction:(NSString *)action window:(NSWindow *)window {
  if (!window) return nil;
  if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
#if DEBUG
  if ([action hasPrefix:@"fakeSpace:"]) {
    NSString *space = [action substringFromIndex:10];
    const bool paused = gActedScreenLocked;
    gActedScreenLocked = [space isEqual:@"locked"] || [space isEqual:@"asleep"];
    if (paused && !gActedScreenLocked) [NSNotificationCenter.defaultCenter postNotificationName:SightResumed object:nil];
    objc_setAssociatedObject(window, kActedSpaceKey, [space isEqual:@"off"] ? nil : space, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
    return space;
  }
  if ([action hasPrefix:@"dragCarry:native:"]) return ACDragCarryDestinationAction(action, window);
  if ([action hasPrefix:@"dragCarry:"]) {
    if ([action isEqualToString:@"dragCarry:start"]) {
      StartDragCarryTrace(window);
      return @"started";
    }
    if ([action isEqualToString:@"dragCarry:stop"]) gDragCarryWindow = 0;
    NSData *json = [NSJSONSerialization dataWithJSONObject:gDragCarryEvents ?: @[] options:0 error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"[]";
  }
  if ([action isEqualToString:@"popupPixels"]) {
    for (SolaraCorePopupWindow *popup in PopupWindows()) {
      if (popup.coreWindow.window != window) continue;
      NSData *json = [NSJSONSerialization dataWithJSONObject:PopupPagePixels(window, popup.tab.view) options:0 error:nil];
      return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
    }
    return @"not a popup window";
  }
  if ([action isEqualToString:@"popupPage"]) {
    for (SolaraCorePopupWindow *popup in PopupWindows()) {
      if (popup.coreWindow.window != window) continue;
      NSView *page = popup.tab.view, *host = popup.coreWindow.hostView;
      NSDictionary *state = @{
        @"windowFrame" : NSStringFromRect(window.frame),
        @"contentBounds" : NSStringFromRect(window.contentView.bounds),
        @"hostFrame" : NSStringFromRect(host.frame),
        @"pageInWindow" : @(page.window == window),
        @"pageInHost" : @([page isDescendantOf:host]),
        @"fullScreen" : @(IsWindowFullScreen(window)),
        @"occlusionVisible" : @((window.occlusionState & NSWindowOcclusionStateVisible) != 0),
        @"collectionBehavior" : @(window.collectionBehavior),
        @"page" : page ? ViewState(page) : NSNull.null,
      };
      NSData *json = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
      return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
    }
    return @"not a popup window";
  }
#endif
  if ([action hasPrefix:@"alertSheets:"]) {
    if (!solaracore_host::ShowAlertSheetsInTests([[action substringFromIndex:12] isEqualToString:@"1"])) return @"test instances only";
    return [action substringFromIndex:12];
  }
  if ([action hasPrefix:@"fakeFullScreenMs:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    ActedTransition() = MAX(0, [action substringFromIndex:17].doubleValue / 1000);
    return [NSString stringWithFormat:@"%.0f", ActedTransition() * 1000];
  }
  if ([action hasPrefix:@"pageCover:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    gPageCoverOff = ![[action substringFromIndex:10] isEqualToString:@"1"];
    return @(!gPageCoverOff).stringValue;
  }
  if ([action hasPrefix:@"fullScreenProbe"]) {
    static NSMutableArray *frames;
    static NSTimer *timer;
    if ([action isEqualToString:@"fullScreenProbe"]) {
      NSData *json = [NSJSONSerialization dataWithJSONObject:frames ?: @[] options:0 error:nil];
      return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"[]";
    }
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    SolaraCoreWindow *coreWindow = [SolaraCoreWindowController forNSWindow:window].coreWindow;
    ACWindowFullScreen *state = coreWindow ? [ACWindowFullScreen ofWindow:coreWindow create:YES] : nil;
    if (!state) return @"not an SolaraCore window";
    [timer invalidate];
    frames = [NSMutableArray array];
    const CFTimeInterval start = CACurrentMediaTime(), until = start + MAX(0, [action substringFromIndex:16].doubleValue) / 1000;
    __weak NSWindow *weakWindow = window;
    timer = [NSTimer timerWithTimeInterval:1.0 / 60
                                   repeats:YES
                                     block:^(NSTimer *t) {
                                       NSWindow *w = weakWindow;
                                       if (!w || CACurrentMediaTime() > until) return [t invalidate];
                                       NSArray *last = [frames.lastObject objectForKey:@"size"];
                                       const NSSize before = last ? NSMakeSize([last[0] doubleValue], [last[1] doubleValue]) : NSZeroSize;
                                       if (NSDictionary *frame = ProbeFrame(w, state, start, before)) [frames addObject:frame];
                                     }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    return @"started";
  }
  if ([action hasPrefix:@"fakeFullScreenOcclusionMs:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    const double ms = [action substringFromIndex:26].doubleValue;
    gActedOcclusionGap = ms == -1 ? NAN : ms / 1000;
    return [NSString stringWithFormat:@"%.0f", ms];
  }
  if ([action hasPrefix:@"fakeAppActive:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    solaracore_host::SetAppActive([[action substringFromIndex:14] isEqualToString:@"1"]);
    return @(NSApp.isActive).stringValue;
  }
  if ([action hasPrefix:@"postNotification:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    NSArray<NSString *> *parts = [[action substringFromIndex:17] componentsSeparatedByString:@":"];
    if (parts.count != 2) return @"postNotification:<workspace|app|window|windows>:<name>";
    NSString *center = parts[0], *name = parts[1];
    if ([center isEqualToString:@"workspace"]) [NSWorkspace.sharedWorkspace.notificationCenter postNotificationName:name object:NSWorkspace.sharedWorkspace];
    else if ([center isEqualToString:@"app"]) [NSNotificationCenter.defaultCenter postNotificationName:name object:NSApp];
    else if ([center isEqualToString:@"window"]) [NSNotificationCenter.defaultCenter postNotificationName:name object:window];
    else if ([center isEqualToString:@"windows"])
      for (NSWindow *each in NSApp.windows) [NSNotificationCenter.defaultCenter postNotificationName:name object:each];
    else return @"unknown center";
    return @"posted";
  }
  if ([action hasPrefix:@"fakeOcclusion:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    NSString *to = [action substringFromIndex:14];
    ActOcclusion(window, [to isEqualToString:@"off"] ? nil : @([to isEqualToString:@"visible"]));
    return @((window.occlusionState & NSWindowOcclusionStateVisible) != 0).stringValue;
  }
  if ([action hasPrefix:@"fakeFullScreen:"] || [action isEqualToString:@"fullScreen"]) {
    SolaraCoreWindow *coreWindow = CoreWindowForNSWindow(window);
    if (!coreWindow) return @"not an SolaraCore window";
    NSArray<NSString *> *parts = [action componentsSeparatedByString:@":"];
    if (parts.count > 1) {
      if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
      const BOOL enter = [parts[1] isEqualToString:@"1"];
      if (enter != IsWindowFullScreen(window)) ActWindowFullScreen(coreWindow, enter, parts.count > 2 ? parts[2].doubleValue / 1000 : 0);
    }
    NSMutableDictionary *state = [@{
      @"fullScreen" : @(IsWindowFullScreen(window)),
      @"styleMask" : @((window.styleMask & NSWindowStyleMaskFullScreen) != 0),
      @"acted" : @(objc_getAssociatedObject(window, kActedFullScreenKey) != nil),
      @"chromeCounts" : @([coreWindow respondsToSelector:@selector(actedFullScreen)] && coreWindow.actedFullScreen),
    } mutableCopy];
    if (ACWindowFullScreen *page = [ACWindowFullScreen ofWindow:coreWindow create:NO]) state[@"pageFullScreen"] = [page state];
    NSData *json = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"{}";
  }
  NSView *frameView = window.contentView.superview;
  if ([action isEqualToString:@"children"]) {
    NSMutableArray *children = [NSMutableArray array];
    for (NSWindow *child in window.childWindows)
      [children addObject:@{@"class" : NSStringFromClass(child.class), @"frame" : NSStringFromRect(child.frame),
                            @"visible" : @(child.visible), @"title" : child.title ?: @""}];
    NSData *json = [NSJSONSerialization dataWithJSONObject:children options:0 error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"[]";
  }
  if ([action hasPrefix:@"hit:"]) {
    NSPoint p = WindowPoint(window, [action substringFromIndex:4]);
    return Describe([frameView hitTest:p]);
  }
#if DEBUG
  if ([action hasPrefix:@"firstMouse:"]) {
    NSPoint p = WindowPoint(window, [action substringFromIndex:11]);
    NSView *hit = [frameView hitTest:p];
    return [NSString stringWithFormat:@"%d %@", [hit acceptsFirstMouse:Mouse(window, NSEventTypeLeftMouseDown, p)] ? 1 : 0, Describe(hit)];
  }
#endif
  if ([action hasPrefix:@"layers:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    NSPoint p = WindowPoint(window, [action substringFromIndex:7]);
    NSView *top = [frameView hitTest:p];
    for (NSView *v = top; v; v = v.superview)
      if ([NSStringFromClass(v.class) containsString:@"SolaraCoreWebView"]) top = v;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    __block void (^layerLines)(CALayer *, NSUInteger) = nil;
    void (^dumpLayer)(CALayer *, NSUInteger) = ^(CALayer *layer, NSUInteger depth) {
      if (lines.count > 400 || depth > 14) return;
      [lines addObject:[NSString stringWithFormat:@"%@L %@ %@ hidden=%d opacity=%.2f bg=%@ contents=%d", [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
                                                  NSStringFromClass(layer.class), NSStringFromRect(layer.frame), layer.hidden, layer.opacity,
                                                  layer.backgroundColor ? [NSColor colorWithCGColor:layer.backgroundColor].description : @"-", layer.contents != nil]];
      for (CALayer *sub in layer.sublayers) layerLines(sub, depth + 1);
    };
    layerLines = dumpLayer;
    __block void (^viewLines)(NSView *, NSUInteger) = nil;
    void (^dumpView)(NSView *, NSUInteger) = ^(NSView *view, NSUInteger depth) {
      if (lines.count > 400) return;
      [lines addObject:[NSString stringWithFormat:@"%@V %@ %@ hidden=%d alpha=%.2f", [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
                                                  NSStringFromClass(view.class), NSStringFromRect(view.frame), view.hidden, view.alphaValue]];
      if (view.layer) layerLines(view.layer, depth + 1);
      for (NSView *sub in view.subviews) viewLines(sub, depth + 1);
    };
    viewLines = dumpView;
    if (top) viewLines(top, 0);
    layerLines = nil;
    viewLines = nil;
    return [lines componentsJoinedByString:@"\n"];
  }
  if ([action hasPrefix:@"responders:"]) {
    NSPoint p = WindowPoint(window, [action substringFromIndex:11]);
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    NSEvent *down = Mouse(window, NSEventTypeLeftMouseDown, p);
    SEL forEvent = NSSelectorFromString(@"_nextResponderForEvent:");
    for (NSResponder *r = [frameView hitTest:p]; r && chain.count < 80;) {
      NSResponder *next = [r respondsToSelector:forEvent] ? ((NSResponder * (*)(id, SEL, NSEvent *))objc_msgSend)(r, forEvent, down) : r.nextResponder;
      [chain addObject:[NSString stringWithFormat:@"%@%@", NSStringFromClass(r.class), next != r.nextResponder ? [NSString stringWithFormat:@" (for the event, next is %@ %p, not %@)", NSStringFromClass(next.class), next, NSStringFromClass(r.nextResponder.class)] : @""]];
      r = next;
    }
    return [chain componentsJoinedByString:@" < "];
  }
  if ([action hasPrefix:@"tip:"]) {
    NSPoint p = WindowPoint(window, [action substringFromIndex:4]);
    SEL at = NSSelectorFromString(@"devToolTipAt:");
    for (NSView *v = [frameView hitTest:p]; v; v = v.superview) {
      NSString *tip = [v respondsToSelector:at] ? ((NSString * (*)(id, SEL, NSValue *))objc_msgSend)(v, at, [NSValue valueWithPoint:p]) : v.toolTip;
      if (tip.length) return tip;
    }
    return @"";
  }
  if ([action hasPrefix:@"ax:"]) {
    NSPoint p = WindowPoint(window, [action substringFromIndex:3]);
    id element = [window accessibilityHitTest:[window convertPointToScreen:p]];
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    for (id e = element; e && chain.count < 4; e = [e respondsToSelector:@selector(accessibilityParent)] ? [e accessibilityParent] : nil) {
      if (![e respondsToSelector:@selector(accessibilityRole)]) break;
      NSString *label = [e accessibilityLabel] ?: [e accessibilityTitle] ?: @"";
      id value = [e accessibilityValue];
      [chain addObject:[NSString stringWithFormat:@"%@|%@|%@", [e accessibilityRole] ?: @"", label,
                                                   [value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class] ? [value description] : @""]];
      if ([e isKindOfClass:NSWindow.class]) break;
    }
    return [chain componentsJoinedByString:@" < "];
  }
  if ([action isEqualToString:@"windowDrags"]) {
    static NSMutableArray<NSString *> *drags;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      drags = [NSMutableArray array];
      for (NSString *name in @[ @"performWindowDragWithEvent:", @"performWindowDragWithEvent:completionHandler:" ]) {
        Method m = class_getInstanceMethod(NSWindow.class, NSSelectorFromString(name));
        if (!m) continue;
        IMP original = method_getImplementation(m);
        bool handler = [name hasSuffix:@"Handler:"];
        method_setImplementation(m, handler ? imp_implementationWithBlock(^(NSWindow *w, NSEvent *e, id done) {
          [drags addObject:[[NSThread callStackSymbols] componentsJoinedByString:@"\n"]];
          ((void (*)(id, SEL, NSEvent *, id))original)(w, NSSelectorFromString(name), e, done);
        }) : imp_implementationWithBlock(^(NSWindow *w, NSEvent *e) {
          [drags addObject:[[NSThread callStackSymbols] componentsJoinedByString:@"\n"]];
          ((void (*)(id, SEL, NSEvent *))original)(w, NSSelectorFromString(name), e);
        }));
      }
    });
    NSString *out = [NSString stringWithFormat:@"%lu\n%@", (unsigned long)drags.count, [drags componentsJoinedByString:@"\n---\n"]];
    [drags removeAllObjects];
    return out;
  }
#if DEBUG
  if ([action isEqualToString:@"responderChanges"] || [action isEqualToString:@"responderChanges:off"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    static NSMutableArray<NSString *> *changes;
    static NSInteger watchedWindow;
    static NSUInteger dropped;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      changes = [NSMutableArray array];
      SEL sel = @selector(makeFirstResponder:);
      Method m = class_getInstanceMethod(NSWindow.class, sel);
      IMP original = method_getImplementation(m);
      method_setImplementation(m, imp_implementationWithBlock(^BOOL(NSWindow *w, NSResponder *r) {
        if (!watchedWindow || w.windowNumber != watchedWindow) return ((BOOL(*)(id, SEL, NSResponder *))original)(w, sel, r);
        const double at = NSProcessInfo.processInfo.systemUptime * 1000;
        NSString *before = Describe((NSView *)w.firstResponder);
        NSString *requested = Describe((NSView *)r);
        NSArray<NSString *> *stack = NSThread.callStackSymbols;
        const BOOL accepted = ((BOOL(*)(id, SEL, NSResponder *))original)(w, sel, r);
        if (changes.count == 256) {
          [changes removeObjectAtIndex:0];
          dropped++;
        }
        [changes addObject:[NSString stringWithFormat:@"at=%.3f end=%.3f window=%ld before=%@ requested=%@ actual=%@ accepted=%d\n%@", at,
                                                       NSProcessInfo.processInfo.systemUptime * 1000, (long)w.windowNumber, before, requested,
                                                       Describe((NSView *)w.firstResponder), accepted, [stack componentsJoinedByString:@"\n"]]];
        return accepted;
      }));
    });
    watchedWindow = [action hasSuffix:@":off"] ? 0 : window.windowNumber;
    NSString *out = [NSString stringWithFormat:@"%lu dropped=%lu\n%@", (unsigned long)changes.count, (unsigned long)dropped, [changes componentsJoinedByString:@"\n---\n"]];
    [changes removeAllObjects];
    dropped = 0;
    return out;
  }
#endif
  if ([action isEqualToString:@"fakeActiveClicks"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      NSMutableSet<Class> *classes = [NSMutableSet setWithObject:NSTextView.class];
      if (Class page = NSClassFromString(@"RenderWidgetHostViewCocoa")) [classes addObject:page];
      for (Class cls in classes) {
        SEL sel = @selector(acceptsFirstMouse:);
        Method m = class_getInstanceMethod(cls, sel);
        IMP original = method_getImplementation(m);
        IMP takes = imp_implementationWithBlock(^BOOL(NSView *v, NSEvent *e) {
          return v.window.isKeyWindow || ((BOOL(*)(id, SEL, NSEvent *))original)(v, sel, e);
        });
        if (!class_addMethod(cls, sel, takes, method_getTypeEncoding(m))) method_setImplementation(m, takes);
      }
    });
    return @"1";
  }
#if DEBUG
  if ([action hasPrefix:@"postClick:"]) {
    if (!solaracore_host::TestHooksAllowed()) return @"test instances only";
    NSString *spec = [action substringFromIndex:10];
    NSArray<NSString *> *parts = [spec componentsSeparatedByString:@","];
    NSPoint point = WindowPoint(window, spec);
    NSEventModifierFlags flags = parts.count > 2 ? (NSEventModifierFlags)parts[2].longLongValue : 0;
    for (NSNumber *type in @[ @(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp) ]) {
      NSEvent *event = [NSEvent mouseEventWithType:(NSEventType)type.unsignedIntegerValue location:point modifierFlags:flags
                                        timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil
                                      eventNumber:0 clickCount:1 pressure:type.unsignedIntegerValue == NSEventTypeLeftMouseUp ? 0 : 1];
      [NSApp postEvent:event atStart:NO];
    }
    return Describe([frameView hitTest:point]);
  }
#endif
  if ([action hasPrefix:@"click:"]) {
    NSString *spec = [action substringFromIndex:6];
    bool right = [spec hasSuffix:@",right"];
    NSPoint p = WindowPoint(window, spec);
    NSView *target = [frameView hitTest:p];
    NSString *hit = Describe(target);
    bool page = [target isKindOfClass:NSClassFromString(@"RenderWidgetHostViewCocoa")];
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!page) {
        [window sendEvent:Mouse(window, right ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown, p)];
        [window sendEvent:Mouse(window, right ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp, p)];
      } else if (right) {
        [target rightMouseDown:Mouse(window, NSEventTypeRightMouseDown, p)];
        [target rightMouseUp:Mouse(window, NSEventTypeRightMouseUp, p)];
      } else {
        [target mouseDown:Mouse(window, NSEventTypeLeftMouseDown, p)];
        [target mouseUp:Mouse(window, NSEventTypeLeftMouseUp, p)];
      }
    });
    return hit;
  }
  if ([action hasPrefix:@"mouse:"]) {
    NSArray<NSString *> *parts = [action componentsSeparatedByString:@":"];
    if (parts.count < 3) return @"mouse:<down|up|dragged|moved|otherdown|otherup>:<x>,<y>[,<clickCount>[,<flags>]]";
    NSDictionary<NSString *, NSNumber *> *types = @{
      @"down" : @(NSEventTypeLeftMouseDown), @"up" : @(NSEventTypeLeftMouseUp),
      @"dragged" : @(NSEventTypeLeftMouseDragged), @"moved" : @(NSEventTypeMouseMoved),
      @"otherdown" : @(NSEventTypeOtherMouseDown), @"otherup" : @(NSEventTypeOtherMouseUp),
    };
    NSNumber *type = types[parts[1]];
    if (!type) return @"unknown mouse event";
    NSArray<NSString *> *n = [parts[2] componentsSeparatedByString:@","];
    NSPoint p = WindowPoint(window, parts[2]);
    const NSEventType t = (NSEventType)type.unsignedIntegerValue;
    NSEvent *event = [NSEvent mouseEventWithType:t location:p modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                    windowNumber:window.windowNumber context:nil eventNumber:0
                                      clickCount:n.count > 2 ? n[2].integerValue : (t == NSEventTypeMouseMoved ? 0 : 1)
                                        pressure:t == NSEventTypeLeftMouseUp || t == NSEventTypeMouseMoved ? 0 : 1];
    const bool other = t == NSEventTypeOtherMouseDown || t == NSEventTypeOtherMouseUp;
    if (other || n.count > 3) {
      CGEventRef cg = event.CGEvent;
      if (n.count > 3) CGEventSetFlags(cg, (CGEventFlags)n[3].longLongValue);
      if (other) CGEventSetIntegerValueField(cg, kCGMouseEventButtonNumber, kCGMouseButtonCenter);
      event = [NSEvent eventWithCGEvent:cg];
    }
    [NSApp postEvent:event atStart:NO];
    return Describe([frameView hitTest:p]);
  }
  if ([action hasPrefix:@"drag:"]) {
    NSMutableArray<NSValue *> *points = [NSMutableArray array];
    for (NSString *spec in [[action substringFromIndex:5] componentsSeparatedByString:@";"])
      [points addObject:[NSValue valueWithPoint:WindowPoint(window, spec)]];
    if (points.count < 2) return @"drag needs two points";
    NSMutableArray<NSEvent *> *events = [NSMutableArray arrayWithObject:Mouse(window, NSEventTypeLeftMouseDown, points[0].pointValue)];
    for (NSUInteger i = 1; i < points.count; i++) {
      NSPoint a = points[i - 1].pointValue, b = points[i].pointValue;
      for (int k = 1; k <= 12; k++)
        [events addObject:Mouse(window, NSEventTypeLeftMouseDragged, NSMakePoint(a.x + (b.x - a.x) * k / 12, a.y + (b.y - a.y) * k / 12))];
    }
    [events addObject:Mouse(window, NSEventTypeLeftMouseUp, points.lastObject.pointValue)];
    NSString *hit = Describe([frameView hitTest:points[0].pointValue]);
    for (NSUInteger i = 0; i < events.count; i++)
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((i ? 150 + i * 16 : 0) * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [window sendEvent:events[i]];
      });
    return [NSString stringWithFormat:@"%@ (%lu events)", hit, (unsigned long)events.count];
  }
  if ([action hasPrefix:@"type:"]) {
    NSString *text = [action substringFromIndex:5];
    for (NSUInteger i = 0; i < text.length; i++) {
      NSString *c = [text substringWithRange:NSMakeRange(i, 1)];
      [window.firstResponder keyDown:Key(window, NSEventTypeKeyDown, 0, c, 0)];
      [window.firstResponder keyUp:Key(window, NSEventTypeKeyUp, 0, c, 0)];
    }
    return Describe((NSView *)window.firstResponder);
  }
#if DEBUG
  if ([action hasPrefix:@"sendKey:"]) {
    NSArray<NSString *> *parts = [action componentsSeparatedByString:@":"];
    if (parts.count < 3) return @"sendKey:<characters>:<keyCode>";
    [NSApp sendEvent:Key(window, NSEventTypeKeyDown, 0, parts[1], (unsigned short)parts[2].intValue)];
    return @"sent";
  }
#endif
  if ([action hasPrefix:@"keys:"]) {
    NSArray<NSString *> *parts = [action componentsSeparatedByString:@":"];
    if (parts.count < 3) return @"keys:<flags>:<characters>[:<keyCode>]";
    NSEventModifierFlags flags = (NSEventModifierFlags)parts[1].longLongValue;
    unsigned short code = parts.count > 3 ? (unsigned short)parts[3].intValue : 0;
    [NSApp postEvent:Key(window, NSEventTypeKeyDown, flags, parts[2], code) atStart:YES];
    NSEvent *down = [NSApp nextEventMatchingMask:NSEventMaskKeyDown untilDate:NSDate.distantPast inMode:NSDefaultRunLoopMode dequeue:YES];
    if (!down) return @"keys: the key event didn't come back";
    NSString *handler = @"none";
    if ([window performKeyEquivalent:down]) handler = @"window";
    else if ([NSApp.mainMenu performKeyEquivalent:down]) handler = @"mainMenu";
    else {
      [window.firstResponder keyDown:down];
      handler = @"keyDown";
    }
    return [NSString stringWithFormat:@"%@ (first responder %@)", handler, Describe((NSView *)window.firstResponder)];
  }
  if ([action isEqualToString:@"ax"]) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    __block void (^walk)(id, NSUInteger);
    __block __weak void (^weakWalk)(id, NSUInteger);
    weakWalk = walk = ^(id element, NSUInteger depth) {
      if (lines.count > 400 || depth > 40) return;
      NSString *role = [element respondsToSelector:@selector(accessibilityRole)] ? [element accessibilityRole] : @"?";
      NSMutableArray *text = [NSMutableArray array];
      for (NSString *key in @[ @"accessibilityTitle", @"accessibilityLabel", @"accessibilityValue" ]) {
        SEL sel = NSSelectorFromString(key);
        id value = [element respondsToSelector:sel] ? [element valueForKey:key] : nil;
        if ([value isKindOfClass:NSString.class] && [value length]) [text addObject:value];
      }
      [lines addObject:[NSString stringWithFormat:@"%@%@%@", [@"" stringByPaddingToLength:depth withString:@" " startingAtIndex:0],
                                                 role ?: @"", text.count ? [@": " stringByAppendingString:[text componentsJoinedByString:@" | "]] : @""]];
      NSArray *children = [element respondsToSelector:@selector(accessibilityChildren)] ? [element accessibilityChildren] : nil;
      for (id child in children) weakWalk(child, depth + 1);
    };
    walk(window, 0);
    return [lines componentsJoinedByString:@"\n"];
  }
  if ([action isEqualToString:@"winfo"]) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"frame"] = NSStringFromRect(window.frame);
    info[@"contentView"] = [NSString stringWithFormat:@"%@ %@", window.contentView.className, NSStringFromRect(window.contentView.frame)];
    info[@"frameView"] = [NSString stringWithFormat:@"%@ %@", window.contentView.superview.className, NSStringFromRect(window.contentView.superview.frame)];
    info[@"root"] = NSStringFromRect([ACChromeWindowHost rootViewOfWindow:window].frame);
    info[@"styleMask"] = @(window.styleMask);
    info[@"opaque"] = @(window.opaque);
    info[@"hasShadow"] = @(window.hasShadow);
    info[@"alpha"] = @(window.alphaValue);
    info[@"level"] = @(window.level);
    info[@"background"] = window.backgroundColor.description ?: @"";
    NSButton *close = [window standardWindowButton:NSWindowCloseButton];
    info[@"closeButton"] = close ? NSStringFromRect([close convertRect:close.bounds toView:nil]) : @"";
    info[@"appearance"] = window.appearance.name ?: @"";
    NSWindow *sheet = window.attachedSheet;
    info[@"sheet"] = sheet ? [NSString stringWithFormat:@"%@ %@", sheet.className, NSStringFromRect(sheet.frame)] : @"";
#if DEBUG
    info[@"sheetWindow"] = @(sheet.windowNumber);
#endif
    if ([sheet.windowController respondsToSelector:@selector(window)] || sheet) {
      NSMutableArray *texts = [NSMutableArray array];
      NSMutableArray *stack = [NSMutableArray arrayWithObject:sheet.contentView ?: [NSView new]];
      while (stack.count) {
        NSView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:NSTextField.class] && [(NSTextField *)v stringValue].length) [texts addObject:[(NSTextField *)v stringValue]];
        if ([v isKindOfClass:NSButton.class] && [(NSButton *)v title].length) [texts addObject:[(NSButton *)v title]];
        [stack addObjectsFromArray:v.subviews];
      }
      info[@"sheetText"] = texts;
    }
    NSMutableArray *effects = [NSMutableArray array];
    NSMutableArray *walk = [NSMutableArray arrayWithObject:[ACChromeWindowHost rootViewOfWindow:window] ?: window.contentView];
    while (walk.count) {
      NSView *v = walk.lastObject;
      [walk removeLastObject];
      if ([v isKindOfClass:NSVisualEffectView.class]) {
        NSVisualEffectView *e = (NSVisualEffectView *)v;
        [effects addObject:[NSString stringWithFormat:@"material %ld blending %ld state %ld emphasized %d %@ hidden %d alpha %.2f",
                                                      (long)e.material, (long)e.blendingMode, (long)e.state, e.emphasized,
                                                      NSStringFromSize(e.frame.size), e.isHiddenOrHasHiddenAncestor, e.alphaValue]];
      }
      [walk addObjectsFromArray:v.subviews];
    }
    info[@"effects"] = effects;
    NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, (CGWindowID)window.windowNumber));
    info[@"cgBounds"] = [list.firstObject objectForKey:(id)kCGWindowBounds] ?: @{};
    NSData *json = [NSJSONSerialization dataWithJSONObject:info options:0 error:nil];
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
  }
  if ([action hasPrefix:@"ns:"]) {
    if ([action hasSuffix:@"out"]) [window orderOut:nil];
    else [window orderFront:nil];
    return [NSString stringWithFormat:@"visible=%d", window.visible];
  }
  if ([action isEqualToString:@"performClose"]) {
    dispatch_async(dispatch_get_main_queue(), ^{ [window performClose:nil]; });
    return @"ok";
  }
  if ([action hasPrefix:@"style:"]) {
    window.styleMask = (NSWindowStyleMask)[action substringFromIndex:6].longLongValue;
    return @"ok";
  }
  if ([action hasPrefix:@"shadow:"]) {
    window.hasShadow = [action hasSuffix:@"1"];
    return @"ok";
  }
  if ([action hasPrefix:@"root:"]) {
    [ACChromeWindowHost rootViewOfWindow:window].hidden = [action hasSuffix:@"hide"];
    return @"ok";
  }
  if ([action hasPrefix:@"opaque:"]) {
    window.opaque = [action hasSuffix:@"1"];
    if (!window.opaque) window.backgroundColor = NSColor.clearColor;
    return [NSString stringWithFormat:@"opaque=%d", window.opaque];
  }
  if ([action hasPrefix:@"ime:"]) {
    NSArray<NSString *> *parts = [[action substringFromIndex:4] componentsSeparatedByString:@"|"];
    id<NSTextInputClient> client = (id<NSTextInputClient>)window.firstResponder;
    if (![(id)client conformsToProtocol:@protocol(NSTextInputClient)]) return @"first responder isn't a text input client";
    [client setMarkedText:parts[0] selectedRange:NSMakeRange(parts[0].length, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    const BOOL marked = client.hasMarkedText;
    const NSRange range = client.markedRange;
    if (parts.count > 1) [client insertText:parts[1] replacementRange:NSMakeRange(NSNotFound, 0)];
    return [NSString stringWithFormat:@"%@ marked=%d range=%@ after commit marked=%d", Describe((NSView *)client), marked,
                                      NSStringFromRange(range), client.hasMarkedText];
  }
  if ([action isEqualToString:@"tabviews"]) {
    NSMutableArray *out = [NSMutableArray array];
    Class tabClass = SolaraCoreWebView.class;
    NSMutableArray<NSView *> *queue = [NSMutableArray arrayWithObject:window.contentView];
    while (queue.count) {
      NSView *v = queue.lastObject;
      [queue removeLastObject];
      if ([v isKindOfClass:tabClass]) {
        if (v.hiddenOrHasHiddenAncestor) continue;
        NSMutableArray *subs = [NSMutableArray array];
        for (NSView *sub in v.subviews)
          [subs addObject:[NSString stringWithFormat:@"%@ %@%@", NSStringFromClass(sub.class), NSStringFromRect(sub.frame),
                                                     sub.hidden ? @" hidden" : @""]];
        [out addObject:@{@"frame" : NSStringFromRect(v.frame), @"subviews" : subs}];
        continue;
      }
      [queue addObjectsFromArray:v.subviews];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
    return [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
  }
  if ([action isEqualToString:@"responder"]) {
    id r = window.firstResponder;
    return [r isKindOfClass:NSView.class] ? Describe(r) : NSStringFromClass([r class]);
  }
  if ([action isEqualToString:@"lights"]) {
    NSButton *close = [window standardWindowButton:NSWindowCloseButton];
    if (!close) return nil;
    NSRect r = [close convertRect:close.bounds toView:nil];
    return [NSString stringWithFormat:@"%.1f,%.1f,%.1f,%.1f", r.origin.x, r.origin.y, r.size.width, r.size.height];
  }
  if ([action isEqualToString:@"cover"] || [action isEqualToString:@"uncover"]) {
    static NSMapTable<NSWindow *, NSWindow *> *covers = [NSMapTable weakToStrongObjectsMapTable];
    NSWindow *cover = [covers objectForKey:window];
    if ([action isEqualToString:@"cover"]) {
      if (!cover) {
        cover = [[NSWindow alloc] initWithContentRect:NSInsetRect(window.frame, -4, -4)
                                            styleMask:NSWindowStyleMaskBorderless
                                              backing:NSBackingStoreBuffered
                                                defer:NO];
        cover.releasedWhenClosed = NO;
        cover.opaque = YES;
        cover.backgroundColor = NSColor.windowBackgroundColor;
        cover.ignoresMouseEvents = YES;
        [covers setObject:cover forKey:window];
      }
      [cover orderWindow:NSWindowAbove relativeTo:window.windowNumber];
      return NSStringFromRect(cover.frame);
    }
    [cover orderOut:nil];
    [covers removeObjectForKey:window];
    return @"uncovered";
  }
  if ([action isEqualToString:@"close-button"]) {
    [[window standardWindowButton:NSWindowCloseButton] performClick:nil];
    return @"clicked";
  }
  return nil;
}

@end

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

static NSView *Renderer(NSView *view) {
  if (view.hidden || view.alphaValue < 0.01) return nil;
  if ([view.className isEqual:@"RenderWidgetHostViewCocoa"]) return view;
  for (NSView *child in view.subviews) {
    NSView *found = Renderer(child);
    if (found) return found;
  }
  return nil;
}

static void Sample(NSWindow *window, NSString *path) {
  NSView *root = window.contentView.superview;
  NSView *view = Renderer(root);
  CALayer *layer = view.layer;
  CALayer *shown = layer.presentationLayer;
  if (!shown || layer.bounds.size.width < 400) return;
  CGRect current = [layer convertRect:layer.bounds toLayer:nil];
  CGRect drawn = [shown convertRect:shown.bounds toLayer:nil];
  static CGFloat top;
  if (!top) top = CGRectGetMaxY(current);
  CGFloat change = fabs(top - CGRectGetMaxY(current));
  if (change < 1 || (change < 20 && ![NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingString:@".band"]])) return;
  top = CGRectGetMaxY(current);
  NSPoint point = NSMakePoint(CGRectGetMinX(drawn) + 370, CGRectGetMaxY(drawn) - 111);
  if ([root hitTest:point] != view) return;
  NSString *receipt = [NSString stringWithFormat:@"%.2f %.2f\n", top, CGRectGetMaxY(drawn)];
  NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:path];
  [file seekToEndOfFile];
  [file writeData:[receipt dataUsingEncoding:NSUTF8StringEncoding]];
  [file closeFile];
  for (NSNumber *type in @[@(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp)]) {
    NSEvent *event = [NSEvent mouseEventWithType:type.integerValue location:point modifierFlags:0
      timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber context:nil
      eventNumber:0 clickCount:1 pressure:type.integerValue == NSEventTypeLeftMouseDown ? 1 : 0];
    [window sendEvent:event];
  }
}

__attribute__((constructor)) static void Install(void) {
  if (!getenv("SOLARA_CLICK_LOG") || ![NSProcessInfo.processInfo.processName isEqual:@"Solara"]) return;
  NSString *path = [NSString stringWithUTF8String:getenv("SOLARA_CLICK_LOG")];
  dispatch_async(dispatch_get_main_queue(), ^{
    CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, true, 1500000, ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
      for (NSWindow *window in NSApp.windows) {
        if (window.isVisible && window.frame.size.width > 600) Sample(window, path);
      }
    });
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    CFRelease(observer);
  });
}

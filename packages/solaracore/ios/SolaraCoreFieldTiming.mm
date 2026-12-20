#import "SolaraCoreFieldTiming.h"
#import "SolaraCoreHost.h"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>

#include <atomic>
#include <cmath>

@interface CATransaction (ACFieldTimingPrivate)
+ (void)addCommitHandler:(void (^)(void))block forPhase:(unsigned int)phase;
@end

namespace {

constexpr NSUInteger kMaxMarks = 512;
constexpr unsigned int kPostCommit = 2;

std::atomic<bool> gEnabled{false};
os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
NSMutableArray<NSArray *> *gMarks;
__weak NSWindow *gLastInputWindow;

}

BOOL ACFieldTimingEnabled(void) {
  return gEnabled;
}

double ACFieldNow(void) {
  return NSDate.date.timeIntervalSince1970 * 1000;
}

void ACFieldMark(NSString *key, NSString *kind, double at) {
  if (!gEnabled || !key.length || !std::isfinite(at)) return;
  NSArray *mark = @[ key, kind, @(round(at * 10) / 10) ];
  os_unfair_lock_lock(&gLock);
  if (!gMarks) gMarks = [NSMutableArray array];
  if (gMarks.count >= kMaxMarks) [gMarks removeObjectAtIndex:0];
  [gMarks addObject:mark];
  os_unfair_lock_unlock(&gLock);
}

void ACFieldMarkNow(NSString *key, NSString *kind) {
  if (gEnabled) ACFieldMark(key, kind, ACFieldNow());
}

void ACFieldMarkAtCommit(NSString *key, NSString *kind) {
  if (!gEnabled || !key.length) return;
  NSString *k = [key copy];
  if ([CATransaction respondsToSelector:@selector(addCommitHandler:forPhase:)])
    [CATransaction addCommitHandler:^{ ACFieldMark(k, kind, ACFieldNow()); } forPhase:kPostCommit];
  else
    ACFieldMark(k, kind, ACFieldNow());
}

@interface ACPresentedMark : NSObject
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) NSString *kind;
@property(nonatomic, strong, nullable) CADisplayLink *link;
@end

@implementation ACPresentedMark

- (void)tick:(CADisplayLink *)link {
  ACFieldMark(self.key, [self.kind stringByAppendingString:@"Frame"], ACFieldNow() + (link.targetTimestamp - CACurrentMediaTime()) * 1000);
  [link invalidate];
  self.link = nil;
}

@end

void ACFieldMarkAtPresent(NSString *key, NSString *kind) {
  if (!gEnabled || !key.length) return;
  NSString *k = [key copy], *what = [kind copy];
  void (^arm)(void) = ^{
    NSWindow *window = gLastInputWindow ?: NSApp.keyWindow ?: NSApp.mainWindow;
    if (!window.contentView) return;
    ACPresentedMark *mark = [ACPresentedMark new];
    mark.key = k;
    mark.kind = what;
    mark.link = [window.contentView displayLinkWithTarget:mark selector:@selector(tick:)];
    [mark.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      [mark.link invalidate];
      mark.link = nil;
    });
  };
  if ([CATransaction respondsToSelector:@selector(addCommitHandler:forPhase:)])
    [CATransaction addCommitHandler:^{
      ACFieldMark(k, what, ACFieldNow());
      dispatch_async(dispatch_get_main_queue(), arm);
    } forPhase:kPostCommit];
  else
    ACFieldMark(k, what, ACFieldNow());
}

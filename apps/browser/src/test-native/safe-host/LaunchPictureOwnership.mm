#import <Foundation/Foundation.h>

constexpr int kLayoutVersion = 3;
NSString *gDirectory;
NSString *gLayoutPath;
NSMutableDictionary *gLayouts;
NSData *gScheduled;

NSDictionary *SessionAt(NSString *) {
  return @{@"profiles": @{@"alias": @{@"dataId": @"work"}}};
}

__PRODUCTION__

int main() {
  @autoreleasepool {
    gDirectory = NSTemporaryDirectory();
    gLayoutPath = [gDirectory stringByAppendingPathComponent:@"launch-layout.json"];
    NSDictionary *windows = @{
      @"legacyDefault": @{@"state": @"{\"w.profileId\":\"default\"}", @"content": @"a", @"pictureContent": @"a"},
      @"legacyAlias": @{@"state": @"{\"w.profileId\":\"alias\"}", @"content": @"b", @"pictureContent": @"b"},
      @"stale": @{@"state": @"{\"w.profileId\":\"default\"}", @"content": @"c", @"pictureContent": @"old"},
      @"owned": @{@"state": @"{\"w.profileId\":\"default\"}", @"content": @"d", @"pictureContent": @"d", @"pictureEngine": @"previous"},
    };
    NSData *layout = [NSJSONSerialization dataWithJSONObject:@{@"version": @3, @"windows": windows} options:0 error:nil];
    if (![layout writeToFile:gLayoutPath atomically:YES]) return 1;
    LoadLayouts();
    NSMutableDictionary *owners = [NSMutableDictionary dictionary];
    for (NSString *window in gLayouts) {
      owners[window] = gLayouts[window][@"pictureEngine"] ?: NSNull.null;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:owners options:0 error:nil];
    puts([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].UTF8String);
  }
}

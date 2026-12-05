#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const SolaraCoreBookmarkURLErrorDomain;

typedef NS_ERROR_ENUM(SolaraCoreBookmarkURLErrorDomain, SolaraCoreBookmarkURLError) {
  SolaraCoreBookmarkURLUnavailable = 1,
  SolaraCoreBookmarkURLInvalid = 2,
  SolaraCoreBookmarkURLBadReply = 3,
};

@class SolaraCoreTab;

@interface SolaraCorePasswordSyncDecryptor : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
- (nullable NSString *)decrypt:(NSData *)ciphertext;
@end

@interface SolaraCoreEngineBridge : NSObject
+ (void)passwordSyncDecryptor:(void (^)(SolaraCorePasswordSyncDecryptor * _Nullable))completion;
+ (void)answerDesktopCapture:(NSString *)receipt tab:(SolaraCoreTab *)tab
                      source:(nullable NSString *)source audio:(BOOL)audio;
+ (nullable NSDictionary<NSString *, id> *)displayCaptureStateForTab:(nullable SolaraCoreTab *)tab;
+ (nullable NSString *)canonicalBookmarkURL:(NSString *)url
                                     error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(canonicalBookmarkURL(_:));
+ (nullable NSString *)canonicalBookmarkURLUTF16:(NSData *)units
                                          error:(NSError * _Nullable * _Nullable)error NS_SWIFT_NAME(canonicalBookmarkURLUTF16(_:));
+ (void)call:(NSString *)name
       profile:(NSString *)profile
          args:(nullable NSString *)args
    completion:(void (^)(NSString *json))completion NS_SWIFT_NAME(call(_:profile:args:completion:));
+ (void)callWithSecret:(NSString *)name
               profile:(NSString *)profile
                  args:(NSMutableData *)args
            completion:(void (^)(NSString *json))completion NS_SWIFT_NAME(callWithSecret(_:profile:args:completion:));
+ (void)setEventHandler:(nullable void (^)(NSString *topic, NSString *json))handler;
+ (void)forwardTopics:(NSArray<NSString *> *)topics;
+ (void)observe:(NSString *)topic handler:(void (^)(NSDictionary<NSString *, id> *payload))handler;
+ (BOOL)exports:(NSString *)name;
+ (nullable NSDictionary<NSString *, id> *)configureHooks:(NSString *)json NS_SWIFT_NAME(configureHooks(_:));
+ (nullable NSDictionary<NSString *, id> *)matchHooks:(NSString *)url NS_SWIFT_NAME(matchHooks(_:));
@end

@interface SolaraCoreCredentialGate : NSObject
+ (void)noteTab:(NSString *)tabId
        profile:(nullable NSString *)profileId
         window:(nullable NSString *)windowId
       revision:(NSInteger)revision NS_SWIFT_NAME(note(tab:profile:window:revision:));
+ (void)revokeAll;
+ (BOOL)rotateTab:(NSString *)tabId
          receipt:(NSString *)receipt
     presentation:(NSString *)presentation NS_SWIFT_NAME(rotate(tab:receipt:presentation:));
+ (void)reofferTab:(NSString *)tabId NS_SWIFT_NAME(reoffer(tab:));
+ (void)rotateAll;
+ (void)setAdmissionOpen:(BOOL)open NS_SWIFT_NAME(setAdmission(open:));
#if DEBUG
+ (void)devNoteRace:(NSString *)tabId
              stale:(NSString *)staleProfile
            current:(NSString *)currentProfile
             window:(NSString *)windowId
         completion:(void (^)(NSString *_Nullable recorded))completion
    NS_SWIFT_NAME(devNoteRace(_:stale:current:window:completion:));
+ (BOOL)devPrunesRemovedTab NS_SWIFT_NAME(devPrunesRemovedTab());
+ (void)setDevRevokeBeforeApply:(BOOL)on NS_SWIFT_NAME(setDevRevokeBeforeApply(_:));
#endif
@end

@interface SolaraCoreCliSidebar : NSObject
+ (BOOL)setHandler:(nullable NSString * (^)(NSString *request))handler;
@end

NS_ASSUME_NONNULL_END

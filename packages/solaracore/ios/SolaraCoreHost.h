#import <AppKit/AppKit.h>

FOUNDATION_EXPORT BOOL SolaraCoreTestHooksAllowed(void);

NS_ASSUME_NONNULL_BEGIN

@interface SolaraCoreHost : NSObject

+ (void)prepareEnvironment;

+ (int)runWithArgc:(int)argc
              argv:(char *_Nullable *_Nonnull)argv
          delegate:(id<NSApplicationDelegate> (^)(void))makeDelegate NS_SWIFT_NAME(run(argc:argv:delegate:));

@property(class, nonatomic) BOOL safeMode;
@property(class, readonly) BOOL launchedHidden;
@property(class, readonly) BOOL testBuild;
@property(class, readonly) BOOL isStarted;
+ (void)finishNativeLaunchLinks;
@property(class, readonly) BOOL launchLinksReady;
@property(class, readonly) NSNotificationName launchLinksDidBecomeReady;
@property(class, readonly) NSArray<NSString *> *loadedProfileNames;
+ (BOOL)isProfileLoaded:(NSString *)profile NS_SWIFT_NAME(isProfileLoaded(_:));
@property(class, readonly) NSNotificationName profileDidLoad;
+ (void)ensureProfile:(NSString *)profile completion:(void (^)(BOOL loaded))completion NS_SWIFT_NAME(ensureProfile(_:completion:));
@property(class, readonly) BOOL chromeUsesRealKeychain;
@property(class, readonly) NSString *installedDataDirectory;
@property(class, readonly) NSString *dataDirectory;
@property(class, readonly) NSDictionary<NSString *, id> *engineInfo;
@property(class, readonly) NSArray<NSDictionary<NSString *, id> *> *chromeWindows;
@property(class, nonatomic, copy, nullable) void (^eventHandler)(NSString *name, NSDictionary<NSString *, id> *payload);
@property(class, readonly) NSArray<NSDictionary<NSString *, id> *> *displayMediaSources;
@property(class, nonatomic, copy, nullable) void (^chromeUIHandler)(NSString *name, NSDictionary<NSString *, id> *payload);
@property(class, nonatomic, copy, nullable) void (^castUIHandler)(NSString *name, NSDictionary<NSString *, id> *payload);
+ (void)resolveExternalApp:(NSString *)requestId open:(BOOL)open remember:(BOOL)remember NS_SWIFT_NAME(resolveExternalApp(_:open:remember:));
@property(class, nonatomic, copy, nullable) void (^deviceChooserHandler)(NSDictionary<NSString *, id> *payload);
+ (void)deviceChooser:(int)chooserId select:(int)optionId NS_SWIFT_NAME(deviceChooser(_:select:));
+ (void)deviceChooser:(int)chooserId action:(NSString *)action NS_SWIFT_NAME(deviceChooser(_:action:));
+ (NSArray<NSDictionary *> *)testExternalLaunches;
+ (BOOL)devShowBluetoothChooser:(int)browserId unauthorized:(BOOL)unauthorized NS_SWIFT_NAME(devShowBluetoothChooser(browserId:unauthorized:));
+ (NSArray<NSDictionary *> *)testChooserEvents;
+ (BOOL)shareTabInstead:(int)capturerBrowserId target:(int)targetBrowserId NS_SWIFT_NAME(shareTabInstead(capturer:target:));
+ (BOOL)showCastDialog:(int)browserId NS_SWIFT_NAME(showCastDialog(browserId:));
+ (void)castDialog:(int)dialogId start:(NSString *)sink mode:(int)mode NS_SWIFT_NAME(castDialog(_:start:mode:));
+ (void)castDialog:(int)dialogId stop:(NSString *)route NS_SWIFT_NAME(castDialog(_:stop:));
+ (void)closeCastDialog:(int)dialogId NS_SWIFT_NAME(closeCastDialog(_:));
+ (void)watchCastRoutes:(NSString *)profile NS_SWIFT_NAME(watchCastRoutes(_:));
+ (void)terminateCastRoute:(NSString *)route NS_SWIFT_NAME(terminateCastRoute(_:));
+ (NSDictionary<NSString *, id> *)actionStates:(int)browserId extensions:(NSArray<NSString *> *)ids NS_SWIFT_NAME(actionStates(browserId:extensions:));
+ (nullable NSString *)sidePanelURL:(int)browserId extension:(NSString *)extensionId NS_SWIFT_NAME(sidePanelURL(browserId:extension:));
+ (void)resolveExtensionInstallPrompt:(NSString *)requestId accepted:(BOOL)accepted
    NS_SWIFT_NAME(resolveExtensionInstallPrompt(_:accepted:));
+ (void)extensionInstallRequesterInvalidated:(int)browserId;
+ (BOOL)isExtensionInstallTabLive:(int)browserId NS_SWIFT_NAME(isExtensionInstallTabLive(_:));
+ (nullable NSString *)extensionInstallTabId:(int)browserId NS_SWIFT_NAME(extensionInstallTabId(_:));
@property(class, nonatomic, copy, nullable) void (^extensionsEventHandler)(NSString *name, NSDictionary<NSString *, id> *payload);
+ (void)beginTracing:(void (^)(BOOL started))completion;
+ (void)endTracing:(BOOL)keep completion:(void (^)(NSString *_Nullable path))completion NS_SWIFT_NAME(endTracing(keep:completion:));
@property(class, readonly) BOOL isTracing;
+ (BOOL)removeDefaultProfilePasskeysIfAllowed:(BOOL (^)(void))deletionAllowed
    NS_SWIFT_NAME(removeDefaultProfilePasskeys(deletionAllowed:));
+ (void)deleteProfileData:(NSString *)profile deletionAllowed:(BOOL (^)(void))deletionAllowed completion:(void (^)(NSArray<NSString *> *remaining))completion
    NS_SWIFT_NAME(deleteProfileData(_:deletionAllowed:completion:));
+ (void)releaseProfile:(NSString *)profile;
+ (void)endPrivateSession:(NSString *)engineProfile aliases:(NSArray<NSString *> *)aliases NS_SWIFT_NAME(endPrivateSession(_:aliases:));
+ (int)rendererPID:(int)browserId NS_SWIFT_NAME(rendererPID(browserId:));
+ (int)chromeTabId:(int)browserId NS_SWIFT_NAME(chromeTabId(browserId:));
+ (BOOL)userSeesWindow:(nullable NSWindow *)window NS_SWIFT_NAME(userSees(_:));
+ (void)confirmDeparture:(nullable NSWindow *)window owner:(NSObject *)owner then:(dispatch_block_t)depart
    NS_SWIFT_NAME(confirmDeparture(_:owner:then:));
@property(class, readonly) NSNotificationName windowSeenDidChange;
+ (void)activateForPictureInPicture:(NSString *)why NS_SWIFT_NAME(activateForPictureInPicture(_:));
+ (void)answerDisplayCapture:(int)browserId receipt:(NSString *)receipt source:(nullable NSString *)source audio:(BOOL)audio
    NS_SWIFT_NAME(answerDisplayCapture(browserId:receipt:source:audio:));
+ (BOOL)stopCapture:(int)browserId NS_SWIFT_NAME(stopCapture(browserId:));
+ (nullable NSDictionary<NSString *, id> *)displayCaptureState:(int)browserId NS_SWIFT_NAME(displayCaptureState(browserId:));
+ (BOOL)showAutofillSuggestions:(int)browserId passwords:(BOOL)passwords NS_SWIFT_NAME(showAutofillSuggestions(browserId:passwords:));
+ (void)resolvePermission:(NSString *)requestId result:(NSString *)result remember:(BOOL)remember
    NS_SWIFT_NAME(resolvePermission(_:result:remember:));
@property(class, nonatomic, copy, nullable) BOOL (^permissionHook)(NSDictionary<NSString *, id> *request, NSString *profile, BOOL offTheRecord);
+ (nullable NSRunningApplication *)takeLinkOrigin;
+ (nullable NSString *)takeLaunchLinkSender;
+ (nullable NSString *)senderOfCurrentAppleEvent;
+ (void)holdNavigationsForHooks;

@end

@interface SolaraCoreFavicons : NSObject
+ (void)forgetPrivateProfiles:(NSArray<NSString *> *)profiles;
+ (void)fetch:(NSString *)url
          page:(NSString *)page
       profile:(NSString *)profile
          name:(nullable NSString *)name
    completion:(void (^)(NSDictionary<NSString *, id> *_Nullable result))completion
    NS_SWIFT_NAME(fetch(_:page:profile:name:completion:));
@end

#if DEBUG
@interface SolaraCoreHost (DevEarlyWindow)
@property(class, readonly) NSDictionary<NSString *, id> *devEarlyWindowDecision;
@end
#endif

NS_ASSUME_NONNULL_END

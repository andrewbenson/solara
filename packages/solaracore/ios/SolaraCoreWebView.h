#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

@class SolaraCoreWebView;
@class SolaraCoreTab;

typedef BOOL (^SolaraPageOpenGuard)(void);
typedef SolaraPageOpenGuard _Nullable (^SolaraPageOpenGuardFactory)(NSString *key);

extern NSNotificationName const SolaraCorePictureInPictureDidChangeNotification;

@protocol SolaraCoreWebViewDelegate <NSObject>
- (void)webView:(SolaraCoreWebView *)view event:(NSString *)name payload:(NSDictionary<NSString *, id> *)payload;
@end

@interface SolaraCoreWebView : NSView

@property (nonatomic, weak, nullable) id<SolaraCoreWebViewDelegate> delegate;
@property (nonatomic, copy) NSString *profile;
@property (nonatomic, copy, nullable) NSString *initialURL;
@property (nonatomic, copy, nullable) NSString *adoptId;
@property (nonatomic, copy, nullable) NSString *transferKey;
@property (nonatomic) BOOL standalone;
@property (nonatomic) BOOL temporary;
@property (nonatomic, copy, nullable) NSString *temporarySource;
@property (nonatomic, copy) NSObject * _Nullable (^ _Nullable takePinnedLinkStorage)(void);
@property (nonatomic, copy, nullable) NSString *extensionHost;
@property (nonatomic, strong, nullable) NSColor *pageBackgroundColor;
@property (nonatomic, strong, nullable) NSColor *contentsBackgroundColor;
@property (nonatomic, copy, nullable) NSString *pageColor;
@property (nonatomic, copy, nullable) NSString *shownURL;
@property (nonatomic) BOOL visible;
@property (nonatomic) BOOL warm;
@property (nonatomic) BOOL neighbour;
@property (nonatomic) BOOL held;
@property (nonatomic, strong, nullable) NSView *frameFill;
@property (nonatomic) BOOL pageFullscreen;
+ (void)drainPainting;
- (void)flushPainting;
- (void)whenDrawnReturningFromNewTab:(BOOL)returningFromNewTab completion:(void (^)(BOOL drawn))done
    NS_SWIFT_NAME(whenDrawn(returningFromNewTab:completion:));
@property (nonatomic) BOOL autoPictureInPicture;
@property (nonatomic, readonly) BOOL discarded;
@property (nonatomic) BOOL frozen;
@property (nonatomic) BOOL owned;
@property (nonatomic, readonly) int browserId;

- (BOOL)prepareHostTransfer;
+ (void)prepareTransfer:(NSString *)transferKey;
+ (void)releaseTransfer:(NSString *)transferKey;
+ (void)startLaunchTab:(NSString *)transferKey url:(NSString *)url profile:(NSString *)profile;
+ (void)claimLaunchTab:(NSString *)transferKey url:(NSString *)url profile:(NSString *)profile;
- (void)revealFrom:(SolaraCoreWebView *)source inlinePage:(BOOL)inlinePage whileCurrent:(BOOL (^)(void))current
    NS_SWIFT_NAME(reveal(from:inlinePage:whileCurrent:));
- (void)revealOffer:(NSString *)adoptId target:(NSString *)target whileCurrent:(BOOL (^)(void))current NS_SWIFT_NAME(revealOffer(_:target:whileCurrent:));
- (void)dropWindowReveals;
- (void)revealOffer:(NSString *)adoptId;
+ (void)startLinkTabs:(NSArray<NSString *> *)urls profile:(NSString *)profile;
+ (NSDictionary<NSString *, id> *)routeLinkTabs:(NSArray<NSString *> *)urls;
+ (void)setSearchEngineName:(NSString *)name;
+ (void)setOwnedTabStillWanted:(nullable BOOL (^)(SolaraCoreWebView *view))handler;
+ (void)installSwitchPrewarm;
+ (void)installOutgoingFocusSnapshots;
+ (void)setDisplayCaptureHandler:(void (^)(SolaraCoreWebView *, NSString *, NSDictionary<NSString *, id> *))handler
    NS_SWIFT_NAME(setDisplayCaptureHandler(_:));
+ (void)setDisplayMediaPicker:(BOOL)enabled;
+ (void)setOpenWindowGuard:(nullable SolaraPageOpenGuardFactory)guardFactory;
+ (void)setPinnedLinkHandler:(void (^)(NSDictionary<NSString *, id> *event))handler owner:(NSString *)owner NS_SWIFT_NAME(setPinnedLinkHandler(_:owner:));
+ (void)clearPinnedLinkHandler:(NSString *)owner NS_SWIFT_NAME(clearPinnedLinkHandler(_:));
+ (void)setPinnedLinkSources:(NSArray<NSString *> *)keys NS_SWIFT_NAME(setPinnedLinkSources(_:));
+ (BOOL)resolvePinnedLink:(NSString *)requestId intercept:(BOOL)intercept NS_SWIFT_NAME(resolvePinnedLink(_:intercept:));
+ (void)setPeekModifier:(NSString *)modifier;
+ (void)setPageLoadHook:(nullable void (^)(NSDictionary<NSString *, id> *page))hook NS_SWIFT_NAME(setPageLoadHook(_:));
+ (void)setSplitLinkModifier:(NSString *)modifier;
+ (void)setSelectionPopoverEnabled:(BOOL)enabled NS_SWIFT_NAME(setSelectionPopoverEnabled(_:));
+ (BOOL)devPostPeekMouseUp:(NSString *)keys over:(NSString *)transferKey;
#if DEBUG
+ (BOOL)devCredentialRouteLeak NS_SWIFT_NAME(devCredentialRouteLeak());
+ (BOOL)devCredentialRouteRekey NS_SWIFT_NAME(devCredentialRouteRekey());
#endif
+ (BOOL)yieldPictureInPicture:(BOOL)commit NS_SWIFT_NAME(yieldPictureInPicture(_:));
+ (void)setAutoPictureInPictureEnabled:(BOOL)enabled NS_SWIFT_NAME(setAutoPictureInPictureEnabled(_:));
+ (void)setVideoUpscalingEnabled:(BOOL)enabled NS_SWIFT_NAME(setVideoUpscalingEnabled(_:));
+ (void)setVideoUpscalingTestConditions:(NSDictionary<NSString *, NSNumber *> *)conditions
    NS_SWIFT_NAME(setVideoUpscalingTestConditions(_:));
+ (NSDictionary<NSString *, id> *)videoUpscalingState;
+ (NSArray<NSDictionary<NSString *, id> *> *)devEventsForBrowser:(int)browserId NS_SWIFT_NAME(devEvents(browserId:));
+ (NSInteger)devWindowNumberForBrowser:(int)browserId NS_SWIFT_NAME(devWindowNumber(browserId:));
+ (NSDictionary<NSString *, id> *)devCloseBrowserKeepingWindowOfBrowser:(int)browserId NS_SWIFT_NAME(devCloseBrowserKeepingWindow(browserId:));
+ (NSInteger)devLiveExtensionViews:(NSString *)host NS_SWIFT_NAME(devLiveExtensionViews(_:));
+ (NSArray<NSDictionary<NSString *, id> *> *)devPictureInPicture NS_SWIFT_NAME(devPictureInPicture());
+ (NSString *)devPictureInPictureAction:(NSString *)action NS_SWIFT_NAME(devPictureInPictureAction(_:));
#if DEBUG
+ (NSDictionary<NSString *, id> *)devPageMute:(NSString *)tabId clear:(BOOL)clear NS_SWIFT_NAME(devPageMute(_:clear:));
+ (NSInteger)devLiveClosedPageViews NS_SWIFT_NAME(devLiveClosedPageViews());
+ (NSDictionary<NSString *, id> *)devRevealProbe:(NSString *)action tabId:(NSString *)tabId value:(NSString *)value
    NS_SWIFT_NAME(devRevealProbe(_:tabId:value:));
#endif
+ (BOOL)devFocusPageOfBrowser:(int)browserId NS_SWIFT_NAME(devFocusPage(browserId:));
+ (NSInteger)devKeepTabsOnClose:(NSInteger)count NS_SWIFT_NAME(devKeepTabsOnClose(_:));
+ (NSInteger)devFailKeptMoves:(NSInteger)count NS_SWIFT_NAME(devFailKeptMoves(_:));
+ (NSInteger)devKeptOnCloseForBrowser:(int)browserId NS_SWIFT_NAME(devKeptOnClose(browserId:));
+ (NSInteger)devKeepBrowsersOnClose:(NSArray<NSNumber *> *)keep failing:(NSArray<NSNumber *> *)failing NS_SWIFT_NAME(devKeepBrowsersOnClose(_:failing:));

- (void)loadURL:(NSString *)url;
- (void)loadURL:(NSString *)url userInitiated:(BOOL)userInitiated NS_SWIFT_NAME(loadURL(_:userInitiated:));
- (void)loadURL:(NSString *)url userInitiated:(BOOL)userInitiated freshNavigationAfterTransfer:(BOOL)freshNavigationAfterTransfer NS_SWIFT_NAME(loadURL(_:userInitiated:freshNavigationAfterTransfer:));
- (void)goBack;
- (void)goForward;
- (void)goToHistoryOffset:(NSInteger)offset;
- (void)reload;
- (void)reloadIgnoringCache;
- (void)stopLoading;
- (void)focusPage;
- (void)activateInChrome;
- (void)setMuted:(BOOL)muted;
- (void)setZoomFactor:(double)factor;
- (void)zoomStep:(NSInteger)direction NS_SWIFT_NAME(zoomStep(_:));
- (void)find:(NSString *)text forward:(BOOL)forward findNext:(BOOL)findNext;
- (void)stopFinding:(BOOL)clearSelection;
- (void)print;
- (void)showDevTools;
- (void)showDevToolsPanel:(nullable NSString *)panel NS_SWIFT_NAME(showDevTools(panel:));
- (void)runPageCommand:(NSString *)name NS_SWIFT_NAME(runPageCommand(_:));
- (void)executeJavaScript:(NSString *)code;
- (void)evaluate:(NSString *)code completion:(void (^)(NSString *_Nullable json))completion;
- (void)capturePicture:(double)scale completion:(void (^)(NSDictionary<NSString *, id> *_Nullable picture))completion;
- (void)navigationEntries:(void (^)(NSArray<NSDictionary<NSString *, id> *> *entries))completion;
- (void)downloadFavicon:(NSString *)url name:(nullable NSString *)name
             completion:(void (^)(NSDictionary<NSString *, id> *_Nullable result))completion
    NS_SWIFT_NAME(downloadFavicon(_:name:completion:));
- (void)downloadImage:(NSString *)url
            maxPixels:(NSInteger)maxPixels
           completion:(void (^)(NSDictionary<NSString *, id> *_Nullable result))completion
    NS_SWIFT_NAME(downloadImage(_:maxPixels:completion:));

- (void)mediaCommand:(NSString *)action seconds:(double)seconds NS_SWIFT_NAME(mediaCommand(_:seconds:));
+ (NSInteger)recordNativePictureInPicturePressInWindow:(NSWindow *)window NS_SWIFT_NAME(recordNativePictureInPicturePress(in:));
- (BOOL)takeControlPressAt:(double)clickMs control:(NSInteger)target NS_SWIFT_NAME(takeControlPress(clickAt:control:));
- (void)requestPictureInPictureForClickAt:(double)clickMs
                                  control:(NSInteger)target
                               completion:(void (^)(BOOL ok))completion NS_SWIFT_NAME(requestPictureInPicture(clickAt:control:_:));
- (void)exitPictureInPicture;
- (void)enterPictureInPicture:(void (^)(BOOL opened))completion NS_SWIFT_NAME(enterPictureInPicture(completion:));
+ (void)minimizePictureInPicture;
+ (nullable NSString *)agentDocumentForTab:(NSString *)key profile:(NSString *)profile sessionId:(NSInteger)sessionId
    NS_SWIFT_NAME(agentDocument(tab:profile:sessionId:));
+ (void)runAgentTool:(NSString *)command window:(NSString *)window profileId:(NSString *)profileId
            createdAt:(double)createdAt tab:(NSString *)key profile:(NSString *)profile
            sessionId:(NSInteger)sessionId document:(NSString *)document lease:(NSString *)lease
                level:(NSString *)level remainingMillis:(NSInteger)remainingMillis
            arguments:(NSDictionary<NSString *, id> *)arguments
              current:(BOOL (^)(NSString *, NSString *, double, NSString *))current
           completion:(void (^)(NSString *))completion
    NS_SWIFT_NAME(runAgentTool(_:window:profileId:createdAt:tab:profile:sessionId:document:lease:level:remainingMillis:arguments:current:completion:));
+ (void)cancelAgentTool:(NSString *)lease NS_SWIFT_NAME(cancelAgentTool(_:));
+ (nullable SolaraCoreWebView *)liveViewForTransferKey:(NSString *)transferKey NS_SWIFT_NAME(liveView(transferKey:));

- (void)securityInfo:(void (^)(NSDictionary<NSString *, id> *info))completion NS_SWIFT_NAME(securityInfo(_:));
- (void)pageCookies:(NSArray<NSString *> *)urls
         completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> *_Nullable cookies))completion
    NS_SWIFT_NAME(pageCookies(_:completion:));
- (void)openBlockedPopup:(NSString *)popupId always:(BOOL)always NS_SWIFT_NAME(openBlockedPopup(_:always:));
- (void)clearSiteData:(void (^)(NSDictionary<NSString *, id> *result))completion NS_SWIFT_NAME(clearSiteData(_:));

- (NSString *)answerPasswordOffer:(NSString *)receipt
                      presentation:(NSString *)presentation
                            action:(NSString *)action
                          username:(nullable NSString *)username
                          password:(nullable NSString *)password
    NS_SWIFT_NAME(answerPasswordOffer(_:presentation:action:username:password:));
+ (void)retireCredentialOffersForTab:(nullable NSString *)transferKey;
+ (void)reofferCredentialsForTab:(NSString *)transferKey;
+ (void)reofferAllCredentialOffers;
+ (BOOL)rotateCredentialOffer:(NSString *)receipt presentation:(NSString *)presentation forTab:(NSString *)transferKey;
- (NSString *)answerAutofillOffer:(NSString *)receipt
                      presentation:(NSString *)presentation
                            action:(NSString *)action NS_SWIFT_NAME(answerAutofillOffer(_:presentation:action:));
- (nullable NSString *)executeExtensionAction:(NSString *)extensionId NS_SWIFT_NAME(executeExtensionAction(_:));

- (void)resolveDisplayMedia:(NSString *)requestId sourceId:(nullable NSString *)sourceId audio:(BOOL)audio
    NS_SWIFT_NAME(resolveDisplayMedia(_:sourceId:audio:));
@property (nonatomic, readonly, nullable) NSString *mediaCaptureSourceId;


- (void)resolveUnresponsive:(BOOL)terminate NS_SWIFT_NAME(resolveUnresponsive(terminate:));
- (NSString *)discard:(BOOL)unload NS_SWIFT_NAME(discard(unload:));
- (nullable NSArray<NSString *> *)reasonsNotToSleep;
- (NSString *)sleepIfEligible;
- (NSString *)sleepIfEligibleWaivingPinned;
- (void)closeBrowser;
- (void)parentWindowDidChange;

@end

NS_ASSUME_NONNULL_END

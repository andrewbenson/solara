#import "SolaraCoreEngineBridge.h"
#import "SolaraCoreCredentials.h"
#import "SolaraCoreWebViewInternal.h"

#import <dlfcn.h>
#include "../../../engine/chromium/src/chrome/browser/solara/public/ac_engine.h"
#import <os/lock.h>

#include <deque>
#include <map>
#include <string>

namespace {

struct TabAssignment {
  NSString *profile;
  NSString *window;
  NSInteger revision;
};

struct Presentation {
  std::string tab;
  NSString *latest;
  bool dead = false;
  bool claimed = false;
};

os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
bool gOpen = true;
uint64_t gEpoch = 1;
std::map<std::string, NSInteger> gRemoved;
std::deque<std::string> gRemovedOrder;
constexpr size_t kRemovedLimit = 1024;
uint64_t gSerial = 0;
std::map<std::string, TabAssignment> gTabs;
std::map<std::string, Presentation> gPresentations;
std::deque<std::string> gOrder;
constexpr size_t kPresentationLimit = 512;
#if DEBUG
bool gDevRevokeBeforeApply = false;
#endif

template <typename T>
T EngineSymbol(const char *name) {
  return reinterpret_cast<T>(dlsym(RTLD_DEFAULT, name));
}

std::string Key(NSString *value) { return value.length ? std::string(value.UTF8String) : std::string(); }

BOOL Same(NSString *a, NSString *b) { return a == b || [a isEqualToString:b]; }

void KillTab(const std::string &tab) {
  for (auto &[receipt, presentation] : gPresentations)
    if (presentation.tab == tab) presentation.dead = true;
}

void Rehost(const std::string &tab) {
  for (auto &[receipt, presentation] : gPresentations)
    if (presentation.tab == tab) presentation.latest = nil;
}

void KillAll() {
  for (auto &[receipt, presentation] : gPresentations) presentation.dead = true;
}

void Remember(const std::string &receipt, const std::string &tab) {
  gPresentations[receipt] = Presentation{tab, nil, false, false};
  gOrder.push_back(receipt);
  while (gOrder.size() > kPresentationLimit) {
    gPresentations.erase(gOrder.front());
    gOrder.pop_front();
  }
}

void Later(dispatch_block_t block) { dispatch_async(dispatch_get_main_queue(), block); }

}

BOOL SolaraCredentialReceiptsAvailable(void) {
  static BOOL available = EngineSymbol<ac_engine_abi_version_t>("ac_engine_abi_version") &&
                          EngineSymbol<ac_engine_abi_version_t>("ac_engine_abi_version")() == AC_ENGINE_ABI_VERSION &&
                          EngineSymbol<void *>("ac_password_offer_v1") && EngineSymbol<void *>("ac_password_claim_v1") &&
                          EngineSymbol<void *>("ac_password_apply_v1") && EngineSymbol<void *>("ac_credentials_revoke_v1") &&
                          EngineSymbol<void *>("ac_credentials_admission_v1") && EngineSymbol<void *>("ac_autofill_offer_v1") &&
                          EngineSymbol<void *>("ac_autofill_claim_v1") && EngineSymbol<void *>("ac_autofill_apply_v1");
  return available;
}

NSString *SolaraCredentialPresent(NSString *tab, NSString *receipt) {
  if (!SolaraCredentialReceiptsAvailable() || !receipt.length) return nil;
  const std::string tabKey = Key(tab), receiptKey = Key(receipt);
  os_unfair_lock_lock(&gLock);
  NSString *presentation = nil;
  if (gOpen) {
    auto found = gPresentations.find(receiptKey);
    if (found == gPresentations.end()) {
      Remember(receiptKey, tabKey);
      found = gPresentations.find(receiptKey);
    }
    if (!found->second.dead && !found->second.claimed && found->second.tab == tabKey) {
      presentation = [NSString stringWithFormat:@"%llu", ++gSerial];
      found->second.latest = presentation;
    }
  }
  os_unfair_lock_unlock(&gLock);
  return presentation;
}

NSString *SolaraCredentialCurrent(NSString *tab, NSString *receipt) {
  if (!SolaraCredentialReceiptsAvailable() || !receipt.length) return nil;
  const std::string tabKey = Key(tab), receiptKey = Key(receipt);
  os_unfair_lock_lock(&gLock);
  auto found = gPresentations.find(receiptKey);
  NSString *presentation = gOpen && found != gPresentations.end() && !found->second.dead && !found->second.claimed &&
                                   found->second.tab == tabKey
                               ? found->second.latest
                               : nil;
  os_unfair_lock_unlock(&gLock);
  return presentation;
}

void SolaraCredentialWithdrawIfLatest(NSString *tab, NSString *receipt, NSString *presentation) {
  const std::string tabKey = Key(tab), receiptKey = Key(receipt);
  os_unfair_lock_lock(&gLock);
  auto found = gPresentations.find(receiptKey);
  if (found != gPresentations.end() && found->second.tab == tabKey && [found->second.latest isEqualToString:presentation])
    found->second.latest = nil;
  os_unfair_lock_unlock(&gLock);
}

void SolaraCredentialWithdraw(NSString *tab, NSString *receipt) {
  const std::string tabKey = Key(tab), receiptKey = Key(receipt);
  os_unfair_lock_lock(&gLock);
  auto found = gPresentations.find(receiptKey);
  if (found != gPresentations.end() && found->second.tab == tabKey) found->second.latest = nil;
  os_unfair_lock_unlock(&gLock);
}

static NSString *ClaimUnderGate(NSString *tab, NSString *receipt, NSString *presentation, NSString **outcome,
                                NSString * (^claim)(NSString **result)) {
  const std::string tabKey = Key(tab), receiptKey = Key(receipt);
  NSString *token = nil;
  os_unfair_lock_lock(&gLock);
  auto found = gPresentations.find(receiptKey);
  if (!gOpen || (found != gPresentations.end() && (found->second.dead || found->second.claimed))) {
    *outcome = @"retired";
  } else if (found != gPresentations.end() && found->second.tab == tabKey && Same(found->second.latest, presentation)) {
    NSString *result = nil;
    token = claim(&result);
    *outcome = result ?: @"rejected";
    if (token) found->second.claimed = true;
    else if ([result isEqualToString:@"retired"]) found->second.dead = true;
  }
  os_unfair_lock_unlock(&gLock);
  return token;
}

NSString *SolaraCredentialClaim(NSString *tab, NSString *receipt, NSString *presentation, SolaraCoreTab *source,
                                SolaraCoreTab *route, NSString *action, NSString **outcome) {
  *outcome = @"rejected";
  auto claim = EngineSymbol<decltype(&ac_password_claim_v1)>("ac_password_claim_v1");
  if (!claim || !receipt.length || !presentation.length || !source) return nil;
  return ClaimUnderGate(tab, receipt, presentation, outcome, ^NSString *(NSString **result) {
    return claim(source, route, receipt, action, result);
  });
}

NSString *SolaraCredentialClaimAutofill(NSString *tab, NSString *receipt, NSString *presentation, SolaraCoreTab *source,
                                        NSString *action, NSString **outcome) {
  *outcome = @"rejected";
  auto claim = EngineSymbol<decltype(&ac_autofill_claim_v1)>("ac_autofill_claim_v1");
  if (!claim || !receipt.length || !presentation.length || !source) return nil;
  return ClaimUnderGate(tab, receipt, presentation, outcome, ^NSString *(NSString **result) {
    return claim(source, receipt, action, result);
  });
}

static bool AdmittedToApply(NSString *tab, NSString *receipt) {
  NSCAssert(NSThread.isMainThread, @"credential apply off main");
  os_unfair_lock_lock(&gLock);
#if DEBUG
  if (gDevRevokeBeforeApply) {
    gDevRevokeBeforeApply = false;
    KillTab(Key(tab));
  }
#endif
  auto found = gPresentations.find(Key(receipt));
  const bool admitted = gOpen && found != gPresentations.end() && found->second.claimed && !found->second.dead;
  os_unfair_lock_unlock(&gLock);
  return admitted;
}

NSString *SolaraCredentialApply(NSString *tab, NSString *receipt, NSString *claim, NSString *username, NSString *password) {
  auto apply = EngineSymbol<decltype(&ac_password_apply_v1)>("ac_password_apply_v1");
  if (!apply || !claim.length) return @"rejected";
  return AdmittedToApply(tab, receipt) ? apply(claim, username, password) : @"retired";
}

NSString *SolaraCredentialApplyAutofill(NSString *tab, NSString *receipt, NSString *claim, SolaraCoreTab *source) {
  auto apply = EngineSymbol<decltype(&ac_autofill_apply_v1)>("ac_autofill_apply_v1");
  if (!apply || !claim.length) return @"rejected";
  if (AdmittedToApply(tab, receipt)) return apply(claim);
  SolaraCredentialRevokeSource(source);
  return @"retired";
}

NSDictionary<NSString *, id> *SolaraCredentialAutofillOffer(SolaraCoreTab *tab) {
  auto offer = EngineSymbol<decltype(&ac_autofill_offer_v1)>("ac_autofill_offer_v1");
  return offer && tab && !tab.closed ? offer(tab) : nil;
}

BOOL SolaraCredentialIsAutofillReceipt(NSString *receipt) {
  return [receipt hasPrefix:@"a"];
}

NSDictionary<NSString *, id> *SolaraCredentialOffer(SolaraCoreTab *tab) {
  auto offer = EngineSymbol<decltype(&ac_password_offer_v1)>("ac_password_offer_v1");
  return offer && tab && !tab.closed ? offer(tab) : nil;
}

void SolaraCredentialRevokeSource(SolaraCoreTab *tab) {
  auto revoke = EngineSymbol<decltype(&ac_credentials_revoke_v1)>("ac_credentials_revoke_v1");
  if (revoke && tab && !tab.closed) revoke(tab);
}

@implementation SolaraCoreCredentialGate

+ (void)noteTab:(NSString *)tabId profile:(NSString *)profileId window:(NSString *)windowId revision:(NSInteger)revision {
  if (!tabId.length) return;
  if (!NSThread.isMainThread) {
    os_unfair_lock_lock(&gLock);
    const uint64_t epoch = gEpoch;
    os_unfair_lock_unlock(&gLock);
    NSString *tab = [tabId copy], *profile = [profileId copy], *window = [windowId copy];
    return Later(^{ [self noteTab:tab profile:profile window:window revision:revision epoch:epoch]; });
  }
  os_unfair_lock_lock(&gLock);
  const uint64_t epoch = gEpoch;
  os_unfair_lock_unlock(&gLock);
  [self noteTab:tabId profile:profileId window:windowId revision:revision epoch:epoch];
}

+ (void)noteTab:(NSString *)tabId profile:(NSString *)profileId window:(NSString *)windowId revision:(NSInteger)revision epoch:(uint64_t)epoch {
  const std::string tabKey = Key(tabId);
  BOOL revoke = NO, rehost = NO;
  os_unfair_lock_lock(&gLock);
  auto found = gTabs.find(tabKey);
  auto removed = gRemoved.find(tabKey);
  if (epoch != gEpoch || (found != gTabs.end() && revision < found->second.revision) ||
      (removed != gRemoved.end() && revision <= removed->second)) {
    os_unfair_lock_unlock(&gLock);
    return;
  }
  if (!profileId) {
    if (found != gTabs.end()) {
      KillTab(tabKey);
      gTabs.erase(found);
      revoke = YES;
    }
    if (removed == gRemoved.end()) {
      gRemovedOrder.push_back(tabKey);
      while (gRemovedOrder.size() > kRemovedLimit) {
        gRemoved.erase(gRemovedOrder.front());
        gRemovedOrder.pop_front();
      }
    }
    gRemoved[tabKey] = revision;
  } else if (found == gTabs.end()) {
    gTabs[tabKey] = TabAssignment{profileId, windowId, revision};
  } else {
    found->second.revision = revision;
    if (!Same(found->second.profile, profileId)) {
      found->second.profile = profileId;
      KillTab(tabKey);
      revoke = YES;
    }
    if (!Same(found->second.window, windowId)) {
      found->second.window = windowId;
      Rehost(tabKey);
      rehost = YES;
    }
  }
  os_unfair_lock_unlock(&gLock);
  if (!revoke && !rehost) return;
  NSString *key = [tabId copy];
  Later(^{
    if (revoke) [SolaraCoreWebView retireCredentialOffersForTab:key];
    else [SolaraCoreWebView reofferCredentialsForTab:key];
  });
}

+ (BOOL)rotateTab:(NSString *)tabId receipt:(NSString *)receipt presentation:(NSString *)presentation {
  NSAssert(NSThread.isMainThread, @"credential rotation off main");
  return [SolaraCoreWebView rotateCredentialOffer:receipt presentation:presentation forTab:tabId];
}

+ (void)reofferTab:(NSString *)tabId {
  NSAssert(NSThread.isMainThread, @"credential reoffer off main");
  [SolaraCoreWebView reofferCredentialsForTab:tabId];
}

+ (void)rotateAll {
  NSAssert(NSThread.isMainThread, @"credential rotation off main");
  [SolaraCoreWebView reofferAllCredentialOffers];
}

+ (void)revokeAll {
  if (!NSThread.isMainThread) return Later(^{ [self revokeAll]; });
  os_unfair_lock_lock(&gLock);
  KillAll();
  gTabs.clear();
  gRemoved.clear();
  gRemovedOrder.clear();
  ++gEpoch;
  os_unfair_lock_unlock(&gLock);
  Later(^{ [SolaraCoreWebView retireCredentialOffersForTab:nil]; });
}

+ (void)setAdmissionOpen:(BOOL)open {
  NSAssert(NSThread.isMainThread, @"credential admission off main");
  os_unfair_lock_lock(&gLock);
  gOpen = open;
  if (!open) KillAll();
  os_unfair_lock_unlock(&gLock);
  auto admission = EngineSymbol<decltype(&ac_credentials_admission_v1)>("ac_credentials_admission_v1");
  if (admission) admission(open);
  if (!open) Later(^{ [SolaraCoreWebView retireCredentialOffersForTab:nil]; });
}

#if DEBUG
+ (void)devNoteRace:(NSString *)tabId
              stale:(NSString *)staleProfile
            current:(NSString *)currentProfile
             window:(NSString *)windowId
         completion:(void (^)(NSString *_Nullable recorded))completion {
  NSAssert(NSThread.isMainThread, @"the race fixture starts on main");
  dispatch_semaphore_t queued = dispatch_semaphore_create(0);
  [NSThread detachNewThreadWithBlock:^{
    [self noteTab:tabId profile:staleProfile window:windowId revision:1];
    dispatch_semaphore_signal(queued);
  }];
  dispatch_semaphore_wait(queued, DISPATCH_TIME_FOREVER);
  [self noteTab:tabId profile:currentProfile window:windowId revision:2];
  Later(^{
    os_unfair_lock_lock(&gLock);
    auto found = gTabs.find(Key(tabId));
    NSString *recorded = found == gTabs.end() ? nil : found->second.profile;
    gTabs.erase(Key(tabId));
    os_unfair_lock_unlock(&gLock);
    completion(recorded);
  });
}

+ (BOOL)devPrunesRemovedTab {
  NSAssert(NSThread.isMainThread, @"the removal fixture runs on main");
  NSString *tab = @"solara-removal-fixture";
  [self noteTab:tab profile:@"p" window:@"w" revision:1];
  [self noteTab:tab profile:nil window:nil revision:2];
  [self noteTab:tab profile:@"p" window:@"w" revision:1];
  os_unfair_lock_lock(&gLock);
  const BOOL pruned = gTabs.find(Key(tab)) == gTabs.end();
  gTabs.erase(Key(tab));
  os_unfair_lock_unlock(&gLock);
  return pruned;
}

+ (void)setDevRevokeBeforeApply:(BOOL)on {
  os_unfair_lock_lock(&gLock);
  gDevRevokeBeforeApply = on;
  os_unfair_lock_unlock(&gLock);
}
#endif

@end

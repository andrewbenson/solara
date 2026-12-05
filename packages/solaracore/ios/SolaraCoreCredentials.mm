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
};

struct Presentation {
  std::string tab;
  NSString *latest;
  bool dead = false;
  bool claimed = false;
};

os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
bool gOpen = true;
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
                          EngineSymbol<void *>("ac_credentials_admission_v1");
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

NSString *SolaraCredentialClaim(NSString *tab, NSString *receipt, NSString *presentation, SolaraCoreTab *source,
                                SolaraCoreTab *route, NSString *action, NSString **outcome) {
  *outcome = @"rejected";
  auto claim = EngineSymbol<decltype(&ac_password_claim_v1)>("ac_password_claim_v1");
  if (!claim || !receipt.length || !presentation.length || !source) return nil;
  const std::string tabKey = Key(tab), receiptKey = Key(receipt);
  NSString *token = nil;
  os_unfair_lock_lock(&gLock);
  auto found = gPresentations.find(receiptKey);
  if (!gOpen || (found != gPresentations.end() && (found->second.dead || found->second.claimed))) {
    *outcome = @"retired";
  } else if (found != gPresentations.end() && found->second.tab == tabKey && Same(found->second.latest, presentation)) {
    NSString *result = nil;
    token = claim(source, route, receipt, action, &result);
    *outcome = result ?: @"rejected";
    if (token) found->second.claimed = true;
    else if ([result isEqualToString:@"retired"]) found->second.dead = true;
  }
  os_unfair_lock_unlock(&gLock);
  return token;
}

NSString *SolaraCredentialApply(NSString *tab, NSString *receipt, NSString *claim, NSString *username, NSString *password) {
  NSCAssert(NSThread.isMainThread, @"credential apply off main");
  auto apply = EngineSymbol<decltype(&ac_password_apply_v1)>("ac_password_apply_v1");
  if (!apply || !claim.length) return @"rejected";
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
  return admitted ? apply(claim, username, password) : @"retired";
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

+ (void)noteTab:(NSString *)tabId profile:(NSString *)profileId window:(NSString *)windowId {
  if (!tabId.length) return;
  if (!NSThread.isMainThread) {
    NSString *tab = [tabId copy], *profile = [profileId copy], *window = [windowId copy];
    return Later(^{ [self noteTab:tab profile:profile window:window]; });
  }
  const std::string tabKey = Key(tabId);
  BOOL revoke = NO, rehost = NO;
  os_unfair_lock_lock(&gLock);
  auto found = gTabs.find(tabKey);
  if (found == gTabs.end()) {
    gTabs[tabKey] = TabAssignment{profileId, windowId};
  } else {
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
  if (!profileId) gTabs.erase(tabKey);
  os_unfair_lock_unlock(&gLock);
  if (!revoke && !rehost) return;
  NSString *key = [tabId copy];
  Later(^{
    if (revoke) [SolaraCoreWebView retireCredentialOffersForTab:key];
    else [SolaraCoreWebView reofferCredentialsForTab:key];
  });
}

+ (void)revokeAll {
  if (!NSThread.isMainThread) return Later(^{ [self revokeAll]; });
  os_unfair_lock_lock(&gLock);
  KillAll();
  gTabs.clear();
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
+ (void)setDevRevokeBeforeApply:(BOOL)on {
  os_unfair_lock_lock(&gLock);
  gDevRevokeBeforeApply = on;
  os_unfair_lock_unlock(&gLock);
}
#endif

@end

#import "SolaraCoreInternal.h"

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

BOOL SolaraCredentialReceiptsAvailable(void);
NSString *_Nullable SolaraCredentialPresent(NSString *tab, NSString *receipt);
NSString *_Nullable SolaraCredentialClaim(NSString *tab, NSString *receipt, NSString *presentation, SolaraCoreTab *source,
                                          SolaraCoreTab *_Nullable route, NSString *action, NSString *_Nonnull *_Nonnull outcome);
NSString *SolaraCredentialApply(NSString *tab, NSString *receipt, NSString *claim, NSString *_Nullable username,
                                NSString *_Nullable password);
NSDictionary<NSString *, id> *_Nullable SolaraCredentialOffer(SolaraCoreTab *tab);
NSString *_Nullable SolaraCredentialClaimAutofill(NSString *tab, NSString *receipt, NSString *presentation, SolaraCoreTab *source,
                                                  NSString *action, NSString *_Nonnull *_Nonnull outcome);
NSString *SolaraCredentialApplyAutofill(NSString *tab, NSString *receipt, NSString *claim, SolaraCoreTab *source);
NSDictionary<NSString *, id> *_Nullable SolaraCredentialAutofillOffer(SolaraCoreTab *tab);
BOOL SolaraCredentialIsAutofillReceipt(NSString *receipt);
void SolaraCredentialRevokeSource(SolaraCoreTab *tab);
void SolaraCredentialWithdraw(NSString *tab, NSString *receipt);
void SolaraCredentialWithdrawIfLatest(NSString *tab, NSString *receipt, NSString *presentation);
NSString *_Nullable SolaraCredentialCurrent(NSString *tab, NSString *receipt);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END

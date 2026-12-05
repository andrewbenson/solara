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
void SolaraCredentialRevokeSource(SolaraCoreTab *tab);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END

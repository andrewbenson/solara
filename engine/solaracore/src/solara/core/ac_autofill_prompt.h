#ifndef SOLARA_CORE_AC_AUTOFILL_PROMPT_H_
#define SOLARA_CORE_AC_AUTOFILL_PROMPT_H_

#import <Foundation/Foundation.h>

#include <memory>
#include <string>

namespace autofill {
class AutofillBubbleBase;
class SaveAddressBubbleController;
class SaveCardBubbleController;
class UpdateAddressBubbleController;
}

namespace content {
class WebContents;
}

namespace solaracore {

autofill::AutofillBubbleBase* ShowSaveAddressPrompt(
    content::WebContents* contents,
    std::unique_ptr<autofill::SaveAddressBubbleController> controller);
autofill::AutofillBubbleBase* ShowUpdateAddressPrompt(
    content::WebContents* contents,
    std::unique_ptr<autofill::UpdateAddressBubbleController> controller);
autofill::AutofillBubbleBase* ShowSaveCardPrompt(
    content::WebContents* contents,
    autofill::SaveCardBubbleController* controller);
autofill::AutofillBubbleBase* SkipIbanBubble(content::WebContents* contents);
autofill::AutofillBubbleBase* SkipOfferNotification(content::WebContents* contents);
autofill::AutofillBubbleBase* SkipAddressSignInPromo(content::WebContents* contents);

NSDictionary<NSString*, id>* LiveAutofillOffer(content::WebContents* contents);

std::string ClaimAutofillOperation(content::WebContents* source,
                                   const std::string& receipt,
                                   const std::string& action,
                                   std::string* outcome);
NSString* ApplyAutofillOperation(const std::string& claim);

void RevokeAutofillOperations(content::WebContents* contents);
void SetAutofillAdmission(bool open);

}

#endif

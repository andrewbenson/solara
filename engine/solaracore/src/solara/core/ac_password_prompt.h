#ifndef SOLARA_CORE_AC_PASSWORD_PROMPT_H_
#define SOLARA_CORE_AC_PASSWORD_PROMPT_H_

#import <Foundation/Foundation.h>

#include <string>

namespace content {
class WebContents;
}

namespace solaracore {

NSDictionary<NSString*, id>* PasswordPrompt(content::WebContents* contents);
NSDictionary<NSString*, id>* LivePasswordOffer(content::WebContents* contents);

void PasswordPromptShown(content::WebContents* contents);
void PasswordConfirmationShown(content::WebContents* contents);

void PasswordOperationInstalled(content::WebContents* contents);

std::string ClaimPasswordOperation(content::WebContents* source,
                                   content::WebContents* route,
                                   const std::string& receipt,
                                   const std::string& action,
                                   std::string* outcome);
std::string ApplyPasswordOperation(const std::string& claim,
                                   NSString* username,
                                   NSString* password);

void RevokePasswordOperations(content::WebContents* contents);
void SetCredentialAdmission(bool open);

}

#endif

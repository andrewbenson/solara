#include "solara/core/ac_autofill_prompt.h"

#include <map>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "base/functional/bind.h"
#include "base/memory/raw_ptr.h"
#include "base/memory/weak_ptr.h"
#include "base/no_destructor.h"
#include "base/rand_util.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/string_split.h"
#include "base/strings/sys_string_conversions.h"
#include "base/supports_user_data.h"
#include "base/task/sequenced_task_runner.h"
#include "base/time/time.h"
#include "chrome/browser/browser_process.h"
#include "chrome/browser/ui/autofill/address_bubbles_controller.h"
#include "chrome/browser/ui/autofill/autofill_bubble_base.h"
#include "chrome/browser/ui/autofill/payments/iban_bubble_controller_impl.h"
#include "chrome/browser/ui/autofill/payments/offer_notification_bubble_controller_impl.h"
#include "chrome/browser/ui/autofill/payments/save_card_bubble_controller.h"
#include "chrome/browser/ui/autofill/payments/save_card_bubble_controller_impl.h"
#include "chrome/browser/ui/autofill/payments/save_card_ui.h"
#include "chrome/browser/ui/autofill/save_address_bubble_controller.h"
#include "chrome/browser/ui/autofill/update_address_bubble_controller.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "components/autofill/core/browser/data_model/addresses/autofill_profile.h"
#include "components/autofill/core/browser/data_model/addresses/autofill_profile_comparator.h"
#include "components/autofill/core/browser/data_model/payments/credit_card.h"
#include "components/autofill/core/browser/foundations/autofill_client.h"
#include "components/autofill/core/browser/payments/payments_autofill_client.h"
#include "components/autofill/core/browser/ui/addresses/autofill_address_util.h"
#include "components/autofill/core/browser/ui/payments/payments_ui_closed_reasons.h"
#include "components/strings/grit/components_strings.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "content/public/browser/weak_document_ptr.h"
#include "third_party/blink/public/common/tokens/tokens.h"
#import "solara/core/solaracore_internal.h"
#include "solara/core/ac_browser.h"
#include "ui/base/l10n/l10n_util.h"
#include "url/origin.h"

namespace solaracore {

namespace {

using autofill::AutofillClient;
using Decision = AutofillClient::AddressPromptUserDecision;

NSString* NS(const std::u16string& text) {
  return base::SysUTF16ToNSString(text);
}

NSArray<NSString*>* Lines(const std::u16string& text) {
  NSMutableArray<NSString*>* lines = [NSMutableArray array];
  for (NSString* line in [NS(text) componentsSeparatedByString:@"\n"]) {
    if (line.length) {
      [lines addObject:line];
    }
  }
  return lines;
}

int g_last_prompt_id = 0;
bool g_admission_open = true;

const std::string& AutofillNonce() {
  static const base::NoDestructor<std::string> nonce(
      "a" + base::NumberToString(base::RandUint64()));
  return *nonce;
}

class Prompt;

std::map<std::string, base::WeakPtr<Prompt>>& Registry() {
  static base::NoDestructor<std::map<std::string, base::WeakPtr<Prompt>>> registry;
  return *registry;
}

struct PromptSlot : public base::SupportsUserData::Data {
  base::WeakPtr<Prompt> prompt;
};
const char kSlotKey[] = "solaracore_autofill_prompt";

class Prompt : public autofill::AutofillBubbleBase, public content::WebContentsObserver {
 public:
  explicit Prompt(content::WebContents* contents)
      : content::WebContentsObserver(contents),
        contents_(contents->GetWeakPtr()),
        id_(++g_last_prompt_id),
        receipt_(AutofillNonce() + "." + base::NumberToString(id_)),
        document_(contents->GetPrimaryMainFrame()->GetWeakDocumentPtr()),
        origin_(contents->GetPrimaryMainFrame()->GetLastCommittedOrigin()) {
    contents->GetPrimaryMainFrame()->ForEachRenderFrameHost(
        [this](content::RenderFrameHost* frame) { source_frames_.insert(frame->GetFrameToken()); });
  }
  Prompt(const Prompt&) = delete;
  Prompt& operator=(const Prompt&) = delete;
  ~Prompt() override {
    auto found = Registry().find(receipt_);
    if (found != Registry().end() && !found->second) {
      Registry().erase(found);
    }
  }

  const std::string& receipt() const { return receipt_; }
  bool closed() const { return closed_; }
  content::WebContents* source() const { return contents_.get(); }
  base::WeakPtr<Prompt> GetWeakPtr() { return weak_factory_.GetWeakPtr(); }

  bool Live() const {
    if (closed_ || claim_ || !offered_ || !contents_) {
      return false;
    }
    content::RenderFrameHost* document = document_.AsRenderFrameHostIfValid();
    return document && document->IsActive() && document == contents_->GetPrimaryMainFrame();
  }

  virtual NSDictionary<NSString*, id>* Describe() const = 0;

  NSDictionary<NSString*, id>* Payload() const {
    NSMutableDictionary<NSString*, id>* payload = [Describe() mutableCopy];
    payload[@"receipt"] = base::SysUTF8ToNSString(receipt_);
    payload[@"origin"] = base::SysUTF8ToNSString(origin_.Serialize());
    return payload;
  }

  autofill::AutofillBubbleBase* Show() {
    if (!g_admission_open) {
      base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE, base::BindOnce(&Prompt::Retire, GetWeakPtr()));
      return this;
    }
    offered_ = true;
    Registry()[receipt_] = GetWeakPtr();
    auto slot = std::make_unique<PromptSlot>();
    slot->prompt = GetWeakPtr();
    contents_->SetUserData(kSlotKey, std::move(slot));
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(
                       [](base::WeakPtr<Prompt> prompt) {
                         if (prompt && prompt->Live()) {
                           prompt->Notify(prompt->Payload());
                         }
                       },
                       GetWeakPtr()));
    return this;
  }

  std::string Claim(const std::string& action) {
    claim_ = base::RandUint64() | 1;
    action_ = action;
    Detach();
    return receipt_ + "#" + action + "#" + base::NumberToString(claim_);
  }

  bool Claimed(const std::string& action, uint64_t claim) const {
    return !closed_ && claim_ && claim_ == claim && action_ == action;
  }

  NSString* Apply() {
    answering_ = true;
    NSString* outcome = @"dismissed";
    NSString* action = base::SysUTF8ToNSString(action_);
    if (action_ == "accept") {
      if (!StillCurrent()) {
        answering_ = false;
        Close(ClosedBy::kChrome, nil);
        return @"retired";
      }
      Accept();
      outcome = @"applied";
    } else if (action_ == "decline") {
      Decline();
      outcome = @"declined";
    }
    answering_ = false;
    Close(ClosedBy::kUser, action);
    return outcome;
  }

  void Retire() { Close(ClosedBy::kChrome, nil); }

  void Hide() override {
    if (answering_) {
      return;
    }
    Close(ClosedBy::kChrome, nil);
  }
  bool IsMouseHovered() const override { return false; }

  void DidFinishNavigation(content::NavigationHandle* navigation) override {
    if (closed_ || !navigation->IsInPrimaryMainFrame() || !navigation->HasCommitted() ||
        navigation->IsSameDocument()) {
      return;
    }
    if (OwnSubmission(navigation)) {
      edge_used_ = true;
      document_ = navigation->GetRenderFrameHost()->GetWeakDocumentPtr();
      return;
    }
    Retire();
  }

  void WebContentsDestroyed() override {
    contents_ = nullptr;
    Retire();
  }

 protected:
  enum class ClosedBy { kUser, kChrome };

  virtual void Accept() = 0;
  virtual void Decline() = 0;
  virtual void Closed(ClosedBy by, NSString* action) = 0;
  virtual bool StillCurrent() const { return true; }
  virtual bool ControllerShowsThis() const = 0;

 private:
  bool OwnSubmission(content::NavigationHandle* navigation) const {
    if (edge_used_ || claim_ || !navigation->IsFormSubmission() ||
        !navigation->IsRendererInitiated() || navigation->IsErrorPage() ||
        navigation->IsServedFromBackForwardCache() ||
        navigation->IsPrerenderedPageActivation()) {
      return false;
    }
    const std::optional<blink::LocalFrameToken>& initiator =
        navigation->GetInitiatorFrameToken();
    return initiator && source_frames_.contains(*initiator);
  }

  void Detach() {
    if (contents_) {
      auto* slot = static_cast<PromptSlot*>(contents_->GetUserData(kSlotKey));
      if (slot && slot->prompt.get() == this) {
        contents_->RemoveUserData(kSlotKey);
      }
    }
  }

  void Close(ClosedBy by, NSString* action) {
    if (closed_) {
      return;
    }
    closed_ = true;
    Observe(nullptr);
    Detach();
    Registry().erase(receipt_);
    if (offered_) {
      Notify(@{@"receipt" : base::SysUTF8ToNSString(receipt_), @"closed" : @YES});
    }
    Closed(by, action);
    base::SequencedTaskRunner::GetCurrentDefault()->DeleteSoon(FROM_HERE, this);
  }

  void Notify(NSDictionary<NSString*, id>* payload) const {
    if (!contents_) {
      return;
    }
    BrowserWindowInterface* browser =
        GlobalBrowserCollection::GetInstance()->FindBrowserWithTab(contents_.get());
    WindowHost* host = browser ? WindowHost::ForBrowser(browser) : nullptr;
    SolaraCoreWindow* owner = host ? host->owner() : nil;
    id<SolaraCoreWindowDelegate> delegate = owner.delegate;
    TabBridge* bridge = TabBridge::FromWebContents(contents_.get());
    if (!bridge || ![delegate respondsToSelector:@selector(window:autofillPrompt:forTab:)]) {
      return;
    }
    [delegate window:owner autofillPrompt:payload forTab:bridge->tab()];
  }

  base::WeakPtr<content::WebContents> contents_;
  const int id_;
  const std::string receipt_;
  content::WeakDocumentPtr document_;
  std::set<blink::LocalFrameToken> source_frames_;
  const url::Origin origin_;
  bool offered_ = false;
  bool closed_ = false;
  bool edge_used_ = false;
  bool answering_ = false;
  uint64_t claim_ = 0;
  std::string action_;
  base::WeakPtrFactory<Prompt> weak_factory_{this};
};

class SaveAddressPrompt : public Prompt {
 public:
  SaveAddressPrompt(content::WebContents* contents,
                    std::unique_ptr<autofill::SaveAddressBubbleController> controller)
      : Prompt(contents), controller_(std::move(controller)) {}

  NSDictionary<NSString*, id>* Describe() const override {
    NSMutableArray<NSString*>* lines = [Lines(controller_->GetAddressSummary()) mutableCopy];
    for (const std::u16string& extra :
         {controller_->GetProfileEmail(), controller_->GetProfilePhone()}) {
      if (!extra.empty()) {
        [lines addObject:NS(extra)];
      }
    }
    return @{
      @"kind" : @"saveAddress",
      @"title" : NS(controller_->GetWindowTitle()),
      @"message" : NS(controller_->GetBodyText()),
      @"accept" : NS(controller_->GetOkButtonLabel()),
      @"decline" : NS(controller_->GetNegativeButtonLabel()),
      @"footer" : NS(controller_->GetFooterMessage()),
      @"lines" : lines,
    };
  }

 protected:
  void Accept() override {
    controller_->OnUserDecision(Decision::kAccepted, controller_->GetAutofillProfile());
  }
  void Decline() override {
    controller_->OnUserDecision(controller_->GetCancelCallbackValue(), std::nullopt);
  }
  void Closed(ClosedBy, NSString*) override {
    if (ControllerShowsThis()) {
      controller_->OnBubbleClosed();
    }
  }
  bool ControllerShowsThis() const override {
    auto* current =
        source() ? autofill::AddressBubblesController::FromWebContents(source()) : nullptr;
    return current && current->GetBubbleView() == this;
  }

 private:
  std::unique_ptr<autofill::SaveAddressBubbleController> controller_;
};

class UpdateAddressPrompt : public Prompt {
 public:
  UpdateAddressPrompt(content::WebContents* contents,
                      std::unique_ptr<autofill::UpdateAddressBubbleController> controller)
      : Prompt(contents), controller_(std::move(controller)) {}

  NSDictionary<NSString*, id>* Describe() const override {
    const std::string& locale = g_browser_process->GetApplicationLocale();
    const std::vector<autofill::ProfileValueDifference> diff = autofill::GetProfileDifferenceForUi(
        controller_->GetProfileToSave(), controller_->GetOriginalProfile(), locale);
    bool adds_only = true;
    bool has_address = false;
    NSMutableArray<NSDictionary<NSString*, NSString*>*>* changes = [NSMutableArray array];
    for (const autofill::ProfileValueDifference& entry : diff) {
      adds_only = adds_only && entry.second_value.empty();
      has_address = has_address || entry.type == autofill::ADDRESS_HOME_ADDRESS;
      NSString* field = @"other";
      switch (autofill::GetAddressUIComponentIconTypeForFieldType(entry.type)) {
        case autofill::AddressUIComponentIconType::kName:
          field = @"name";
          break;
        case autofill::AddressUIComponentIconType::kAddress:
          field = @"address";
          break;
        case autofill::AddressUIComponentIconType::kEmail:
          field = @"email";
          break;
        case autofill::AddressUIComponentIconType::kPhone:
          field = @"phone";
          break;
        case autofill::AddressUIComponentIconType::kNoIcon:
          break;
      }
      [changes addObject:@{@"field" : field, @"to" : NS(entry.first_value), @"from" : NS(entry.second_value)}];
    }
    return @{
      @"kind" : @"updateAddress",
      @"title" : NS(controller_->GetWindowTitle(adds_only)),
      @"message" : NS(autofill::GetProfileDescription(controller_->GetOriginalProfile(), locale,
                                                      !has_address)),
      @"accept" : NS(controller_->GetPositiveButtonText(adds_only)),
      @"decline" : NS(controller_->GetNegativeButtonText(adds_only)),
      @"footer" : NS(controller_->GetFooterMessage()),
      @"lines" : @[],
      @"changes" : changes,
      @"newLabel" : adds_only ? @"" : NS(l10n_util::GetStringUTF16(IDS_AUTOFILL_UPDATE_ADDRESS_PROMPT_NEW_VALUES_SECTION_LABEL)),
      @"oldLabel" : adds_only ? @"" : NS(l10n_util::GetStringUTF16(IDS_AUTOFILL_UPDATE_ADDRESS_PROMPT_OLD_VALUES_SECTION_LABEL)),
    };
  }

 protected:
  void Accept() override {
    controller_->OnUserDecision(Decision::kAccepted, controller_->GetProfileToSave());
  }
  void Decline() override { controller_->OnUserDecision(Decision::kDeclined, std::nullopt); }
  void Closed(ClosedBy, NSString*) override {
    if (ControllerShowsThis()) {
      controller_->OnBubbleClosed();
    }
  }
  bool ControllerShowsThis() const override {
    auto* current =
        source() ? autofill::AddressBubblesController::FromWebContents(source()) : nullptr;
    return current && current->GetBubbleView() == this;
  }

 private:
  std::unique_ptr<autofill::UpdateAddressBubbleController> controller_;
};

class SaveCardPrompt : public Prompt {
 public:
  SaveCardPrompt(content::WebContents* contents, autofill::SaveCardBubbleController* controller)
      : Prompt(contents),
        controller_(controller),
        on_closed_(controller->GetOnBubbleClosedCallback()) {}

  NSDictionary<NSString*, id>* Describe() const override {
    const autofill::CreditCard& card = controller_->GetCard();
    std::u16string identifier = card.CardNameAndLastFourDigits(u"",
                                                               2);
    if (!card.IsExpired(base::Time::Now())) {
      identifier += u" • " + card.AbbreviatedExpirationDateForDisplay(false);
    }
    return @{
      @"kind" : @"saveCard",
      @"title" : NS(controller_->GetWindowTitle()),
      @"message" : NS(controller_->GetExplanatoryMessage()),
      @"accept" : NS(controller_->GetAcceptButtonText()),
      @"decline" : NS(controller_->GetDeclineButtonText()),
      @"footer" : @"",
      @"lines" : @[ NS(identifier) ],
    };
  }

 protected:
  void Accept() override { controller_->OnSaveButton({}); }
  void Decline() override {}
  bool StillCurrent() const override { return ControllerShowsThis(); }
  bool ControllerShowsThis() const override {
    auto* current =
        source() ? autofill::SaveCardBubbleControllerImpl::FromWebContents(source()) : nullptr;
    return current &&
           static_cast<autofill::SaveCardBubbleController*>(current) == controller_.get() &&
           current->GetPaymentBubbleView() == this;
  }
  void Closed(ClosedBy by, NSString* action) override {
    autofill::PaymentsUiClosedReason reason = autofill::PaymentsUiClosedReason::kNotInteracted;
    if (by == ClosedBy::kUser) {
      reason = [action isEqualToString:@"accept"]    ? autofill::PaymentsUiClosedReason::kAccepted
               : [action isEqualToString:@"decline"] ? autofill::PaymentsUiClosedReason::kCancelled
                                                     : autofill::PaymentsUiClosedReason::kClosed;
    }
    if (ControllerShowsThis()) {
      std::move(on_closed_).Run(reason);
    }
  }

 private:
  raw_ptr<autofill::SaveCardBubbleController> controller_;
  base::OnceCallback<void(autofill::PaymentsUiClosedReason)> on_closed_;
};

class SkippedBubble : public autofill::AutofillBubbleBase {
 public:
  using CloseCallback =
      base::OnceCallback<void(content::WebContents*, autofill::AutofillBubbleBase*)>;

  SkippedBubble(content::WebContents* contents, CloseCallback close)
      : contents_(contents->GetWeakPtr()), close_(std::move(close)) {
    base::SequencedTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&SkippedBubble::CloseNow, weak_factory_.GetWeakPtr()));
  }

  void Hide() override {
    if (!hidden_) {
      hidden_ = true;
      base::SequencedTaskRunner::GetCurrentDefault()->DeleteSoon(FROM_HERE, this);
    }
  }
  bool IsMouseHovered() const override { return false; }

 private:
  void CloseNow() {
    if (hidden_) {
      return;
    }
    hidden_ = true;
    if (contents_) {
      std::move(close_).Run(contents_.get(), this);
    }
    delete this;
  }

  base::WeakPtr<content::WebContents> contents_;
  CloseCallback close_;
  bool hidden_ = false;
  base::WeakPtrFactory<SkippedBubble> weak_factory_{this};
};

Prompt* PendingPrompt(content::WebContents* contents) {
  auto* slot = contents ? static_cast<PromptSlot*>(contents->GetUserData(kSlotKey)) : nullptr;
  Prompt* prompt = slot ? slot->prompt.get() : nullptr;
  return prompt && prompt->Live() ? prompt : nullptr;
}

bool KnownAction(const std::string& action) {
  return action == "accept" || action == "decline" || action == "dismiss";
}

std::vector<base::WeakPtr<Prompt>> RegisteredPrompts() {
  std::vector<base::WeakPtr<Prompt>> prompts;
  for (const auto& [receipt, prompt] : Registry()) {
    prompts.push_back(prompt);
  }
  return prompts;
}

}

autofill::AutofillBubbleBase* ShowSaveAddressPrompt(
    content::WebContents* contents,
    std::unique_ptr<autofill::SaveAddressBubbleController> controller) {
  return (new SaveAddressPrompt(contents, std::move(controller)))->Show();
}

autofill::AutofillBubbleBase* ShowUpdateAddressPrompt(
    content::WebContents* contents,
    std::unique_ptr<autofill::UpdateAddressBubbleController> controller) {
  return (new UpdateAddressPrompt(contents, std::move(controller)))->Show();
}

autofill::AutofillBubbleBase* ShowSaveCardPrompt(content::WebContents* contents,
                                                 autofill::SaveCardBubbleController* controller) {
  using autofill::PaymentsBubbleType;
  switch (controller->GetPaymentsBubbleType()) {
    case PaymentsBubbleType::kLocalSave:
    case PaymentsBubbleType::kLocalCvcSave:
      return (new SaveCardPrompt(contents, controller))->Show();
    default:
      return new SkippedBubble(
          contents, base::BindOnce([](content::WebContents* contents,
                                      autofill::AutofillBubbleBase* bubble) {
            auto* controller = autofill::SaveCardBubbleControllerImpl::FromWebContents(contents);
            if (controller && controller->GetPaymentBubbleView() == bubble) {
              controller->OnBubbleClosed(autofill::PaymentsUiClosedReason::kNotInteracted);
            }
          }));
  }
}

autofill::AutofillBubbleBase* SkipIbanBubble(content::WebContents* contents) {
  return new SkippedBubble(
      contents,
      base::BindOnce([](content::WebContents* contents, autofill::AutofillBubbleBase* bubble) {
        auto* controller = autofill::IbanBubbleControllerImpl::FromWebContents(contents);
        if (controller && controller->GetPaymentBubbleView() == bubble) {
          controller->OnBubbleClosed(autofill::PaymentsUiClosedReason::kNotInteracted);
        }
      }));
}

autofill::AutofillBubbleBase* SkipOfferNotification(content::WebContents* contents) {
  return new SkippedBubble(
      contents,
      base::BindOnce([](content::WebContents* contents, autofill::AutofillBubbleBase* bubble) {
        auto* controller =
            autofill::OfferNotificationBubbleControllerImpl::FromWebContents(contents);
        if (controller && controller->GetOfferNotificationBubbleView() == bubble) {
          controller->OnBubbleClosed(autofill::PaymentsUiClosedReason::kNotInteracted);
        }
      }));
}

autofill::AutofillBubbleBase* SkipAddressSignInPromo(content::WebContents* contents) {
  return new SkippedBubble(
      contents,
      base::BindOnce([](content::WebContents* contents, autofill::AutofillBubbleBase* bubble) {
        auto* controller = autofill::AddressBubblesController::FromWebContents(contents);
        if (controller && controller->GetBubbleView() == bubble) {
          controller->OnBubbleClosed();
        }
      }));
}

NSDictionary<NSString*, id>* LiveAutofillOffer(content::WebContents* contents) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  Prompt* prompt = PendingPrompt(contents);
  return prompt ? prompt->Payload() : nil;
}

std::string ClaimAutofillOperation(content::WebContents* source,
                                   const std::string& receipt,
                                   const std::string& action,
                                   std::string* outcome) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  *outcome = "rejected";
  if (!source || !KnownAction(action) || !receipt.starts_with(AutofillNonce() + ".")) {
    return std::string();
  }
  auto found = Registry().find(receipt);
  Prompt* prompt = found == Registry().end() ? nullptr : found->second.get();
  if (prompt && prompt->source() != source) {
    return std::string();
  }
  if (!g_admission_open || !prompt || !prompt->Live()) {
    *outcome = "retired";
    return std::string();
  }
  *outcome = "claimed";
  return prompt->Claim(action);
}

NSString* ApplyAutofillOperation(const std::string& claim) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  std::vector<std::string> parts =
      base::SplitString(claim, "#", base::KEEP_WHITESPACE, base::SPLIT_WANT_ALL);
  uint64_t token = 0;
  if (parts.size() != 3 || !base::StringToUint64(parts[2], &token) || !token) {
    return @"rejected";
  }
  auto found = Registry().find(parts[0]);
  Prompt* prompt = found == Registry().end() ? nullptr : found->second.get();
  if (!prompt || !prompt->Claimed(parts[1], token)) {
    return @"retired";
  }
  if (!g_admission_open) {
    prompt->Retire();
    return @"retired";
  }
  return prompt->Apply();
}

void RevokeAutofillOperations(content::WebContents* contents) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  for (const base::WeakPtr<Prompt>& prompt : RegisteredPrompts()) {
    if (prompt && (!contents || prompt->source() == contents)) {
      prompt->Retire();
    }
  }
}

void SetAutofillAdmission(bool open) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  g_admission_open = open;
  if (!open) {
    RevokeAutofillOperations(nullptr);
  }
}

}

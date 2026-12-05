#include "solara/core/ac_password_prompt.h"

#include <map>
#include <memory>
#include <string>

#include "base/memory/weak_ptr.h"
#include "base/no_destructor.h"
#include "base/rand_util.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/sys_string_conversions.h"
#include "chrome/browser/ui/passwords/passwords_model_delegate.h"
#include "components/password_manager/core/browser/password_form.h"
#include "components/password_manager/core/browser/password_string.h"
#include "components/password_manager/core/common/password_manager_ui.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/weak_document_ptr.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "url/origin.h"

namespace solaracore {

namespace {

using password_manager::ui::State;

class PrimaryPageWatch;

struct PasswordOperation {
  PasswordOperation();
  PasswordOperation(PasswordOperation&&);
  PasswordOperation& operator=(PasswordOperation&&);
  ~PasswordOperation();
  base::WeakPtr<content::WebContents> contents;
  content::WeakDocumentPtr document;
  base::WeakPtr<content::WebContents> opener;
  content::WeakDocumentPtr opener_document;
  State state = State::INACTIVE_STATE;
  uint64_t claim = 0;
  bool offered = false;
  bool left_primary_page = false;
  std::unique_ptr<PrimaryPageWatch> watch;
};

std::map<uint64_t, PasswordOperation>& Operations() {
  static base::NoDestructor<std::map<uint64_t, PasswordOperation>> operations;
  return *operations;
}

class PrimaryPageWatch : public content::WebContentsObserver {
 public:
  PrimaryPageWatch(content::WebContents* contents, uint64_t operation_id)
      : content::WebContentsObserver(contents), operation_id_(operation_id) {}

  void PrimaryPageChanged(content::Page& page) override {
    auto found = Operations().find(operation_id_);
    if (found != Operations().end()) {
      found->second.left_primary_page = true;
    }
  }

 private:
  const uint64_t operation_id_;
};

PasswordOperation::PasswordOperation() = default;
PasswordOperation::PasswordOperation(PasswordOperation&&) = default;
PasswordOperation& PasswordOperation::operator=(PasswordOperation&&) = default;
PasswordOperation::~PasswordOperation() = default;

uint64_t g_last_operation = 0;
bool g_admission_open = true;

const std::string& EngineNonce() {
  static const base::NoDestructor<std::string> nonce(
      base::NumberToString(base::RandUint64()));
  return *nonce;
}

std::string ReceiptFor(uint64_t operation_id) {
  return EngineNonce() + "." + base::NumberToString(operation_id);
}

uint64_t OperationFromReceipt(const std::string& receipt) {
  const std::string& nonce = EngineNonce();
  if (receipt.size() <= nonce.size() + 1 ||
      receipt.compare(0, nonce.size(), nonce) != 0 ||
      receipt[nonce.size()] != '.') {
    return 0;
  }
  uint64_t operation_id = 0;
  if (!base::StringToUint64(receipt.substr(nonce.size() + 1), &operation_id)) {
    return 0;
  }
  return operation_id;
}

base::WeakPtr<PasswordsModelDelegate> ModelFor(content::WebContents* contents) {
  return contents ? PasswordsModelDelegateFromWebContents(contents) : nullptr;
}

bool IsPending(State state) {
  return state == State::PENDING_PASSWORD_STATE ||
         state == State::PENDING_PASSWORD_UPDATE_STATE;
}

bool IsActivePrimaryDocument(const content::WeakDocumentPtr& document,
                             content::WebContents* contents) {
  content::RenderFrameHost* frame = document.AsRenderFrameHostIfValid();
  return frame && contents && frame == contents->GetPrimaryMainFrame() &&
         frame->IsActive();
}

bool IsLive(const PasswordOperation& operation, content::WebContents* source) {
  if (operation.claim || operation.left_primary_page || !operation.contents ||
      operation.contents.get() != source ||
      !IsActivePrimaryDocument(operation.document, source)) {
    return false;
  }
  base::WeakPtr<PasswordsModelDelegate> model = ModelFor(source);
  return model && model->GetState() == operation.state;
}

uint64_t LiveOperationFor(content::WebContents* contents) {
  for (const auto& [operation_id, operation] : Operations()) {
    if (IsLive(operation, contents)) {
      return operation_id;
    }
  }
  return 0;
}

void Forget(content::WebContents* contents) {
  std::erase_if(Operations(), [contents](const auto& entry) {
    const PasswordOperation& operation = entry.second;
    return !operation.contents || operation.contents.get() == contents ||
           (operation.opener && operation.opener.get() == contents);
  });
}

bool ActionFits(const std::string& action, State state) {
  if (action == "save" || action == "update") {
    return IsPending(state);
  }
  if (action == "never") {
    return state == State::PENDING_PASSWORD_STATE;
  }
  if (action == "nope") {
    return state == State::PENDING_PASSWORD_UPDATE_STATE;
  }
  return action == "dismiss";
}

}

NSDictionary<NSString*, id>* PasswordPrompt(content::WebContents* contents) {
  base::WeakPtr<PasswordsModelDelegate> model = ModelFor(contents);
  if (!model) {
    return nil;
  }
  const State state = model->GetState();
  NSString* name = nil;
  switch (state) {
    case State::PENDING_PASSWORD_STATE:
      name = @"save";
      break;
    case State::PENDING_PASSWORD_UPDATE_STATE:
      name = @"update";
      break;
    case State::SAVE_CONFIRMATION_STATE:
    case State::UPDATE_CONFIRMATION_STATE:
      name = @"saved";
      break;
    default:
      return nil;
  }
  NSString* username = @"";
  NSUInteger length = 0;
  NSString* federation = @"";
  if (state != State::UPDATE_CONFIRMATION_STATE) {
    const password_manager::PasswordForm& form = model->GetPendingPassword();
    username = base::SysUTF16ToNSString(form.username_value);
    length = form.password_value.size();
    if (form.federation_origin.IsValid()) {
      federation = base::SysUTF8ToNSString(form.federation_origin.Serialize());
    }
  }
  NSMutableArray<NSString*>* usernames = [NSMutableArray array];
  for (const auto& form : model->GetCurrentForms()) {
    if (form && !form->username_value.empty()) {
      [usernames addObject:base::SysUTF16ToNSString(form->username_value)];
    }
  }
  NSMutableDictionary<NSString*, id>* prompt = [@{
    @"state" : name,
    @"origin" : base::SysUTF8ToNSString(model->GetOrigin().Serialize()),
    @"username" : username,
    @"passwordLength" : @(length),
    @"federation" : federation,
    @"usernames" : usernames,
  } mutableCopy];
  if (IsPending(state)) {
    if (const uint64_t operation_id = LiveOperationFor(contents)) {
      prompt[@"receipt"] = base::SysUTF8ToNSString(ReceiptFor(operation_id));
    }
  }
  return prompt;
}

NSDictionary<NSString*, id>* LivePasswordOffer(content::WebContents* contents) {
  const uint64_t operation_id = LiveOperationFor(contents);
  if (!operation_id || !Operations()[operation_id].offered) {
    return nil;
  }
  NSDictionary<NSString*, id>* prompt = PasswordPrompt(contents);
  return prompt[@"receipt"] ? prompt : nil;
}

void PasswordPromptShown(content::WebContents* contents) {
  if (const uint64_t operation_id = LiveOperationFor(contents)) {
    Operations()[operation_id].offered = true;
  }
  if (base::WeakPtr<PasswordsModelDelegate> model = ModelFor(contents)) {
    model->OnBubbleShown();
  }
}

void PasswordConfirmationShown(content::WebContents* contents) {
  base::WeakPtr<PasswordsModelDelegate> model = ModelFor(contents);
  if (model && (model->GetState() == State::SAVE_CONFIRMATION_STATE ||
                model->GetState() == State::UPDATE_CONFIRMATION_STATE)) {
    model->OnBubbleHidden();
  }
}

void PasswordOperationInstalled(content::WebContents* contents) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  if (!contents) {
    return;
  }
  std::erase_if(Operations(), [contents](const auto& entry) {
    return !entry.second.contents || entry.second.contents.get() == contents;
  });
  ++g_last_operation;
  base::WeakPtr<PasswordsModelDelegate> model = ModelFor(contents);
  if (!g_admission_open || !model || !IsPending(model->GetState())) {
    return;
  }
  PasswordOperation operation;
  operation.contents = contents->GetWeakPtr();
  operation.document = contents->GetPrimaryMainFrame()->GetWeakDocumentPtr();
  operation.state = model->GetState();
  if (contents->HasLiveOriginalOpenerChain()) {
    if (content::WebContents* opener =
            contents->GetFirstWebContentsInLiveOriginalOpenerChain()) {
      operation.opener = opener->GetWeakPtr();
      operation.opener_document =
          opener->GetPrimaryMainFrame()->GetWeakDocumentPtr();
    }
  }
  operation.watch = std::make_unique<PrimaryPageWatch>(contents, g_last_operation);
  Operations().emplace(g_last_operation, std::move(operation));
}

std::string ClaimPasswordOperation(content::WebContents* source,
                                   content::WebContents* route,
                                   const std::string& receipt,
                                   const std::string& action,
                                   std::string* outcome) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  const uint64_t operation_id = OperationFromReceipt(receipt);
  if (!operation_id || operation_id > g_last_operation) {
    *outcome = "rejected";
    return std::string();
  }
  auto found = Operations().find(operation_id);
  if (!g_admission_open || found == Operations().end() ||
      !IsLive(found->second, source)) {
    *outcome = "retired";
    return std::string();
  }
  PasswordOperation& operation = found->second;
  if (route && route != source &&
      (!operation.opener || operation.opener.get() != route ||
       !IsActivePrimaryDocument(operation.opener_document, route))) {
    *outcome = "rejected";
    return std::string();
  }
  if (!ActionFits(action, operation.state)) {
    *outcome = "rejected";
    return std::string();
  }
  do {
    operation.claim = base::RandUint64();
  } while (!operation.claim);
  *outcome = "claimed";
  return receipt + "#" + action + "#" + base::NumberToString(operation.claim);
}

std::string ApplyPasswordOperation(const std::string& claim,
                                   NSString* username,
                                   NSString* password) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  const size_t first = claim.find('#');
  const size_t second =
      first == std::string::npos ? std::string::npos : claim.find('#', first + 1);
  uint64_t token = 0;
  if (second == std::string::npos ||
      !base::StringToUint64(claim.substr(second + 1), &token) || !token) {
    return "rejected";
  }
  const uint64_t operation_id = OperationFromReceipt(claim.substr(0, first));
  const std::string action = claim.substr(first + 1, second - first - 1);
  auto found = Operations().find(operation_id);
  if (found == Operations().end() || found->second.claim != token) {
    return "rejected";
  }
  base::WeakPtr<content::WebContents> contents = found->second.contents;
  const State state = found->second.state;
  Operations().erase(found);
  base::WeakPtr<PasswordsModelDelegate> model = ModelFor(contents.get());
  if (!model || model->GetState() != state || !ActionFits(action, state)) {
    return "retired";
  }
  const uint64_t before = g_last_operation;
  std::string outcome = "dismissed";
  if (action == "save" || action == "update") {
    const password_manager::PasswordForm& pending = model->GetPendingPassword();
    model->SavePassword(
        username.length ? base::SysNSStringToUTF16(username)
                        : pending.username_value,
        password.length ? password_manager::PasswordString(
                              base::SysNSStringToUTF16(password))
                        : pending.password_value);
    outcome = "applied";
  } else if (action == "never") {
    model->NeverSavePassword();
    outcome = "declined";
  } else if (action == "nope") {
    model->OnNopeUpdateClicked();
    outcome = "declined";
  }
  if (model && g_last_operation == before) {
    model->OnBubbleHidden();
  }
  return outcome;
}

void RevokePasswordOperations(content::WebContents* contents) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  Forget(contents);
}

void SetCredentialAdmission(bool open) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  if (!open) {
    Operations().clear();
  }
  g_admission_open = open;
}

}

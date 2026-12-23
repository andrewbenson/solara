#include <algorithm>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <utility>

#include "base/base64.h"
#include "base/callback_list.h"
#include "base/containers/span.h"
#include "base/functional/bind.h"
#include "base/json/json_reader.h"
#include "base/json/json_writer.h"
#include "base/memory/ref_counted.h"
#include "base/memory/scoped_refptr.h"
#include "base/memory/weak_ptr.h"
#include "base/no_destructor.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/string_view_util.h"
#include "base/task/single_thread_task_runner.h"
#include "base/time/time.h"
#include "base/timer/timer.h"
#include "chrome/browser/solara/ac_agent_policy.h"
#include "chrome/browser/solara/ac_cli_token_policy.h"
#include "chrome/browser/solara/ac_engine.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "components/sessions/content/session_tab_helper.h"
#include "components/sessions/core/session_id.h"
#include "components/tabs/public/tab_interface.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/devtools_agent_host.h"
#include "content/public/browser/devtools_agent_host_client.h"
#include "content/public/browser/navigation_controller.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/weak_document_ptr.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "url/gurl.h"
#include "solara/core/ac_devtools_call.h"  // nogncheck

namespace solara {
namespace {

using Host = content::DevToolsAgentHost;
class Work;
auto& Running() {
  static base::NoDestructor<std::map<std::string, scoped_refptr<Work>>> work;
  return *work;
}

AgentQueue& Queue() {
  static base::NoDestructor<AgentQueue> queue;
  return *queue;
}

bool Busy(content::WebContents* tab) {
  for (const auto& host : Host::GetAll()) {
    if (host->IsAttached() && host->GetWebContents() == tab)
      return true;
  }
  return false;
}

content::WebContents* Resolve(Profile* profile, int id, std::string& stamp) {
  content::WebContents* found = nullptr;
  GlobalBrowserCollection::GetInstance()->ForEach(
      [&](BrowserWindowInterface* browser) {
        if (browser->GetProfile() != profile)
          return true;
        auto* strip = browser->GetTabStripModel();
        for (int i = 0; strip && i < strip->count(); ++i) {
          auto* tab = strip->GetWebContentsAt(i);
          if (tab && sessions::SessionTabHelper::IdForTab(tab).id() == id) {
            auto* frame = tab->GetPrimaryMainFrame();
            if (!frame || !AgentWebFrame(frame) || tab->IsBeingDestroyed() ||
                tab->IsCrashed() || tab->WasDiscarded() ||
                tab->GetController().GetPendingEntry())
              return false;
            stamp = base::NumberToString(browser->GetSessionID().id()) + ":" +
                    frame->GetDocumentToken().ToString();
            found = tab;
            return false;
          }
        }
        return true;
      });
  return found;
}

class Work final : public content::DevToolsAgentHostClient,
                   public content::WebContentsObserver,
                   public base::RefCounted<Work> {
 public:
  Work(content::WebContents* tab, Call& call, base::TimeTicks deadline,
       ac_agent_current_t current, void* context)
      : WebContentsObserver(tab),
        lease_(call.String("lease")),
        command_(call.String("command")),
        session_(call.args().FindInt("tabId").value()),
        window_(call.String("window")),
        profile_id_(call.String("profileId")),
        created_at_(call.Double("createdAt")),
        key_(call.String("tab")),
        stamp_(call.String("document")),
        args_(call.args().FindDict("arguments")->Clone()),
        current_(current),
        context_data_(context),
        deadline_(deadline),
        document_(tab->GetPrimaryMainFrame()->GetWeakDocumentPtr()),
        frame_(tab->GetPrimaryMainFrame()->GetDevToolsFrameToken().ToString()),
        reply_(call.TakeReply()) {}

  void Admit() {
    auto admission = Queue().Enter(session_, lease_);
    if (admission == AgentQueue::Admission::kBusy)
      return Fail("busy");
    if (!Live())
      return Stop(false);
    auto* tab = tabs::TabInterface::MaybeGetFromContents(web_contents());
    if (!tab || tab->GetContents() != web_contents())
      return Stop(false);
    detach_ = tab->RegisterWillDetach(
        base::BindRepeating(&Work::WillDetach, weak_.GetWeakPtr()));
    discard_ = tab->RegisterWillDiscardContents(
        base::BindRepeating(&Work::WillDiscard, weak_.GetWeakPtr()));
    if (admission == AgentQueue::Admission::kStart)
      return Start();
    timeout_.Start(FROM_HERE, std::min(deadline_, wait_until_) -
                                   base::TimeTicks::Now(),
                   base::BindOnce(&Work::Expired, weak_.GetWeakPtr()));
  }

  void YieldTo(content::DevToolsAgentHostClient* client,
               content::WebContents* tab) {
    if (client != this && web_contents() == tab && !stopped_)
      Fail("busy");
  }

  void Start() {
    scoped_refptr<Work> hold(this);
    if (stopped_)
      return;
    if (base::TimeTicks::Now() >= std::min(wait_until_, deadline_))
      return Expired();
    if (!Approved() || stopped_)
      return Stop(false);
    const auto& args = args_;
    bodies_ = args.FindBool("include_bodies").value_or(false);
    duration_ = args.FindInt("duration_ms").value_or(1000);
    if (duration_ < 100 || duration_ > 10000)
      return Stop(false);
    auto host = Host::GetOrCreateFor(web_contents());
    if (stopped_)
      return;
    if (!host || host->GetType() != Host::kTypePage)
      return Stop(false);
    if (base::TimeTicks::Now() >= std::min(wait_until_, deadline_))
      return Expired();
    if (host->IsAttached() || Busy(web_contents())) {
      if (!solaracore::OwnDevToolsAttached(web_contents()))
        return Fail("busy");
      sample_.Start(FROM_HERE, base::Milliseconds(50),
                    base::BindOnce(&Work::Start, weak_.GetWeakPtr()));
      return;
    }
    if (!host->AttachClient(this))
      return Stop(false);
    if (stopped_) {
      host->DetachClient(this);
      return;
    }
    host_ = host;
    started_ = base::Time::Now().InMillisecondsFSinceUnixEpochIgnoringNull();
    timeout_.Start(FROM_HERE, deadline_ - base::TimeTicks::Now(),
                   base::BindOnce(&Work::Expired, weak_.GetWeakPtr()));
    if (command_ == "console")
      return Send(1, "Runtime.enable", {});
    if (command_ == "network") {
      base::DictValue limits;
      limits.Set("maxTotalBufferSize", 2097152);
      limits.Set("maxResourceBufferSize", static_cast<int>(kAgentBytes));
      limits.Set("maxPostDataSize",
                 bodies_ ? static_cast<int>(kAgentBytes) : 1);
      return Send(1, "Network.enable", std::move(limits));
    }
    if (command_ == "emulate") {
      int width = args.FindInt("width").value_or(0);
      int height = args.FindInt("height").value_or(0);
      if (width < 1 || width > 4096 || height < 1 || height > 4096)
        return Stop(false);
      base::DictValue params;
      params.Set("width", width);
      params.Set("height", height);
      params.Set("mobile", args.FindBool("mobile").value_or(false));
      params.Set("deviceScaleFactor", 1);
      return Send(1, "Emulation.setDeviceMetricsOverride", std::move(params));
    }
    if (command_ == "fill_form") {
      const auto* fields = args.FindList("fields");
      if (!fields || fields->empty() || fields->size() > 32)
        return Stop(false);
      fields_ = fields->Clone();
    } else {
      auto expression = AgentExpression(command_, args);
      if (!expression)
        return Stop(false);
      expression_ = std::move(*expression);
    }
    if (command_ == "evaluate")
      return Send(1, "Runtime.enable", {});
    base::DictValue params;
    params.Set("frameId", frame_);
    params.Set("worldName", "SolaraAgentTools");
    return Send(2, "Page.createIsolatedWorld", std::move(params));
  }

  void Stop(bool success) {
    if (stopped_)
      return;
    scoped_refptr<Work> hold(this);
    stopped_ = true;
    weak_.InvalidateWeakPtrs();
    timeout_.Stop();
    sample_.Stop();
    if (auto host = std::move(host_))
      host->DetachClient(this);
    success = success && (acted_ || Approved());
    Observe(nullptr);
    Running().erase(lease_);
    auto next = Queue().Leave(session_, lease_);
    if (auto it = Running().find(next); it != Running().end()) {
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE, base::BindOnce(&Work::Start, it->second->weak_.GetWeakPtr()));
    }
    if (!success) {
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE, base::BindOnce(
              [](Reply reply, std::string error) { reply.Error(error); },
              std::move(reply_), std::move(error_)));
      return;
    }
    base::DictValue result;
    if (command_ == "console" || command_ == "network")
      result.Set(command_ == "console" ? "messages" : "requests",
                 std::move(rows_));
    else if (command_ == "evaluate")
      result.Set("value", std::move(value_));
    else
      result.Set("success", true);
    reply_.Send(std::move(result));
  }

 private:
  friend class base::RefCounted<Work>;
  ~Work() override = default;

  void Fail(std::string error) {
    error_ = std::move(error);
    Stop(false);
  }

  void Expired() {
    Fail(base::TimeTicks::Now() >= deadline_ ? "timeout" : "busy");
  }

  bool Approved() const {
    if (!Live() || !current_(context_data_, window_.c_str(), profile_id_.c_str(),
                            created_at_, key_.c_str()) || !Live())
      return false;
    auto* profile =
        Profile::FromBrowserContext(web_contents()->GetBrowserContext());
    std::string stamp;
    return profile && !profile->ShutdownStarted() && profile->IsRegularProfile() &&
           !profile->IsOffTheRecord() &&
           Resolve(profile, session_, stamp) == web_contents() && stamp == stamp_;
  }

  bool LeftAfterActing() const {
    return acted_ && left_ && field_ >= fields_.size();
  }

  bool Live() const {
    auto* tab = web_contents();
    auto* frame = document_.AsRenderFrameHostIfValid();
    return base::TimeTicks::Now() < deadline_ && tab &&
           !tab->IsBeingDestroyed() && !tab->IsCrashed() &&
           !tab->WasDiscarded() && !tab->GetController().GetPendingEntry() &&
           frame && tab->GetPrimaryMainFrame() == frame && AgentWebFrame(frame);
  }

  bool MayAttachToURL(const GURL& url, bool webui) override {
    return !webui && url.SchemeIsHTTPOrHTTPS() && Live();
  }
  bool MayAttachToRenderFrameHost(content::RenderFrameHost* frame) override {
    return frame == document_.AsRenderFrameHostIfValid() && Live();
  }
  bool IsTrusted() override { return false; }
  bool MayReadLocalFiles() override { return false; }
  bool MayWriteLocalFiles() override { return false; }
  bool AllowUnsafeOperations() override { return false; }

  void WillDetach(tabs::TabInterface*, tabs::TabInterface::DetachReason) {
    Stop(false);
  }
  void WillDiscard(tabs::TabInterface*, content::WebContents*,
                   content::WebContents*) {
    Stop(false);
  }
  void PrimaryMainFrameRenderProcessGone(base::TerminationStatus) override {
    Stop(false);
  }
  void DidStartNavigation(content::NavigationHandle* navigation) override {
    if (!navigation->IsInPrimaryMainFrame())
      return;
    if (!acted_)
      return Stop(false);
    left_ = left_ || navigation->IsRendererInitiated();
  }
  void PrimaryPageChanged(content::Page&) override { Stop(LeftAfterActing()); }
  void WebContentsDestroyed() override { Stop(false); }
  void AgentHostClosed(Host*) override {
    host_ = nullptr;
    Stop(LeftAfterActing());
  }

  void Send(int id, std::string_view method, base::DictValue params) {
    scoped_refptr<Work> hold(this);
    if (!host_ || !Approved() || stopped_)
      return Stop(false);
    base::DictValue message;
    message.Set("id", id);
    message.Set("method", method);
    message.Set("params", std::move(params));
    auto json = base::WriteJson(message);
    if (!json)
      return Stop(false);
    scoped_refptr<Host> host = host_;
    host->DispatchProtocolMessage(this, base::as_byte_span(*json));
  }

  void DispatchProtocolMessage(Host* host,
                               base::span<const uint8_t> bytes) override {
    if (stopped_ || host != host_.get())
      return;
    auto message = base::as_string_view(bytes);
    auto data = message.size() <= 2 * 1024 * 1024
                    ? base::JSONReader::ReadDict(message, base::JSON_PARSE_RFC)
                    : std::nullopt;
    if (!data) {
      if (command_ == "evaluate" && AgentEvaluationReply(message)) {
        std::string error = message.size() > kAgentBytes ? "too_large" : "denied";
        base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
            FROM_HERE, base::BindOnce(&Work::Fail, weak_.GetWeakPtr(),
                                      std::move(error)));
      }
      return;
    }
    if (data->Find("sessionId"))
      return;
    if (data->Find("id")) {
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE, base::BindOnce(&Work::Response, weak_.GetWeakPtr(),
                                    std::move(*data)));
      return;
    }
    const auto* params = data->FindDict("params");
    const auto* method = data->FindString("method");
    if (!params || !method || !Live())
      return;
    if (command_ == "console" || command_ == "evaluate")
      Console(*method, *params);
    if (command_ == "network")
      Network(*method, *params);
  }

  void Evaluate() {
    if (command_ == "fill_form") {
      base::ListValue next;
      next.Append(std::move(fields_[field_++]));
      base::DictValue args;
      args.Set("fields", std::move(next));
      auto expression = AgentExpression(command_, args);
      if (!expression)
        return Stop(false);
      expression_ = std::move(*expression);
    }
    base::DictValue params;
    if (command_ == "evaluate") {
      if (world_.empty())
        return Stop(false);
      params.Set("uniqueContextId", world_);
      params.Set("awaitPromise", true);
      params.Set("includeCommandLineAPI", false);
      params.Set("allowUnsafeEvalBlockedByCSP", false);
    } else {
      params.Set("contextId", context_);
    }
    params.Set("expression", std::move(expression_));
    params.Set("returnByValue", true);
    params.Set("timeout", 1000);
    scoped_refptr<Work> hold(this);
    Send(3, "Runtime.evaluate", std::move(params));
    acted_ = !stopped_ && command_ != "evaluate";
  }

  void Response(base::DictValue data) {
    int id = data.FindInt("id").value_or(0);
    if (!(acted_ && id == 3) && !Live())
      return Stop(false);
    const auto* result = data.FindDict("result");
    if (id >= 10) {
      size_t index = id - 10;
      if (!bodies_ || !result || index >= rows_.size())
        return;
      const auto* text = result->FindString("body");
      auto encoded = result->FindBool("base64Encoded");
      if (!text || !encoded)
        return;
      std::string decoded;
      if (*encoded) {
        if (!base::Base64Decode(*text, &decoded))
          return;
        text = &decoded;
      }
      if (auto body = AgentBody(*text, mime_[index]))
        AddBody(rows_[index].GetDict(), "responseBody", std::move(*body));
      return;
    }
    if (id == 3 && result && result->Find("exceptionDetails"))
      return Fail("invalid_arguments");
    if (!result || result->Find("exceptionDetails"))
      return Stop(id == 3 && !result && LeftAfterActing());
    if (id == 1) {
      if (command_ == "evaluate")
        return Evaluate();
      sample_.Start(FROM_HERE, base::Milliseconds(duration_),
                    base::BindOnce(&Work::Stop, weak_.GetWeakPtr(), true));
    } else if (id == 2) {
      auto context = result->FindInt("executionContextId");
      if (!context || *context <= 0)
        return Stop(false);
      context_ = *context;
      Evaluate();
    } else if (id == 3) {
      const auto* object = result->FindDict("result");
      if (!object)
        return Stop(false);
      if (command_ != "evaluate") {
        if (const auto* status = object->FindString("value");
            status && *status == "busy")
          return Fail("busy");
        if (!object->FindBool("value").value_or(false))
          return Fail("invalid_arguments");
        if (field_ < fields_.size())
          return Evaluate();
        return Stop(true);
      }
      const auto* value = object->Find("value");
      if (!value)
        return Stop(false);
      if (!AgentEvaluationFits(*value))
        return Fail("too_large");
      value_ = value->Clone();
      Stop(true);
    }
  }

  void Console(const std::string& method, const base::DictValue& params) {
    if (method == "Runtime.executionContextCreated") {
      const auto* frame =
          params.FindStringByDottedPath("context.auxData.frameId");
      if (frame && *frame == frame_ &&
          params.FindBoolByDottedPath("context.auxData.isDefault")
              .value_or(false)) {
        context_ = params.FindIntByDottedPath("context.id").value_or(0);
        const auto* unique = params.FindStringByDottedPath("context.uniqueId");
        world_ = unique ? *unique : "";
      }
    } else if (method == "Runtime.executionContextsCleared" ||
               (method == "Runtime.executionContextDestroyed" &&
                params.FindInt("executionContextId") == context_)) {
      context_ = 0;
      world_.clear();
    } else if (command_ == "console" && method == "Runtime.consoleAPICalled" &&
               rows_.size() < 100 && context_ > 0 &&
               params.FindInt("executionContextId") == context_ &&
               params.FindDouble("timestamp").value_or(0) >= started_) {
      const auto* args = params.FindList("args");
      const auto* level = params.FindString("type");
      if (!args || !level || level->empty() || level->size() > 32)
        return;
      auto previews = AgentPreviews(*args);
      if (!previews)
        return;
      base::DictValue row;
      row.Set("level", *level);
      row.Set("args", std::move(*previews));
      if (Reserve(row))
        rows_.Append(std::move(row));
    }
  }

  bool Reserve(const base::DictValue& data) {
    auto encoded = base::WriteJson(data);
    if (!encoded || encoded->size() > remaining_)
      return false;
    remaining_ -= encoded->size();
    return true;
  }

  void AddBody(base::DictValue& row, std::string_view key, std::string body) {
    base::DictValue extra;
    extra.Set(key, std::move(body));
    if (Reserve(extra))
      row.Merge(std::move(extra));
  }

  void Details(size_t index, const base::DictValue& response) {
    auto& row = rows_[index].GetDict();
    if (auto status = response.FindInt("status"))
      row.Set("status", *status);
    if (auto size = response.FindDouble("encodedDataLength");
        size && *size >= 0)
      row.Set("size", *size);
    if (bodies_) {
      base::DictValue extra;
      mime_[index] = AgentHeaders(response, extra, true);
      if (Reserve(extra))
        row.Merge(std::move(extra));
    }
  }

  void Network(const std::string& method, const base::DictValue& params) {
    const auto* id = params.FindString("requestId");
    if (!id || id->size() > 256)
      return;
    auto found = pending_.find(*id);
    const bool continuation =
        found != pending_.end() && params.FindDict("redirectResponse");
    if (const auto* frame = params.FindString("frameId");
        frame && *frame != frame_) {
      pending_.erase(*id);
      return;
    }
    if (found != pending_.end()) {
      size_t index = found->second;
      auto& row = rows_[index].GetDict();
      if (method == "Network.responseReceived") {
        if (auto* response = params.FindDict("response"))
          Details(index, *response);
        if (auto* type = params.FindString("type"); type && type->size() <= 64)
          row.Set("resourceType", *type);
        return;
      }
      if (method != "Network.requestWillBeSent" &&
          method != "Network.loadingFinished" &&
          method != "Network.loadingFailed")
        return;
      pending_.erase(found);
      if (auto end = params.FindDouble("timestamp")) {
        double elapsed = *end * 1000 - row.FindDouble("startMs").value_or(0);
        if (elapsed >= 0)
          row.Set("durationMs", elapsed);
      }
      if (const auto* redirect = params.FindDict("redirectResponse"))
        Details(index, *redirect);
      if (method == "Network.loadingFinished") {
        if (auto size = params.FindDouble("encodedDataLength");
            size && *size >= 0)
          row.Set("size", *size);
        if (bodies_ && AgentTextType(mime_[index])) {
          base::DictValue request;
          request.Set("requestId", *id);
          base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
              FROM_HERE,
              base::BindOnce(&Work::Send, weak_.GetWeakPtr(),
                             10 + static_cast<int>(index),
                             "Network.getResponseBody", std::move(request)));
        }
      }
    }
    if (method != "Network.requestWillBeSent" || rows_.size() >= 100)
      return;
    auto row = AgentRequest(params, frame_, continuation);
    if (!row)
      return;
    pending_[*id] = rows_.size();
    if (bodies_) {
      const auto& request = *params.FindDict("request");
      base::DictValue extra;
      auto type = AgentHeaders(request, extra, false);
      if (Reserve(extra))
        row->Merge(std::move(extra));
      if (auto body = AgentPostData(request, type))
        AddBody(*row, "requestBody", std::move(*body));
    }
    rows_.Append(std::move(*row));
  }

  const std::string lease_;
  const std::string command_;
  const int session_;
  const std::string window_;
  const std::string profile_id_;
  const double created_at_;
  const std::string key_;
  const std::string stamp_;
  const base::DictValue args_;
  const ac_agent_current_t current_;
  void* const context_data_;
  const base::TimeTicks deadline_;
  const base::TimeTicks wait_until_ = base::TimeTicks::Now() + base::Seconds(2);
  const content::WeakDocumentPtr document_;
  const std::string frame_;
  double started_ = 0;
  std::string error_ = "denied";
  Reply reply_;
  scoped_refptr<Host> host_;
  base::CallbackListSubscription detach_;
  base::CallbackListSubscription discard_;
  base::OneShotTimer timeout_;
  base::OneShotTimer sample_;
  bool stopped_ = false;
  bool acted_ = false;
  bool left_ = false;
  bool bodies_ = false;
  int duration_ = 0;
  int context_ = 0;
  std::string expression_;
  base::Value value_;
  std::string world_;
  base::ListValue fields_;
  size_t field_ = 0;
  base::ListValue rows_;
  std::map<std::string, size_t> pending_;
  std::map<size_t, std::string> mime_;
  size_t remaining_ = 2 * 1024 * 1024;
  base::WeakPtrFactory<Work> weak_{this};
};

}

void YieldAgentTab(content::DevToolsAgentHostClient* client, Host* host) {
  if (Running().empty() || solaracore::IsOwnDevToolsClient(client))
    return;
  for (const auto& item : Running()) {
    if (item.second.get() == client)
      return;
  }
  auto* tab = host->GetWebContents();
  if (!tab)
    return;
  auto snapshot = Running();
  for (const auto& item : snapshot)
    item.second->YieldTo(client, tab);
}

}

AC_ENGINE_CALL(ac_agent_document_v1) {
  solara::Call call(profile_dir, args_json, reply, context);
  if (!call)
    return;
  auto* profile = call.profile();
  int id = call.args().FindInt("tabId").value_or(-1);
  std::string stamp;
  if (id <= 0 || !profile->IsRegularProfile() || profile->IsOffTheRecord() ||
      profile->ShutdownStarted() || !solara::Resolve(profile, id, stamp))
    return call.TakeReply().Error("not_found");
  call.TakeReply().Send(base::DictValue().Set("document", stamp));
}

extern "C" AC_ENGINE_EXPORT void ac_agent_tools_v2(
    const char* profile_dir, const char* args_json, int remaining_ms,
    ac_agent_current_t current, ac_engine_reply_t reply, void* context) {
  auto deadline = base::TimeTicks::Now() +
                  base::Milliseconds(std::clamp(remaining_ms, 0, 15000));
  solara::Call call(profile_dir, args_json, reply, context);
  if (!call)
    return;
  auto* profile = call.profile();
  auto lease = call.String("lease");
  const auto* args = call.args().FindDict("arguments");
  int tab_id = call.args().FindInt("tabId").value_or(-1);
  if (!profile->IsRegularProfile() || profile->IsOffTheRecord() ||
      profile->ShutdownStarted() || tab_id <= 0 || !args || lease.empty() ||
      lease.size() > 128 || !current || !context ||
      call.String("window").empty() || call.String("profileId").empty() ||
      !call.args().FindDouble("createdAt") || call.String("tab").empty() ||
      call.String("document").empty() ||
      (args->Find("include_bodies") && !args->FindBool("include_bodies")) ||
      solara::Running().contains(lease) ||
      !solara::AgentAllows(call.String("level"), call.String("command"),
                           args->FindBool("include_bodies").value_or(false)))
    return call.TakeReply().Error("denied");
  if (remaining_ms <= 0)
    return call.TakeReply().Error("timeout");
  if (solara::Running().size() >= 8)
    return call.TakeReply().Error("busy");
  std::string stamp;
  auto* tab = solara::Resolve(profile, tab_id, stamp);
  if (!tab || tab->GetBrowserContext() != profile ||
      stamp != call.String("document"))
    return call.TakeReply().Error("not_found");
  g_solara_devtools_may_attach = &solara::TokenClientMayAttach;
  auto work = base::MakeRefCounted<solara::Work>(tab, call, deadline, current,
                                               context);
  solara::Running().emplace(lease, work);
  work->Admit();
}

extern "C" AC_ENGINE_EXPORT void ac_agent_cancel_v1(const char* lease) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  if (!lease)
    return;
  auto it = solara::Running().find(lease);
  if (it != solara::Running().end())
    it->second->Stop(false);
}

#include <algorithm>
#include <limits>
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
#include "chrome/browser/solara/ac_agent_recording.h"
#include "chrome/browser/solara/ac_engine.h"
#include "chrome/browser/ui/browser_window/public/browser_window_interface.h"
#include "chrome/browser/ui/browser_window/public/global_browser_collection.h"
#include "chrome/browser/ui/tabs/tab_strip_model.h"
#include "components/sessions/content/session_tab_helper.h"
#include "components/sessions/core/session_id.h"
#include "components/tabs/public/tab_interface.h"
#include "content/public/browser/browser_thread.h"
#include "content/public/browser/child_process_security_policy.h"
#include "content/public/browser/devtools_agent_host.h"
#include "content/public/browser/devtools_agent_host_client.h"
#include "content/public/browser/global_routing_id.h"
#include "content/public/browser/navigation_controller.h"
#include "content/public/browser/navigation_handle.h"
#include "content/public/browser/render_frame_host.h"
#include "content/public/browser/render_process_host.h"
#include "content/public/browser/render_widget_host.h"
#include "content/public/browser/render_widget_host_view.h"
#include "content/public/browser/weak_document_ptr.h"
#include "content/public/browser/web_contents.h"
#include "content/public/browser/web_contents_observer.h"
#include "extensions/browser/process_map.h"
#include "extensions/browser/script_injection_tracker.h"
#include "third_party/blink/public/common/web_preferences/web_preferences.h"
#include "ui/gfx/geometry/rect.h"
#include "ui/gfx/geometry/size.h"
#include "url/gurl.h"
#include "url/origin.h"
#include "solara/core/ac_hooks.h"  // nogncheck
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

bool IsPrivilegedContents(content::WebContents* contents) {
  if (!contents) {
    return true;
  }
  BrowserWindowInterface* browser =
      GlobalBrowserCollection::GetInstance()->FindBrowserWithTab(contents);
  if (!browser) {
    return true;
  }
  return g_solara_hidden_from_extensions &&
         g_solara_hidden_from_extensions(browser);
}

bool IsWebProcess(content::RenderProcessHost* process) {
  if (!process) {
    return false;
  }
  if (content::ChildProcessSecurityPolicy::GetInstance()->HasWebUIBindings(
          process->GetID())) {
    return false;
  }
  extensions::ProcessMap* extension_processes =
      extensions::ProcessMap::Get(process->GetBrowserContext());
  return extension_processes && !extension_processes->Contains(process->GetID());
}

bool AgentWebFrame(content::RenderFrameHost* frame) {
  if (!frame || !g_solara_hidden_from_extensions ||
      IsPrivilegedContents(content::WebContents::FromRenderFrameHost(frame)) ||
      !IsWebProcess(frame->GetProcess()) || !frame->IsActive() ||
      !frame->IsRenderFrameLive() || frame->IsErrorDocument() ||
      !frame->GetLastCommittedURL().SchemeIsHTTPOrHTTPS()) {
    return false;
  }
  const auto& origin = frame->GetLastCommittedOrigin();
  return !origin.opaque() &&
         (origin.scheme() == "http" || origin.scheme() == "https");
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
            stamp = "agent5:" + base::NumberToString(browser->GetSessionID().id()) + ":" +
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
       ac_agent_current_t current, void* context, int recording_fd)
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
        reply_(call.TakeReply()),
        recording_(recording_fd) {}

  bool MayInput(content::RenderFrameHost* frame) {
    if (!frame || frame != document_.AsRenderFrameHostIfValid() || stopped_)
      return false;
    if (pending_effect_ == kUp)
      return SameDocument() && InputReady();
    if (!Approved() || stopped_ || !InputReady())
      return false;
    down_sent_ = pending_effect_ == kDown;
    return true;
  }

  void Admit() {
    auto admission = Queue().Enter(session_, lease_);
    if (admission == AgentQueue::Admission::kBusy)
      return Fail("busy");
    if (!Approved() || stopped_)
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
    if ((args.Find("duration_ms") && !args.FindInt("duration_ms")) ||
        !AgentDuration(command_, duration_))
      return Fail("invalid_arguments");
    if (Sampling() && base::TimeTicks::Now() + base::Milliseconds(duration_) >= deadline_)
      return Fail("timeout");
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
    if (Recording() && !Exclusive())
      return Fail("shared_renderer");
    if (!host->AttachClient(this))
      return Stop(false);
    if (stopped_) {
      host->DetachClient(this);
      return;
    }
    host_ = host;
    timeout_.Start(FROM_HERE, deadline_ - base::TimeTicks::Now(),
                   base::BindOnce(&Work::Expired, weak_.GetWeakPtr()));
    if (Recording()) {
      if (!recording_.ready())
        return Fail("recording_failed");
      if (command_ == "heap_snapshot")
        return Send(kEnable, "HeapProfiler.enable", {});
      return Send(kEnable, "Profiler.enable", {});
    }
    if (command_ == "page_memory") {
      strict_document_ = true;
      expression_ = "document.getElementsByTagName('*').length";
      return IsolatedWorld();
    }
    if (command_ == "back_tab" || command_ == "forward_tab") {
      if (!args.empty() || !Approved() || stopped_)
        return Stop(false);
      auto& history = web_contents()->GetController();
      bool back = command_ == "back_tab";
      const int offset = back ? -1 : 1;
      if (!history.CanGoToOffset(offset))
        return Fail(back ? "no_back" : "no_forward");
      acted_ = true;
      left_ = true;
      history.GoToOffset(offset);
      return Stop(true);
    }
    if (command_ == "protected_viewport") {
      if (!args.empty())
        return Fail("invalid_arguments");
      return Send(kArtifact, "Page.captureAgentViewport", {});
    }
    if (command_ == "print_pdf") {
      auto pages = AgentPages(args);
      if (!pages)
        return Fail("invalid_arguments");
      base::DictValue params;
      params.Set("pageRanges", *pages);
      params.Set("printBackground", true);
      params.Set("transferMode", "ReturnAsBase64");
      return Send(kArtifact, "Page.printToPDF", std::move(params));
    }
    if (command_ == "capture_page" || command_ == "capture_element" ||
        command_ == "send_mouse") {
      if (command_ == "capture_page" && !args.empty())
        return Fail("invalid_arguments");
      return Send(kMetrics, "Page.getLayoutMetrics", {});
    }
    if (command_ == "send_keys") {
      if (!AgentKeys(args))
        return Fail("invalid_arguments");
      return Input();
    }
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
    strict_document_ = command_ == "list_elements" || command_ == "probe_element" ||
                       (command_ == "type_text" && args.Find("position"));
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
    IsolatedWorld();
  }

  void IsolatedWorld() {
    base::DictValue params;
    params.Set("frameId", frame_);
    params.Set("worldName", "SolaraAgentTools");
    return Send(2, "Page.createIsolatedWorld", std::move(params));
  }

  void Cancel() {
    if (stopped_ || cancelled_)
      return;
    if (pending_effect_ == kArtifact && command_ == "print_pdf" && Live()) {
      cancelled_ = true;
      return PostError();
    }
    Stop(false);
  }

  void Stop(bool success) {
    if (stopped_)
      return;
    scoped_refptr<Work> hold(this);
    if (MustFinishEffect()) {
      if (!cancelled_) {
        cancelled_ = true;
        PostError();
        if (pending_effect_ == kDown && down_sent_)
          ReleaseInput();
      }
      return;
    }
    stopped_ = true;
    weak_.InvalidateWeakPtrs();
    timeout_.Stop();
    sample_.Stop();
    if (auto host = std::move(host_))
      host->DetachClient(this);
    if (pending_effect_ == kArtifact &&
        (command_ == "capture_page" || command_ == "capture_element"))
      RestoreCapture();
    success = success && ((acted_ && !strict_document_) || Approved());
    if (success && Recording() && !Exclusive()) {
      success = false;
      error_ = "shared_renderer";
    }
    if (success && command_ == "page_memory" && !Exclusive()) {
      if (auto* counts = value_.GetDict().FindDict("value"))
        counts->Remove("listeners");
    }
    Observe(nullptr);
    Running().erase(lease_);
    auto next = Queue().Leave(session_, lease_);
    if (auto it = Running().find(next); it != Running().end()) {
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE, base::BindOnce(&Work::Start, it->second->weak_.GetWeakPtr()));
    }
    if (cancelled_)
      return;
    if (!success)
      return PostError();
    base::DictValue result;
    if (value_.is_dict() && command_ != "evaluate") {
      result = std::move(value_).TakeDict();
    } else if (!artifact_.empty()) {
      result.Set("mimeType", command_ == "print_pdf" ? "application/pdf" : "image/png");
      result.Set("data", std::move(artifact_));
    } else if (Sampling()) {
      result.Set("coverageMs", duration_);
      result.Set("overflow", counts_.overflow);
      result.Set("incomplete", counts_.incomplete + counts_.reading +
                                   static_cast<int>(pending_.size()));
      result.Set(command_ == "console" ? "messages" : "requests",
                 std::move(rows_));
    } else if (command_ == "evaluate" || command_ == "probe_element")
      result.Set("value", std::move(value_));
    else
      result.Set("success", true);
    reply_.Send(std::move(result));
  }

 private:
  friend class base::RefCounted<Work>;
  ~Work() override = default;

  enum { kMetrics = 4, kArtifact, kDown, kUp, kMove, kCounters,
         kEnable, kStartProfiler, kFinishRecording, kEnableCounters };

  bool Recording() const {
    return command_ == "heap_snapshot" || command_ == "cpu_profile";
  }

  bool Exclusive() const {
    auto* main = document_.AsRenderFrameHostIfValid();
    auto* process = main ? main->GetProcess() : nullptr;
    return process && web_contents() && main == web_contents()->GetPrimaryMainFrame() &&
           process->GetBrowserContext() == web_contents()->GetBrowserContext() &&
           IsWebProcess(process) && process->SoleRecordingTarget(main) &&
           !extensions::ScriptInjectionTracker::HasOtherScripts(
               *process, kBundledContentBlockerId);
  }

  void StopProfiler() {
    Send(kFinishRecording, "Profiler.stop", {});
  }

  void RecordingResponse(int id, const base::DictValue* result) {
    if (!Exclusive())
      return Fail("shared_renderer");
    if (!result || id != expected_)
      return Fail("recording_failed");
    expected_ = 0;
    const bool heap = command_ == "heap_snapshot";
    if (id == kEnable) {
      if (heap)
        return Send(kFinishRecording, "HeapProfiler.takeHeapSnapshot", {});
      return Send(kStartProfiler, "Profiler.start", {});
    }
    if (id == kStartProfiler && !heap) {
      auto delay = base::Seconds(args_.FindInt("seconds").value());
      if (base::TimeTicks::Now() + delay >= deadline_)
        return Fail("timeout");
      sample_.Start(FROM_HERE, delay,
                    base::BindOnce(&Work::StopProfiler, weak_.GetWeakPtr()));
      return;
    }
    if (id != kFinishRecording)
      return Fail("recording_failed");
    std::string summary;
    if (heap) {
      auto header = base::JSONReader::ReadDict(recording_.SnapshotHeader(),
                                               base::JSON_PARSE_RFC);
      const auto* snapshot = header ? header->FindDict("snapshot") : nullptr;
      if (!snapshot || !snapshot->FindDict("meta") ||
          snapshot->FindInt("node_count").value_or(0) <= 0 ||
          snapshot->FindInt("edge_count").value_or(0) <= 0)
        return Fail("recording_failed");
      summary = "V8 heap snapshot · " +
                base::NumberToString(*snapshot->FindInt("node_count")) + " nodes, " +
                base::NumberToString(*snapshot->FindInt("edge_count")) + " edges, " +
                base::NumberToString(recording_.bytes()) + " file bytes";
    } else {
      const auto* profile = result->FindDict("profile");
      if (!profile || !profile->FindList("nodes") || !profile->FindList("samples") ||
          !profile->FindDouble("startTime") || !profile->FindDouble("endTime"))
        return Fail("recording_failed");
      auto json = base::WriteJson(*profile);
      if (!json || !recording_.Append(*json))
        return Fail("recording_failed");
      summary = "CPU profile · " +
                base::NumberToString(profile->FindList("samples")->size()) +
                " samples, " + base::NumberToString(profile->FindList("nodes")->size()) +
                " call tree nodes in " +
                base::NumberToString(args_.FindInt("seconds").value()) + " seconds";
    }
    value_ = base::Value(base::DictValue().Set("summary", summary));
    Stop(true);
  }

  void RecordingMessage(std::string_view message) {
    scoped_refptr<Work> hold(this);
    if (recording_failed_)
      return;
    auto reject = [&](std::string reason) {
      recording_failed_ = true;
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE, base::BindOnce(&Work::Fail, weak_.GetWeakPtr(), std::move(reason)));
    };
    const bool heap = command_ == "heap_snapshot";
    if (message.size() > (heap ? 8 : 32) * 1024 * 1024)
      return reject("too_large");
    auto data = base::JSONReader::ReadDict(message, base::JSON_PARSE_RFC);
    if (!data || data->Find("sessionId"))
      return reject("recording_failed");
    if (data->Find("id")) {
      base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
          FROM_HERE, base::BindOnce(&Work::Response, weak_.GetWeakPtr(),
                                    std::move(*data)));
      return;
    }
    auto* method = data->FindString("method");
    if (!method || *method != "HeapProfiler.addHeapSnapshotChunk")
      return;
    auto* chunk = data->FindStringByDottedPath("params.chunk");
    if (!heap || expected_ != kFinishRecording || !chunk || chunk->empty())
      return reject("recording_failed");
    if (!Approved() || stopped_)
      return reject("denied");
    if (!Exclusive())
      return reject("shared_renderer");
    if (chunk->size() > recording_.remaining())
      return reject("too_large");
    if (!recording_.Append(*chunk))
      return reject("recording_failed");
  }

  bool MustFinishEffect() const {
    return (pending_effect_ == kDown || pending_effect_ == kUp) && host_ &&
           base::TimeTicks::Now() < deadline_ && SameDocument();
  }

  void RestoreCapture() {
    auto* tab = web_contents();
    if (!tab || tab->IsBeingDestroyed())
      return;
    auto prefs = tab->GetOrCreateWebPreferences();
    if (prefs.hide_scrollbars != hide_scrollbars_ ||
        prefs.record_whole_document != record_whole_document_) {
      prefs.hide_scrollbars = hide_scrollbars_;
      prefs.record_whole_document = record_whole_document_;
      tab->SetWebPreferences(prefs);
    }
    auto* frame = content::RenderFrameHost::FromID(capture_frame_);
    if (auto* view = frame ? frame->GetView() : nullptr)
      view->SetSize(capture_size_);
  }

  void PostError() {
    base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(
            [](Reply reply, std::string error) { reply.Error(error); },
            std::move(reply_), std::move(error_)));
  }

  bool SameDocument() const {
    auto* tab = web_contents();
    auto* frame = document_.AsRenderFrameHostIfValid();
    return tab && !tab->IsBeingDestroyed() && !tab->IsCrashed() &&
           !tab->WasDiscarded() && frame && frame == tab->GetPrimaryMainFrame() &&
           AgentWebFrame(frame);
  }

  bool InputReady() const {
    auto* tab = tabs::TabInterface::MaybeGetFromContents(web_contents());
    auto* view = web_contents()->GetRenderWidgetHostView();
    return tab && tab->IsActivated() && tab->IsVisible() && !tab->IsBlocked() &&
           tab->CanShowModalUI() && !web_contents()->IsShowingContextMenu() &&
           web_contents()->GetFocusedFrame() == document_.AsRenderFrameHostIfValid() &&
           view && view->HasFocus() && !view->IsPointerLocked() &&
           web_contents()->GetPopupWidgets().empty() &&
           !solaracore::AgentInputBlocked(web_contents());
  }

  std::string_view InputMethod() const {
    return command_ == "send_keys" ? "Input.dispatchKeyEvent" : "Input.dispatchMouseEvent";
  }

  void Input() {
    if (!InputReady())
      return Fail("busy");
    base::DictValue params;
    if (command_ == "send_keys") {
      const auto& key = (*args_.FindList("keys"))[field_++].GetString();
      params.Set("key", key);
      params.Set("code", key);
      params.Set("windowsVirtualKeyCode", AgentKeyCode(key));
      params.Set("modifiers", args_.FindBool("shift").value_or(false) ? 8 : 0);
      params.Set("type", "rawKeyDown");
    } else {
      params.Set("x", *args_.FindInt("x"));
      params.Set("y", *args_.FindInt("y"));
      if (*args_.FindString("action") == "move") {
        params.Set("type", "mouseMoved");
        return Send(kMove, InputMethod(), std::move(params));
      }
      params.Set("type", "mousePressed");
      params.Set("button", "left");
      params.Set("buttons", 1);
      params.Set("clickCount", 1);
    }
    down_sent_ = false;
    release_ = params.Clone();
    release_.Set("type", command_ == "send_keys" ? "keyUp" : "mouseReleased");
    if (command_ == "send_mouse")
      release_.Set("buttons", 0);
    Send(kDown, InputMethod(), std::move(params));
  }

  void ReleaseInput() {
    pending_effect_ = 0;
    if (!down_sent_ || !SameDocument())
      return Stop(false);
    Send(kUp, InputMethod(), std::move(release_));
  }

  void Capture(const base::DictValue* element) {
    auto* widget = web_contents()->GetPrimaryMainFrame()->GetRenderWidgetHost();
    auto* view = widget ? widget->GetView() : nullptr;
    if (!view || view != web_contents()->GetRenderWidgetHostView() ||
        view->GetViewBounds().IsEmpty() || !view->IsShowing() ||
        web_contents()->GetVisibility() != content::Visibility::VISIBLE)
      return Fail("busy");
    const double scale = widget->GetDeviceScaleFactor();
    capture_size_ = view->GetViewBounds().size();
    auto clip = AgentClip(metrics_, element, scale);
    if (!clip || !AgentPixels(capture_size_.width(), capture_size_.height(), scale))
      return Fail("too_large");
    capture_frame_ = web_contents()->GetPrimaryMainFrame()->GetGlobalId();
    const auto& prefs = web_contents()->GetOrCreateWebPreferences();
    hide_scrollbars_ = prefs.hide_scrollbars;
    record_whole_document_ = prefs.record_whole_document;
    base::DictValue params;
    params.Set("clip", std::move(*clip));
    params.Set("format", "png");
    params.Set("fromSurface", true);
    params.Set("captureBeyondViewport", true);
    Send(kArtifact, "Page.captureScreenshot", std::move(params));
  }

  bool Sampling() const {
    return command_ == "console" || command_ == "network";
  }

  void RejectSample(std::string error) {
    if (stopped_ || sample_failed_)
      return;
    sample_failed_ = true;
    sample_.Stop();
    base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
        FROM_HERE, base::BindOnce(&Work::Fail, weak_.GetWeakPtr(), std::move(error)));
  }

  void FinishSample() {
    if (base::TimeTicks::Now() < until_) {
      sample_.Start(FROM_HERE, until_ - base::TimeTicks::Now(),
                    base::BindOnce(&Work::FinishSample, weak_.GetWeakPtr()));
      return;
    }
    Stop(true);
  }

  void Fail(std::string error) {
    error_ = std::move(error);
    Stop(false);
  }

  void Expired() {
    Fail(base::TimeTicks::Now() >= deadline_ ? "timeout" : "busy");
  }

  bool Approved() const {
    if (cancelled_ || !Live() ||
        !current_(context_data_, window_.c_str(), profile_id_.c_str(), created_at_,
                  key_.c_str()) || cancelled_ || !Live())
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
    return base::TimeTicks::Now() < deadline_ && SameDocument() &&
           !web_contents()->GetController().GetPendingEntry();
  }

  bool MayAttachToURL(const GURL& url, bool webui) override {
    return !webui && url.SchemeIsHTTPOrHTTPS() && Live();
  }
  bool MayAttachToRenderFrameHost(content::RenderFrameHost* frame) override {
    return frame == document_.AsRenderFrameHostIfValid() && Live();
  }
  bool IsTrusted() override { return Recording(); }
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
    if (!acted_ || strict_document_)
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
    if (Sampling() && id >= 10 &&
        (sample_failed_ || base::TimeTicks::Now() >= until_))
      return;
    if (!host_ || (id == kUp ? !SameDocument() : !Approved()) || stopped_)
      return Stop(false);
    if (Recording()) {
      if (!Exclusive())
        return Fail("shared_renderer");
      expected_ = id;
    }
    base::DictValue message;
    message.Set("id", id);
    message.Set("method", method);
    message.Set("params", std::move(params));
    auto json = base::WriteJson(message);
    if (!json)
      return Stop(false);
    if (id == kArtifact || id == kDown || id == kUp)
      pending_effect_ = id;
    scoped_refptr<Host> host = host_;
    host->DispatchProtocolMessage(this, base::as_byte_span(*json));
  }

  void DispatchProtocolMessage(Host* host,
                               base::span<const uint8_t> bytes) override {
    if (stopped_ || host != host_.get())
      return;
    auto message = base::as_string_view(bytes);
    if (Recording())
      return RecordingMessage(message);
    if (Sampling()) {
      if (sample_failed_)
        return;
      if (!until_.is_null() && base::TimeTicks::Now() >= until_)
        return;
      if (!counts_.AcceptMessage(message.size()))
        return RejectSample("too_large");
      scoped_refptr<Work> hold(this);
      if (!Approved() || stopped_)
        return RejectSample("denied");
    }
    const bool artifact =
        pending_effect_ == kArtifact && message.starts_with(R"({"id":5,)");
    const size_t limit = artifact ? kAgentEncodedBytes + 1024 : 2 * 1024 * 1024;
    auto data = message.size() <= limit && !(artifact && cancelled_)
                    ? base::JSONReader::ReadDict(message, base::JSON_PARSE_RFC)
                    : std::nullopt;
    if (!data) {
      if (Sampling())
        return RejectSample("too_large");
      if (artifact || (command_ == "evaluate" && AgentEvaluationReply(message))) {
        if (artifact)
          pending_effect_ = 0;
        std::string error = message.size() > (artifact ? limit : kAgentBytes)
                                ? "too_large" : "denied";
        base::SingleThreadTaskRunner::GetCurrentDefault()->PostTask(
            FROM_HERE, base::BindOnce(&Work::Fail, weak_.GetWeakPtr(),
                                      std::move(error)));
      }
      return;
    }
    if (data->Find("sessionId"))
      return;
    if (Sampling() && data->FindInt("id") == 1 && data->FindDict("result")) {
      started_ = base::Time::Now().InMillisecondsFSinceUnixEpochIgnoringNull();
      until_ = base::TimeTicks::Now() + base::Milliseconds(duration_);
      if (until_ >= deadline_)
        return RejectSample("timeout");
      sample_.Start(FROM_HERE, until_ - base::TimeTicks::Now(),
                    base::BindOnce(&Work::FinishSample, weak_.GetWeakPtr()));
      return;
    }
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
    if (command_ == "network" && !until_.is_null())
      Network(*method, *params);
  }

  void Evaluate() {
    if (command_ == "fill_form") {
      base::DictValue args;
      if (!field_) {
        base::ListValue selectors;
        for (const auto& field : fields_) {
          const auto* entry = field.GetIfDict();
          const auto* selector = entry ? entry->FindString("selector") : nullptr;
          if (!selector || !entry->FindString("value"))
            return Fail("invalid_arguments");
          selectors.Append(*selector);
        }
        args.Set("selectors", std::move(selectors));
      }
      base::ListValue next;
      next.Append(std::move(fields_[field_++]));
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
    acted_ = !stopped_ && command_ != "evaluate" && command_ != "capture_element" &&
             command_ != "page_memory";
  }

  void Response(base::DictValue data) {
    int id = data.FindInt("id").value_or(0);
    scoped_refptr<Work> hold(this);
    if (id == kDown) {
      if (pending_effect_ != kDown)
        return;
      if (!data.FindDict("result") || !Approved()) {
        Stop(false);
        if (stopped_ || pending_effect_ != kDown)
          return;
      }
      return ReleaseInput();
    }
    if (id == kArtifact || id == kUp) {
      if (pending_effect_ != id)
        return;
      pending_effect_ = 0;
    }
    if (!(acted_ && id == 3 && !strict_document_) && (!Approved() || stopped_))
      return Stop(false);
    const auto* result = data.FindDict("result");
    if (Recording()) {
      if (!recording_failed_)
        RecordingResponse(id, result);
      return;
    }
    if (command_ == "page_memory" && id == kEnableCounters) {
      if (!result || !Exclusive())
        return Stop(true);
      return Send(kCounters, "Performance.getMetrics", {});
    }
    if (command_ == "page_memory" && id == kCounters) {
      auto* counts = value_.is_dict() ? value_.GetDict().FindDict("value") : nullptr;
      if (!counts)
        return Stop(false);
      const auto* metrics = result ? result->FindList("metrics") : nullptr;
      if (metrics && Exclusive()) {
        for (const auto& metric : *metrics) {
          const auto* entry = metric.GetIfDict();
          const auto* name = entry ? entry->FindString("name") : nullptr;
          if (!name || *name != "JSEventListeners")
            continue;
          const auto count = entry->FindDouble("value");
          if (count && *count >= 0 && *count <= std::numeric_limits<int>::max() &&
              static_cast<int>(*count) == *count)
            counts->Set("listeners", static_cast<int>(*count));
          break;
        }
      }
      return Stop(true);
    }
    if (id >= 10) {
      size_t index = id - 10;
      if (!bodies_ || index >= rows_.size() || !counts_.reading)
        return;
      --counts_.reading;
      ++counts_.incomplete;
      if (!result)
        return;
      const auto* text = result->FindString("body");
      auto encoded = result->FindBool("base64Encoded");
      if (!text || !encoded)
        return;
      std::string decoded;
      if (*encoded) {
        if (text->size() > ((kAgentBytes + 2) / 3) * 4 ||
            !base::Base64Decode(*text, &decoded))
          return;
        text = &decoded;
      }
      if (auto body = AgentBody(*text, mime_[index])) {
        --counts_.incomplete;
        AddBody(rows_[index].GetDict(), "responseBody", std::move(*body));
      }
      return;
    }
    if (id == kArtifact && command_ == "protected_viewport" && !result)
      return Fail("unsafe_capture");
    if (id == 3 && result && result->Find("exceptionDetails"))
      return Fail("invalid_arguments");
    if (!result || result->Find("exceptionDetails"))
      return Stop(id == 3 && !result && LeftAfterActing());
    if (id == kArtifact) {
      auto* encoded = data.FindStringByDottedPath("result.data");
      if (!encoded || result->Find("stream") ||
          !AgentArtifact(*encoded, command_ == "print_pdf"))
        return Fail("too_large");
      artifact_ = std::move(*encoded);
      return Stop(true);
    }
    if (id == kUp || id == kMove) {
      if (command_ == "send_keys" && field_ < args_.FindList("keys")->size())
        return Input();
      return Stop(true);
    }
    if (id == kMetrics) {
      if (command_ == "send_mouse") {
        const auto* viewport = result->FindDict("cssVisualViewport");
        if (!viewport ||
            !AgentMouse(args_, viewport->FindDouble("clientWidth").value_or(0),
                        viewport->FindDouble("clientHeight").value_or(0)))
          return Fail("invalid_arguments");
        return Input();
      }
      metrics_ = result->Clone();
      if (command_ == "capture_page")
        return Capture(nullptr);
      auto expression = AgentExpression(command_, args_);
      if (!expression)
        return Fail("invalid_arguments");
      expression_ = std::move(*expression);
      return IsolatedWorld();
    }
    if (id == 1) {
      if (Sampling())
        return Stop(false);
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
      if (command_ == "page_memory") {
        auto elements = object->FindInt("value");
        if (!elements || *elements < 0)
          return Fail("page_error");
        base::DictValue counts;
        counts.Set("elements", *elements);
        value_ = base::Value(base::DictValue().Set("value", std::move(counts)));
        if (Exclusive())
          return Send(kEnableCounters, "Performance.enable", {});
        return Stop(true);
      }
      if (command_ != "evaluate") {
        const auto* value = object->FindDict("value");
        if (value && (value->FindDict("matches") || command_ == "list_elements")) {
          if (!Approved() || stopped_)
            return Stop(false);
          value_ = base::Value(value->Clone());
          return Stop(true);
        }
        if (const auto* status = object->FindString("value");
            status && (*status == "busy" || *status == "stale_ref" ||
                       *status == "not_checkable" || *status == "no_match" ||
                       *status == "no_scroll" || *status == "no_option"))
          return Fail(*status);
        if (command_ == "probe_element") {
          auto matched = object->FindBool("value");
          if (!matched)
            return Fail("invalid_arguments");
          value_ = base::Value(*matched);
          return Stop(true);
        }
      }
      if (command_ == "capture_element") {
        const auto* box = object->FindDict("value");
        if (!box)
          return Fail("invalid_arguments");
        return Capture(box);
      }
      if (command_ != "evaluate") {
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
               !until_.is_null() && context_ > 0 &&
               params.FindInt("executionContextId") == context_ &&
               params.FindDouble("timestamp").value_or(0) >= started_) {
      if (!counts_.BeginRow(rows_.size()))
        return;
      const auto* args = params.FindList("args");
      const auto* level = params.FindString("type");
      auto previews = args ? AgentPreviews(*args) : std::nullopt;
      if (!previews || !level || level->empty() || level->size() > 32) {
        ++counts_.overflow;
        return;
      }
      base::DictValue row;
      row.Set("sequence", counts_.sequence);
      row.Set("level", *level);
      row.Set("args", std::move(*previews));
      if (Reserve(row))
        rows_.Append(std::move(row));
    }
  }

  bool Reserve(const base::DictValue& data) {
    auto encoded = base::WriteJson(data);
    return counts_.Reserve(encoded ? encoded->size() + 1 : 2097153);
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
      counts_.incomplete += static_cast<int>(pending_.erase(*id));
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
      if (method == "Network.loadingFailed") {
        row.Set("failed", true);
        ++counts_.incomplete;
      }
      if (method == "Network.loadingFinished") {
        if (auto size = params.FindDouble("encodedDataLength");
            size && *size >= 0)
          row.Set("size", *size);
        if (bodies_ && AgentTextType(mime_[index]) && counts_.BeginBody()) {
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
    if (method != "Network.requestWillBeSent")
      return;
    auto row = AgentRequest(params, frame_, continuation);
    if (!row || !counts_.BeginRow(rows_.size()))
      return;
    row->Set("sequence", counts_.sequence);
    if (!Reserve(*row) || !counts_.Reserve(640))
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
      else if (request.FindBool("hasPostData").value_or(false) && AgentTextType(type))
        ++counts_.incomplete;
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
  AgentRecording recording_;
  int expected_ = 0;
  bool recording_failed_ = false;
  scoped_refptr<Host> host_;
  base::CallbackListSubscription detach_;
  base::CallbackListSubscription discard_;
  base::OneShotTimer timeout_;
  base::OneShotTimer sample_;
  int pending_effect_ = 0;
  bool cancelled_ = false;
  bool down_sent_ = false;
  base::DictValue release_;
  content::GlobalRenderFrameHostId capture_frame_;
  gfx::Size capture_size_;
  bool hide_scrollbars_ = false;
  bool record_whole_document_ = false;
  base::DictValue metrics_;
  std::string artifact_;
  bool stopped_ = false;
  bool acted_ = false;
  bool strict_document_ = false;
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
  bool sample_failed_ = false;
  AgentSample counts_;
  base::TimeTicks until_;
  base::WeakPtrFactory<Work> weak_{this};
};

}

bool AgentMayInput(content::DevToolsAgentHostClient* client,
                   content::RenderFrameHost* frame) {
  for (const auto& [lease, work] : Running()) {
    if (client == work.get()) {
      scoped_refptr<Work> hold = work;
      return hold->MayInput(frame);
    }
  }
  return true;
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
  if (!solara::AgentProtocol(call.args()))
    return call.TakeReply().Error("unsupported");
  auto* profile = call.profile();
  int id = call.args().FindInt("tabId").value_or(-1);
  std::string stamp;
  if (id <= 0 || !profile->IsRegularProfile() || profile->IsOffTheRecord() ||
      profile->ShutdownStarted() || !solara::Resolve(profile, id, stamp))
    return call.TakeReply().Error("not_found");
  call.TakeReply().Send(base::DictValue().Set("document", stamp));
}

static void StartAgentTool(std::optional<int> recording_fd,
    const char* profile_dir, const char* args_json, int remaining_ms,
    ac_agent_current_t current, ac_engine_reply_t reply, void* context) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  const auto began = base::TimeTicks::Now();
  solara::Call call(profile_dir, args_json, reply, context);
  if (!call)
    return;
  if (!solara::AgentProtocol(call.args()))
    return call.TakeReply().Error("unsupported");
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
                           args->FindBool("include_bodies").value_or(false),
                           args->Find("position") != nullptr))
    return call.TakeReply().Error("denied");
  const bool heap = call.String("command") == "heap_snapshot";
  const bool cpu = call.String("command") == "cpu_profile";
  if (recording_fd.has_value() != (heap || cpu))
    return call.TakeReply().Error("denied");
  if (((heap || call.String("command") == "page_memory") && !args->empty()) ||
      (cpu && (args->size() != 1 || args->FindInt("seconds").value_or(0) < 1 ||
               args->FindInt("seconds").value_or(0) > 25)))
    return call.TakeReply().Error("invalid_arguments");
  if (remaining_ms <= 0)
    return call.TakeReply().Error("timeout");
  if (solara::Running().size() >= 8)
    return call.TakeReply().Error("busy");
  std::string stamp;
  auto* tab = solara::Resolve(profile, tab_id, stamp);
  if (!tab || tab->GetBrowserContext() != profile ||
      stamp != call.String("document"))
    return call.TakeReply().Error("not_found");
  g_solara_devtools_may_attach = [](content::DevToolsAgentHostClient* client,
                                    content::DevToolsAgentHost* host) {
    solara::YieldAgentTab(client, host);
    return true;
  };
  if (call.String("command") == "send_keys" || call.String("command") == "send_mouse")
    g_solara_devtools_may_input = &solara::AgentMayInput;
  auto deadline = began + base::Milliseconds(std::min(
      remaining_ms, solara::AgentDeadlineMs(call.String("command"))));
  auto work = base::MakeRefCounted<solara::Work>(tab, call, deadline, current,
                                               context, recording_fd.value_or(-1));
  solara::Running().emplace(lease, work);
  work->Admit();
}

extern "C" AC_ENGINE_EXPORT void ac_agent_tools_v2(
    const char* profile_dir, const char* args_json, int remaining_ms,
    ac_agent_current_t current, ac_engine_reply_t reply, void* context) {
  StartAgentTool(std::nullopt, profile_dir, args_json, remaining_ms, current, reply, context);
}

extern "C" AC_ENGINE_EXPORT void ac_agent_record_v1(
    int fd, const char* profile_dir, const char* args_json, int remaining_ms,
    ac_agent_current_t current, ac_engine_reply_t reply, void* context) {
  StartAgentTool(fd, profile_dir, args_json, remaining_ms, current, reply, context);
}

extern "C" AC_ENGINE_EXPORT void ac_agent_cancel_v1(const char* lease) {
  DCHECK_CURRENTLY_ON(content::BrowserThread::UI);
  if (!lease)
    return;
  auto it = solara::Running().find(lease);
  if (it != solara::Running().end())
    it->second->Cancel();
}

#ifndef SOLARA_CORE_AC_CONTENT_HOOKS_H_
#define SOLARA_CORE_AC_CONTENT_HOOKS_H_

#include <stddef.h>
#include <stdint.h>

#include <array>
#include <memory>
#include <optional>
#include <string>
#include <string_view>

#include "base/containers/flat_map.h"
#include "base/functional/callback_forward.h"
#include "base/values.h"
#include "extensions/common/extension_id.h"
#include "third_party/blink/public/common/helium_noise/noise_token.h"

class GURL;

namespace content {
class BrowserContext;
class DevToolsAgentHost;
class DevToolsAgentHostClient;
class DevToolsSocketFactory;
class RenderFrameHost;
class WebContents;

extern bool g_solara_opacity_from_default_color;

bool SolaraHasAccessedInitialMainDocument(WebContents* contents);

bool SolaraMainFrameHandlesEnterPictureInPicture(WebContents* contents);
}

namespace crypto::apple {
class KeychainV2;
}

class SessionID;

namespace sessions {
class LiveTab;
}

namespace extensions {
struct WebRequestInfo;
namespace declarative_net_request {
struct RequestAction;
}
}

extern int g_solara_disk_space_check_seconds;

extern bool g_solara_auto_picture_in_picture_off;

extern bool (*g_solara_safe_storage_key_may_be_created)();

extern void (*g_solara_safe_storage_unreadable)(int status,
                                              base::OnceClosure retry);

extern crypto::apple::KeychainV2* (*g_solara_test_keychain)();

extern void (*g_solara_created_window_link)(content::WebContents* contents,
                                             bool link);

extern bool g_solara_lazy_storage_usage;

extern bool g_solara_script_loader_ready_at_once;

extern bool g_solara_scripts_wait_at_response;

extern bool g_solara_bluetooth_poll_on_demand;

extern bool g_solara_hybrid_scan_on_demand;

void SolaraSetHybridUiShown(const void* model, bool shown);

extern bool (*g_solara_restricted_component_extension)(
    const extensions::ExtensionId& extension_id);

extern bool g_solara_begin_frame_bridge;

extern void (*g_solara_initial_main_document_accessed)(
    content::WebContents* contents);

extern bool (*g_solara_live_tab_skips_restore)(sessions::LiveTab* live_tab,
                                              SessionID* source);

extern int (*g_solara_permission_tab_shown)(content::WebContents*);

extern void (*g_solara_dnr_rule_matched)(
    content::BrowserContext* browser_context,
    int tab_id,
    const extensions::declarative_net_request::RequestAction& action,
    const extensions::WebRequestInfo& request);

extern void (*g_solara_dnr_rulesets_in_force)(
    content::BrowserContext* browser_context,
    const extensions::ExtensionId& extension_id,
    bool all_loaded);

extern bool (*g_solara_devtools_token_factory)(
    const content::DevToolsSocketFactory* factory);

extern bool (*g_solara_devtools_token_accepts)(
    const content::DevToolsSocketFactory* factory,
    std::string_view token);

extern void (*g_solara_devtools_token_server)(
    const content::DevToolsSocketFactory* factory,
    std::string_view browser_path,
    int port,
    size_t connections);

extern bool (*g_solara_devtools_active_target)(
    const content::DevToolsSocketFactory* factory,
    std::string_view token,
    std::string* target_id);

extern bool (*g_solara_devtools_tabs)(
    const content::DevToolsSocketFactory* factory,
    std::string_view token,
    base::OnceCallback<void(std::optional<base::ListValue>)> callback);

class SolaraDevToolsTokenClient {
 public:
  virtual ~SolaraDevToolsTokenClient() = default;
  virtual bool FilterCommand(std::string& message, std::string* reply) = 0;
  virtual bool FilterEvent(std::string& message) = 0;
  virtual bool ShouldClose() const = 0;
  virtual bool MayAttachToURL(const GURL& url, bool is_webui) = 0;
  virtual bool MayAttachToRenderFrameHost(
      content::RenderFrameHost* render_frame_host) = 0;
};

extern std::unique_ptr<SolaraDevToolsTokenClient> (*g_solara_devtools_token_client)(
    const content::DevToolsSocketFactory* factory,
    content::DevToolsAgentHostClient* client,
    content::DevToolsAgentHost* host);

extern bool (*g_solara_devtools_may_attach)(
    content::DevToolsAgentHostClient* root_client,
    content::DevToolsAgentHost* host);

extern bool (*g_solara_devtools_may_input)(
    content::DevToolsAgentHostClient* root_client,
    content::RenderFrameHost* frame);

using SolaraNoiseTokenValues = base::flat_map<blink::HeliumNoiseFeature, uint64_t>;
using SolaraNoiseSiteSalts = base::flat_map<std::string, uint64_t>;
using SolaraNoiseSiteSecret = std::array<uint8_t, 32>;
extern bool (*g_solara_noise_tokens_load)(
    content::BrowserContext* context,
    SolaraNoiseTokenValues* tokens,
    SolaraNoiseSiteSalts* site_salts,
    std::optional<SolaraNoiseSiteSecret>* site_secret);
extern void (*g_solara_noise_tokens_store)(
    content::BrowserContext* context,
    const SolaraNoiseTokenValues& tokens,
    const SolaraNoiseSiteSalts& site_salts,
    const SolaraNoiseSiteSecret& site_secret);

#endif

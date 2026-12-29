#ifndef SOLARA_CORE_AC_HOOKS_H_
#define SOLARA_CORE_AC_HOOKS_H_

#include <memory>
#include <optional>
#include <string>

#include "solara/core/ac_content_hooks.h"
#include "base/containers/span.h"
#include "mojo/public/cpp/bindings/pending_receiver.h"
#include "third_party/blink/public/mojom/badging/badging.mojom-forward.h"
#include "base/functional/callback_forward.h"
#include "base/functional/callback_helpers.h"
#include "base/memory/scoped_refptr.h"
#include "chrome/browser/file_system_access/file_system_access_permission_request_manager.h"
#include "chrome/browser/ui/extensions/extension_popup_types.h"
#include "components/permissions/permission_prompt.h"
#include "content/public/browser/session_storage_namespace_handle.h"
#include "extensions/browser/extension_install_prompt_client.h"
#include "ui/base/resource/resource_bundle.h"

struct NavigateParams;
void SolaraNavigateWithStorage(NavigateParams* params,
                               content::SessionStorageNamespaceHandleMap storage);

class Browser;
class BrowserUiController;
class BrowserWebContentsDelegate;
class BrowserWindow;
class BrowserWindowInterface;
class DesktopBrowserWindowCapabilities;
class ExclusiveAccessManager;
class GURL;
class Profile;
class NotificationPlatformBridge;
class SkBitmap;
class UnloadController;

namespace autofill {
struct Suggestion;
}

namespace chrome {
class BrowserCommandController;
}

namespace content {
class BrowserContext;
class RenderFrameHost;
class WebContents;
class WeakDocumentPtr;
}

namespace extensions {
class Extension;
class InstallPromptData;
}

namespace media_router {
class MediaRouterUI;
}

namespace permissions {
class ChooserController;
}

namespace ui {
class Accelerator;
}

namespace url {
class Origin;
}

namespace web_app {
class AppBrowserController;
}

inline constexpr char kBundledContentBlockerId[] = "fajbdaomknpkicfjcpipdmcpoamdmilh";

extern bool g_solara_embedder;

extern bool (*g_solara_bind_tab_badge)(
    content::RenderFrameHost*,
    mojo::PendingReceiver<blink::mojom::BadgeService>*);

extern std::unique_ptr<NotificationPlatformBridge> (
    *g_solara_notification_bridge_factory)();

extern void (*g_solara_notification_provider_attempt)(const char* kind);

extern void (*g_solara_notification_quit)(base::OnceClosure continuation);

extern void (*g_solara_notification_profile_loaded)(Profile* profile);

extern ui::ResourceBundle::Delegate* g_solara_resource_bundle_delegate;

extern bool g_solara_viewless_browsers;

extern bool g_solara_skip_cpu_health_sampling;

extern BrowserWindow* (*g_solara_browser_window_factory)(Browser*);

extern bool (*g_solara_keeps_window_without_tabs)(
    const BrowserWindowInterface* browser);

extern void (*g_solara_browser_close_starting)(BrowserWindowInterface* browser);

extern bool (*g_solara_keeps_tab_on_close)(const BrowserWindowInterface* browser,
                                          content::WebContents* contents);

extern bool (*g_solara_browser_will_close_tabs)(BrowserWindowInterface* browser);

extern void (*g_solara_browser_close_cancelled)(BrowserWindowInterface* browser);

extern std::unique_ptr<BrowserWebContentsDelegate> (
    *g_solara_create_web_contents_delegate)(
    BrowserWindowInterface* browser,
    ExclusiveAccessManager& exclusive_access_manager,
    chrome::BrowserCommandController& command_controller,
    UnloadController& unload_controller,
    web_app::AppBrowserController* app_browser_controller,
    BrowserWindow& window,
    DesktopBrowserWindowCapabilities& capabilities,
    BrowserUiController& browser_ui_controller);

extern std::unique_ptr<permissions::PermissionPrompt> (
    *g_solara_create_permission_prompt)(
    content::WebContents* web_contents,
    permissions::PermissionPrompt::Delegate* delegate,
    bool* default_handling);

extern bool (*g_solara_file_system_restore_prompt)(
    const FileSystemAccessPermissionRequestManager::RequestData& request,
    base::OnceCallback<void(permissions::PermissionAction)>& callback,
    content::WebContents* web_contents);

extern bool (*g_solara_external_protocol_dialog)(
    const GURL& url,
    content::WebContents* web_contents,
    const std::optional<url::Origin>& initiating_origin,
    content::WeakDocumentPtr initiator_document,
    const std::u16string& program_name);

extern bool (*g_solara_history_eligible)(content::WebContents*);

namespace autofill {
extern void (*g_solara_autofill_suggestions_shown)(
    content::WebContents* web_contents,
    base::span<const Suggestion> suggestions);
}

extern bool (*g_solara_password_bubble)(content::WebContents* web_contents);
extern void (*g_solara_password_operation_installed)(
    content::WebContents* web_contents);

extern bool (*g_solara_device_chooser)(
    content::RenderFrameHost* requester,
    std::unique_ptr<permissions::ChooserController>* controller,
    base::ScopedClosureRunner* fullscreen_blocker,
    base::OnceClosure* close_closure);

extern bool (*g_solara_wants_cast_dialog)(content::WebContents* initiator);

extern bool (*g_solara_cast_dialog)(content::WebContents* initiator,
                                   media_router::MediaRouterUI* ui,
                                   base::ScopedClosureRunner* fullscreen_blocker);

extern bool (*g_solara_hidden_from_extensions)(
    const BrowserWindowInterface* browser);

extern bool (*g_solara_omits_from_session_service)(
    const BrowserWindowInterface* browser);

extern bool (*g_solara_extension_install_prompt)(
    Profile* profile,
    content::WebContents* parent,
    const extensions::InstallPromptData& prompt,
    extensions::ExtensionInstallPromptClient::DoneCallback* done_callback);

extern bool (*g_solara_extension_installed)(
    Profile* profile,
    scoped_refptr<const extensions::Extension> extension,
    const SkBitmap* icon);

namespace download_crx_util {
extern bool g_solara_prompts_without_tab;
}

extern bool (*g_solara_extension_side_panel)(
    BrowserWindowInterface* browser_window,
    content::WebContents* web_contents,
    const extensions::ExtensionId& extension_id,
    bool open);

extern std::optional<bool> (*g_solara_open_action_popup)(
    BrowserWindowInterface& browser,
    const extensions::Extension& extension,
    ShowPopupCallback& callback,
    std::string* error);

extern void (*g_solara_devtools_dock_changed)(BrowserWindowInterface* browser,
                                             content::WebContents* inspected,
                                             content::WebContents* devtools);

extern int (*g_solara_tab_shown_by_host)(content::WebContents*);

extern bool (*g_solara_reserved_accelerator)(const ui::Accelerator& accelerator);

extern bool (*g_solara_reserved_global_accelerator)(const ui::Accelerator& accelerator);

extern void (*g_solara_global_shortcuts_resumed)();

namespace extensions {
void SolaraReregisterGlobalCommands(content::BrowserContext* context);
}

void SolaraAutoPictureInPictureHostVisibilityChanged(
    content::WebContents* contents);

#endif

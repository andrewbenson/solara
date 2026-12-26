// Copyright 2026 Solara. Apache-2.0.

#include "chrome/browser/solara/ac_extensions_sync.h"

#include <algorithm>
#include <memory>
#include <optional>
#include <string>
#include <utility>
#include <vector>

#include "base/functional/bind.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/string_util.h"
#include "base/strings/utf_string_conversions.h"
#include "base/scoped_observation.h"
#include "base/values.h"
#include "base/uuid.h"
#include "chrome/browser/extensions/extension_util.h"
#include "chrome/browser/extensions/sync/extension_sync_util.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/ui/toolbar/toolbar_actions_model.h"
#include "components/crx_file/id_util.h"
#include "content/public/browser/browser_context.h"
#include "extensions/browser/api/management/management_api.h"
#include "extensions/browser/api/management/management_api_delegate.h"
#include "extensions/browser/disable_reason.h"
#include "extensions/browser/extension_prefs.h"
#include "extensions/browser/extension_registrar.h"
#include "extensions/browser/extension_registry.h"
#include "extensions/browser/extension_registry_observer.h"
#include "extensions/browser/extension_system.h"
#include "extensions/browser/extension_util.h"
#include "extensions/browser/pref_names.h"
#include "components/prefs/pref_service.h"
#include "components/prefs/scoped_user_pref_update.h"
#include "extensions/browser/management_policy.h"
#include "extensions/browser/pending_extension_info.h"
#include "extensions/browser/pending_extension_manager.h"
#include "extensions/browser/uninstall_reason.h"
#include "extensions/common/extension.h"
#include "extensions/common/manifest_handlers/permissions_parser.h"
#include "extensions/common/permissions/api_permission_set.h"
#include "extensions/common/permissions/permission_message_provider.h"
#include "extensions/common/permissions/permission_set.h"
#include "extensions/common/permissions/permissions_data.h"

namespace solara {
namespace {

using extensions::Extension;
using extensions::ExtensionPrefs;
using extensions::ExtensionRegistry;
namespace reason = extensions::disable_reason;

bool Syncable(content::BrowserContext* context, const Extension* extension) {
  return extension && extension->is_extension() && !extension->is_theme() &&
         extension->from_webstore() &&
         extensions::sync_util::ShouldSync(context, extension);
}

bool PendingFromSync(Profile* profile, const std::string& id) {
  const extensions::PendingExtensionInfo* info =
      extensions::PendingExtensionManager::Get(profile)->GetById(id);
  return info && info->is_from_sync();
}

const Extension* Installed(Profile* profile, const std::string& id) {
  return ExtensionRegistry::Get(profile)->GetExtensionById(
      id, ExtensionRegistry::EVERYTHING);
}

const extensions::ManagementAPIDelegate* Management(Profile* profile) {
  return extensions::ManagementAPI::GetFactoryInstance()
      ->Get(profile)
      ->GetDelegate();
}

extensions::ManagementPolicy* Policy(Profile* profile) {
  return extensions::ExtensionSystem::Get(profile)->management_policy();
}

const extensions::PermissionSet& Required(const Extension* extension) {
  return extensions::PermissionsParser::GetRequiredPermissions(extension);
}

bool Approved(Profile* profile, const Extension* extension) {
  ExtensionPrefs* prefs = ExtensionPrefs::Get(profile);
  if (prefs->HasDisableReason(extension->id(),
                              reason::DISABLE_PERMISSIONS_INCREASE)) {
    return false;
  }
  std::unique_ptr<const extensions::PermissionSet> granted =
      prefs->GetGrantedPermissions(extension->id());
  std::unique_ptr<const extensions::PermissionSet> runtime =
      prefs->GetRuntimeGrantedPermissions(extension->id());
  if (!granted) {
    granted = std::make_unique<extensions::PermissionSet>();
  }
  if (!runtime) {
    runtime = std::make_unique<extensions::PermissionSet>();
  }
  std::unique_ptr<const extensions::PermissionSet> total =
      extensions::PermissionSet::CreateUnion(*granted, *runtime);
  return !extensions::PermissionMessageProvider::Get()->IsPrivilegeIncrease(
      *total, Required(extension), extension->GetType());
}

std::string PermissionFingerprint(const Extension* extension) {
  std::vector<std::string> parts;
  for (const extensions::PermissionID& permission :
       extensions::PermissionMessageProvider::Get()->GetAllPermissionIDs(
           Required(extension), extension->GetType())) {
    parts.push_back(
        base::NumberToString(static_cast<int>(permission.id())) + ":" +
        base::UTF16ToUTF8(permission.parameter()));
  }
  std::sort(parts.begin(), parts.end());
  return base::JoinString(parts, "\n");
}

bool Pinned(Profile* profile, const std::string& id) {
  const extensions::ExtensionIdList pinned =
      ExtensionPrefs::Get(profile)->GetPinnedExtensions();
  return std::ranges::find(pinned, id) != pinned.end();
}

bool ForcePinned(Profile* profile, const std::string& id) {
  ToolbarActionsModel* model = ToolbarActionsModel::Get(profile);
  return model && model->IsActionForcePinned(id);
}

void SetPinned(Profile* profile, const std::string& id, bool pin) {
  if (ForcePinned(profile, id) || Pinned(profile, id) == pin) {
    return;
  }
  ExtensionPrefs* prefs = ExtensionPrefs::Get(profile);
  extensions::ExtensionIdList pinned = prefs->GetPinnedExtensions();
  if (pin) {
    pinned.push_back(id);
  } else {
    std::erase(pinned, id);
  }
  prefs->SetPinnedExtensions(pinned);
}

constexpr char kIntents[] = "solara.extension_intents";

bool UserIntent(extensions::UninstallReason why) {
  return why == extensions::UNINSTALL_REASON_USER_INITIATED ||
         why == extensions::UNINSTALL_REASON_MANAGEMENT_API ||
         why == extensions::UNINSTALL_REASON_CHROME_WEBSTORE;
}

class ExtensionSync : public ProfileState,
                      public extensions::ExtensionRegistryObserver {
 public:
  explicit ExtensionSync(Profile* profile) : ProfileState(profile) {
    observation_.Observe(ExtensionRegistry::Get(profile));
  }

  ~ExtensionSync() override { Release(); }

  void Intent(const std::string& id, const std::string& kind) {
    {
      ScopedDictPrefUpdate update(profile()->GetPrefs(), kIntents);
      base::DictValue item;
      item.Set("kind", kind);
      item.Set("revision", base::Uuid::GenerateRandomV4().AsLowercaseString());
      update->Set(id, std::move(item));
    }
    profile()->GetPrefs()->CommitPendingWrite();
    Emit("extensions.sync", profile(),
         base::DictValue().Set("id", id).Set("kind", kind));
  }

  base::DictValue State(const base::DictValue* saved) {
    if (saved) {
      ScopedDictPrefUpdate update(profile()->GetPrefs(), kIntents);
      for (const auto [id, revision] : *saved) {
        const auto* current = update->FindDict(id);
        const auto* token = current ? current->FindString("revision") : nullptr;
        if (token && revision.is_string() && *token == revision.GetString()) {
          update->Remove(id);
        }
      }
    }
    Profile* p = profile();
    extensions::ExtensionRegistrar* registrar =
        extensions::ExtensionRegistrar::Get(p);
    base::ListValue list;
    for (const auto& extension :
         ExtensionRegistry::Get(p)->GenerateInstalledExtensionsSet()) {
      const std::string& id = extension->id();
      const bool syncable = Syncable(p, extension.get());
      base::DictValue entry;
      entry.Set("id", id);
      entry.Set("syncable", syncable);
      if (syncable) {
        entry.Set("version", extension->version().GetString());
        entry.Set("approved", Approved(p, extension.get()));
        entry.Set("fingerprint", PermissionFingerprint(extension.get()));
        entry.Set("enabled", registrar->IsExtensionEnabled(id));
        entry.Set("userDisabled",
                  Prefs()->HasDisableReason(id, reason::DISABLE_USER_ACTION));
        entry.Set("incognito", extensions::util::IsIncognitoEnabled(id, p));
        entry.Set("pinned", Pinned(p, id));
      }
      list.Append(std::move(entry));
    }
    base::ListValue pending;
    for (const std::string& id :
         extensions::PendingExtensionManager::Get(p)
             ->GetPendingIdsForUpdateCheck()) {
      if (PendingFromSync(p, id)) {
        pending.Append(id);
      }
    }
    base::ListValue intents;
    for (const auto [id, value] : p->GetPrefs()->GetDict(kIntents)) {
      if (!value.is_dict()) {
        return base::DictValue().Set("ready", false);
      }
      auto item = value.GetDict().Clone();
      item.Set("id", id);
      intents.Append(std::move(item));
    }
    return base::DictValue()
        .Set("offersOnly", true)
        .Set("ready", extensions::ExtensionSystem::Get(p)->is_ready())
        .Set("extensions", std::move(list))
        .Set("pending", std::move(pending))
        .Set("intents", std::move(intents));
  }

  base::DictValue Apply(const std::string& id, const base::DictValue& args) {
    const base::DictValue* record = args.FindDict("record");
    if (!record) {
      return base::DictValue().Set("state", "invalid");
    }
    if (record->FindBool("removed").value_or(false)) {
      return Cancel(id);
    }
    if (const Extension* extension = Installed(profile(), id)) {
      if (profile()->GetPrefs()->GetDict(kIntents).contains(id)) {
        return base::DictValue().Set("state", "kept");
      }
      return Reconcile(extension, *record);
    }
    return base::DictValue().Set("state", "absent");
  }

 private:
  ExtensionPrefs* Prefs() { return ExtensionPrefs::Get(profile()); }

  void Release() override { observation_.Reset(); }

  void OnShutdown(ExtensionRegistry* registry) override {
    observation_.Reset();
  }

  void OnExtensionInstalled(content::BrowserContext* context,
                            const Extension* extension,
                            bool is_update) override {
    if (!is_update && Syncable(profile(), extension)) {
      Intent(extension->id(), "installed");
    }
  }

  void OnExtensionUninstalled(content::BrowserContext* context,
                              const Extension* extension,
                              extensions::UninstallReason why) override {
    if (UserIntent(why) && Syncable(profile(), extension)) {
      Intent(extension->id(), "uninstalled");
    }
  }

  base::DictValue Cancel(const std::string& id) {
    if (Installed(profile(), id)) {
      return base::DictValue().Set("state", "kept");
    }
    if (!PendingFromSync(profile(), id)) {
      return base::DictValue().Set("state", "absent");
    }
    extensions::PendingExtensionManager::Get(profile())->Remove(id);
    return base::DictValue().Set("state", "cancelled");
  }

  base::DictValue Reconcile(const Extension* extension,
                            const base::DictValue& record) {
    Profile* p = profile();
    const std::string id = extension->id();
    if (!Syncable(p, extension) ||
        !Policy(p)->UserMayModifySettings(extension, nullptr)) {
      return base::DictValue().Set("state", "kept");
    }
    ExtensionPrefs* prefs = Prefs();
    extensions::ExtensionRegistrar* registrar =
        extensions::ExtensionRegistrar::Get(p);
    if (std::optional<bool> on = record.FindBool("on")) {
      if (!*on && !prefs->HasDisableReason(id, reason::DISABLE_USER_ACTION)) {
        if (registrar->IsExtensionEnabled(id)) {
          Management(p)->DisableExtension(p, nullptr, id,
                                          reason::DISABLE_USER_ACTION);
        } else {
          prefs->AddDisableReason(id, reason::DISABLE_USER_ACTION);
        }
      } else if (*on &&
                 prefs->HasDisableReason(id, reason::DISABLE_USER_ACTION)) {
        prefs->RemoveDisableReason(id, reason::DISABLE_USER_ACTION);
        const Extension* current = Installed(p, id);
        if (current && !registrar->IsExtensionEnabled(id) &&
            prefs->GetDisableReasons(id).empty() &&
            !Policy(p)->MustRemainDisabled(current, nullptr)) {
          registrar->EnableExtension(id);
        }
      }
    }
    extension = Installed(p, id);
    if (!extension) {
      return base::DictValue().Set("state", "absent");
    }
    if (std::optional<bool> pin = record.FindBool("pin")) {
      SetPinned(p, id, *pin);
    }
    return base::DictValue().Set("state", "installed");
  }

  base::ScopedObservation<ExtensionRegistry,
                          extensions::ExtensionRegistryObserver>
      observation_{this};
};

}

void PrepareExtensionSync(Profile* profile) {
  StateFor<ExtensionSync>(profile);
  auto* prefs = ExtensionPrefs::Get(profile);
  std::vector<std::string> queued;
  for (const auto [id, entry] :
       profile->GetPrefs()->GetDict(extensions::pref_names::kExtensions)) {
    if (!entry.is_dict() || !crx_file::id_util::IdIsValid(id)) {
      continue;
    }
    const auto& fields = entry.GetDict();
    if (!fields.FindString("path") &&
        (fields.FindDict("solara_sync_desired") ||
         fields.FindBool("solara_sync_delayed").value_or(false))) {
      queued.emplace_back(id);
    }
  }
  for (const auto& id : queued) {
    prefs->UpdateExtensionPref(id, "idle_install_info", std::nullopt);
    prefs->SetIsIncognitoEnabled(id, false);
    prefs->SetIsIsolatedModeEnabled(id, false);
    prefs->RemoveDisableReason(id, reason::DISABLE_USER_ACTION);
    auto pinned = prefs->GetPinnedExtensions();
    if (std::erase(pinned, id)) {
      prefs->SetPinnedExtensions(pinned);
    }
    prefs->UpdateExtensionPref(id, "solara_sync_delayed", std::nullopt);
    prefs->UpdateExtensionPref(id, "solara_sync_desired", std::nullopt);
  }
}

}

using solara::Call;

AC_ENGINE_CALL(ac_extensions_sync_state) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  const auto* saved = call.args().FindDict("saved");
  auto state = solara::StateFor<solara::ExtensionSync>(call.profile()).State(saved);
  if (!saved) {
    return call.TakeReply().Send(std::move(state));
  }
  call.profile()->GetPrefs()->CommitPendingWrite(base::BindOnce(
      [](solara::Reply done, base::DictValue result) {
        done.Send(std::move(result));
      },
      call.TakeReply(), std::move(state)));
}

AC_ENGINE_CALL(ac_extensions_sync_apply) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  const std::string id = call.String("id");
  if (!crx_file::id_util::IdIsValid(id)) {
    return call.TakeReply().Error("not an extension id");
  }
  call.TakeReply().Send(solara::StateFor<solara::ExtensionSync>(call.profile())
                            .Apply(id, call.args()));
}

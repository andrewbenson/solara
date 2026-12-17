// Copyright 2026 Solara. Apache-2.0.

#include "chrome/browser/solara/ac_noise.h"

#include <optional>
#include <set>
#include <string>
#include <utility>

#include "chrome/browser/browser_process.h"
#include "chrome/browser/content_settings/host_content_settings_map_factory.h"
#include "chrome/browser/helium_noise/helium_noise_settings.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/solara/ac_process.h"
#include "components/content_settings/core/browser/host_content_settings_map.h"
#include "components/content_settings/core/common/content_settings.h"
#include "components/content_settings/core/common/content_settings_pattern.h"
#include "components/content_settings/core/common/content_settings_types.h"
#include "components/prefs/pref_service.h"
#include "url/gurl.h"
#include "url/origin.h"

namespace solara {
namespace {

constexpr char kNoiseEnabledPref[] = "solara.noise_enabled";

PrefService* NoiseLocalState() {
  return g_browser_process ? g_browser_process->local_state() : nullptr;
}

const char* StateName(helium_noise::HeliumNoiseState state) {
  switch (state) {
    case helium_noise::HeliumNoiseState::kUnavailable:
      return "unavailable";
    case helium_noise::HeliumNoiseState::kGloballyDisabled:
      return "offInSettings";
    case helium_noise::HeliumNoiseState::kDisabledForSite:
      return "offForSite";
    case helium_noise::HeliumNoiseState::kEnabled:
      return "on";
  }
  return "unavailable";
}

GURL NoiseOrigin(Call& call) {
  const GURL url(call.String("origin"));
  if (!helium_noise::CanSetHeliumNoiseForOrigin(url)) {
    call.TakeReply().Error("origin must be an http(s) origin");
    return GURL();
  }
  return url::Origin::Create(url).GetURL();
}

}
}

AC_ENGINE_CALL(ac_noise_global) {
  solara::Reply out(reply, context);
  std::optional<base::DictValue> args = solara::ArgsOf(args_json, out);
  if (!args) {
    return;
  }
  PrefService* local_state = solara::NoiseLocalState();
  if (!local_state) {
    return out.Error("no local state");
  }
  if (std::optional<bool> enabled = args->FindBool("enabled")) {
    local_state->SetBoolean(solara::kNoiseEnabledPref, *enabled);
  }
  out.Send(base::DictValue().Set(
      "enabled", local_state->GetBoolean(solara::kNoiseEnabledPref)));
}

AC_ENGINE_CALL(ac_noise_state) {
  solara::Call call(profile_dir, args_json, reply, context,
                    solara::OffTheRecord::kAllow);
  if (!call) {
    return;
  }
  const GURL origin = solara::NoiseOrigin(call);
  if (!origin.is_valid()) {
    return;
  }
  call.TakeReply().Send(base::DictValue().Set(
      "state", solara::StateName(helium_noise::GetHeliumNoiseState(
                   call.profile(), origin))));
}

AC_ENGINE_CALL(ac_noise_site_set) {
  solara::Call call(profile_dir, args_json, reply, context,
                    solara::OffTheRecord::kAllow);
  if (!call) {
    return;
  }
  const GURL origin = solara::NoiseOrigin(call);
  if (!origin.is_valid()) {
    return;
  }
  helium_noise::SetHeliumNoiseEnabledForOrigin(call.profile(), origin,
                                               call.Bool("enabled", true));
  call.TakeReply().Send(base::DictValue().Set(
      "state", solara::StateName(helium_noise::GetHeliumNoiseState(
                   call.profile(), origin))));
}

AC_ENGINE_CALL(ac_noise_exceptions) {
  solara::Call call(profile_dir, args_json, reply, context,
                    solara::OffTheRecord::kAllow);
  if (!call) {
    return;
  }
  HostContentSettingsMap* map =
      HostContentSettingsMapFactory::GetForProfile(call.profile());
  std::set<std::string> origins;
  for (const ContentSettingPatternSource& rule :
       map->GetSettingsForOneType(ContentSettingsType::HELIUM_NOISE)) {
    if (rule.source != content_settings::mojom::ProviderType::kPrefProvider ||
        rule.GetContentSetting() != CONTENT_SETTING_BLOCK ||
        (rule.incognito && !map->IsOffTheRecord())) {
      continue;
    }
    const std::string spec = rule.primary_pattern.ToString();
    const GURL url(spec);
    if (spec.find('*') == std::string::npos && url.is_valid()) {
      origins.insert(url::Origin::Create(url).Serialize());
    }
  }
  base::ListValue list;
  for (const std::string& origin : origins) {
    list.Append(origin);
  }
  call.TakeReply().Send(base::DictValue().Set("origins", std::move(list)));
}

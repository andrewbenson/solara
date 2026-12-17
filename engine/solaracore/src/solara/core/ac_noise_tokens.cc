#include "solara/core/ac_noise_tokens.h"

#include <array>
#include <cstdint>
#include <optional>
#include <string>
#include <utility>

#include "base/strings/string_number_conversions.h"
#include "base/values.h"
#include "chrome/browser/profiles/profile.h"
#include "components/prefs/pref_service.h"
#include "solara/core/ac_content_hooks.h"

namespace solaracore {
namespace {

constexpr char kNoiseTokensPref[] = "solara.noise_tokens";
constexpr int kLastFeature = static_cast<int>(blink::HeliumNoiseFeature::kHardware);

PrefService* RegularProfilePrefs(content::BrowserContext* context) {
  if (!context || context->IsOffTheRecord()) {
    return nullptr;
  }
  Profile* profile = Profile::FromBrowserContext(context);
  return profile ? profile->GetPrefs() : nullptr;
}

std::optional<uint64_t> StoredNumber(const base::Value& value) {
  uint64_t number = 0;
  if (!value.is_string() || !base::StringToUint64(value.GetString(), &number) || number == 0) {
    return std::nullopt;
  }
  return number;
}

bool LoadNoiseTokens(content::BrowserContext* context,
                     SolaraNoiseTokenValues* tokens,
                     SolaraNoiseSiteSalts* site_salts,
                     std::optional<SolaraNoiseSiteSecret>* site_secret) {
  PrefService* prefs = RegularProfilePrefs(context);
  if (!prefs) {
    return false;
  }
  const base::DictValue& stored = prefs->GetDict(kNoiseTokensPref);
  if (const base::DictValue* values = stored.FindDict("tokens")) {
    for (const auto [key, value] : *values) {
      int feature = -1;
      std::optional<uint64_t> token = StoredNumber(value);
      if (token && base::StringToInt(key, &feature) && feature >= 0 && feature <= kLastFeature) {
        (*tokens)[static_cast<blink::HeliumNoiseFeature>(feature)] = *token;
      }
    }
  }
  const std::string* encoded_secret = stored.FindString("site_secret");
  SolaraNoiseSiteSecret secret;
  if (encoded_secret && base::HexStringToSpan(*encoded_secret, secret)) {
    *site_secret = secret;
    if (const base::DictValue* sites = stored.FindDict("sites")) {
      for (const auto [key, value] : *sites) {
        std::array<uint8_t, 16> digest;
        std::optional<uint64_t> salt = StoredNumber(value);
        if (salt && base::HexStringToSpan(key, digest)) {
          (*site_salts)[key] = *salt;
        }
      }
    }
  }
  return !tokens->empty();
}

void StoreNoiseTokens(content::BrowserContext* context,
                      const SolaraNoiseTokenValues& tokens,
                      const SolaraNoiseSiteSalts& site_salts,
                      const SolaraNoiseSiteSecret& site_secret) {
  PrefService* prefs = RegularProfilePrefs(context);
  if (!prefs) {
    return;
  }
  base::DictValue values;
  for (const auto& [feature, token] : tokens) {
    values.Set(base::NumberToString(static_cast<int>(feature)), base::NumberToString(token));
  }
  base::DictValue sites;
  for (const auto& [key, salt] : site_salts) {
    sites.Set(key, base::NumberToString(salt));
  }
  prefs->SetDict(
      kNoiseTokensPref,
      base::DictValue()
          .Set("tokens", std::move(values))
          .Set("sites", std::move(sites))
          .Set("site_secret", base::HexEncodeLower(site_secret)));
}

}

void InstallNoiseTokenStore() {
  g_solara_noise_tokens_load = &LoadNoiseTokens;
  g_solara_noise_tokens_store = &StoreNoiseTokens;
}

}

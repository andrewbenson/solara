#import "solara/core/public/SolaraCore.h"

#include <algorithm>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "base/functional/bind.h"
#include "base/scoped_observation.h"
#include "base/strings/sys_string_conversions.h"
#include "base/time/time.h"
#include "chrome/browser/profiles/profile.h"
#include "chrome/browser/profiles/profile_observer.h"
#include "content/public/browser/storage_partition.h"
#include "net/url_request/redirect_info.h"
#include "solara/core/ac_icon_host.h"
#include "net/base/mime_sniffer.h"
#include "services/network/public/mojom/client_security_state.mojom.h"
#include "net/base/net_errors.h"
#include "net/http/http_response_headers.h"
#include "net/traffic_annotation/network_traffic_annotation.h"
#include "solara/core/solaracore_internal.h"
#include "services/network/public/cpp/resource_request.h"
#include "services/network/public/cpp/shared_url_loader_factory.h"
#include "services/network/public/cpp/simple_url_loader.h"
#include "services/network/public/mojom/url_response_head.mojom.h"
#include "third_party/blink/public/common/mime_util/mime_util.h"
#include "url/gurl.h"

namespace {

constexpr base::TimeDelta kTimeout = base::Seconds(30);

constexpr net::NetworkTrafficAnnotationTag kTrafficAnnotation =
    net::DefineNetworkTrafficAnnotation("solara_icon_fetch", R"(
      semantics {
        sender: "Solara favicons"
        description:
          "Downloads the favicon of a page the browser shows without a live "
          "tab (a restored or unloaded tab, a bookmark, a history entry)."
        trigger: "The sidebar, bookmarks or history list a page with no icon."
        data: "None: no cookies or credentials are sent."
        destination: WEBSITE
      }
      policy {
        cookies_allowed: NO
        setting: "None."
        policy_exception_justification: "Not implemented."
      })");

bool IsAvif(std::string_view body) {
  if (body.size() < 16 || body.substr(4, 4) != "ftyp") {
    return false;
  }
  const size_t box = std::min<size_t>(
      body.size(), (size_t{static_cast<uint8_t>(body[0])} << 24) |
                       (size_t{static_cast<uint8_t>(body[1])} << 16) |
                       (size_t{static_cast<uint8_t>(body[2])} << 8) |
                       size_t{static_cast<uint8_t>(body[3])});
  for (size_t at = 8; at + 4 <= box; at += at == 8 ? 8 : 4) {
    const std::string_view brand = body.substr(at, 4);
    if (brand == "avif" || brand == "avis") {
      return true;
    }
  }
  return false;
}

bool IsIconBody(std::string_view body, const std::string& mime_type) {
  if (body.empty()) {
    return false;
  }
  if (mime_type == "image/svg+xml") {
    return body.substr(0, 4096).find("<svg") != std::string_view::npos;
  }
  if (IsAvif(body)) {
    return blink::IsSupportedImageMimeType("image/avif");
  }
  if (body.starts_with(std::string_view("\x00\x00\x02\x00", 4))) {
    return true;
  }
  std::string sniffed;
  return net::SniffMimeTypeFromLocalData(body, &sniffed) &&
         (sniffed == "image/png" || sniffed == "image/jpeg" ||
          sniffed == "image/gif" || sniffed == "image/webp" ||
          sniffed == "image/x-icon" || sniffed == "image/bmp");
}

class IconFetch : public ProfileObserver {
 public:
  static void Start(Profile* profile,
                    const GURL& url,
                    const GURL& page,
                    size_t max_bytes,
                    void (^completion)(NSData* _Nullable)) {
    (new IconFetch(profile, completion))->Load(profile, url, page, max_bytes);
  }

  IconFetch(const IconFetch&) = delete;
  IconFetch& operator=(const IconFetch&) = delete;

 private:
  IconFetch(Profile* profile, void (^completion)(NSData* _Nullable))
      : completion_(completion) {
    observation_.Observe(profile);
  }
  ~IconFetch() override = default;

  void Load(Profile* profile, const GURL& url, const GURL& page, size_t max_bytes) {
    auto request = std::make_unique<network::ResourceRequest>();
    request->url = url;
    request->method = "GET";
    request->credentials_mode = network::mojom::CredentialsMode::kOmit;
    request->destination = network::mojom::RequestDestination::kImage;
    const bool same_host = solaracore::SameIconHost(
        page.is_valid() && page.SchemeIsHTTPOrHTTPS(), page.host(), url.host());
    if (!same_host) {
      auto state = network::mojom::ClientSecurityState::New();
      state->ip_address_space = network::mojom::IPAddressSpace::kPublic;
      state->is_web_secure_context = page.SchemeIs("https");
      state->local_network_access_request_policy =
          network::mojom::LocalNetworkAccessRequestPolicy::kBlock;
      request->trusted_params.emplace();
      request->trusted_params->client_security_state = std::move(state);
    }
    loader_ = network::SimpleURLLoader::Create(std::move(request),
                                               kTrafficAnnotation);
    loader_->SetOnRedirectCallback(base::BindRepeating(
        &IconFetch::OnRedirect, base::Unretained(this), base::Unretained(profile), page, max_bytes));
    loader_->SetTimeoutDuration(deadline_ - base::TimeTicks::Now());
    loader_->DownloadToString(
        profile->GetDefaultStoragePartition()
            ->GetURLLoaderFactoryForBrowserProcess()
            .get(),
        base::BindOnce(&IconFetch::OnLoaded, base::Unretained(this)),
        max_bytes);
  }

  void OnRedirect(Profile* profile,
                  GURL page,
                  size_t max_bytes,
                  const GURL& before,
                  const net::RedirectInfo& info,
                  const network::mojom::URLResponseHead&,
                  std::vector<std::string>*) {
    const GURL next = info.new_url;
    if (!next.SchemeIsHTTPOrHTTPS() || ++redirects_ > 20 ||
        base::TimeTicks::Now() >= deadline_) {
      Finish(nil);
      return;
    }
    if (before.host() != next.host()) {
      loader_.reset();
      Load(profile, next, page, max_bytes);
    }
  }

  void OnLoaded(std::optional<std::string> body) {
    const network::mojom::URLResponseHead* head = loader_->ResponseInfo();
    const bool ok = loader_->NetError() == net::OK && body && head &&
                    head->headers && head->headers->response_code() == 200 &&
                    IsIconBody(*body, head->mime_type);
    Finish(ok ? [NSData dataWithBytes:body->data() length:body->size()] : nil);
  }

  void OnProfileWillBeDestroyed(Profile* profile) override { Finish(nil); }

  void Finish(NSData* _Nullable data) {
    void (^completion)(NSData* _Nullable) = completion_;
    delete this;
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(data);
    });
  }

  const base::TimeTicks deadline_ = base::TimeTicks::Now() + kTimeout;
  int redirects_ = 0;
  void (^completion_)(NSData* _Nullable);
  std::unique_ptr<network::SimpleURLLoader> loader_;
  base::ScopedObservation<Profile, ProfileObserver> observation_{this};
};

}

@implementation SolaraCoreProfile (Icons)

- (void)fetchIcon:(NSString*)url
             page:(NSString*)page
         maxBytes:(NSUInteger)maxBytes
       completion:(void (^)(NSData* _Nullable body))completion {
  const GURL target(base::SysNSStringToUTF8(url ?: @""));
  Profile* profile = self.chromeProfile;
  if (!profile || solaracore::IsProfileDying(profile) ||
      !target.SchemeIsHTTPOrHTTPS() || maxBytes == 0) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(nil);
    });
    return;
  }
  IconFetch::Start(
      profile, target, GURL(base::SysNSStringToUTF8(page ?: @"")),
      std::min<size_t>(maxBytes,
                       network::SimpleURLLoader::kMaxBoundedStringDownloadSize),
      completion);
}

@end

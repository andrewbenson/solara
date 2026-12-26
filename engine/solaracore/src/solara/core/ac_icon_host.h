#pragma once

#include <string_view>

namespace solaracore {

constexpr bool SameIconHost(bool web_page,
                            std::string_view page,
                            std::string_view icon) {
  return web_page && !page.empty() && page == icon;
}

}

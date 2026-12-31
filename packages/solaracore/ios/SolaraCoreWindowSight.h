#pragma once

#include <optional>

namespace solaracore_host {

struct WindowSight {
  bool hidden;
  bool visible;
  bool onActiveSpace;
  std::optional<bool> onScreen;
  bool overview;

  static constexpr int delay(bool settling) { return settling ? 400 : 200; }

  bool seen(bool previous) const {
    if (overview) return previous;
    return !hidden && visible && onScreen.value_or(onActiveSpace);
  }
};

}

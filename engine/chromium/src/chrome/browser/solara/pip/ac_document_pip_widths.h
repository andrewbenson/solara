#pragma once

#include <algorithm>

struct SolaraPipWidths {
  int title;
  int gap;
  int origin;
};

constexpr SolaraPipWidths SolaraPipTextWidths(int room, int title, int origin) {
  const int site = std::min(std::max(room, 0), origin);
  const int gap = site && title && room - site > 8 ? 8 : 0;
  return {site && !gap ? 0 : std::min(title, std::max(0, room - site - gap)),
          gap, site};
}

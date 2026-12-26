#include "../../../engine/chromium/src/chrome/browser/solara/pip/ac_document_pip_widths.h"
#include <cassert>

int main() {
  for (int width = 0; width <= 500; ++width) {
    auto parts = SolaraPipTextWidths(width, 300, 120);
    assert(parts.origin == std::min(width, 120));
    assert(parts.title + parts.gap + parts.origin <= width);
    assert(!parts.title || parts.origin == 120);
  }
  assert(SolaraPipTextWidths(250, 300, 120).title == 122);
  assert(SolaraPipTextWidths(500, 0, 120).gap == 0);
}

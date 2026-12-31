#include "../ios/SolaraCoreWindowSight.h"

#include <cassert>

int main() {
  using solaracore_host::WindowSight;
  static_assert(WindowSight::delay(false) + 300 == 500);
  static_assert(WindowSight::delay(true) > 300);
  WindowSight source{false, true, true, true, false};
  assert(source.seen(false));
  source.onActiveSpace = false;
  assert(source.seen(true));
  source.onScreen = false;
  assert(!source.seen(true));
  source.onActiveSpace = true;
  assert(!source.seen(true));
  source.onScreen.reset();
  assert(source.seen(false));
  source.onActiveSpace = false;
  assert(!source.seen(true));
  source.overview = true;
  assert(source.seen(true));
  assert(!source.seen(false));
  source = {false, true, true, true, true};
  assert(!source.seen(false));
  source = {false, false, true, true, true};
  assert(source.seen(true));
  source = {false, false, true, true, false};
  assert(!source.seen(true));
  source = {true, true, true, true, false};
  assert(!source.seen(true));
}

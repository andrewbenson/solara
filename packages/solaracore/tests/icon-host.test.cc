#include "../../../engine/solaracore/src/solara/core/ac_icon_host.h"

using solaracore::SameIconHost;

static_assert(SameIconHost(true, "nas.local", "nas.local"));
static_assert(SameIconHost(true, "router.lan", "router.lan"));
static_assert(SameIconHost(true, "intranet", "intranet"));
static_assert(!SameIconHost(true, "nas.local", "127.0.0.1"));
static_assert(!SameIconHost(true, "nas.local", "other.nas.local"));
static_assert(!SameIconHost(false, "nas.local", "nas.local"));
static_assert(!SameIconHost(false, "", ""));

int main() {}

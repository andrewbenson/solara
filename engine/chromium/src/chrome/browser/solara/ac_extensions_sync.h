// Copyright 2026 Solara. Apache-2.0.

#ifndef CHROME_BROWSER_SOLARA_AC_EXTENSIONS_SYNC_H_
#define CHROME_BROWSER_SOLARA_AC_EXTENSIONS_SYNC_H_

#include "chrome/browser/solara/ac_engine.h"

namespace solara {
void PrepareExtensionSync(Profile* profile);
}

AC_ENGINE_CALL(ac_extensions_sync_state);
AC_ENGINE_CALL(ac_extensions_sync_apply);

#endif

// Copyright 2026 Solara. Apache-2.0.

#ifndef CHROME_BROWSER_SOLARA_AC_PROCESS_H_
#define CHROME_BROWSER_SOLARA_AC_PROCESS_H_

#include <optional>

#include "chrome/browser/solara/ac_engine.h"

namespace solara {

std::optional<base::DictValue> ArgsOf(const char* args_json, Reply& reply);

}

AC_ENGINE_CALL(ac_tasks_list);
AC_ENGINE_CALL(ac_task_manager_open);
AC_ENGINE_CALL(ac_battery_saver);
AC_ENGINE_CALL(ac_components_list);

#endif

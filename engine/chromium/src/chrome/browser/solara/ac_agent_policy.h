#ifndef CHROME_BROWSER_SOLARA_AC_AGENT_POLICY_H_
#define CHROME_BROWSER_SOLARA_AC_AGENT_POLICY_H_

#include <deque>
#include <map>
#include <optional>
#include <string>
#include <string_view>

#include "base/values.h"

namespace solara {

class AgentQueue {
 public:
  enum class Admission { kStart, kWait, kBusy };
  Admission Enter(int tab, const std::string& lease);
  std::string Leave(int tab, const std::string& lease);

 private:
  std::map<int, std::deque<std::string>> lanes_;
};

bool AgentEvaluationFits(const base::Value& value);
bool AgentEvaluationReply(std::string_view message);
bool AgentAllows(std::string_view level, std::string_view command, bool bodies);
std::optional<base::DictValue> AgentRequest(const base::DictValue& params,
                                            std::string_view frame,
                                            bool continuation = false);
inline constexpr size_t kAgentBytes = 256 * 1024;
bool AgentTextType(std::string_view mime);
std::optional<std::string> AgentPostData(const base::DictValue& request,
                                         std::string_view mime);
std::optional<std::string> AgentBody(std::string_view text,
                                     std::string_view mime);
std::string AgentHeaders(const base::DictValue& source,
                         base::DictValue& row,
                         bool response);
std::optional<base::ListValue> AgentPreviews(const base::ListValue& args);
std::optional<std::string> AgentExpression(const std::string& command,
                                           const base::DictValue& arguments);

}

#endif

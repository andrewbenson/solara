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

bool AgentProtocol(const base::DictValue& request);
int AgentDeadlineMs(std::string_view command);
bool AgentDuration(std::string_view command, int duration);

struct AgentSample {
  bool AcceptMessage(size_t bytes);
  bool BeginRow(size_t rows);
  bool Reserve(size_t bytes);
  bool BeginBody();

  size_t remaining = 2 * 1024 * 1024;
  int reading = 0;
  int overflow = 0;
  int incomplete = 0;
  int events = 0;
  int sequence = 0;
};

std::optional<base::DictValue> AgentClip(const base::DictValue& metrics,
                                         const base::DictValue* element,
                                         double scale);
bool AgentPixels(double width, double height, double scale);
std::optional<std::string> AgentPages(const base::DictValue& args);
inline constexpr size_t kAgentArtifactBytes = 2 * 1024 * 1024;
inline constexpr size_t kAgentEncodedBytes = (kAgentArtifactBytes + 2) / 3 * 4;
bool AgentArtifact(std::string_view data, bool pdf);
int AgentKeyCode(std::string_view key);
bool AgentKeys(const base::DictValue& args);
bool AgentMouse(const base::DictValue& args, double width, double height);
bool AgentEvaluationFits(const base::Value& value);
bool AgentEvaluationReply(std::string_view message);
bool AgentAllows(std::string_view level, std::string_view command, bool bodies,
                 bool position = false);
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

#include "chrome/browser/solara/ac_agent_policy.h"

#include <algorithm>
#include <cmath>
#include <utility>

#include "base/base64.h"
#include "base/json/json_reader.h"
#include "base/json/json_writer.h"
#include "base/no_destructor.h"
#include "base/strings/escape.h"
#include "base/strings/strcat.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/string_split.h"
#include "base/strings/string_util.h"
#include "third_party/re2/src/re2/re2.h"
#include "url/gurl.h"
#include "url/origin.h"

namespace solara {

namespace {
using Pattern = base::NoDestructor<re2::RE2>;
constexpr bool kEnableAgentKeys = false;
constexpr bool kEnableAgentMouse = false;
constexpr char kHidden[] = "[redacted]";

bool Sensitive(std::string_view name) {
  std::string key;
  for (char c : name)
    if (base::IsAsciiAlphaNumeric(c))
      key += base::ToLowerASCII(c);
  for (auto part : {"password", "passwd", "passphrase", "pwd", "token",
                    "secret", "authorization", "cookie", "session", "apikey",
                    "accesskey", "privatekey", "credential", "csrf", "xsrf",
                    "signature", "bearer", "authkey"})
    if (key.find(part) != std::string::npos)
      return true;
  return key == "auth" || key == "key" || key == "sid" || key == "pin" ||
         key == "pass" || key == "xauth" || key == "jwt" || key == "otp";
}

bool Token(std::string_view value) {
  static const Pattern pattern(
      R"((?i)@|[a-z0-9_+-]{20,}|[a-z0-9_-]+\.[a-z0-9_-]+\.[a-z0-9_-]{6,}|(?:bearer|basic)\s+\S+)");
  return re2::RE2::PartialMatch(value, *pattern);
}

constexpr char kField[] =
    R"((?i)[\w.-]*(?:pass(?:word|wd|phrase)?|pwd|jwt|otp|token|secret|auth(?:orization)?|cookie|session|api[ _-]?key|private[ _-]?key|access[ _-]?key|credential|csrf|xsrf|signature|bearer|sid|pin|key)[\w.-]*[\\"']*\s*[:=]\s*)";

void Scrub(base::Value& value) {
  if (value.is_dict()) {
    for (auto [key, item] : value.GetDict()) {
      if (Sensitive(key))
        item = base::Value(kHidden);
      else
        Scrub(item);
    }
  } else if (value.is_list()) {
    for (auto& item : value.GetList())
      Scrub(item);
  }
}

bool TokenRun(std::string_view run) {
  bool digit = false, upper = false, lower = false;
  for (char c : run) {
    digit |= base::IsAsciiDigit(c);
    upper |= base::IsAsciiUpper(c);
    lower |= base::IsAsciiLower(c);
  }
  if (run.find('/') != std::string_view::npos)
    return digit && upper && lower;
  return run.size() >= 32 || digit || (upper && lower);
}

std::string ConsoleText(std::string_view source) {
  static constexpr char kTail[] = R"(["']*(?:[?#=]["']*|[^\s"'])*)";
  static const Pattern line(base::StrCat({kField, R"(([^\r\n]*))"}));
  static const Pattern url(
      base::StrCat({R"(://[^\s?#"']*[?#]()", kTail, ")"}));
  static const Pattern relative(
      base::StrCat({R"(/[^\s?#"']*[?#]()", kTail, ")"}));
  static const Pattern query(
      base::StrCat({R"([?&#]([^\s"']*=)", kTail, ")"}));
  static const Pattern login(R"(://([^\s/?#"':]*(?::[^\s/"']*)?)@)");
  static const Pattern cut_login(R"(://([^\s/"']+)(?:@|$))");
  static const Pattern quoted(
      R"((?i)(?:bearer\s+|[?&#][^\s"']*=|/[^\s?#"']*[?#])("[^"\r\n]*"|'[^'\r\n]*'))");
  static const Pattern token(
      R"((?i)(bearer\s+(?:\S*bearer\s+)*["']*[^\s"']+|basic\s+[a-z0-9+/=]{12,}|eyj[a-z0-9_-]+\.[a-z0-9_-]+\.[a-z0-9_-]*))");
  static const Pattern block(R"((?s)(-----BEGIN .*?(?:-----END [^\r\n]*|$)))");
  static const Pattern path(R"(([A-Za-z0-9+/=]{40,}))");
  static const Pattern run(R"(([A-Za-z0-9_+=-]{20,}))");
  std::string text;
  base::TruncateUTF8ToByteSize(source, 16384, &text);
  const auto& address = text.size() < source.size() ? cut_login : login;
  if (auto parsed = base::JSONReader::Read(text, base::JSON_PARSE_RFC);
      parsed && (parsed->is_dict() || parsed->is_list())) {
    Scrub(*parsed);
    text = base::WriteJson(*parsed).value_or("");
  }
  std::string mask(text.size(), ' ');
  for (const auto* pattern : {&url, &relative, &query, &address, &line,
                              &quoted, &token, &block, &path, &run}) {
    std::string_view rest(text), found;
    while (re2::RE2::FindAndConsume(&rest, **pattern, &found)) {
      if ((pattern == &path || pattern == &run) && !TokenRun(found))
        continue;
      size_t start = found.data() - text.data();
      if (pattern == &url && mask[start - 1] != 'x')
        mask[start - 1] = '?';
      std::fill_n(mask.begin() + start, found.size(), 'x');
    }
  }
  std::string output;
  for (size_t i = 0; i < text.size(); ++i) {
    if (mask[i] != 'x')
      output += mask[i] == '?' ? '?' : text[i];
    else if (i == 0 || mask[i - 1] != 'x')
      output += kHidden;
  }
  return output;
}

bool NamesSecret(std::string_view text) {
  text = text.substr(0, 4096);
  for (auto word : base::SplitStringPiece(text, " \t\r\n:=,;()[]{}\"'", base::TRIM_WHITESPACE,
                                          base::SPLIT_WANT_NONEMPTY)) {
    if (Sensitive(word))
      return true;
  }
  return false;
}

bool WebSource(const std::string* source) {
  if (!source)
    return false;
  GURL url(*source);
  return url.is_valid() && url.SchemeIsHTTPOrHTTPS();
}

bool WebInitiator(const base::DictValue& params) {
  const auto* initiator = params.FindDict("initiator");
  if (!initiator)
    return false;
  const auto* kind = initiator->FindString("type");
  if (!kind || (*kind != "parser" && *kind != "script"))
    return false;
  if (*kind == "parser") {
    const auto* parser = initiator->FindString("url");
    if (!WebSource(parser))
      return false;
  } else {
    const auto* stack = initiator->FindDict("stack");
    if (!stack)
      return false;
    for (; stack; stack = stack->FindDict("parent")) {
      const auto* calls = stack->FindList("callFrames");
      if (stack->Find("parentId") || !calls || calls->empty())
        return false;
      for (const auto& call : *calls) {
        const auto* url =
            call.is_dict() ? call.GetDict().FindString("url") : nullptr;
        if (!WebSource(url))
          return false;
      }
    }
  }
  return true;
}

std::string Clip(std::string_view text, size_t limit) {
  std::string clipped;
  base::TruncateUTF8ToByteSize(text, limit, &clipped);
  return clipped;
}
}

AgentQueue::Admission AgentQueue::Enter(int tab, const std::string& lease) {
  auto& lane = lanes_[tab];
  if (lane.size() >= 4)
    return Admission::kBusy;
  lane.push_back(lease);
  return lane.size() == 1 ? Admission::kStart : Admission::kWait;
}

std::string AgentQueue::Leave(int tab, const std::string& lease) {
  auto it = lanes_.find(tab);
  if (it == lanes_.end())
    return {};
  auto& lane = it->second;
  bool head = lane.front() == lease;
  std::erase(lane, lease);
  if (lane.empty()) {
    lanes_.erase(it);
    return {};
  }
  return head ? lane.front() : std::string();
}

bool AgentProtocol(const base::DictValue& request) {
  return request.FindInt("agentProtocol") == 5;
}

int AgentDeadlineMs(std::string_view command) {
  return command == "console" || command == "network" ||
                 command == "heap_snapshot" || command == "cpu_profile"
             ? 29000 : 15000;
}

bool AgentDuration(std::string_view command, int duration) {
  return duration >= 100 &&
         duration <= (AgentDeadlineMs(command) == 29000 ? 25000 : 10000);
}

bool AgentSample::AcceptMessage(size_t bytes) {
  if (events >= 8192 || bytes > 2 * 1024 * 1024)
    return false;
  ++events;
  return true;
}

bool AgentSample::BeginRow(size_t rows) {
  ++sequence;
  if (rows < 100)
    return true;
  ++overflow;
  return false;
}

bool AgentSample::Reserve(size_t bytes) {
  if (bytes > remaining) {
    ++overflow;
    return false;
  }
  remaining -= bytes;
  return true;
}

bool AgentSample::BeginBody() {
  if (reading >= 4) {
    ++overflow;
    return false;
  }
  ++reading;
  return true;
}

bool AgentPixels(double width, double height, double scale) {
  double w = std::ceil(width * scale);
  double h = std::ceil(height * scale);
  return scale > 0 && w > 0 && h > 0 && w <= 16384 && h <= 16384 &&
         w * h <= 16000000;
}

std::optional<base::DictValue> AgentClip(const base::DictValue& metrics,
                                         const base::DictValue* element,
                                         double scale) {
  double zoom =
      metrics.FindDoubleByDottedPath("cssVisualViewport.zoom").value_or(0);
  if (!(scale >= 1 && scale <= 4 && zoom > 0 && zoom <= 5) ||
      metrics.FindDoubleByDottedPath("cssVisualViewport.scale") != 1)
    return std::nullopt;
  double x = 0, y = 0;
  double width =
      metrics.FindDoubleByDottedPath("contentSize.width").value_or(0) / scale;
  double height =
      metrics.FindDoubleByDottedPath("contentSize.height").value_or(0) / scale;
  if (element) {
    x = element->FindDouble("x").value_or(-1) * zoom;
    y = element->FindDouble("y").value_or(-1) * zoom;
    width = element->FindDouble("width").value_or(0) * zoom;
    height = element->FindDouble("height").value_or(0) * zoom;
    if (!(x >= 0 && y >= 0 && x + width <= 10000000 && y + height <= 10000000))
      return std::nullopt;
  }
  if (!AgentPixels(std::ceil(width), std::ceil(height), scale))
    return std::nullopt;
  base::DictValue clip;
  clip.Set("x", x);
  clip.Set("y", y);
  clip.Set("width", width);
  clip.Set("height", height);
  clip.Set("scale", 1);
  return clip;
}

std::optional<std::string> AgentPages(const base::DictValue& args) {
  int first = args.FindInt("first").value_or(1);
  int last = args.FindInt("last").value_or(20);
  size_t fields =
      args.FindInt("first").has_value() + args.FindInt("last").has_value();
  if (args.size() != fields || first < 1 || last > 1000 || last < first ||
      last - first >= 20)
    return std::nullopt;
  return base::StrCat({base::NumberToString(first), "-", base::NumberToString(last)});
}

bool AgentArtifact(std::string_view data, bool pdf) {
  std::string bytes;
  return data.size() <= kAgentEncodedBytes && base::Base64Decode(data, &bytes) &&
         bytes.size() <= kAgentArtifactBytes &&
         (pdf ? bytes.starts_with("%PDF-") : bytes.starts_with("\x89PNG\r\n\x1a\n"));
}

int AgentKeyCode(std::string_view key) {
  if (key == "Enter")
    return 13;
  if (key == "ArrowLeft")
    return 37;
  if (key == "ArrowUp")
    return 38;
  if (key == "ArrowRight")
    return 39;
  if (key == "ArrowDown")
    return 40;
  return 0;
}

bool AgentKeys(const base::DictValue& args) {
  const auto* keys = args.FindList("keys");
  return keys && !keys->empty() && keys->size() <= 8 &&
         args.size() == 1u + args.FindBool("shift").has_value() &&
         std::ranges::all_of(*keys, [](const base::Value& key) {
           return key.is_string() && AgentKeyCode(key.GetString()) != 0;
         });
}

bool AgentMouse(const base::DictValue& args, double width, double height) {
  int x = args.FindInt("x").value_or(-1);
  int y = args.FindInt("y").value_or(-1);
  const auto* action = args.FindString("action");
  return args.size() == 3 && action && (*action == "move" || *action == "click") &&
         x >= 0 && x < width && x <= 16383 && y >= 0 && y < height && y <= 16383;
}

bool AgentEvaluationFits(const base::Value& value) {
  auto json = base::WriteJson(value);
  return json && json->size() <= kAgentBytes;
}

bool AgentEvaluationReply(std::string_view message) {
  return message.starts_with(R"({"id":3,)");
}

bool AgentAllows(std::string_view level,
                 std::string_view command,
                 bool bodies,
                 bool position) {
  if (level != "read" && level != "act" && level != "developer")
    return false;
  if (position)
    return !bodies && level == "developer" && command == "type_text";
  if (bodies)
    return command == "network" && level == "developer";
  if (command == "protected_viewport" || command == "console" ||
      command == "network" || command == "list_elements")
    return true;
  if (command == "click" || command == "type_text" || command == "fill_form" ||
      command == "back_tab" || command == "forward_tab" || command == "scroll_page" ||
      command == "select_option" || command == "check_box" || command == "uncheck_box")
    return level != "read";
  return level == "developer" &&
         (command == "page_memory" || command == "heap_snapshot" ||
          command == "cpu_profile" || command == "evaluate" ||
          command == "emulate" || command == "probe_element" ||
          command == "capture_page" || command == "capture_element" ||
          command == "print_pdf" || (kEnableAgentKeys && command == "send_keys") ||
          (kEnableAgentMouse && command == "send_mouse"));
}

std::optional<base::DictValue> AgentRequest(const base::DictValue& params,
                                            std::string_view frame,
                                            bool continuation) {
  const auto* source = params.FindString("frameId");
  const auto* request = params.FindDict("request");
  if (!source || frame.empty() || *source != frame || !request)
    return std::nullopt;
  if (!WebInitiator(params)) {
    if (!continuation || !params.FindDict("redirectResponse"))
      return std::nullopt;
    if (params.Find("initiator")) {
      const auto* initiator = params.FindDict("initiator");
      const auto* kind = params.FindStringByDottedPath("initiator.type");
      if (!initiator || initiator->size() != 1 || !kind || *kind != "other")
        return std::nullopt;
    }
  }
  const auto* spec = request->FindString("url");
  const auto* method = request->FindString("method");
  if (!spec || spec->size() > 8192 || !method || method->empty() || method->size() > 32 ||
      !base::ContainsOnlyChars(*method, "ABCDEFGHIJKLMNOPQRSTUVWXYZ-"))
    return std::nullopt;
  GURL url(*spec);
  if (!url.is_valid() || !url.SchemeIsHTTPOrHTTPS())
    return std::nullopt;
  base::DictValue result;
  result.Set("method", *method);
  std::string safe = url::Origin::Create(url).Serialize();
  bool first = true;
  for (auto segment : base::SplitStringPiece(
           url.path(), "/", base::KEEP_WHITESPACE, base::SPLIT_WANT_ALL)) {
    if (!first)
      safe += "/";
    first = false;
    safe += Token(base::UnescapeBinaryURLComponent(segment))
                ? std::string_view(kHidden)
                : segment;
  }
  if (url.has_query() && !url.query().empty()) {
    char separator = '?';
    for (auto pair : base::SplitStringPiece(
             url.query(), "&", base::KEEP_WHITESPACE, base::SPLIT_WANT_ALL)) {
      safe += separator;
      auto end = pair.find('=');
      auto name = pair.substr(0, end);
      safe += end == std::string_view::npos ||
                      Token(base::UnescapeBinaryURLComponent(name))
                  ? std::string_view(kHidden)
                  : name;
      safe += "=[redacted]";
      separator = '&';
    }
  }
  if (safe.size() > 8192)
    return std::nullopt;
  result.Set("url", std::move(safe));
  const auto* type = params.FindString("type");
  result.Set("resourceType", type && type->size() <= 64 ? *type : "Other");
  result.Set("startMs", params.FindDouble("timestamp").value_or(0) * 1000);
  return result;
}

bool AgentTextType(std::string_view mime) {
  auto type = base::ToLowerASCII(base::TrimWhitespaceASCII(
      mime.substr(0, mime.find(';')), base::TRIM_ALL));
  return (type.starts_with("text/") && type.size() > 5) ||
         type == "application/json" || type.ends_with("+json");
}

std::optional<std::string> AgentPostData(const base::DictValue& request,
                                         std::string_view mime) {
  if (!AgentTextType(mime))
    return std::nullopt;
  if (auto* entries = request.FindList("postDataEntries");
      entries && !entries->empty()) {
    std::string body;
    for (const auto& entry : *entries) {
      const auto* bytes =
          entry.is_dict() ? entry.GetDict().FindString("bytes") : nullptr;
      std::string part;
      if (!bytes || bytes->size() > ((kAgentBytes - body.size() + 2) / 3) * 4 ||
          !base::Base64Decode(*bytes, &part) ||
          part.size() > kAgentBytes - body.size())
        return std::nullopt;
      body += part;
    }
    return AgentBody(body, mime);
  }
  if (const auto* text = request.FindString("postData"))
    return AgentBody(*text, mime);
  return std::nullopt;
}

std::optional<std::string> AgentBody(std::string_view text,
                                     std::string_view mime) {
  if (text.size() > kAgentBytes || text.find('\0') != std::string_view::npos ||
      !base::IsStringUTF8(text))
    return std::nullopt;
  auto type = base::ToLowerASCII(base::TrimWhitespaceASCII(
      mime.substr(0, mime.find(';')), base::TRIM_ALL));
  bool json = type == "application/json" || type.ends_with("+json");
  if (!AgentTextType(mime))
    return std::nullopt;
  auto parsed = base::JSONReader::Read(text, base::JSON_PARSE_RFC);
  if (parsed) {
    Scrub(*parsed);
    auto output = base::WriteJson(*parsed);
    if (output && output->size() <= kAgentBytes)
      return output;
    return std::nullopt;
  }
  auto trimmed = base::TrimWhitespaceASCII(text, base::TRIM_ALL);
  if (json || type == "text/json" || trimmed.starts_with("{") ||
      trimmed.starts_with("["))
    return std::nullopt;
  std::string output(text);
  static const Pattern part(base::StrCat({"(", kField, R"()[^\r\n&]*)"}));
  re2::RE2::GlobalReplace(&output, *part, R"(\1[redacted])");
  if (output.size() > kAgentBytes)
    return std::nullopt;
  return output;
}

std::string AgentHeaders(const base::DictValue& source,
                         base::DictValue& row,
                         bool response) {
  std::string mime;
  base::ListValue headers;
  if (const auto* fields = source.FindDict("headers")) {
    for (auto [name, value] : *fields) {
      if (!value.is_string())
        continue;
      const auto& text = value.GetString();
      auto key = base::ToLowerASCII(name);
      if (key == "content-type")
        mime = text;
      if (headers.size() >= 100 || name.size() > 256)
        continue;
      base::DictValue pair;
      pair.Set("name", name);
      const bool url = key == "location" || key == "referer" ||
                       key == "content-location" || key == "link" ||
                       key == "refresh" || key == "origin" ||
                       key == "sourcemap" || key == "x-sourcemap" ||
                       key.ends_with("-url") || key.ends_with("-uri") ||
                       text.find("://") != std::string::npos;
      pair.Set("value", Sensitive(key) || Token(text) || url
                            ? kHidden
                            : Clip(text, 4096));
      headers.Append(std::move(pair));
    }
  }
  row.Set(response ? "responseHeaders" : "requestHeaders", std::move(headers));
  if (mime.empty() && source.FindString("mimeType"))
    mime = *source.FindString("mimeType");
  return mime.size() <= 4096 ? mime : std::string();
}

std::optional<base::ListValue> AgentPreviews(const base::ListValue& args) {
  base::ListValue previews;
  if (args.size() > 8192)
    return std::nullopt;
  size_t bytes = 32768;
  bool secret = false;
  for (const auto& arg : args) {
    if (!arg.is_dict())
      return std::nullopt;
    const auto& object = arg.GetDict();
    const auto* subtype = object.FindString("subtype");
    const auto* type = object.FindString("type");
    const auto* value = object.Find("value");
    std::string preview;
    const bool hide = secret;
    secret = hide || (value && value->is_string() && NamesSecret(value->GetString()));
    if (hide)
      preview = kHidden;
    else if (subtype && *subtype == "node")
      preview = "[element]";
    else if (value && !value->is_dict() && !value->is_list())
      preview = value->is_string() ? ConsoleText(value->GetString())
                                   : base::WriteJson(*value).value_or("null");
    else if (auto* scalar = object.FindString("unserializableValue"))
      preview = *scalar;
    else {
      preview = subtype ? *subtype : type ? *type : "unknown";
      if (auto* properties =
              object.FindListByDottedPath("preview.properties")) {
        for (const auto& prop : *properties) {
          if (!prop.is_dict() || preview.size() >= 4096)
            break;
          const auto& field = prop.GetDict();
          auto* name = field.FindString("name");
          auto* kind = field.FindString("type");
          auto* text = field.FindString("value");
          if (name && kind)
            preview += base::StrCat(
                {" ", ConsoleText(*name), ": ",
                 text &&
                         (*kind == "string" || *kind == "number" ||
                          *kind == "boolean" || *kind == "bigint") &&
                         !Sensitive(*name)
                     ? ConsoleText(*text)
                     : "[…]"});
        }
      }
    }
    const size_t limit = bytes / (args.size() - previews.size());
    preview = Clip(preview, limit < 4096 ? limit : 4096);
    bytes -= preview.size();
    previews.Append(std::move(preview));
  }
  return previews;
}

std::optional<std::string> AgentExpression(const std::string& command,
                                           const base::DictValue& arguments) {
  if (command == "evaluate") {
    const auto* expression = arguments.FindString("expression");
    if (!expression || expression->empty() || expression->size() > 16384)
      return std::nullopt;
    return base::StrCat({"(\n", *expression, "\n)"});
  }
  if (command == "capture_element") {
    const auto* selector = arguments.FindString("selector");
    if (arguments.size() != 1 || !selector || selector->empty() || selector->size() > 4096)
      return std::nullopt;
  } else if (command != "click" && command != "type_text" && command != "fill_form" &&
             command != "list_elements" && command != "probe_element" &&
             command != "select_option" && command != "check_box" &&
             command != "uncheck_box" && command != "scroll_page") {
    return std::nullopt;
  }
  if (arguments.Find("position")) {
    const auto* position = arguments.FindString("position");
    if (command != "type_text" || !position ||
        (*position != "selection" && *position != "end"))
      return std::nullopt;
  }
  auto json = base::WriteJson(arguments);
  if (!json || json->size() > 262144)
    return std::nullopt;
  return base::StrCat({R"JS(((op,a)=>{
    const controls = 'a[href],button,input:not([type=hidden i]),textarea,select,summary,' +
      '[contenteditable=""],[contenteditable=true],[contenteditable=plaintext-only],' +
      '[role=button],[role=link],[role=textbox],[role=searchbox],[role=checkbox],[role=switch],' +
      '[role=radio],[role=combobox],[role=listbox],[role=menu],[role=menuitem],[role=tab]';
    const clean = value => (value || '').replace(/\s+/g,' ').trim();
    const visible = node => {
      const box = node.getBoundingClientRect();
      return box.width > 0 && box.height > 0 && node.checkVisibility({
        opacityProperty:true,visibilityProperty:true,contentVisibilityAuto:true
      }) && getComputedStyle(node).contentVisibility !== 'hidden';
    };
    const role = node => {
      const explicit = node.getAttribute('role');
      if(explicit && /^[a-z]{1,40}$/.test(explicit)) return explicit;
      if(node instanceof HTMLInputElement){
        if(['button','submit','reset','image'].includes(node.type)) return 'button';
        if(['text','email','tel','url','password'].includes(node.type)) return 'textbox';
        return node.type;
      }
      if(node.isContentEditable) return 'textbox';
      if(node instanceof HTMLSelectElement) return node.multiple ? 'listbox' : 'combobox';
      if(node instanceof HTMLTextAreaElement) return 'textbox';
      if(node.localName === 'a') return 'link';
      return node.localName === 'summary' ? 'button' : node.localName.slice(0,40);
    };
    const privateText = 'input,textarea,select,:is(:enabled,:disabled):not(button,fieldset,option,optgroup),' +
      '[autocomplete]:not([autocomplete=on i],[autocomplete=off i])';
    const safeText = node => node && !node.closest(privateText) && !node.querySelector(privateText);
    const rendered = node => {
      if(node.localName === 'label' && node.control) return labelText(node,node.control);
      return safeText(node) ? clean(node.innerText) : '';
    };
    const labelText = (label,node) => {
      if(!label.contains(node)) return safeText(label) ? clean(label.innerText) : '';
      const parts = [];
      const walker = document.createTreeWalker(label,NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT);
      while(walker.nextNode()){
        const text = walker.currentNode;
        if(node.contains(text) || text.parentElement?.closest(privateText)) continue;
        if(text.nodeType === 3 && visible(text.parentElement)) parts.push(text.data);
        if(text.localName === 'br') parts.push(' ');
      }
      return clean(parts.join(''));
    };
    let labelIndex;
    const associated = node => {
      if(!labelIndex){
        labelIndex = new Map();
        for(const label of document.querySelectorAll('label')){
          const control = label.control;
          if(!control) continue;
          if(!labelIndex.has(control)) labelIndex.set(control,[]);
          labelIndex.get(control).push(label);
        }
      }
      return labelIndex.get(node) || [];
    };
    const labels = node => associated(node).map(label => labelText(label,node));
    const name = node => {
      const ids = clean(node.getAttribute('aria-labelledby')).split(' ').filter(Boolean);
      return clean(ids.map(id => document.getElementById(id)).filter(safeText).map(e => e.textContent).join(' ')) ||
        clean(node.getAttribute('aria-label')) ||
        clean(labels(node).join(' ')) ||
        clean(node.getAttribute('alt')) || clean(node.getAttribute('placeholder')) ||
        (node instanceof HTMLSelectElement ? '' : rendered(node)) || clean(node.title);
    };
    const referenceKey = Symbol.for('SolaraAgentReferences');
    const reference = node => {
      if(!document[referenceKey]){
        const reset = () => {
          const prefix = btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(12))))
            .replaceAll('+','-').replaceAll('/','_');
          document[referenceKey] = {prefix, next:1};
        };
        reset();
        addEventListener('pagehide',reset,true);
        globalThis.navigation?.addEventListener('currententrychange',reset);
      }
      const scope = document[referenceKey];
      if(node[referenceKey]?.scope !== scope)
        node[referenceKey] = {scope, ref:'@'+scope.prefix+'.'+scope.next++};
      return node[referenceKey].ref;
    };
    const describe = node => {
      const state = [];
      if(node.matches(':disabled,[aria-disabled=true]')) state.push('disabled');
      if(node.readOnly || node.matches('[aria-readonly=true]')) state.push('readonly');
      if(node.matches('input[type=password i]')) state.push('password');
      if(node.matches('input[type=file i]')) state.push('unsupported');
      if(node.matches('input[type=checkbox i],input[type=radio i]'))
        state.push(node.indeterminate ? 'mixed' : node.checked ? 'checked' : 'unchecked');
      if(node instanceof HTMLSelectElement) state.push('selected index ' + node.selectedIndex);
      for(const key of ['checked','expanded','pressed','selected']){
        const value = node.getAttribute('aria-'+key);
        if(['true','false','mixed'].includes(value)) state.push(key+'='+value);
      }
      return {ref:reference(node),role:role(node),name:[...name(node)].slice(0,160).join(''),
        state:state.join(' ') || 'enabled'};
    };
    const list = nodes => {
      const elements = [];
      for(const node of nodes){
        if(elements.length === 100) return {elements,untrusted:true,truncated:true};
        elements.push(describe(node));
      }
      return {elements,untrusted:true,truncated:false};
    };
    function* usable(){
      for(const node of document.querySelectorAll(controls))
        if(node instanceof HTMLElement && (visible(node) ||
           ((op === 'check_box' || op === 'uncheck_box') && node instanceof HTMLInputElement &&
            node.type === 'checkbox' && associated(node).some(visible)))) yield node;
    }
    if(op === 'list_elements') return list(usable());
    const resolve = s => {
      if(typeof s !== 'string' || !s || [...s].length > 1024) throw Error();
      if(s.startsWith('@')){
        const scope = document[referenceKey];
        if(scope) for(const node of document.querySelectorAll('*')){
          const saved = node[referenceKey];
          if(saved?.scope === scope && saved.ref === s) return node;
        }
        throw 'stale_ref';
      }
      const label = s.startsWith('label=');
      if(!label && !s.startsWith('text=')){
        const nodes = document.querySelectorAll(s);
        if(nodes.length !== 1) throw Error();
        return nodes[0];
      }
      const wanted = clean(s.slice(s.indexOf('=')+1));
      if(!wanted) throw Error();
      const matches = new Set();
      if(label){
        for(const node of usable()){
          if(name(node) === wanted || labels(node).includes(wanted)) matches.add(node);
          if(matches.size > 100) break;
        }
      } else {
        for(const node of document.querySelectorAll('body *')){
          if(!(node instanceof HTMLElement) || !visible(node) || rendered(node) !== wanted) continue;
          const control = node.closest(controls) || node.closest('label')?.control;
          if(control instanceof HTMLElement) matches.add(control);
          else if(!Array.from(node.children).some(child => visible(child) && rendered(child) === wanted))
            matches.add(node);
          if(matches.size > 100) break;
        }
      }
      if(matches.size > 1) throw {matches:list(matches)};
      return matches.values().next().value;
    };
    const one = s => {
      const node = resolve(s);
      if(!node) throw 'no_match';
      if(!(node instanceof HTMLElement)) throw Error();
      return node;
    };
    try {
      if(op === 'probe_element'){
        const node = resolve(a.selector);
        return !!node && (!a.visible || visible(node));
      }
      if(op === 'capture_element'){
        const node = resolve(a.selector);
        if(!node || !visible(node)) return null;
        const {x,y,width,height} = node.getBoundingClientRect();
        return {x:x+scrollX,y:y+scrollY,width,height};
      }
      const active = document.activeElement;
      if(document.querySelector(':active') || (document.hasFocus() && (active?.isContentEditable ||
         active instanceof HTMLInputElement || active instanceof HTMLTextAreaElement ||
         active instanceof HTMLSelectElement || active?.shadowRoot?.activeElement))) return 'busy';
      if(op === 'scroll_page'){
        if(Object.keys(a).length !== 1) return false;
        if(a.selector){
          const node = resolve(a.selector);
          if(!node || !visible(node)) return 'no_match';
          node.scrollIntoView({block:'center',inline:'nearest',behavior:'instant'});
          let {top,bottom,left,right} = node.getBoundingClientRect();
          for(let parent = node.parentElement; parent && parent !== document.scrollingElement; parent = parent.parentElement){
            const style = getComputedStyle(parent);
            if(style.overflowX === 'visible' && style.overflowY === 'visible') continue;
            const box = parent.getBoundingClientRect();
            if(style.overflowY !== 'visible'){
              top = Math.max(top,box.top);
              bottom = Math.min(bottom,box.bottom);
            }
            if(style.overflowX !== 'visible'){
              left = Math.max(left,box.left);
              right = Math.min(right,box.right);
            }
          }
          return (Math.max(top,0) < Math.min(bottom,innerHeight) &&
                  Math.max(left,0) < Math.min(right,innerWidth)) || 'no_scroll';
        }
        const y = scrollY;
        if(Number.isInteger(a.by) && a.by && Math.abs(a.by) <= 1000000)
          scrollBy({top:a.by,behavior:'instant'});
        else if(a.edge === 'top' || a.edge === 'bottom')
          scrollTo({top:a.edge === 'top' ? 0 : document.scrollingElement.scrollHeight,behavior:'instant'});
        else return false;
        return scrollY !== y || 'no_scroll';
      }
      if(op === 'check_box' || op === 'uncheck_box'){
        const node = one(a.selector);
        if(!(node instanceof HTMLInputElement) || node.type !== 'checkbox' ||
           node.matches(':disabled,[aria-disabled=true]')) return 'not_checkable';
        const checked = op === 'check_box';
        if(node.checked !== checked) node.click();
        return (node.isConnected && node.checked === checked && !node.indeterminate) || 'not_checkable';
      }
      if(op === 'select_option'){
        const node = one(a.selector);
        if(!(node instanceof HTMLSelectElement) || node.multiple || node.matches(':disabled,[aria-disabled=true]')) return 'no_option';
        const options = Array.from(node.options).filter(o => o.value === a.option || o.label === a.option);
        if(options.length !== 1 || options[0].matches(':disabled')) return 'no_option';
        if(!options[0].selected){
          node.selectedIndex = options[0].index;
          node.dispatchEvent(new Event('input',{bubbles:true,composed:true}));
          node.dispatchEvent(new Event('change',{bubbles:true}));
        }
        return (node.isConnected && options[0].selected && options[0].closest('select') === node) || 'no_option';
      }
      if(op === 'click'){
        const node = one(a.selector);
        const control = node.closest('label')?.control;
        if(node.matches('input[type=file],:disabled') || (control && control !== node &&
           !(control instanceof HTMLInputElement && ['checkbox','radio'].includes(control.type)))) return false;
        node.click();
        return true;
      }
      const fields = op === 'type_text' ? [{selector:a.selector,value:a.text}] : a.fields;
      if(!Array.isArray(fields) || !fields.length || fields.length > 32) return false;
      const writable = node => !node.matches(':disabled') && !node.readOnly &&
        (node instanceof HTMLTextAreaElement || (node instanceof HTMLInputElement &&
          ['text','search','tel','url','password','email'].includes(node.type)));
      if(op === 'fill_form' && a.selectors){
        const nodes = a.selectors.map(one);
        if(new Set(nodes).size !== nodes.length || !nodes.every(writable)) return false;
      }
      for(const {selector,value} of fields){
        const node = one(selector);
        if(typeof value !== 'string' || [...value].length > 16384 || !writable(node)) return false;
        if(op === 'type_text'){
          const append = a.position === 'end';
          const start = append ? node.value.length : node.selectionStart ?? node.value.length;
          const end = append ? start : node.selectionEnd ?? start;
          if(node.maxLength >= 0 && node.value.length - (end - start) + value.length > node.maxLength) return false;
          if(node.selectionStart === null) node.value += value;
          else node.setRangeText(value,start,end,'end');
          node.dispatchEvent(new InputEvent('input',{bubbles:true,composed:true,inputType:'insertText',data:value}));
        } else {
          node.value = value;
          node.dispatchEvent(new Event('input',{bubbles:true}));
          node.dispatchEvent(new Event('change',{bubbles:true}));
        }
      }
      return true;
    } catch(error) {
      if(error === 'stale_ref' || error === 'no_match' || error?.matches) return error;
      throw error;
    }
  })(')JS",
                       command, "',", *json, ")"});
}

}

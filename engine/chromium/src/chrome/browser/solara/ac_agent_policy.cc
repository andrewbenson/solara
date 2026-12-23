#include "chrome/browser/solara/ac_agent_policy.h"

#include <algorithm>
#include <utility>

#include "base/base64.h"
#include "base/json/json_reader.h"
#include "base/json/json_writer.h"
#include "base/no_destructor.h"
#include "base/strings/escape.h"
#include "base/strings/strcat.h"
#include "base/strings/string_split.h"
#include "base/strings/string_util.h"
#include "third_party/re2/src/re2/re2.h"
#include "url/gurl.h"
#include "url/origin.h"

namespace solara {

namespace {
using Pattern = base::NoDestructor<re2::RE2>;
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

bool AgentEvaluationFits(const base::Value& value) {
  auto json = base::WriteJson(value);
  return json && json->size() <= kAgentBytes;
}

bool AgentEvaluationReply(std::string_view message) {
  return message.starts_with(R"({"id":3,)");
}

bool AgentAllows(std::string_view level,
                 std::string_view command,
                 bool bodies) {
  if (level != "read" && level != "act" && level != "developer")
    return false;
  if (bodies)
    return command == "network" && level == "developer";
  if (command == "console" || command == "network")
    return true;
  if (command == "click" || command == "type_text" || command == "fill_form")
    return level != "read";
  return level == "developer" &&
         (command == "evaluate" || command == "emulate");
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
  if (!spec || !method || method->empty() || method->size() > 32 ||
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
      if (!bytes || !base::Base64Decode(*bytes, &part) ||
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
  if (command != "click" && command != "type_text" && command != "fill_form")
    return std::nullopt;
  auto json = base::WriteJson(arguments);
  if (!json || json->size() > 262144)
    return std::nullopt;
  return base::StrCat({R"JS(((op,a)=>{
    const active = document.activeElement;
    if(document.querySelector(':active') || (document.hasFocus() && (active?.isContentEditable ||
       active instanceof HTMLInputElement || active instanceof HTMLTextAreaElement ||
       active instanceof HTMLSelectElement || active?.shadowRoot?.activeElement))) return 'busy';
    const one = s => {
      if(typeof s !== 'string' || !s || [...s].length > 1024) throw Error();
      const nodes = document.querySelectorAll(s);
      if(nodes.length !== 1 || !(nodes[0] instanceof HTMLElement)) throw Error();
      return nodes[0];
    };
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
    for(const {selector,value} of fields){
      const node = one(selector);
      if(typeof value !== 'string' || [...value].length > 16384 || node.matches(':disabled') || node.readOnly ||
         !(node instanceof HTMLTextAreaElement || (node instanceof HTMLInputElement &&
           ['text','search','tel','url','password','email'].includes(node.type)))) return false;
      if(op === 'type_text'){
        const start = node.selectionStart ?? node.value.length;
        const end = node.selectionEnd ?? start;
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
  })(')JS",
                       command, "',", *json, ")"});
}

}

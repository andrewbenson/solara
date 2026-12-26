#include "chrome/browser/solara/ac_agent_policy.h"

#include <limits>
#include <string>
#include <utility>
#include <vector>

#include "base/files/scoped_temp_dir.h"
#include "base/json/json_writer.h"
#include "chrome/browser/solara/ac_agent_recording.h"
#include "testing/gtest/include/gtest/gtest.h"

namespace solara {
namespace {

TEST(AgentPolicyTest, IndependentQueuesAndCancellation) {
  using Admission = AgentQueue::Admission;
  AgentQueue queue;
  EXPECT_EQ(Admission::kStart, queue.Enter(1, "a"));
  EXPECT_EQ(Admission::kWait, queue.Enter(1, "b"));
  EXPECT_EQ(Admission::kStart, queue.Enter(2, "c"));
  EXPECT_EQ(Admission::kWait, queue.Enter(1, "d"));
  EXPECT_EQ(Admission::kWait, queue.Enter(1, "e"));
  EXPECT_EQ(Admission::kBusy, queue.Enter(1, "f"));
  EXPECT_TRUE(queue.Leave(1, "d").empty());
  EXPECT_TRUE(queue.Leave(2, "c").empty());
  EXPECT_EQ("b", queue.Leave(1, "a"));
  EXPECT_EQ("e", queue.Leave(1, "b"));
  EXPECT_TRUE(queue.Leave(1, "e").empty());
  EXPECT_EQ(Admission::kStart, queue.Enter(1, "g"));
}

TEST(AgentPolicyTest, EvaluationIncludesQuotesAndEscaping) {
  EXPECT_TRUE(AgentEvaluationFits(base::Value(std::string(kAgentBytes - 2, 'a'))));
  EXPECT_FALSE(AgentEvaluationFits(base::Value(std::string(kAgentBytes - 1, 'a'))));
  EXPECT_FALSE(AgentEvaluationFits(base::Value(std::string(kAgentBytes / 2, '\n'))));
}

TEST(AgentPolicyTest, LargeEvaluationEnvelopeExcludesEvents) {
  EXPECT_TRUE(AgentEvaluationReply(R"({"id":3,"result":{}})"));
  EXPECT_FALSE(AgentEvaluationReply(R"({"id":30,"result":{}})"));
  EXPECT_FALSE(AgentEvaluationReply(
      R"({"method":"Runtime.consoleAPICalled","params":{"id":3}})"));
}

TEST(AgentPolicyTest, OnlyReviewedOperationsAtEachLevel) {
  for (auto level : {"off", "read", "act", "developer", "owner"}) {
    const bool developer = level == std::string_view("developer");
    const bool act = developer || level == std::string_view("act");
    const bool read = act || level == std::string_view("read");
    EXPECT_EQ(read, AgentAllows(level, "console", false));
    EXPECT_EQ(read, AgentAllows(level, "network", false));
    EXPECT_EQ(developer, AgentAllows(level, "network", true));
    EXPECT_EQ(read, AgentAllows(level, "list_elements", false));
    EXPECT_EQ(read, AgentAllows(level, "protected_viewport", false));
    EXPECT_FALSE(AgentAllows(level, "protected_viewport", true));
    EXPECT_EQ(developer, AgentAllows(level, "probe_element", false));
    for (auto name : {"type_text", "fill_form", "click", "back_tab", "forward_tab",
                      "select_option", "check_box", "uncheck_box", "scroll_page"})
      EXPECT_EQ(act, AgentAllows(level, name, false));
    for (auto name : {"page_memory", "heap_snapshot", "cpu_profile", "emulate", "evaluate", "capture_page", "capture_element", "print_pdf"})
      EXPECT_EQ(developer, AgentAllows(level, name, false));
    EXPECT_EQ(developer, AgentAllows(level, "type_text", false, true));
    EXPECT_FALSE(AgentAllows(level, "click", false, true));
    EXPECT_FALSE(AgentAllows(level, "type_text", true, true));
    for (auto name : {"key_tab", "mouse_tab", "screenshot_tab", "pdf_tab",
                      "Runtime.evaluate", "exec", "Target.attachToTarget",
                      "Network.getCookies"})
      EXPECT_FALSE(AgentAllows(level, name, false));
  }
}

TEST(AgentPolicyTest, CaptureDimensionsAfterRounding) {
  EXPECT_TRUE(AgentPixels(2000, 2000, 2));
  EXPECT_TRUE(AgentPixels(8192, 1, 2));
  EXPECT_FALSE(AgentPixels(2000.01, 2000, 2));
  EXPECT_FALSE(AgentPixels(8192.01, 1, 2));
  EXPECT_FALSE(AgentPixels(1, 16385, 1));
  for (double bad : {0., -1., std::numeric_limits<double>::infinity(),
                     std::numeric_limits<double>::quiet_NaN()}) {
    EXPECT_FALSE(AgentPixels(bad, 1, 1));
    EXPECT_FALSE(AgentPixels(1, bad, 1));
    EXPECT_FALSE(AgentPixels(1, 1, bad));
  }
}

TEST(AgentPolicyTest, CaptureClipsInDeviceIndependentPixels) {
  base::DictValue metrics;
  metrics.SetByDottedPath("contentSize.width", 1601);
  metrics.SetByDottedPath("contentSize.height", 2400);
  metrics.SetByDottedPath("cssVisualViewport.zoom", 1.25);
  metrics.SetByDottedPath("cssVisualViewport.scale", 1);
  auto full = AgentClip(metrics, nullptr, 2);
  ASSERT_TRUE(full);
  EXPECT_EQ(800.5, full->FindDouble("width"));
  EXPECT_EQ(1200, full->FindDouble("height"));
  base::DictValue box;
  box.Set("x", 12);
  box.Set("y", 8);
  box.Set("width", 1600);
  box.Set("height", 1600);
  auto clip = AgentClip(metrics, &box, 2);
  ASSERT_TRUE(clip);
  EXPECT_EQ(15, clip->FindDouble("x"));
  EXPECT_EQ(10, clip->FindDouble("y"));
  EXPECT_EQ(2000, clip->FindDouble("width"));
  box.Set("width", 1600.01);
  EXPECT_FALSE(AgentClip(metrics, &box, 2));
  box.Set("width", 0);
  EXPECT_FALSE(AgentClip(metrics, &box, 2));
  box.Set("width", 10);
  box.Set("x", -1);
  EXPECT_FALSE(AgentClip(metrics, &box, 2));
  EXPECT_FALSE(AgentClip(metrics, nullptr, 0));
  metrics.SetByDottedPath("cssVisualViewport.scale", 2);
  EXPECT_FALSE(AgentClip(metrics, nullptr, 2));
  base::DictValue args;
  EXPECT_FALSE(AgentExpression("capture_element", args));
  args.Set("selector", "div");
  EXPECT_TRUE(AgentExpression("capture_element", args));
  args.Set("expression", "document.body");
  EXPECT_FALSE(AgentExpression("capture_element", args));
}

TEST(AgentPolicyTest, ArtifactDeadlinesAreFifteenSeconds) {
  for (auto name : {"capture_page", "capture_element", "print_pdf"})
    EXPECT_EQ(15000, AgentDeadlineMs(name));
}

TEST(AgentPolicyTest, BoundedArtifacts) {
  base::DictValue args;
  EXPECT_EQ("1-20", AgentPages(args));
  args.Set("first", 981);
  args.Set("last", 1000);
  EXPECT_EQ("981-1000", AgentPages(args));
  for (int last : {0, 980, 1001}) {
    args.Set("last", last);
    EXPECT_FALSE(AgentPages(args));
  }
  args.Set("first", 1);
  args.Set("last", 21);
  EXPECT_FALSE(AgentPages(args));
  args.Set("last", "1");
  EXPECT_FALSE(AgentPages(args));
  args.Set("last", 1);
  args.Set("transferMode", "ReturnAsStream");
  EXPECT_FALSE(AgentPages(args));
  EXPECT_FALSE(AgentArtifact("", true));
  EXPECT_FALSE(AgentArtifact("JVBERi0=", false));
  EXPECT_TRUE(AgentArtifact("JVBERi0=", true));
  EXPECT_TRUE(AgentArtifact("iVBORw0KGgo=", false));
  EXPECT_FALSE(AgentArtifact("iVBORw0KGgo!", false));
  std::string limit = "JVBERi0" + std::string(2796203 - 7, 'A') + "=";
  EXPECT_TRUE(AgentArtifact(limit, true));
  limit.back() = 'A';
  EXPECT_FALSE(AgentArtifact(limit, true));
  EXPECT_FALSE(AgentArtifact(limit + "AAAA", true));
}

TEST(AgentPolicyTest, RestrictedInput) {
  for (auto name : {"send_keys", "send_mouse"}) {
    EXPECT_FALSE(AgentAllows("read", name, false));
    EXPECT_FALSE(AgentAllows("act", name, false));
    EXPECT_FALSE(AgentAllows("developer", name, false));
  }
  base::DictValue args;
  base::ListValue keys;
  for (int i = 0; i < 8; ++i)
    keys.Append("ArrowLeft");
  args.Set("keys", std::move(keys));
  args.Set("shift", true);
  EXPECT_TRUE(AgentKeys(args));
  args.FindList("keys")->Append("ArrowLeft");
  EXPECT_FALSE(AgentKeys(args));
  for (auto key : {"Escape", "Meta", "Command", "Tab", "F1", "a"}) {
    args.Set("keys", base::ListValue().Append(key));
    EXPECT_FALSE(AgentKeys(args));
  }
  args.Set("keys", base::ListValue().Append("Enter"));
  args.Set("modifiers", 4);
  EXPECT_FALSE(AgentKeys(args));
  base::DictValue mouse;
  mouse.Set("action", "click");
  mouse.Set("x", 0);
  mouse.Set("y", 49);
  EXPECT_TRUE(AgentMouse(mouse, 100, 50));
  EXPECT_FALSE(AgentMouse(mouse, 100, 49));
  mouse.Set("x", -1);
  EXPECT_FALSE(AgentMouse(mouse, 100, 50));
  mouse.Set("x", 100);
  EXPECT_FALSE(AgentMouse(mouse, 100, 50));
  mouse.Set("x", 1);
  mouse.Set("action", "press");
  EXPECT_FALSE(AgentMouse(mouse, 100, 50));
  mouse.Set("action", "move");
  EXPECT_TRUE(AgentMouse(mouse, 100, 50));
  mouse.Set("button", "back");
  EXPECT_FALSE(AgentMouse(mouse, 100, 50));
}

TEST(AgentPolicyTest, SanitizedRequestAndRedirect) {
  base::DictValue params;
  params.Set("frameId", "main");
  params.SetByDottedPath("initiator.type", "parser");
  params.SetByDottedPath("initiator.url", "https://example.test/");
  params.SetByDottedPath("request.method", "POST");
  params.SetByDottedPath(
      "request.url",
      "https://user:secret@example.test:8443/docs/name%40example.test/"
      "abcdefghijk1234567890/aaa.bbb.cccccc?%74oken=secret&q=a&q=b#secret");
  params.SetByDottedPath("request.headers.cOoKiE", "secret");
  params.SetByDottedPath("request.headers.Authorization", "secret");
  params.SetByDottedPath("request.postData", "secret");
  auto request = AgentRequest(params, "main");
  ASSERT_TRUE(request);
  EXPECT_EQ(4u, request->size());
  ASSERT_TRUE(request->FindString("url"));
  EXPECT_EQ(
      "https://example.test:8443/docs/[redacted]/[redacted]/"
      "[redacted]?%74oken=[redacted]&q=[redacted]&q=[redacted]",
      *request->FindString("url"));
  EXPECT_FALSE(AgentRequest(params, "child"));
  params.SetByDottedPath("initiator.url", "chrome-extension://abc/script");
  EXPECT_FALSE(AgentRequest(params, "main"));
  params.SetByDottedPath("initiator.url", "https://example.test/");
  params.Set("redirectResponse", base::DictValue());
  auto redirect = AgentRequest(params, "main");
  ASSERT_TRUE(redirect);
  EXPECT_EQ(*request, *redirect);
  params.SetByDottedPath("initiator.url", "chrome-extension://abc/script");
  EXPECT_FALSE(AgentRequest(params, "main", true));
  params.SetByDottedPath("initiator.url", "https://");
  EXPECT_FALSE(AgentRequest(params, "main", true));
  params.Remove("initiator");
  params.SetByDottedPath("request.url", "https://example.test/");
  EXPECT_FALSE(AgentRequest(params, "main"));
  auto hop = AgentRequest(params, "main", true);
  ASSERT_TRUE(hop);
  EXPECT_EQ("https://example.test/", *hop->FindString("url"));
  EXPECT_FALSE(AgentRequest(params, "child", true));
  params.SetByDottedPath("initiator.type", "other");
  EXPECT_TRUE(AgentRequest(params, "main", true));
  EXPECT_FALSE(AgentRequest(params, "main"));
}

TEST(AgentPolicyTest, RejectPrivilegedAndMalformedDestinations) {
  base::DictValue params;
  params.Set("frameId", "main");
  params.SetByDottedPath("initiator.type", "parser");
  params.SetByDottedPath("initiator.url", "https://example.test/");
  params.SetByDottedPath("request.method", "GET");
  for (auto url : {"chrome://flags", "chrome-extension://abc/", "file:///tmp/x",
                   "data:,x", "invalid"}) {
    params.SetByDottedPath("request.url", url);
    EXPECT_FALSE(AgentRequest(params, "main"));
  }
}

TEST(AgentPolicyTest, RecursiveBodyRedactionAndLimits) {
  auto body = AgentBody(
      R"([{"count":2,"nested":[{"api_key":"private","sessionId":{"x":"private"},"accessToken":"private","Password":"private"}]}])",
      "application/problem+json; charset=UTF-8");
  ASSERT_TRUE(body);
  EXPECT_EQ(std::string::npos, body->find("private"));
  EXPECT_NE(std::string::npos, body->find(R"("count":2)"));
  EXPECT_EQ(AgentBody("password=private&ok=yes", "text/plain"),
            "password=[redacted]&ok=yes");
  EXPECT_EQ(AgentBody("hello", "TEXT/PLAIN; charset=utf-8"), "hello");
  EXPECT_FALSE(AgentBody("{}", "image/png"));
  EXPECT_FALSE(AgentBody("{broken", "application/json"));
  EXPECT_TRUE(AgentBody(std::string(kAgentBytes, 'a'), "text/plain"));
  EXPECT_FALSE(AgentBody(std::string(kAgentBytes + 1, 'a'), "text/plain"));
}

TEST(AgentPolicyTest, JoinTextBeforeRedaction) {
  base::DictValue request;
  base::ListValue entries;
  entries.Append(base::DictValue().Set("bytes", "cGFzcw=="));
  entries.Append(base::DictValue().Set("bytes", "d29yZD1wcml2YXRl"));
  request.Set("postDataEntries", std::move(entries));
  EXPECT_EQ(AgentPostData(request, "text/plain"), "password=[redacted]");
  EXPECT_FALSE(AgentPostData(request, "application/octet-stream"));
  request.FindList("postDataEntries")->Append(base::DictValue());
  EXPECT_FALSE(AgentPostData(request, "text/plain"));
}

TEST(AgentPolicyTest, HeaderNamesAndValues) {
  base::DictValue source;
  base::DictValue headers;
  for (auto key : {"cOOkie", "Set-Cookie", "authorization",
                   "Proxy-Authorization", "X-API-Key"})
    headers.Set(key, "private");
  headers.Set("Custom", "Bearer private");
  headers.Set("Link", "</next?q=private>");
  headers.Set("Refresh", "0;url=/next?q=private");
  headers.Set("Other", "https://example.test/?q=private");
  headers.Set("Late", "private" + std::string(4096, ' ') + "Bearer token");
  headers.Set("Content-Type", "application/json");
  headers.Set("Accept", "text/plain");
  source.Set("headers", std::move(headers));
  base::DictValue row;
  EXPECT_EQ("application/json", AgentHeaders(source, row, true));
  auto output = base::WriteJson(row);
  ASSERT_TRUE(output);
  EXPECT_EQ(std::string::npos, output->find("private"));
  EXPECT_NE(std::string::npos, output->find("text/plain"));
}

TEST(AgentPolicyTest, OversizedMimeDoesNotAuthorizeBody) {
  base::DictValue source;
  source.SetByDottedPath("headers.Content-Type",
                         "text/plain;" + std::string(4096, 'a'));
  base::DictValue row;
  EXPECT_TRUE(AgentHeaders(source, row, true).empty());
}

TEST(AgentPolicyTest, AllArgumentsWithoutElementData) {
  base::ListValue args;
  args.Append(base::DictValue().Set("value", 42));
  args.Append(base::DictValue()
                  .Set("subtype", "node")
                  .Set("description", "private")
                  .Set("value", "private"));
  std::string words;
  while (words.size() < 4100)
    words += "word ";
  args.Append(base::DictValue().Set("value", words));
  auto previews = AgentPreviews(args);
  ASSERT_TRUE(previews);
  ASSERT_EQ(3u, previews->size());
  EXPECT_EQ("42", (*previews)[0].GetString());
  EXPECT_EQ("[element]", (*previews)[1].GetString());
  EXPECT_EQ(4096u, (*previews)[2].GetString().size());
}

TEST(AgentPolicyTest, QueryPartsWithoutPlainNamesAreHidden) {
  constexpr char kSecret[] = "abcdefghijk1234567890";
  for (const auto& [query, expected] :
       std::vector<std::pair<std::string, std::string>>{
           {std::string("?") + kSecret, "?[redacted]=[redacted]"},
           {"?short", "?[redacted]=[redacted]"},
           {std::string("?a=1&") + kSecret, "?a=[redacted]&[redacted]=[redacted]"},
           {"?%61bcdefghijk1234567890", "?[redacted]=[redacted]"},
           {"?%61bcdefghijk1234567890=1", "?[redacted]=[redacted]"},
           {"?page=2", "?page=[redacted]"}}) {
    base::DictValue params;
    params.Set("frameId", "main");
    params.SetByDottedPath("initiator.type", "parser");
    params.SetByDottedPath("initiator.url", "https://example.test/");
    params.SetByDottedPath("request.method", "GET");
    params.SetByDottedPath("request.url", "https://example.test/" + query);
    auto request = AgentRequest(params, "main");
    ASSERT_TRUE(request);
    EXPECT_EQ("https://example.test/" + expected, *request->FindString("url"));
  }
}

TEST(AgentPolicyTest, ConsoleTextHidesSecrets) {
  for (const auto& [text, expected] :
       std::vector<std::pair<std::string, std::string>>{
           {"loaded 3 items from www.example.test", "loaded 3 items from www.example.test"},
           {"token=hidden1", "token=[redacted]"},
           {R"({"password":"hidden1&hidden1","page":2})",
            R"({"page":2,"password":[redacted])"},
           {R"(sent {"password":"hidden1&hidden1"})", R"(sent {"password":[redacted])"},
           {R"(Bearer "Bearer hidden1")", "[redacted]"},
           {R"(?code="two hidden1")", "?[redacted]"},
           {"https://a.test?email=me@a.test", "https://a.test?[redacted]"},
           {"sent Bearer hidden1 now", "sent [redacted] now"},
           {"GET https://a.test/x?hidden1 ok", "GET https://a.test/x?[redacted] ok"},
           {"GET https://a.test/x?q=1&hidden1#hidden1 ok", "GET https://a.test/x?[redacted] ok"},
           {"GET https://a.test/x#hidden1 ok", "GET https://a.test/x?[redacted] ok"},
           {"GET /x?q=hidden1&hidden1 ok", "GET /x?[redacted] ok"},
           {"GET /x?hidden1 ok", "GET /x?[redacted] ok"},
           {"#code=hidden1", "#[redacted]"},
           {"?password='hidden1'", "?[redacted]"},
           {"?password=x@y z", "?[redacted]"},
           {"?password=hidden1 hidden1", "?[redacted]"},
           {"/x?token: hidden1", "/x?[redacted] [redacted]"},
           {"https://a.test/?secret=\"hidden1\" hidden1", "https://a.test/?[redacted]"},
           {"Authorization: Bearer hidden1 hidden1", "Authorization: [redacted]"},
           {"password:\nhidden1", "password:\n[redacted]"},
           {"/cb#code=hidden1&state=hidden1", "/cb#[redacted]"},
           {"?hidden1&state=hidden1", "?[redacted]"},
           {"clicked #menu, ready? yes", "clicked #menu, ready? yes"},
           {"Server=tcp://db.example;Password=p@hidden1",
            "Server=tcp://[redacted]"},
           {"https://me:hidden1?x@a.test/", "https://[redacted]"},
           {"https://me:hidden1#x@a.test/", "https://[redacted]"},
           {"https://me@corp.test:hidden1@a.test/", "https://[redacted]@a.test/"},
           {R"({"body":"{\"password\":\"hidden1\"}"})",
            R"({"body":"{\"password\":[redacted])"},
           {R"(sent {\"otp\": \"hidden1\"})", R"(sent {\"otp\": [redacted])"},
           {"雪 🔑 password=秘密🌙", "雪 🔑 password=[redacted]"},
           {"Bearer https://a.test/?token=hidden1 more", "[redacted]"},
           {"aB3/aB3/aB3/aB3/aB3/aB3/aB3/aB3/aB3/aB3/-----BEGIN KEY-----hidden1",
            "[redacted]"},
           {"https://me:hidden1@a.test/", "https://[redacted]@a.test/"},
           {"https://me:hidden1!key=x@a.test/", "https://[redacted]"},
           {"https://hidden1key:x@a.test/", "https://[redacted]"},
           {"https://a.test/?password=hidden1@b hidden1", "https://a.test/?[redacted]"},
           {"-----BEGIN PRIVATE KEY-----\nhidden1\n-----END PRIVATE KEY----- ok", "[redacted]"},
           {"use internationalizationhelper", "use internationalizationhelper"},
           {"id hidden1abcdefghijklmn", "id [redacted]"},
           {"id aB3/aB3aB3aB3aB3/aB3aB3aB3aB3/aB3aB3aB3aB3", "id [redacted]"},
           {"at /assets/scripts/components/navigation/index.js",
            "at /assets/scripts/components/navigation/index.js"},
           {"id abcdefghijklmnopqrstuvwxyzabcdefgh", "id [redacted]"}}) {
    base::ListValue args;
    args.Append(base::DictValue().Set("value", text));
    auto previews = AgentPreviews(args);
    ASSERT_TRUE(previews);
    EXPECT_EQ(expected, (*previews)[0].GetString());
  }
  base::ListValue pair;
  pair.Append(base::DictValue().Set("value", "loaded"));
  pair.Append(base::DictValue().Set("value", "the token is %s for %s"));
  pair.Append(base::DictValue().Set("value", "hidden1"));
  pair.Append(base::DictValue().Set("value", "hidden2"));
  auto previews = AgentPreviews(pair);
  ASSERT_TRUE(previews);
  EXPECT_EQ("loaded", (*previews)[0].GetString());
  EXPECT_EQ("[redacted]", (*previews)[2].GetString());
  EXPECT_EQ("[redacted]", (*previews)[3].GetString());
}

TEST(AgentPolicyTest, ConsoleTextLimits) {
  std::string text;
  std::string expected;
  for (int i = 0; i < 2000; ++i) {
    text += "/?a ";
    expected += "/?[redacted] ";
  }
  base::ListValue args;
  args.Append(base::DictValue().Set("value", text));
  std::string prefix = "-----BEGIN DATA-----" + std::string(16328, ' ') +
                       "-----END DATA-----\n";
  ASSERT_EQ(16384u - 17, prefix.size());
  args.Append(base::DictValue().Set("value", prefix + "password=hidden1秘密hidden2"));
  args.Append(base::DictValue().Set("value", prefix + "https://me:hidden1@a.test/"));
  auto previews = AgentPreviews(args);
  ASSERT_TRUE(previews);
  ASSERT_EQ(3u, previews->size());
  EXPECT_EQ(expected.substr(0, 4096), (*previews)[0].GetString());
  EXPECT_EQ("[redacted]\npassword=[redacted]", (*previews)[1].GetString());
  EXPECT_EQ("[redacted]\nhttps://[redacted]", (*previews)[2].GetString());
}

TEST(AgentPolicyTest, StructuredConsoleAndPreviewProperties) {
  base::ListValue properties;
  properties.Append(base::DictValue().Set("name", "label").Set("type", "string")
                        .Set("value", "雪"));
  properties.Append(base::DictValue().Set("name", "password").Set("type", "string")
                        .Set("value", "hidden1"));
  properties.Append(base::DictValue().Set("name", "link").Set("type", "string")
                        .Set("value", "https://me:hidden1!key=x@a.test/"));
  base::DictValue object;
  object.Set("type", "object");
  object.SetByDottedPath("preview.properties", std::move(properties));
  base::ListValue args;
  args.Append(std::move(object));
  args.Append(base::DictValue().Set("value", R"({"page":2,"pass\u0077ord":"hidden1"})"));
  auto previews = AgentPreviews(args);
  ASSERT_TRUE(previews);
  ASSERT_EQ(2u, previews->size());
  EXPECT_EQ("object label: 雪 password: […] link: https://[redacted]",
            (*previews)[0].GetString());
  EXPECT_EQ(R"({"page":2,"password":[redacted])", (*previews)[1].GetString());
}

TEST(AgentPolicyTest, SelectorsAreSerializedData) {
  for (auto selector : {R"(label='");globalThis.ran=true;(")", R"(text=`${alert(1)}`)", R"([name="\\"])"}) {
    base::DictValue args;
    args.Set("selector", selector);
    auto json = base::WriteJson(args);
    ASSERT_TRUE(json);
    for (auto command : {"click", "capture_element", "probe_element", "check_box", "scroll_page"}) {
      auto script = AgentExpression(command, args);
      ASSERT_TRUE(script);
      EXPECT_TRUE(script->ends_with(*json + ")"));
    }
    EXPECT_FALSE(AgentExpression(selector, args));
  }
}

TEST(AgentPolicyTest, ExactAgentProtocol) {
  base::DictValue request;
  EXPECT_FALSE(AgentProtocol(request));
  for (int version : {1, 2, 3, 4, 5}) {
    request.Set("agentProtocol", version);
    EXPECT_EQ(version == 5, AgentProtocol(request));
  }
  request.Set("agentProtocol", "5");
  EXPECT_FALSE(AgentProtocol(request));
}

TEST(AgentPolicyTest, ExplicitInsertionPosition) {
  base::DictValue args;
  args.Set("selector", "#q");
  args.Set("text", "hé");
  EXPECT_TRUE(AgentExpression("type_text", args));
  for (auto position : {"selection", "end"}) {
    args.Set("position", position);
    EXPECT_TRUE(AgentExpression("type_text", args));
  }
  args.Set("position", "start");
  EXPECT_FALSE(AgentExpression("type_text", args));
  args.Set("position", true);
  EXPECT_FALSE(AgentExpression("type_text", args));
}

TEST(AgentPolicyTest, RecordingNeedsPrivateUnlinkedEmptyFile) {
  base::ScopedTempDir dir;
  ASSERT_TRUE(dir.CreateUniqueTempDir());
  auto path = dir.GetPath().AppendASCII("recording");
  int fd = open(path.value().c_str(), O_RDWR | O_CREAT | O_EXCL, 0600);
  ASSERT_GE(fd, 0);
  EXPECT_FALSE(AgentRecording(fd).ready());
  ASSERT_EQ(unlink(path.value().c_str()), 0);
  ASSERT_EQ(fchmod(fd, 0644), 0);
  EXPECT_FALSE(AgentRecording(fd).ready());
  ASSERT_EQ(fchmod(fd, 0600), 0);
  AgentRecording writer(fd);
  ASSERT_TRUE(writer.ready());
  EXPECT_EQ(writer.remaining(), 128u * 1024 * 1024);
  EXPECT_FALSE(writer.Append(""));
  EXPECT_TRUE(writer.Append(R"({"snapshot":{"node_)"));
  EXPECT_TRUE(writer.Append(R"(count":2},)"));
  EXPECT_TRUE(writer.Append(R"("nodes":[]})"));
  EXPECT_EQ(writer.SnapshotHeader(), R"({"snapshot":{"node_count":2}})");
  EXPECT_FALSE(AgentRecording(fd).ready());
  EXPECT_EQ(close(fd), 0);
  EXPECT_TRUE(writer.Append(" "));
}

TEST(AgentPolicyTest, TimeAndSampleBudgets) {
  for (auto name : {"console", "network", "heap_snapshot", "cpu_profile"}) {
    EXPECT_EQ(29000, AgentDeadlineMs(name));
    EXPECT_TRUE(AgentDuration(name, 25000));
    EXPECT_FALSE(AgentDuration(name, 25001));
    EXPECT_FALSE(AgentDuration(name, 99));
  }
  EXPECT_EQ(15000, AgentDeadlineMs("emulate"));
  EXPECT_TRUE(AgentDuration("emulate", 10000));
  EXPECT_FALSE(AgentDuration("emulate", 10001));
  EXPECT_TRUE(AgentDuration("console", 100));
  AgentSample sample;
  for (int i = 0; i < 8192; ++i)
    ASSERT_TRUE(sample.AcceptMessage(2097152));
  EXPECT_FALSE(sample.AcceptMessage(2097152));
  EXPECT_FALSE(sample.AcceptMessage(2097152));
  EXPECT_EQ(8192, sample.events);
  EXPECT_TRUE(sample.Reserve(2097152));
  EXPECT_FALSE(sample.Reserve(1));
  EXPECT_EQ(1, sample.overflow);
  for (int i = 0; i < 4; ++i)
    EXPECT_TRUE(sample.BeginBody());
  EXPECT_FALSE(sample.BeginBody());
  EXPECT_EQ(2, sample.overflow);
  EXPECT_EQ(4, sample.reading);
}

TEST(AgentPolicyTest, RowAndMessageLimits) {
  AgentSample sample;
  EXPECT_FALSE(sample.AcceptMessage(2097153));
  EXPECT_EQ(0, sample.events);
  EXPECT_TRUE(sample.BeginRow(99));
  EXPECT_EQ(1, sample.sequence);
  EXPECT_FALSE(sample.BeginRow(100));
  EXPECT_EQ(2, sample.sequence);
  EXPECT_EQ(1, sample.overflow);
  EXPECT_FALSE(sample.Reserve(2097153));
  EXPECT_EQ(2097152u, sample.remaining);
  EXPECT_EQ(2, sample.overflow);
}

TEST(AgentPolicyTest, DeveloperExpressionsOnlyOnNamedTool) {
  base::DictValue args;
  for (auto source : {"document.title", "Promise.resolve({ok:true})", "2+2",
                      "window.innerWidth"}) {
    args.Set("expression", source);
    EXPECT_EQ(AgentExpression("evaluate", args),
              std::string("(\n") + source + "\n)");
  }
  EXPECT_FALSE(AgentExpression("Runtime.evaluate", args));
  args.Set("expression", "");
  EXPECT_FALSE(AgentExpression("evaluate", args));
}

}
}

#include "chrome/browser/solara/ac_agent_policy.h"

#include <string>
#include <utility>
#include <vector>

#include "base/json/json_writer.h"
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
    for (auto name : {"type_text", "fill_form", "click"})
      EXPECT_EQ(act, AgentAllows(level, name, false));
    for (auto name : {"emulate", "evaluate"})
      EXPECT_EQ(developer, AgentAllows(level, name, false));
    for (auto name : {"Runtime.evaluate", "exec", "Target.attachToTarget",
                      "Network.getCookies"})
      EXPECT_FALSE(AgentAllows(level, name, false));
  }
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

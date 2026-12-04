// Copyright 2026 Solara. Apache-2.0.

#include <algorithm>
#include <cmath>
#include <compare>
#include <cstdint>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "base/i18n/case_conversion.h"
#include "base/memory/raw_ptr.h"
#include "base/no_destructor.h"
#include "base/scoped_observation.h"
#include "base/strings/string_number_conversions.h"
#include "base/strings/string_split.h"
#include "base/strings/string_util.h"
#include "base/strings/utf_string_conversions.h"
#include "base/task/cancelable_task_tracker.h"
#include "base/time/time.h"
#include "base/timer/timer.h"
#include "chrome/browser/history/history_service_factory.h"
#include "chrome/browser/history/history_utils.h"
#include "chrome/browser/solara/ac_engine.h"
#include "chrome/browser/profiles/profile.h"
#include "components/history/core/browser/history_backend.h"
#include "components/history/core/browser/history_database.h"
#include "components/history/core/browser/history_db_task.h"
#include "components/history/core/browser/history_service.h"
#include "components/history/core/browser/history_service_observer.h"
#include "components/history/core/browser/history_types.h"
#include "components/keyed_service/core/service_access_type.h"
#include "components/url_formatter/url_formatter.h"
#include "sql/database.h"
#include "sql/statement.h"
#include "third_party/icu/source/common/unicode/unorm2.h"
#include "ui/base/page_transition_types.h"
#include "url/gurl.h"

namespace solara {

namespace {

const base::ListValue& EmptyList() {
  static base::NoDestructor<base::ListValue> empty;
  return *empty;
}

constexpr size_t kDefaultMaxUrls = 5000;
constexpr size_t kDefaultMaxVisits = 50;
constexpr int kLibraryPageLimit = 100;
constexpr int kLibraryScanLimit = 512;
constexpr size_t kLibraryQueryBytes = 512;

struct LibraryHistoryCursor {
  int64_t time;
  history::VisitID id;

  static std::optional<LibraryHistoryCursor> Parse(std::string_view text) {
    const size_t separator = text.find(':');
    LibraryHistoryCursor cursor{};
    if (separator == std::string_view::npos ||
        !base::StringToInt64(text.substr(0, separator), &cursor.time) ||
        !base::StringToInt64(text.substr(separator + 1), &cursor.id) ||
        cursor.id <= 0) {
      return std::nullopt;
    }
    return cursor;
  }

  auto operator<=>(const LibraryHistoryCursor&) const = default;

  std::string ToString() const {
    return base::NumberToString(time) + ":" + base::NumberToString(id);
  }
};

std::u16string LibraryHistoryFold(std::u16string_view text) {
  UErrorCode error = U_ZERO_ERROR;
  const UNormalizer2* nfc = unorm2_getNFCInstance(&error);
  if (U_FAILURE(error)) {
    return base::i18n::FoldCase(text);
  }
  std::u16string normalized(text.size(), u'\0');
  int32_t length = unorm2_normalize(nfc, text.data(), text.size(),
                                    normalized.data(), normalized.size(), &error);
  if (error == U_BUFFER_OVERFLOW_ERROR) {
    error = U_ZERO_ERROR;
    normalized.resize(length);
    length = unorm2_normalize(nfc, text.data(), text.size(),
                              normalized.data(), normalized.size(), &error);
  }
  if (U_FAILURE(error)) {
    return base::i18n::FoldCase(text);
  }
  normalized.resize(length);
  return base::i18n::FoldCase(normalized);
}

std::optional<std::vector<std::u16string>> LibraryHistoryWords(
    std::string_view query) {
  const std::u16string text = base::UTF8ToUTF16(query);
  std::vector<std::u16string> words;
  size_t bytes = 0;
  for (std::u16string_view word : base::SplitStringPiece(
           text, base::kWhitespaceUTF16, base::KEEP_WHITESPACE,
           base::SPLIT_WANT_NONEMPTY)) {
    auto folded = LibraryHistoryFold(word);
    bytes += base::UTF16ToUTF8(folded).size() + !words.empty();
    if (bytes > kLibraryQueryBytes) {
      return std::nullopt;
    }
    words.push_back(std::move(folded));
  }
  return words;
}

bool LibraryHistoryMatches(const history::URLRow& row,
                           const std::vector<std::u16string>& words) {
  if (words.empty()) {
    return true;
  }
  std::u16string text = row.title() + u" " + base::UTF8ToUTF16(row.url().spec());
  if (row.url().host().find("xn--") != std::string_view::npos) {
    text += u" " + url_formatter::FormatUrl(
                       row.url(), url_formatter::kFormatUrlOmitNothing,
                       base::UnescapeRule::NONE, nullptr, nullptr, nullptr);
  }
  text = LibraryHistoryFold(text);
  return std::ranges::all_of(words, [&](const std::u16string& word) {
    return text.find(word) != std::u16string::npos;
  });
}

bool LibraryVisitIsVisible(int32_t transition) {
  const auto type = ui::IsValidPageTransitionType(transition)
                        ? ui::PageTransitionFromInt(transition)
                        : ui::PAGE_TRANSITION_LINK;
  return (transition & ui::PAGE_TRANSITION_CHAIN_END) &&
         ui::PageTransitionIsMainFrame(type) &&
         !ui::PageTransitionCoreTypeIs(type,
                                       ui::PAGE_TRANSITION_KEYWORD_GENERATED);
}

base::CancelableTaskTracker& Tracker() {
  static base::NoDestructor<base::CancelableTaskTracker> tracker;
  return *tracker;
}

history::HistoryService* HistoryFor(Profile* profile) {
  if (!profile || profile->IsOffTheRecord()) {
    return nullptr;
  }
  return HistoryServiceFactory::GetForProfile(
      profile, ServiceAccessType::EXPLICIT_ACCESS);
}

double Ms(base::Time time) {
  return std::floor(time.InMillisecondsFSinceUnixEpoch());
}

bool Visible(ui::PageTransition transition) {
  return (transition & ui::PAGE_TRANSITION_CHAIN_END) &&
         !ui::PageTransitionCoreTypeIs(transition,
                                       ui::PAGE_TRANSITION_AUTO_SUBFRAME) &&
         !ui::PageTransitionCoreTypeIs(transition,
                                       ui::PAGE_TRANSITION_MANUAL_SUBFRAME);
}

base::DictValue Row(const history::URLRow& row) {
  return base::DictValue()
      .Set("u", row.url().spec())
      .Set("t", base::UTF16ToUTF8(row.title()))
      .Set("n", row.visit_count());
}

constexpr base::TimeDelta kBatchDelay = base::Milliseconds(20);
constexpr size_t kBatchMax = 2000;

class Watcher : public history::HistoryServiceObserver {
 public:
  Watcher(Profile* profile, history::HistoryService* service)
      : profile_(profile) {
    observation_.Observe(service);
  }

  void OnURLVisited(history::HistoryService*,
                    const history::VisitedURLInfo& info) override {
    if (!Visible(info.visit_row.transition) || info.url_row.hidden()) {
      return;
    }
    Add(Row(info.url_row)
            .Set("kind", "visit")
            .Set("at", Ms(info.visit_row.visit_time)));
  }

  void OnURLsModified(history::HistoryService*,
                      const history::URLRows& changed) override {
    base::ListValue rows;
    for (const auto& row : changed) {
      rows.Append(Row(row));
    }
    Add(base::DictValue().Set("kind", "modified").Set("rows", std::move(rows)));
  }

  void OnHistoryDeletions(history::HistoryService*,
                          const history::DeletionInfo& info) override {
    base::ListValue urls;
    const bool whole_urls = !info.time_range().IsValid() &&
                            !info.IsAllHistory();
    if (whole_urls) {
      for (const auto& row : info.deleted_rows()) {
        urls.Append(row.url().spec());
      }
    }
    Add(base::DictValue()
            .Set("kind", "deleted")
            .Set("all", !whole_urls)
            .Set("urls", std::move(urls)));
  }

  void HistoryServiceBeingDeleted(history::HistoryService*) override;

 private:
  void Add(base::DictValue change) {
    pending_.Append(std::move(change));
    if (pending_.size() >= kBatchMax) {
      Flush();
    } else if (!flush_.IsRunning()) {
      flush_.Start(FROM_HERE, kBatchDelay,
                   base::BindOnce(&Watcher::Flush, base::Unretained(this)));
    }
  }

  void Flush() {
    flush_.Stop();
    if (pending_.empty()) {
      return;
    }
    Emit("history.changed", profile_,
         base::DictValue().Set("kind", "batch").Set("changes",
                                                    std::move(pending_)));
    pending_ = base::ListValue();
  }

  raw_ptr<Profile> profile_;
  base::ListValue pending_;
  base::OneShotTimer flush_;
  base::ScopedObservation<history::HistoryService,
                          history::HistoryServiceObserver>
      observation_{this};
};

std::map<Profile*, std::unique_ptr<Watcher>>& Watchers() {
  static base::NoDestructor<std::map<Profile*, std::unique_ptr<Watcher>>>
      watchers;
  return *watchers;
}

void Watcher::HistoryServiceBeingDeleted(history::HistoryService*) {
  Flush();
  observation_.Reset();
  Watchers().erase(profile_);
}

struct Page {
  GURL url;
  std::u16string title;
  std::vector<base::Time> visits;
};

class MissingVisitsTask : public history::HistoryDBTask {
 public:
  MissingVisitsTask(std::vector<Page> pages,
                    base::TimeDelta tolerance,
                    base::OnceCallback<void(std::vector<Page>)> done)
      : pages_(std::move(pages)),
        tolerance_(tolerance),
        done_(std::move(done)) {}

  bool RunOnDBThread(history::HistoryBackend*,
                     history::HistoryDatabase* db) override {
    for (Page& page : pages_) {
      history::URLRow row;
      const history::URLID id = db->GetRowForURL(page.url, &row);
      if (!id) {
        continue;
      }
      history::VisitVector existing;
      db->GetVisitsForURL(id, &existing);
      std::vector<base::Time> times;
      for (const auto& visit : existing) {
        times.push_back(visit.visit_time);
      }
      std::sort(times.begin(), times.end());
      std::sort(page.visits.begin(), page.visits.end());
      std::vector<bool> used(times.size(), false);
      std::vector<base::Time> missing;
      size_t from = 0;
      for (base::Time t : page.visits) {
        while (from < times.size() && times[from] < t - tolerance_) {
          from++;
        }
        size_t match = from;
        while (match < times.size() && times[match] <= t + tolerance_ &&
               used[match]) {
          match++;
        }
        if (match < times.size() && times[match] <= t + tolerance_) {
          used[match] = true;
        } else {
          missing.push_back(t);
        }
      }
      page.visits = std::move(missing);
      if (!row.title().empty()) {
        page.title.clear();
      }
    }
    return true;
  }

  void DoneRunOnMainThread() override {
    std::move(done_).Run(std::move(pages_));
  }

 private:
  std::vector<Page> pages_;
  base::TimeDelta tolerance_;
  base::OnceCallback<void(std::vector<Page>)> done_;
};

}

}

using solara::Call;
using solara::Reply;

namespace history {

class SolaraLibraryHistoryTask : public HistoryDBTask {
 public:
  SolaraLibraryHistoryTask(std::vector<std::u16string> words,
                           int limit,
                           std::optional<solara::LibraryHistoryCursor> cursor,
                           std::optional<solara::LibraryHistoryCursor> after,
                           Reply reply)
      : words_(std::move(words)),
        limit_(limit),
        cursor_(cursor),
        after_(after),
        reply_(std::move(reply)) {}

  bool RunOnDBThread(HistoryBackend*, HistoryDatabase* db) override {
    if (!db) {
      return true;
    }
    if (cursor_) {
      sql::Statement ties(db->GetDB().GetCachedStatement(
          SQL_FROM_HERE,
          "SELECT v.id,v.visit_time,v.url,v.transition,s.source "
          "FROM visits v INDEXED BY visits_time_index "
          "LEFT JOIN visit_source s ON s.id=v.id "
          "WHERE v.visit_time=? AND v.id<? "
          "ORDER BY v.visit_time DESC,v.id DESC LIMIT ?"));
      if (!ties.is_valid()) {
        return true;
      }
      ties.BindInt64(0, cursor_->time);
      ties.BindInt64(1, cursor_->id);
      ties.BindInt(2, solara::kLibraryScanLimit);
      if (!Read(*db, ties)) {
        return true;
      }
    }
    if (!AtLimit() && !reached_after_) {
      sql::Statement older(db->GetDB().GetCachedStatement(
          SQL_FROM_HERE,
          "SELECT v.id,v.visit_time,v.url,v.transition,s.source "
          "FROM visits v INDEXED BY visits_time_index "
          "LEFT JOIN visit_source s ON s.id=v.id "
          "WHERE v.visit_time<? "
          "ORDER BY v.visit_time DESC,v.id DESC LIMIT ?"));
      if (!older.is_valid()) {
        return true;
      }
      older.BindInt64(0, cursor_ ? cursor_->time
                                 : std::numeric_limits<int64_t>::max());
      older.BindInt(1, solara::kLibraryScanLimit - examined_);
      if (!Read(*db, older)) {
        return true;
      }
    }
    success_ = true;
    return true;
  }

  void DoneRunOnMainThread() override {
    if (!success_) {
      return reply_.Error("history page unavailable");
    }
    base::DictValue page;
    if (AtLimit() && last_) {
      page.Set("next", last_->ToString());
    }
    if (first_) {
      page.Set("first", first_->ToString());
    }
    page.Set("rows", std::move(rows_));
    page.Set("examined", examined_);
    reply_.Send(std::move(page));
  }

 private:
  bool AtLimit() const {
    return examined_ == solara::kLibraryScanLimit ||
           rows_.size() == static_cast<size_t>(limit_);
  }

  bool Read(HistoryDatabase& db, sql::Statement& statement) {
    while (!AtLimit() && statement.Step()) {
      const solara::LibraryHistoryCursor visit{statement.ColumnInt64(1),
                                               statement.ColumnInt64(0)};
      if (after_ && visit <= *after_) {
        reached_after_ = true;
        break;
      }
      ++examined_;
      if (!first_) {
        first_ = visit;
      }
      last_ = visit;
      if (statement.ColumnInt(4) == SOURCE_ACTOR ||
          !solara::LibraryVisitIsVisible(statement.ColumnInt(3))) {
        continue;
      }
      const URLID id = statement.ColumnInt64(2);
      URLRow row;
      if (matched_.contains(id) || !db.GetURLRow(id, &row) || row.hidden() ||
          !row.url().is_valid() ||
          !(row.url().SchemeIsHTTPOrHTTPS() || row.url().SchemeIsFile()) ||
          !solara::LibraryHistoryMatches(row, words_)) {
        continue;
      }
      matched_.insert(id);
      rows_.Append(base::DictValue()
                       .Set("url", row.url().spec())
                       .Set("title", base::UTF16ToUTF8(row.title()))
                       .Set("lastVisit", solara::Ms(statement.ColumnTime(1))));
    }
    return statement.Succeeded();
  }

  const std::vector<std::u16string> words_;
  const int limit_;
  const std::optional<solara::LibraryHistoryCursor> cursor_;
  const std::optional<solara::LibraryHistoryCursor> after_;
  Reply reply_;
  base::ListValue rows_;
  std::set<URLID> matched_;
  std::optional<solara::LibraryHistoryCursor> first_;
  std::optional<solara::LibraryHistoryCursor> last_;
  bool reached_after_ = false;
  int examined_ = 0;
  bool success_ = false;
};

}

AC_ENGINE_CALL(ac_history_page) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  history::HistoryService* service = solara::HistoryFor(call.profile());
  if (!service) {
    return call.TakeReply().Error("no history");
  }
  std::optional<solara::LibraryHistoryCursor> cursor;
  if (call.args().contains("cursor")) {
    cursor = solara::LibraryHistoryCursor::Parse(call.String("cursor"));
    if (!cursor) {
      return call.TakeReply().Error("invalid history cursor");
    }
  }
  std::optional<solara::LibraryHistoryCursor> after;
  if (call.args().contains("after")) {
    after = solara::LibraryHistoryCursor::Parse(call.String("after"));
    if (!after) {
      return call.TakeReply().Error("invalid history cursor");
    }
  }
  auto words = solara::LibraryHistoryWords(call.String("query"));
  if (!words) {
    return call.TakeReply().Send(
        base::DictValue().Set("rows", base::ListValue()).Set("examined", 0));
  }
  const int limit = std::clamp(
      call.args().FindInt("limit").value_or(solara::kLibraryPageLimit), 1,
      solara::kLibraryPageLimit);
  service->ScheduleDBTask(
      FROM_HERE,
      std::make_unique<history::SolaraLibraryHistoryTask>(
          std::move(*words), limit, cursor, after, call.TakeReply()),
      &solara::Tracker());
}

AC_ENGINE_CALL(ac_history_query) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  history::HistoryService* service = solara::HistoryFor(call.profile());
  if (!service) {
    return call.TakeReply().Error("no history");
  }
  const size_t max_urls = static_cast<size_t>(
      call.Double("maxUrls", solara::kDefaultMaxUrls));
  const size_t max_visits = static_cast<size_t>(
      call.Double("maxVisits", solara::kDefaultMaxVisits));
  history::QueryOptions options;
  options.duplicate_policy = history::QueryOptions::KEEP_ALL_DUPLICATES;
  options.max_count = 0;
  service->QueryHistory(
      std::u16string(), options,
      base::BindOnce(
          [](Reply reply, size_t max_urls, size_t max_visits,
             history::QueryResults results) {
            struct Entry {
              const history::URLResult* row;
              std::vector<double> visits;
            };
            std::vector<Entry> entries;
            std::map<GURL, size_t> index;
            for (const auto& result : results) {
              auto [it, added] = index.try_emplace(result.url(), entries.size());
              if (added) {
                if (entries.size() >= max_urls) {
                  index.erase(it);
                  continue;
                }
                entries.push_back({&result, {}});
              }
              auto& visits = entries[it->second].visits;
              if (visits.size() < max_visits) {
                visits.push_back(solara::Ms(result.visit_time()));
              }
            }
            base::ListValue list;
            for (auto& entry : entries) {
              base::ListValue visits;
              for (auto t = entry.visits.rbegin(); t != entry.visits.rend();
                   ++t) {
                visits.Append(*t);
              }
              list.Append(solara::Row(*entry.row).Set("v", std::move(visits)));
            }
            reply.Send(base::DictValue().Set("entries", std::move(list)));
          },
          call.TakeReply(), max_urls, max_visits),
      &solara::Tracker());
}

AC_ENGINE_CALL(ac_history_add) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  history::HistoryService* service = solara::HistoryFor(call.profile());
  if (!service) {
    return call.TakeReply().Error("no history");
  }
  std::vector<solara::Page> pages;
  const base::ListValue* list = call.args().FindList("pages");
  for (const base::Value& value : list ? *list : solara::EmptyList()) {
    if (!value.is_dict()) {
      continue;
    }
    const base::DictValue& dict = value.GetDict();
    const std::string* url = dict.FindString("u");
    const std::string* title = dict.FindString("t");
    const base::ListValue* visits = dict.FindList("v");
    GURL gurl(url ? *url : std::string());
    if (!gurl.is_valid() || !CanAddURLToHistory(gurl) || !visits) {
      continue;
    }
    solara::Page page{gurl, title ? base::UTF8ToUTF16(*title) : u"", {}};
    for (const base::Value& at : *visits) {
      if (at.is_double() || at.is_int()) {
        page.visits.push_back(
            base::Time::FromMillisecondsSinceUnixEpoch(at.GetDouble()));
      }
    }
    if (!page.visits.empty()) {
      pages.push_back(std::move(page));
    }
  }
  const base::TimeDelta tolerance =
      base::Milliseconds(std::max(0.0, call.Double("toleranceMs", 1000)));
  service->ScheduleDBTask(
      FROM_HERE,
      std::make_unique<solara::MissingVisitsTask>(
          std::move(pages), tolerance,
          base::BindOnce(
              [](Reply reply, base::WeakPtr<history::HistoryService> service,
                 std::vector<solara::Page> pages) {
                if (!service) {
                  return reply.Error("history went away");
                }
                int added = 0;
                for (const auto& page : pages) {
                  for (size_t i = 0; i < page.visits.size(); ++i) {
                    history::HistoryAddPageArgs args(
                        page.url, page.visits[i], 0,
                        0, std::nullopt,
                        GURL(), history::RedirectList(),
                        ui::PageTransitionFromInt(
                            ui::PAGE_TRANSITION_LINK |
                            ui::PAGE_TRANSITION_CHAIN_START |
                            ui::PAGE_TRANSITION_CHAIN_END),
                        false, history::SOURCE_BROWSED,
                        history::VisitResponseCodeCategory::kNot404,
                        false,
                        true);
                    if (i == page.visits.size() - 1 && !page.title.empty()) {
                      args.title = page.title;
                    }
                    service->AddPage(std::move(args));
                    added++;
                  }
                }
                reply.Send(base::DictValue().Set("added", added));
              },
              call.TakeReply(), service->AsWeakPtr())),
      &solara::Tracker());
}

AC_ENGINE_CALL(ac_history_import) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  history::HistoryService* service = solara::HistoryFor(call.profile());
  if (!service) {
    return call.TakeReply().Error("no history");
  }
  history::URLRows rows;
  const base::ListValue* list = call.args().FindList("rows");
  for (const base::Value& value : list ? *list : solara::EmptyList()) {
    if (!value.is_dict()) {
      continue;
    }
    const base::DictValue& dict = value.GetDict();
    const std::string* url = dict.FindString("u");
    GURL gurl(url ? *url : std::string());
    const double last = dict.FindDouble("l").value_or(0);
    if (!gurl.is_valid() || !CanAddURLToHistory(gurl) || last <= 0) {
      continue;
    }
    history::URLRow row(gurl);
    if (const std::string* title = dict.FindString("t")) {
      row.set_title(base::UTF8ToUTF16(*title));
    }
    row.set_visit_count(std::max(1, dict.FindInt("n").value_or(1)));
    row.set_last_visit(base::Time::FromMillisecondsSinceUnixEpoch(last));
    rows.push_back(std::move(row));
  }
  service->AddPagesWithDetails(rows, history::SOURCE_BROWSED);
  call.TakeReply().Ok();
}

AC_ENGINE_CALL(ac_history_delete_urls) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  history::HistoryService* service = solara::HistoryFor(call.profile());
  if (!service) {
    return call.TakeReply().Error("no history");
  }
  std::vector<GURL> urls;
  const base::ListValue* list = call.args().FindList("urls");
  for (const base::Value& value : list ? *list : solara::EmptyList()) {
    if (value.is_string() && GURL(value.GetString()).is_valid()) {
      urls.emplace_back(value.GetString());
    }
  }
  service->DeleteURLs(urls);
  call.TakeReply().Ok();
}

AC_ENGINE_CALL(ac_history_watch) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  history::HistoryService* service = solara::HistoryFor(call.profile());
  if (!service) {
    return call.TakeReply().Error("no history");
  }
  auto& watchers = solara::Watchers();
  if (!watchers.contains(call.profile())) {
    watchers[call.profile()] =
        std::make_unique<solara::Watcher>(call.profile(), service);
  }
  call.TakeReply().Ok();
}

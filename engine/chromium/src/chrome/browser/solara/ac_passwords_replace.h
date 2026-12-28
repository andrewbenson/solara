#ifndef CHROME_BROWSER_SOLARA_AC_PASSWORDS_REPLACE_H_
#define CHROME_BROWSER_SOLARA_AC_PASSWORDS_REPLACE_H_

#include <algorithm>
#include <string_view>
#include <utility>
#include <vector>

namespace solara {

using LoginIdentities = std::vector<std::pair<bool, int>>;

template <typename Row>
LoginIdentities LoginIds(const std::vector<Row>& rows) {
  LoginIdentities ids;
  for (const auto& row : rows) {
    if (!row.primary_key || row.primary_key->value() <= 0 ||
        row.IsUsingAccountStore() == row.IsUsingProfileStore()) {
      return {};
    }
    ids.emplace_back(row.IsUsingAccountStore(), row.primary_key->value());
  }
  std::ranges::sort(ids);
  if (std::ranges::adjacent_find(ids) != ids.end()) {
    return {};
  }
  return ids;
}

enum class StoreRead { kWaiting, kFailed, kComplete };

template <typename Row>
struct LoginRead {
  explicit LoginRead(bool account) : need_account(account) {}

  StoreRead Add(bool account, std::vector<Row>* batch) {
    bool& pending = account ? need_account : need_profile;
    if (!pending || !batch) {
      return StoreRead::kFailed;
    }
    pending = false;
    for (auto& row : *batch) {
      if (row.IsUsingAccountStore() != account) {
        return StoreRead::kFailed;
      }
      rows.push_back(std::move(row));
    }
    return need_account || need_profile ? StoreRead::kWaiting
                                        : StoreRead::kComplete;
  }

  bool need_profile = true;
  bool need_account;
  std::vector<Row> rows;
};

enum class LoginDecision { kMatched, kRefused, kDifferentSavedValues, kUncertain };

template <typename Row, typename Password>
std::vector<Row> MatchingLogins(std::vector<Row> rows,
                                std::string_view origin,
                                std::u16string_view username,
                                const Password& expected,
                                LoginDecision* decision = nullptr,
                                bool readback = false) {
  if (decision) {
    *decision = readback ? LoginDecision::kUncertain : LoginDecision::kRefused;
  }
  std::erase_if(rows, [&](const Row& row) {
    std::string_view realm = row.signon_realm;
    if (realm.ends_with('/')) {
      realm.remove_suffix(1);
    }
    return row.blocked_by_user || row.federation_origin.IsValid() ||
           realm != origin || row.username_value != username;
  });
  if (LoginIds(rows).empty()) {
    return {};
  }
  if (std::ranges::any_of(rows, [&](const Row& row) {
        return row.password_value != rows.front().password_value;
      })) {
    if (decision && !readback) {
      *decision = LoginDecision::kDifferentSavedValues;
    }
    return {};
  }
  if (rows.front().password_value != expected) {
    return {};
  }
  if (decision) {
    *decision = LoginDecision::kMatched;
  }
  return rows;
}

template <typename Row, typename Password, typename Time>
void ChangePasswords(std::vector<Row>& rows,
                     const Password& replacement,
                     Time now) {
  for (auto& row : rows) {
    row.password_value = replacement;
    row.date_password_modified = now;
    row.password_issues.clear();
  }
}

}

#endif

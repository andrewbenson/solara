#ifndef CHROME_BROWSER_SOLARA_AC_PASSWORDS_REPLACE_H_
#define CHROME_BROWSER_SOLARA_AC_PASSWORDS_REPLACE_H_

#include <algorithm>
#include <string_view>
#include <utility>
#include <vector>

namespace solara {

template <typename Row, typename Password>
std::vector<Row> MatchingLogins(std::vector<Row> rows,
                                std::string_view origin,
                                std::u16string_view username,
                                const Password& expected) {
  std::erase_if(rows, [&](const Row& row) {
    std::string_view realm = row.signon_realm;
    if (realm.ends_with('/')) {
      realm.remove_suffix(1);
    }
    return row.blocked_by_user || row.federation_origin.IsValid() ||
           realm != origin || row.username_value != username;
  });
  if (std::ranges::any_of(rows, [&](const Row& row) {
        return row.password_value != expected;
      })) {
    return {};
  }
  return rows;
}

using LoginIdentities = std::vector<std::pair<bool, int>>;

template <typename Row>
LoginIdentities LoginIds(const std::vector<Row>& rows) {
  LoginIdentities ids;
  for (const auto& row : rows) {
    if (!row.primary_key ||
        row.IsUsingAccountStore() == row.IsUsingProfileStore()) {
      return {};
    }
    ids.emplace_back(row.IsUsingAccountStore(), row.primary_key->value());
  }
  std::ranges::sort(ids);
  return ids;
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

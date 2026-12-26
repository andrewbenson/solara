#include "../../../engine/chromium/src/chrome/browser/solara/ac_passwords_replace.h"

#include <cassert>
#include <optional>
#include <string>
#include <vector>

struct Row {
  std::string signon_realm = "https://site.example/";
  std::u16string username_value = u"user";
  std::u16string password_value = u"old";
  bool blocked_by_user = false;
  struct Federation {
    bool valid = false;
    bool IsValid() const { return valid; }
  } federation_origin;
  int date_password_modified = 1;
  std::vector<int> password_issues = {1, 2};
  std::string note = "apex";
  int form = 1;
  bool account = false;
  struct Key {
    int id = 1;
    int value() const { return id; }
  };
  std::optional<Key> primary_key = Key();
  bool IsUsingAccountStore() const { return account; }
  bool IsUsingProfileStore() const { return !account; }
};

int main() {
  Row apex;
  Row www = apex;
  www.signon_realm = "https://www.site.example/";
  www.note = "www";
  Row second = apex;
  second.form = 2;
  second.account = true;
  second.note = "other";
  Row blocked = apex;
  blocked.blocked_by_user = true;
  blocked.password_value.clear();
  Row federated = blocked;
  federated.blocked_by_user = false;
  federated.federation_origin.valid = true;
  Row other = apex;
  other.username_value = u"User";
  auto select = [](std::vector<Row> rows, std::u16string expected = u"old") {
    return solara::MatchingLogins(std::move(rows), "https://site.example",
                                  u"user", expected);
  };
  assert(select({www, blocked, federated, other}).empty());
  auto rows = select({www, apex, blocked, federated, other, second});
  assert(rows.size() == 2);
  const auto ids = solara::LoginIds(rows);
  assert(ids.size() == 2);
  solara::ChangePasswords(rows, std::u16string(u"new"), 42);
  assert(rows[0].note == "apex" && rows[0].form == 1);
  assert(rows[1].note == "other" && rows[1].form == 2);
  for (const auto& row : rows) {
    assert(row.password_value == u"new" && row.date_password_modified == 42);
    assert(row.password_issues.empty());
  }
  assert(select({apex, www, rows[1]}).empty());
  assert(solara::LoginIds(select({rows[1], www, rows[0]}, u"new")) == ids);
  assert(solara::LoginIds(select({www, rows[0]}, u"new")) != ids);
  rows[1].primary_key->id = 2;
  assert(solara::LoginIds(rows) != ids);
  rows[1].primary_key.reset();
  assert(solara::LoginIds(rows).empty());
  assert(select({www, apex}).size() == 1);
}

#include "../src/chrome/browser/solara/ac_passwords_replace.h"

#include <cassert>
#include <optional>
#include <string>

struct Row {
  std::string signon_realm = "https://site.test/";
  std::u16string username_value = u"user";
  std::u16string password_value = u"one";
  bool blocked_by_user = false;
  struct Federation {
    bool valid = false;
    bool IsValid() const { return valid; }
  } federation_origin;
  struct Key {
    int id;
    int value() const { return id; }
  };
  std::optional<Key> primary_key = Key{1};
  bool account = false;
  bool profile = true;
  bool IsUsingAccountStore() const { return account; }
  bool IsUsingProfileStore() const { return profile; }
};

int main() {
  using solara::LoginDecision;
  using solara::StoreRead;
  auto check = [](std::vector<Row> rows, LoginDecision wanted,
                  bool readback = false) {
    auto decision = LoginDecision::kRefused;
    auto writes = solara::MatchingLogins(std::move(rows), "https://site.test",
        u"user", std::u16string(u"one"), &decision, readback);
    assert(decision == wanted);
    assert(writes.empty() == (wanted != LoginDecision::kMatched));
  };
  Row a;
  Row b = a;
  b.primary_key->id = 2;
  check({}, LoginDecision::kRefused);
  check({a, b}, LoginDecision::kMatched);
  b.password_value = u"two";
  check({b}, LoginDecision::kRefused);
  check({a, b}, LoginDecision::kDifferentSavedValues);
  check({a, b}, LoginDecision::kUncertain, true);
  b.primary_key->id = 1;
  check({a, b}, LoginDecision::kRefused);
  b.primary_key.reset();
  check({a, b}, LoginDecision::kRefused);
  b.primary_key = Row::Key{1};
  b.account = true;
  check({a, b}, LoginDecision::kRefused);
  b.profile = false;
  check({a, b}, LoginDecision::kDifferentSavedValues);
  a.account = true;
  a.profile = false;
  a.primary_key->id = 2;
  check({a, b}, LoginDecision::kDifferentSavedValues);
  b.blocked_by_user = true;
  check({a, b}, LoginDecision::kMatched);
  b.blocked_by_user = false;
  b.federation_origin.valid = true;
  check({a, b}, LoginDecision::kMatched);
  b.federation_origin.valid = false;
  b.username_value = u"User";
  check({a, b}, LoginDecision::kMatched);
  b.username_value = a.username_value;
  b.signon_realm = "https://other.test/";
  check({a, b}, LoginDecision::kMatched);
  b.signon_realm = a.signon_realm;
  solara::LoginRead<Row> read(true);
  std::vector<Row> batch{a, b};
  assert(read.Add(true, &batch) == StoreRead::kWaiting);
  assert(read.Add(false, nullptr) == StoreRead::kFailed);
  solara::LoginRead<Row> duplicate(true);
  std::vector<Row> empty;
  assert(duplicate.Add(false, &empty) == StoreRead::kWaiting);
  assert(duplicate.Add(false, &empty) == StoreRead::kFailed);
  solara::LoginRead<Row> complete(true);
  std::vector<Row> account{a, b};
  assert(complete.Add(true, &account) == StoreRead::kWaiting);
  assert(complete.Add(false, &empty) == StoreRead::kComplete);
  check(std::move(complete.rows), LoginDecision::kDifferentSavedValues);
}

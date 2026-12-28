// Copyright 2026 Solara. Apache-2.0.

#include "chrome/browser/solara/ac_passwords.h"

#include <algorithm>
#include <memory>
#include <optional>
#include <string_view>
#include <utility>
#include <vector>

#include "base/barrier_closure.h"
#include "base/compiler_specific.h"
#include "base/containers/span.h"
#include "base/files/file_path.h"
#include "base/functional/bind.h"
#include "base/functional/callback_helpers.h"
#include "base/memory/scoped_refptr.h"
#include "base/memory/weak_ptr.h"
#include "base/scoped_observation.h"
#include "base/strings/string_util.h"
#include "base/strings/utf_string_conversions.h"
#include "base/task/sequenced_task_runner.h"
#include "base/time/time.h"
#include "base/timer/timer.h"
#include "base/types/expected.h"
#include "chrome/browser/browser_process.h"
#include "chrome/browser/extensions/api/passwords_private/passwords_private_delegate.h"
#include "chrome/browser/extensions/api/passwords_private/passwords_private_delegate_factory.h"
#include "chrome/browser/password_manager/factories/account_password_store_factory.h"
#include "chrome/browser/password_manager/factories/profile_password_store_factory.h"
#include "chrome/browser/solara/ac_passwords_replace.h"
#include "chrome/browser/solara/ac_reauth.h"
#include "chrome/browser/solara/ac_sensitive_args.h"
#include "chrome/common/extensions/api/passwords_private.h"
#include "chrome/grit/generated_resources.h"
#include "components/os_crypt/async/browser/os_crypt_async.h"
#include "components/os_crypt/async/common/encryptor.h"
#include "components/password_manager/core/browser/export/export_progress_status.h"
#include "components/password_manager/core/browser/export/password_manager_exporter.h"
#include "components/password_manager/core/browser/password_store/password_store_consumer.h"
#include "components/password_manager/core/browser/password_store/password_store_interface.h"
#include "components/password_manager/core/browser/password_store/stored_credential.h"
#include "components/password_manager/core/browser/password_string.h"
#include "components/password_manager/core/browser/ui/credential_ui_entry.h"
#include "components/password_manager/core/browser/ui/saved_passwords_presenter.h"
#include "components/password_manager/core/common/password_manager_constants.h"
#include "crypto/secure_util.h"
#include "ui/base/l10n/l10n_util.h"

namespace solara {
namespace {

using extensions::PasswordsPrivateDelegate;
namespace pp = extensions::api::passwords_private;
using Entries = PasswordsPrivateDelegate::UiEntries;

constexpr int kSettleChecks = 20;
constexpr size_t kMaxSecretArgsBytes = 64 * 1024;
constexpr base::TimeDelta kSettleStep = base::Milliseconds(50);
constexpr base::TimeDelta kIdle = base::Seconds(60);

std::string WithoutSlash(std::string realm) {
  if (base::EndsWith(realm, "/")) {
    realm.pop_back();
  }
  return realm;
}

std::string OriginOf(const pp::PasswordUiEntry& entry) {
  return entry.affiliated_domains.empty()
             ? std::string()
             : WithoutSlash(entry.affiliated_domains[0].signon_realm);
}

const pp::PasswordUiEntry* Find(const Entries& entries,
                                const std::string& origin,
                                const std::string& username) {
  for (const pp::PasswordUiEntry& entry : entries) {
    if (!entry.is_passkey && entry.username == username &&
        OriginOf(entry) == origin) {
      return &entry;
    }
  }
  return nullptr;
}

std::string ExceptionOrigin(const pp::ExceptionEntry& entry) {
  return WithoutSlash(entry.urls.signon_realm.empty() ? entry.urls.link
                                                      : entry.urls.signon_realm);
}

const char* StatusName(password_manager::ExportProgressStatus status) {
  switch (status) {
    case password_manager::ExportProgressStatus::kNotStarted:
      return "notStarted";
    case password_manager::ExportProgressStatus::kInProgress:
      return "inProgress";
    case password_manager::ExportProgressStatus::kSucceeded:
      return "succeeded";
    case password_manager::ExportProgressStatus::kFailedCancelled:
      return "cancelled";
    case password_manager::ExportProgressStatus::kFailedWrite:
      return "writeFailed";
  }
  return "unknown";
}

class PasswordsState : public ProfileState {
 public:
  explicit PasswordsState(Profile* profile) : ProfileState(profile) {}

  base::WeakPtr<PasswordsState> GetWeakPtr() {
    return weak_factory_.GetWeakPtr();
  }

  PasswordsPrivateDelegate* Use(base::ScopedClosureRunner* busy) {
    if (!delegate_) {
      delegate_ = extensions::PasswordsPrivateDelegateFactory::
          GetForBrowserContext(profile(), true);
    }
    ++busy_;
    *busy = base::ScopedClosureRunner(base::BindOnce(
        &PasswordsState::Done, weak_factory_.GetWeakPtr()));
    idle_.Stop();
    return delegate_.get();
  }

  void Export(PasswordsPrivateDelegate* delegate,
              const base::FilePath& path,
              base::ScopedClosureRunner busy,
              Reply reply) {
    if (exporter_) {
      return reply.Send(base::DictValue().Set("status", "inProgress"));
    }
    export_reply_.emplace(std::move(reply));
    export_busy_ = std::move(busy);
    exporter_ = std::make_unique<password_manager::PasswordManagerExporter>(
        *delegate->GetSavedPasswordsPresenter(),
        base::BindRepeating(&PasswordsState::ExportProgress,
                            weak_factory_.GetWeakPtr()),
        base::DoNothing());
    exporter_->PreparePasswordsForExport();
    exporter_->SetDestination(path);
  }

 private:
  void Release() override {
    idle_.Stop();
    weak_factory_.InvalidateWeakPtrs();
    exporter_.reset();
    export_reply_.reset();
    export_busy_.ReplaceClosure(base::DoNothing());
    delegate_ = nullptr;
  }

  void Done() {
    if (--busy_ == 0) {
      idle_.Start(FROM_HERE, kIdle,
                  base::BindOnce(&PasswordsState::Idle, base::Unretained(this)));
    }
  }

  void Idle() {
    if (busy_ == 0) {
      delegate_ = nullptr;
    }
  }

  void ExportProgress(const password_manager::PasswordExportInfo& info) {
    Emit("passwords.export", profile(),
         base::DictValue()
             .Set("status", StatusName(info.status))
             .Set("folder", info.folder_name));
    if (info.status == password_manager::ExportProgressStatus::kInProgress ||
        info.status == password_manager::ExportProgressStatus::kNotStarted) {
      return;
    }
    if (export_reply_) {
      export_reply_->Send(
          base::DictValue().Set("status", StatusName(info.status)));
      export_reply_.reset();
    }
    base::SequencedTaskRunner::GetCurrentDefault()->DeleteSoon(
        FROM_HERE, std::move(exporter_));
    export_busy_.RunAndReset();
  }

  scoped_refptr<PasswordsPrivateDelegate> delegate_;
  int busy_ = 0;
  base::OneShotTimer idle_;
  std::unique_ptr<password_manager::PasswordManagerExporter> exporter_;
  std::optional<Reply> export_reply_;
  base::ScopedClosureRunner export_busy_;
  base::WeakPtrFactory<PasswordsState> weak_factory_{this};
};

struct Session {
  base::WeakPtr<PasswordsState> state;
  base::WeakPtr<PasswordsPrivateDelegate> delegate;
  base::ScopedClosureRunner busy;

  bool alive() const { return state && delegate; }
  Profile* profile() const { return state->profile(); }
};

std::optional<Session> Open(const Call& call) {
  PasswordsState& state = StateFor<PasswordsState>(call.profile());
  Session session{state.GetWeakPtr(), nullptr, {}};
  PasswordsPrivateDelegate* delegate = state.Use(&session.busy);
  if (!delegate) {
    return std::nullopt;
  }
  session.delegate = delegate->AsWeakPtr();
  return session;
}

using Then = base::OnceCallback<void(Session, Reply, const Entries&)>;

void WithList(Session session, Reply reply, Then then) {
  if (!session.alive()) {
    return reply.Error("closed");
  }
  base::WeakPtr<PasswordsPrivateDelegate> delegate = session.delegate;
  delegate->GetSavedPasswordsList(base::BindOnce(
      [](Session session, Reply reply, Then then, const Entries& entries) {
        if (!session.alive()) {
          return reply.Error("closed");
        }
        std::move(then).Run(std::move(session), std::move(reply), entries);
      },
      std::move(session), std::move(reply), std::move(then)));
}

using Authenticated = base::OnceCallback<void(Session, Reply, bool)>;

void Reauthenticate(Session session,
                    Reply reply,
                    int prompt,
                    base::TimeDelta validity,
                    Authenticated then) {
  Profile* profile = session.profile();
  Reauth(profile, device_reauth::DeviceAuthSource::kPasswordManager,
         l10n_util::GetStringUTF16(prompt), validity,
         base::BindOnce(
             [](Session session, Reply reply, Authenticated then,
                bool authenticated) {
               if (!session.alive()) {
                 return reply.Error("closed");
               }
               std::move(then).Run(std::move(session), std::move(reply),
                                   authenticated);
             },
             std::move(session), std::move(reply), std::move(then)));
}

using Check =
    base::RepeatingCallback<bool(PasswordsPrivateDelegate*, const Entries&)>;

void Settle(Session session, Reply reply, Check landed, int checks_left) {
  WithList(
      std::move(session), std::move(reply),
      base::BindOnce(
          [](Check landed, int checks_left, Session session, Reply reply,
             const Entries& entries) {
            if (landed.Run(session.delegate.get(), entries)) {
              return reply.Ok();
            }
            if (checks_left <= 1) {
              return reply.Error("The password store didn't take the change");
            }
            base::SequencedTaskRunner::GetCurrentDefault()->PostDelayedTask(
                FROM_HERE,
                base::BindOnce(&Settle, std::move(session), std::move(reply),
                               landed, checks_left - 1),
                kSettleStep);
          },
          landed, checks_left));
}

Check Saved(std::string origin, std::string username, Secret password) {
  return base::BindRepeating(
      [](const std::string& origin, const std::string& username,
         const Secret& password, PasswordsPrivateDelegate* delegate,
         const Entries& entries) {
        const pp::PasswordUiEntry* entry = Find(entries, origin, username);
        if (!entry || !password.present()) {
          return !!entry;
        }
        std::optional<password_manager::CredentialUIEntry> credential =
            delegate->GetCredentialFromId(entry->id);
        if (!credential) {
          return false;
        }
        auto plaintext = credential->password.secure_value();
        std::string saved = base::UTF16ToUTF8(std::u16string_view(plaintext));
        const bool same = saved == password.value();
        Cleanse(saved);
        crypto::SecureZeroBuffer(base::as_writable_byte_span(plaintext));
        credential->password.secure_clear();
        return same;
      },
      std::move(origin), std::move(username), std::move(password));
}

std::u16string UTF16Of(const Secret& secret) {
  return base::UTF8ToUTF16(secret.value());
}

class PasswordReplacement final : public password_manager::PasswordStoreConsumer {
 public:
  using Store = password_manager::PasswordStoreInterface;
  using Row = password_manager::StoredCredential;

  PasswordReplacement(Call& call,
                      std::string origin,
                      std::string username,
                      const Secret& expected,
                      const Secret& replacement)
      : reply_(call.TakeReply()),
        origin_(std::move(origin)),
        username_(base::UTF8ToUTF16(username)),
        expected_(UTF16Of(expected)),
        replacement_(UTF16Of(replacement)),
        profile_(ProfilePasswordStoreFactory::GetForProfile(
            call.profile(), ServiceAccessType::EXPLICIT_ACCESS)),
        account_(AccountPasswordStoreFactory::GetForProfile(
            call.profile(), ServiceAccessType::EXPLICIT_ACCESS)) {}

  void Read() {
    if (!profile_) {
      return Finish(false);
    }
    read_ = LoginRead<Row>(!!account_);
    profile_->GetAllLogins(weak_.GetWeakPtr());
    if (account_) {
      account_->GetAllLogins(weak_.GetWeakPtr());
    }
  }

  void Finish(bool confirmed) {
    if (!reply_) {
      return;
    }
    weak_.InvalidateWeakPtrs();
    expected_.secure_clear();
    replacement_.secure_clear();
    read_.rows.clear();
    profile_.reset();
    account_.reset();
    Reply reply = std::move(*reply_);
    reply_.reset();
    if (confirmed) {
      return reply.Ok();
    }
    base::DictValue response;
    response.Set(ids_.empty() ? "refused" : "uncertain", true);
    if (ids_.empty() && decision_ == LoginDecision::kDifferentSavedValues) {
      response.Set("reason", "differentSavedValues");
    }
    reply.Send(std::move(response));
  }

 private:
  void OnGetPasswordStoreResultsOrErrorFrom(
      Store* store,
      base::expected<std::vector<Row>, password_manager::PasswordStoreBackendError>
          result) override {
    if (!store || (store != profile_.get() && store != account_.get())) {
      return Finish(false);
    }
    switch (read_.Add(store == account_.get(), result.has_value() ? &*result : nullptr)) {
      case StoreRead::kFailed:
        return Finish(false);
      case StoreRead::kWaiting:
        return;
      case StoreRead::kComplete:
        break;
    }
    auto rows = MatchingLogins(std::move(read_.rows), origin_, username_,
                               ids_.empty() ? expected_ : replacement_,
                               &decision_, !ids_.empty());
    auto ids = LoginIds(rows);
    if (ids.empty()) {
      return Finish(false);
    }
    if (!ids_.empty()) {
      return Finish(ids == ids_);
    }
    if (expected_ == replacement_) {
      return Finish(true);
    }
    ids_ = std::move(ids);
    ChangePasswords(rows, replacement_, base::Time::Now());
    auto done = base::BarrierClosure(
        rows.size(), base::BindOnce(&PasswordReplacement::Read,
                                    weak_.GetWeakPtr()));
    for (auto& row : rows) {
      auto& target = row.IsUsingAccountStore() ? account_ : profile_;
      target->UpdateLogin(std::move(row), done);
    }
  }

  std::optional<Reply> reply_;
  const std::string origin_;
  const std::u16string username_;
  password_manager::PasswordString expected_;
  password_manager::PasswordString replacement_;
  scoped_refptr<Store> profile_;
  scoped_refptr<Store> account_;
  LoginRead<Row> read_{false};
  LoginDecision decision_ = LoginDecision::kRefused;
  LoginIdentities ids_;
  base::WeakPtrFactory<PasswordReplacement> weak_{this};
};

Check Gone(std::string origin, std::string username) {
  return base::BindRepeating(
      [](const std::string& origin, const std::string& username,
         PasswordsPrivateDelegate*, const Entries& entries) {
        return !Find(entries, origin, username);
      },
      std::move(origin), std::move(username));
}

}
}

using solara::Call;
using solara::Entries;
using solara::Reply;
using solara::Session;

#define AC_PASSWORDS_OPEN_WITH(json)                         \
  Call call(profile_dir, json, reply, context);              \
  if (!call) {                                               \
    return;                                                  \
  }                                                          \
  std::optional<Session> session = solara::Open(call);        \
  if (!session) {                                            \
    return call.TakeReply().Error("no password manager");    \
  }

#define AC_PASSWORDS_OPEN() AC_PASSWORDS_OPEN_WITH(args_json)

#define AC_PASSWORDS_SENSITIVE_ARGS(args, limit)                            \
  solara::SensitiveArgs args(args_json, limit);                             \
  if (!args.dict()) {                                                       \
    return call.TakeReply().Error(args.too_large()                          \
                                      ? "arguments too large"               \
                                      : "arguments are not a JSON object"); \
  }                                                                         \
  if (args.dict()->FindBool("offTheRecord").value_or(false)) {              \
    return call.TakeReply().Error("not for a private session");             \
  }

AC_ENGINE_CALL(ac_passwords_list) {
  AC_PASSWORDS_OPEN();
  solara::WithList(
      std::move(*session), call.TakeReply(),
      base::BindOnce([](Session, Reply reply, const Entries& entries) {
        base::ListValue list;
        for (const auto& entry : entries) {
          if (entry.is_passkey) {
            continue;
          }
          list.Append(base::DictValue()
                          .Set("origin", solara::OriginOf(entry))
                          .Set("username", entry.username));
        }
        reply.Send(base::DictValue().Set("passwords", std::move(list)));
      }));
}

AC_ENGINE_CALL(ac_passwords_unlock) {
  AC_PASSWORDS_OPEN();
  solara::WithList(
      std::move(*session), call.TakeReply(),
      base::BindOnce([](Session session, Reply reply, const Entries& entries) {
        const bool any = std::ranges::any_of(
            entries, [](const auto& entry) { return !entry.is_passkey; });
        if (!any) {
          return reply.Send(base::DictValue().Set("unlocked", true));
        }
        solara::Reauthenticate(
            std::move(session), std::move(reply),
            IDS_PASSWORDS_PAGE_AUTHENTICATION_PROMPT_BIOMETRIC_SUFFIX,
            password_manager::constants::kPasswordManagerAuthValidity,
            base::BindOnce([](Session, Reply reply, bool unlocked) {
              reply.Send(base::DictValue().Set("unlocked", unlocked));
            }));
      }));
}

AC_ENGINE_CALL(ac_passwords_reveal) {
  AC_PASSWORDS_OPEN();
  solara::WithList(
      std::move(*session), call.TakeReply(),
      base::BindOnce(
          [](std::string origin, std::string username, Session session,
             Reply reply, const Entries& entries) {
            const auto* entry = solara::Find(entries, origin, username);
            if (!entry) {
              return reply.Error("No such password");
            }
            solara::Reauthenticate(
                std::move(session), std::move(reply),
                IDS_PASSWORDS_PAGE_AUTHENTICATION_PROMPT_BIOMETRIC_SUFFIX,
                password_manager::constants::kPasswordManagerAuthValidity,
                base::BindOnce(
                    [](int id, Session session, Reply reply,
                       bool authenticated) {
                      std::optional<password_manager::CredentialUIEntry>
                          credential;
                      if (authenticated) {
                        credential = session.delegate->GetCredentialFromId(id);
                      }
                      base::DictValue result;
                      if (credential) {
                        auto plaintext = credential->password.secure_value();
                        result.Set("password", std::u16string_view(plaintext));
                        crypto::SecureZeroBuffer(
                            base::as_writable_byte_span(plaintext));
                        credential->password.secure_clear();
                      } else {
                        result.Set("password", base::Value());
                      }
                      reply.Send(std::move(result));
                    },
                    entry->id));
          },
          call.String("origin"), call.String("username")));
}

AC_ENGINE_CALL(ac_passwords_add) {
  AC_PASSWORDS_OPEN_WITH(nullptr);
  AC_PASSWORDS_SENSITIVE_ARGS(args, solara::kMaxSecretArgsBytes);
  const std::string origin = args.String("origin");
  std::optional<solara::Secret> secret = args.SecretAt("password");
  if (!secret) {
    return call.TakeReply().Error("bad arguments");
  }
  solara::Secret password = std::move(*secret);
  if (origin.empty() || password.value().empty()) {
    return call.TakeReply().Error("origin and password required");
  }
  solara::WithList(
      std::move(*session), call.TakeReply(),
      base::BindOnce(
          [](std::string origin, std::string username, solara::Secret password,
             Session session, Reply reply, const Entries&) {
            std::u16string password16 = solara::UTF16Of(password);
            const bool added = session.delegate->AddPassword(
                origin, base::UTF8ToUTF16(username), password16, u"", false);
            solara::Cleanse(password16);
            if (!added) {
              return reply.Error(
                  "Could not save the password (invalid, or already saved)");
            }
            solara::Settle(std::move(session), std::move(reply),
                          solara::Saved(origin, username, std::move(password)),
                          solara::kSettleChecks);
          },
          origin, args.String("username"), std::move(password)));
}

AC_ENGINE_CALL(ac_passwords_replace) {
  Call call(profile_dir, nullptr, reply, context);
  if (!call) {
    return;
  }
  AC_PASSWORDS_SENSITIVE_ARGS(args, 2 * solara::kMaxSecretArgsBytes);
  const std::string origin = args.String("origin");
  auto expected = args.SecretAt("expected");
  auto replacement = args.SecretAt("replacement");
  if (origin.empty() || !args.dict()->FindString("username") || !expected ||
      expected->value().empty() || !replacement || replacement->value().empty()) {
    return call.TakeReply().Error("bad arguments");
  }
  auto operation = std::make_unique<solara::PasswordReplacement>(
      call, origin, args.String("username"), *expected, *replacement);
  operation->Read();
  base::SequencedTaskRunner::GetCurrentDefault()->PostDelayedTask(
      FROM_HERE,
      base::BindOnce(&solara::PasswordReplacement::Finish, std::move(operation),
                     false),
      base::Seconds(3));
}

AC_ENGINE_CALL(ac_passwords_update) {
  AC_PASSWORDS_OPEN_WITH(nullptr);
  AC_PASSWORDS_SENSITIVE_ARGS(args, solara::kMaxSecretArgsBytes);
  std::optional<solara::Secret> new_password = args.SecretAt("newPassword");
  if (!new_password) {
    return call.TakeReply().Error("bad arguments");
  }
  solara::WithList(
      std::move(*session), call.TakeReply(),
      base::BindOnce(
          [](std::string origin, std::string username,
             std::optional<std::string> new_username,
             solara::Secret new_password, Session session, Reply reply,
             const Entries& entries) {
            const auto* entry = solara::Find(entries, origin, username);
            if (!entry) {
              return reply.Error("No such password");
            }
            solara::Reauthenticate(
                std::move(session), std::move(reply),
                IDS_PASSWORDS_PAGE_EDIT_AUTHENTICATION_PROMPT_BIOMETRIC_SUFFIX,
                password_manager::constants::kPasswordManagerAuthValidity,
                base::BindOnce(
                    [](int id, std::string origin, std::string username,
                       solara::Secret new_password, Session session,
                       Reply reply, bool authenticated) {
                      if (!authenticated) {
                        return reply.Error("Not authenticated");
                      }
                      solara::pp::PasswordUiEntry change;
                      change.id = id;
                      change.username = username;
                      if (new_password.present()) {
                        change.password = new_password.value();
                      }
                      const bool changed =
                          session.delegate->ChangeCredential(change);
                      if (change.password) {
                        solara::Cleanse(*change.password);
                      }
                      if (!changed) {
                        return reply.Error("Could not change the password");
                      }
                      solara::Settle(
                          std::move(session), std::move(reply),
                          solara::Saved(origin, username,
                                       std::move(new_password)),
                          solara::kSettleChecks);
                    },
                    entry->id, origin, new_username.value_or(username),
                    std::move(new_password)));
          },
          args.String("origin"), args.String("username"),
          args.dict()->FindString("newUsername")
              ? std::optional<std::string>(args.String("newUsername"))
              : std::nullopt,
          std::move(*new_password)));
}

AC_ENGINE_CALL(ac_passwords_remove) {
  AC_PASSWORDS_OPEN();
  solara::WithList(
      std::move(*session), call.TakeReply(),
      base::BindOnce(
          [](std::string origin, std::string username, Session session,
             Reply reply, const Entries& entries) {
            const auto* entry = solara::Find(entries, origin, username);
            if (!entry) {
              return reply.Ok();
            }
            session.delegate->RemoveCredential(entry->id, entry->stored_in);
            solara::Settle(std::move(session), std::move(reply),
                              solara::Gone(origin, username),
                              solara::kSettleChecks);
          },
          call.String("origin"), call.String("username")));
}

AC_ENGINE_CALL(ac_passwords_exceptions) {
  AC_PASSWORDS_OPEN();
  base::WeakPtr<extensions::PasswordsPrivateDelegate> delegate =
      session->delegate;
  delegate->GetPasswordExceptionsList(base::BindOnce(
      [](Session, Reply reply,
         const extensions::PasswordsPrivateDelegate::ExceptionEntries&
             exceptions) {
        base::ListValue origins;
        for (const auto& exception : exceptions) {
          std::string origin = solara::ExceptionOrigin(exception);
          if (!origin.empty()) {
            origins.Append(std::move(origin));
          }
        }
        reply.Send(base::DictValue().Set("origins", std::move(origins)));
      },
      std::move(*session), call.TakeReply()));
}

AC_ENGINE_CALL(ac_passwords_allow) {
  AC_PASSWORDS_OPEN();
  base::WeakPtr<extensions::PasswordsPrivateDelegate> delegate =
      session->delegate;
  delegate->GetPasswordExceptionsList(base::BindOnce(
      [](std::string origin, Session session, Reply reply,
         const extensions::PasswordsPrivateDelegate::ExceptionEntries&
             exceptions) {
        std::vector<int> ids;
        for (const auto& exception : exceptions) {
          if (solara::ExceptionOrigin(exception) == origin) {
            ids.push_back(exception.id);
          }
        }
        for (int id : ids) {
          if (session.alive()) {
            session.delegate->RemovePasswordException(id);
          }
        }
        reply.Ok();
      },
      call.String("origin"), std::move(*session), call.TakeReply()));
}

AC_ENGINE_CALL(ac_passwords_export) {
  AC_PASSWORDS_OPEN();
  const std::string path = call.String("path");
  if (path.empty() || path[0] != '/') {
    return call.TakeReply().Error("an absolute path required");
  }
  solara::WithList(
      std::move(*session), call.TakeReply(),
      base::BindOnce(
          [](std::string path, Session session, Reply reply, const Entries&) {
            solara::Reauthenticate(
                std::move(session), std::move(reply),
                IDS_PASSWORDS_PAGE_EXPORT_AUTHENTICATION_PROMPT_BIOMETRIC_SUFFIX,
                base::TimeDelta(),
                base::BindOnce(
                    [](std::string path, Session session, Reply reply,
                       bool authenticated) {
                      if (!authenticated) {
                        return reply.Send(
                            base::DictValue().Set("status", "reauthFailed"));
                      }
                      session.state->Export(session.delegate.get(),
                                            base::FilePath(path),
                                            std::move(session.busy),
                                            std::move(reply));
                    },
                    path));
          },
          path));
}

void ac_passwords_sync_get_decryptor_v1(
    ac_password_sync_decryptor_reply_t reply,
    void* context) {
  if (!g_browser_process) {
    reply(context, nullptr);
    return;
  }
  g_browser_process->os_crypt_async()->GetInstance(base::BindOnce(
      [](ac_password_sync_decryptor_reply_t reply, void* context,
         scoped_refptr<os_crypt_async::Encryptor> encryptor) {
        if (!encryptor || !encryptor->IsEncryptionAvailable()) {
          reply(context, nullptr);
          return;
        }
        using Encryptor = os_crypt_async::Encryptor;
        encryptor->AddRef();
        const ac_password_sync_decryptor decryptor{
            encryptor.get(),
            [](void* handle, const uint8_t* ciphertext, size_t length,
               ac_password_sync_plaintext_t reply, void* reply_context) {
              auto plaintext = static_cast<Encryptor*>(handle)->DecryptData(
                  UNSAFE_BUFFERS(base::span(ciphertext, length)));
              if (!plaintext || plaintext->empty()) {
                reply(reply_context, nullptr, 0);
                return;
              }
              const auto bytes = base::as_byte_span(*plaintext);
              reply(reply_context, bytes.data(), bytes.size());
              crypto::SecureZeroBuffer(base::as_writable_byte_span(*plaintext));
            },
            [](void* handle) { static_cast<Encryptor*>(handle)->Release(); }};
        reply(context, &decryptor);
      },
      reply, context));
}

AC_ENGINE_CALL(ac_passwords_mark) {
  Call call(profile_dir, args_json, reply, context);
  if (!call) {
    return;
  }
  const std::string key = call.String("key");
  const std::string value = call.String("value");
  if (!base::StartsWith(key, "solara_") || value.empty()) {
    return call.TakeReply().Error("a solara_ key and a value required");
  }
  scoped_refptr<password_manager::PasswordStoreInterface> store =
      ProfilePasswordStoreFactory::GetForProfile(
          call.profile(), ServiceAccessType::EXPLICIT_ACCESS);
  if (!store) {
    return call.TakeReply().Error("no password store");
  }
  store->SetSolaraSyncAdapterMarkAsync(
      key, value,
      base::BindOnce(
          [](scoped_refptr<password_manager::PasswordStoreInterface>,
             Reply reply, bool marked) {
            if (!marked) {
              return reply.Error("couldn't write Login Data's mark");
            }
            reply.Ok();
          },
          store, call.TakeReply()));
}

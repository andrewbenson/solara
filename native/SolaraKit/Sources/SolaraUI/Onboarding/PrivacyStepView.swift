import SwiftUI

struct PrivacyDraft {
  var original: ContentBlockerState?
  var selection: BlockingLevel?
  var cookies = false
  var saving = false
  var error: String?

  @MainActor
  init(_ state: ContentBlockerState? = nil) {
    original = state
    selection = state?.level
    if let state { cookies = PrivacyPaneModel.categoryOn(state, .cookies) }
  }

  mutating func select(_ level: BlockingLevel) {
    if selection == nil, original?.enabled == false,
       original?.lists.contains(where: { $0.category == .cookies && $0.enabled }) == true {
      cookies = true
    }
    selection = level
  }
}

extension OnboardingModel {
  func loadPrivacy() async {
    guard privacy.original == nil, !privacy.saving else { return }
    let current = session
    let state = await services.privacyServices?.contentBlocker()
    guard !Task.isCancelled, current == session, step == .privacy, isActive, privacy.original == nil else { return }
    privacy = PrivacyDraft(state)
    if state == nil { privacy.error = "Blocking settings are unavailable. Try again or skip this step." }
  }

  func continuePrivacy() async {
    guard isActive, step == .privacy, syncRoute == .setup, !privacy.saving,
          let service = services.privacyServices, let original = privacy.original else { return }
    let level = privacy.selection == original.level ? nil : privacy.selection
    let hadCookies = original.lists.contains { $0.category == .cookies && $0.enabled }
    let cookies = privacy.cookies == (hadCookies && (original.enabled || level != nil)) ? nil : privacy.cookies
    guard level != nil || cookies != nil || privacy.error != nil else { return next() }
    let current = session
    privacy.saving = true
    do {
      let state = try await service.applyBlocking(level: level, cookies: cookies)
      guard current == session, isActive, step == .privacy else { return }
      privacy = PrivacyDraft(state)
      next()
    } catch {
      let state = await service.contentBlocker()
      guard current == session, isActive, step == .privacy else { return }
      privacy = PrivacyDraft(state)
      privacy.error = "Changes may be incomplete in some profiles. Check your choices and try again."
    }
  }
}

struct PrivacyStepView: View {
  @Environment(\.colorScheme) private var scheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.onboardingSettled) private var settled
  @FocusState private var focused: BlockingLevel?
  let model: OnboardingModel

  var body: some View {
    let draft = model.privacy
    let colors = OnboardingColors.of(scheme)
    OnboardingStepLayout(model: model, text: model.pageText(.privacy)) {
      if draft.original != nil {
        VStack(spacing: 8) {
          VStack(spacing: 8) {
            ForEach(BlockingLevel.allCases, id: \.self) { level in
              OnboardingChoiceRow(title: title(level), subtitle: detail(level), selected: draft.selection == level) {
                model.privacy.select(level)
              }
              .focused($focused, equals: level)
            }
          }
          .onMoveCommand { direction in
            guard focused != nil else { return }
            let level: BlockingLevel = direction == .up || direction == .left ? .standard : .strict
            model.privacy.select(level)
            focused = level
          }
          .accessibilityRepresentation {
            Picker("Ad blocking", selection: Binding(
              get: { model.privacy.selection },
              set: { if let level = $0 { model.privacy.select(level) } }
            )) {
              ForEach(BlockingLevel.allCases, id: \.self) { level in
                Text(title(level)).tag(Optional(level)).accessibilityHint(detail(level))
              }
            }
            .pickerStyle(.radioGroup)
          }
          OnboardingRowFrame {
            Text("Hide cookie banners")
              .font(OnboardingFont.system(13, 500))
              .foregroundStyle(colors.title)
              .accessibilityHidden(true)
            Spacer(minLength: 12)
            Toggle("Hide cookie banners", isOn: Binding(
              get: { model.privacy.cookies }, set: { model.privacy.cookies = $0 }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
          }
        }
        OnboardingText("No account needed. No usage reports. We don’t collect your history.", size: 12, color: colors.footnote)
      } else if draft.error == nil {
        ProgressView("Reading blocking settings…")
      }
      if draft.original == nil, let error = draft.error {
        Text(error).font(.callout)
        Button("Try Again") { Task { await model.loadPrivacy() } }
      }
    } actions: {
      OnboardingStepActions(model: model, continueTitle: draft.saving ? "Saving…" : "Continue",
        disabled: draft.original == nil || draft.saving) {
        Task { await model.continuePrivacy() }
      }
    } preview: {
      VStack(spacing: 18) {
        Image(systemName: draft.selection == .strict ? "checkmark.shield.fill" : "shield")
          .font(.system(size: 64, weight: .light))
          .foregroundStyle(colors.title)
          .accessibilityHidden(true)
        if let state = draft.original {
          Text(draft.selection?.rawValue ?? state.levelTitle).font(.headline).foregroundStyle(colors.title)
          if let error = draft.error { Text(error).foregroundStyle(colors.title) }
          if !state.enabled {
            Text("Turning on a level or cookie blocking also enables your other selected lists.")
          } else if state.levelTitle == "Custom" {
            Text("Standard restores the default lists and turns off Strict additions. Other lists can keep the label Custom.")
          }
          if draft.selection == .strict {
            Text("Strict targets tracking links, pop-up overlays, chats and newsletter prompts.")
          }
          Text(state.webKitNote)
        }
        Text("Solara checks for updates and downloads filter lists. Opening a bug report shares app and device details with GitHub.")
      }
      .font(.callout)
      .foregroundStyle(colors.subtitle)
      .multilineTextAlignment(.center)
      .frame(maxWidth: 290)
    }
    .disabled(draft.saving)
    .environment(\.onboardingSettled, settled || reduceMotion)
    .transaction { if reduceMotion { $0.disablesAnimations = true } }
  }

  private func title(_ level: BlockingLevel) -> String { "\(level.rawValue) ad blocking" }

  private func detail(_ level: BlockingLevel) -> String {
    switch level {
    case .standard: "Blocks ads, trackers and known malicious sites."
    case .strict: "Adds tracking and annoyance filters. Some pages may break."
    }
  }
}

export function settingsProbe(app) {
  return {
    ui: (action, argument) => app.probe("settings.ui", { action, ...(argument == null ? {} : { argument }) }),
    open: (pane, profileId) => app.probe("settings.ui", { action: "open", pane, ...(profileId == null ? {} : { profileId }) }),
    navigate: (pane, profileId) => app.probe("settings.ui", { action: "navigate", pane, ...(profileId == null ? {} : { profileId }) }),
    switchPane: (pane) => app.probe("settings.ui", { action: "switch", pane }),
    write: (action, args = {}) => app.probe("settings.write", { action, arguments: args }),
    imports: (action, argument) => app.probe("settings.import", { action, ...(argument == null ? {} : { argument }) }, { timeout: 60000 }),
    workspace: (action = "state", args = {}) => app.probe("settings.workspace", { action, ...args }),
    library: () => app.probe("settings.library"),
    seedArcHolder: () => app.probe("settings.seedArcHolder"),
  };
}

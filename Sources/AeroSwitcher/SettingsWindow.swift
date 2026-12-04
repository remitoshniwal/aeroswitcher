import Cocoa
import SwiftUI
import ServiceManagement
import Combine
import UniformTypeIdentifiers

// MARK: - Settings window
//
// Opened from the menu bar ("Settings..."). Five tabs:
//   General         tile status text, auto reload, launch at login,
//                   buttons for config.json
//   Launcher tiles  which apps get a grey tile in which workspace
//   Keys            the keys used while the switcher is open, recorded by
//                   pressing them
//   Icons           custom icons per app
//   Workspaces      the window manager (Phase 14): its
//                   workspaces and their Option+keys, the rules that send
//                   new windows to a workspace, and the maximize settings
//                   (config.json's "windowManager" section)
//
// How it saves: every change is saved the moment you make it (text fields
// when you press Return or click somewhere else), through editConfigFile in
// Config.swift. That function explains the rules; the short version is that
// it only ever changes the one part of config.json you touched, so edits
// you make by hand in the file are never thrown away, and it never writes a
// file that wouldn't load.
//
// What the window shows always comes from the file itself, read again
// after every reload (yours or its own), so a hand edit appears here
// within about a second.
//
// Launch at login isn't in config.json, it's macOS's own setting. Its
// toggle here runs exactly the same code as the menu item (MenuBar.swift).
//
// Key recording: while you record a key, the window listens to keys typed
// into THIS window only (a "local monitor", removed again after one key).
// It never sees keys typed in other apps, and the Cmd+Tab event tap
// (HotkeyInterception.swift) is not touched: Cmd+Tab and Cmd+` still open
// the switcher as always, everything else passes through to this window.
//
// The window is a fixed size (not resizable), so it has no working green
// full screen button and the maximize script leaves it alone, the same
// trick the config problems window uses.

// Plain-English names for each keybind, shown in the Keys tab. Change the
// wording here.
private let keybindDescriptions: [String: (title: String, detail: String)] = [
    "cycleNext": ("Next", ""),
    "cyclePrevious": ("Previous", ""),
    "enterGreyedRow": ("Down to launcher tiles", ""),
    "exitGreyedRow": ("Up to windows", ""),
    "pageUp": ("Previous page", ""),
    "pageDown": ("Next page", ""),
    "confirm": ("Switch", ""),
    "cancel": ("Cancel", ""),
]

// MARK: The model (what the window shows, and every change it can make)

@MainActor
final class SettingsModel: ObservableObject {
    // config.json as last read. nil while the file can't be used, see
    // fileProblem; the window then shows only the problem.
    @Published private(set) var config: SwitcherConfig?
    @Published private(set) var fileProblem: String?
    // A message at the top of the window, e.g. why a change wasn't saved.
    @Published var notice: String?
    @Published private(set) var managedWorkspaces: [String] = []
    @Published private(set) var launchAtLogin = false
    @Published private(set) var recordingAction: String?
    // Which Option+key of the Workspaces tab is being recorded, if any. Kept
    // apart from recordingAction (the Keys tab) because these keys are
    // stored somewhere else in config.json and follow other rules.
    @Published private(set) var recordingWindowManagerKey: WindowManagerKeyTarget?
    // Workspace names that were renamed or removed in the Workspaces tab
    // while they still had launcher tiles. Only used for the note under the
    // workspace list; the tiles themselves are never touched from there.
    @Published private(set) var namesWithLeftoverTiles: [String] = []
    // For the app chips in the Workspaces tab: the installed apps (loaded
    // once in the background) and each rule's looked-up name and icon.
    @Published private(set) var installedAppsForIcons: [InstalledApp] = []
    private var installedAppsLoaded = false
    private var ruleLooks: [String: (title: String, icon: NSImage)] = [:]
    @Published var selectedWorkspace: String?

    // The file as plain JSON, exactly as shown. Handed to editConfigFile so
    // it can tell whether you changed the same part by hand meanwhile.
    private(set) var shownTree: [String: Any] = [:]
    private var keyMonitor: Any?
    private var appIconCache: [String: NSImage] = [:]
    // helperAppInside answers by Open text, looked up once (it asks macOS),
    // because SwiftUI redraws the rows often. Cleared when config.json is
    // reloaded, so a newly installed app is seen then.
    private var helperCache: [String: (helper: String, outerApp: String)?] = [:]

    init() {
        NotificationCenter.default.addObserver(forName: .configDidReload, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        NotificationCenter.default.addObserver(forName: .menuBarTogglesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshToggles() }
        }
    }

    func refresh() {
        helperCache = [:]
        let snapshot = readConfigSnapshot()
        shownTree = snapshot.tree ?? [:]
        fileProblem = snapshot.problem
        config = snapshot.problem == nil ? snapshot.config : nil
        // A workspace added or renamed in the Workspaces tab should show up
        // in the Launcher tiles tab straight away, not only the next time
        // the window opens.
        managedWorkspaces = windowManagerSettings.workspaceNames
        if selectedWorkspace == nil || !workspaceNames.contains(selectedWorkspace!) {
            selectedWorkspace = workspaceNames.first
        }
    }

    func refreshToggles() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // The workspaces in the Workspaces tab (config.json's "windowManager"
    // section, as the running app loaded it). refresh() keeps them up to
    // date after every reload.
    func loadManagedWorkspaces() {
        managedWorkspaces = windowManagerSettings.workspaceNames
        if selectedWorkspace == nil { selectedWorkspace = workspaceNames.first }
    }

    // The window manager's workspaces in their order, then any that only
    // the launcher tiles part of config.json has (those are flagged in the
    // Launcher tiles tab).
    var workspaceNames: [String] {
        let configOnly = (config?.workspaces.keys.sorted() ?? []).filter { !managedWorkspaces.contains($0) }
        return managedWorkspaces + configOnly
    }

    // Every change goes through here. Returns whether it was saved.
    @discardableResult
    private func edit(_ description: String, touching paths: [[String]], change: (inout [String: Any]) -> Void) -> Bool {
        let outcome = editConfigFile(description, touching: paths, shownTree: shownTree, change: change)
        refresh()
        switch outcome {
        case .saved:
            notice = nil
            return true
        case .refused(let why):
            logWarn("Settings: not saved: \(why)")
            notice = why
            NSSound.beep()
            return false
        }
    }

    // MARK: General

    func setTopLevelBool(_ key: String, _ value: Bool) {
        edit("set \(key) = \(value)", touching: [[key]]) { $0[key] = value }
    }

    // Tiles come from the workspaces' apps (see tilesFromRules in
    // Config.swift). Missing in the file means yes.
    var tilesFromWorkspaces: Bool { config?.tilesFromWorkspaces ?? true }

    func toggleLaunchAtLogin() {
        menuBar?.launchAtLoginClicked()
        refreshToggles()
    }

    // MARK: Launcher tiles

    func tiles(in workspace: String) -> [LauncherAppConfig] {
        config?.workspaces[workspace] ?? []
    }

    // Changes one workspace's list of tiles. A workspace left with no tiles
    // is removed from config.json, there's nothing left to say about it.
    private func changeTiles(_ description: String, in workspace: String, _ change: @escaping (inout [Any]) -> Void) {
        edit(description, touching: [["workspaces", workspace]]) { tree in
            var workspaces = tree["workspaces"] as? [String: Any] ?? [:]
            var list = workspaces[workspace] as? [Any] ?? []
            change(&list)
            workspaces[workspace] = list.isEmpty ? nil : list
            tree["workspaces"] = workspaces
        }
    }

    func addTile(_ entry: [String: Any], to workspace: String) {
        changeTiles("add \(entry["name"] as? String ?? "?") to \(workspace)", in: workspace) { $0.append(entry) }
    }

    func removeTile(at index: Int, from workspace: String) {
        let name = tiles(in: workspace)[safe: index]?.name ?? "?"
        changeTiles("remove \(name) from \(workspace)", in: workspace) { list in
            if list.indices.contains(index) { list.remove(at: index) }
        }
    }

    // Drag and drop in the Launcher tiles tab: a tile moved to another
    // workspace, in one change (removed there, added here).
    func moveTile(at index: Int, from source: String, to target: String) {
        guard source != target, let tile = tiles(in: source)[safe: index] else { return }
        edit("move \(tile.name) from \(source) to \(target)", touching: [["workspaces", source], ["workspaces", target]]) { tree in
            var workspaces = tree["workspaces"] as? [String: Any] ?? [:]
            var from = workspaces[source] as? [Any] ?? []
            guard from.indices.contains(index) else { return }
            let entry = from.remove(at: index)
            var to = workspaces[target] as? [Any] ?? []
            to.append(entry)
            workspaces[source] = from.isEmpty ? nil : from
            workspaces[target] = to
            tree["workspaces"] = workspaces
        }
    }

    func removeWorkspace(_ workspace: String) {
        edit("remove workspace \(workspace)", touching: [["workspaces", workspace]]) { tree in
            var workspaces = tree["workspaces"] as? [String: Any] ?? [:]
            workspaces[workspace] = nil
            tree["workspaces"] = workspaces
        }
    }

    // One field of one tile. nil removes the field (only for the optional
    // ones, newWindowStyle and icon).
    func setTileField(_ field: String, to value: String?, at index: Int, in workspace: String) {
        changeTiles("set workspaces.\(workspace)[\(index)].\(field) = \(value ?? "(removed)")", in: workspace) { list in
            guard list.indices.contains(index), var entry = list[index] as? [String: Any] else { return }
            entry[field] = value
            list[index] = entry
        }
    }

    // The tile's icon in the window: its custom image if it has one,
    // otherwise the app's own icon (looked up once, then remembered).
    func icon(forTile tile: LauncherAppConfig) -> NSImage {
        if let path = tile.icon ?? config?.icons?[tile.match],
           let image = NSImage(contentsOfFile: (path as NSString).expandingTildeInPath) {
            return image
        }
        return appIcon(match: tile.match, open: tile.open)
    }

    // The helper-app warning for one tile's Open text (see helperAppInside
    // in Config.swift). nil = no warning.
    func helperWarning(forOpen open: String) -> (helper: String, outerApp: String)? {
        if let cached = helperCache[open] { return cached }
        let answer = helperAppInside(openName: open)
        helperCache[open] = answer
        return answer
    }

    func appIcon(match: String, open: String) -> NSImage {
        let key = match + "|" + open
        if let cached = appIconCache[key] { return cached }
        let image = resolvedAppIcon(matchKey: match, openName: open)
            ?? NSWorkspace.shared.icon(for: .applicationBundle)
        appIconCache[key] = image
        return image
    }

    // MARK: Keys

    // What config.json says for this action (may be a name that isn't a
    // real key, the warnings below say so).
    func currentKey(for action: String) -> String {
        guard let path = keybindActions.first(where: { $0.name == action })?.keyPath else { return "" }
        return (config?.keybinds ?? KeybindConfig())[keyPath: path]
    }

    // Same checks as a reload (resolveKeybinds in Keybinds.swift), so the
    // window and the problems window always agree.
    var keybindWarnings: [String] {
        guard let config else { return [] }
        let report = ConfigReport()
        _ = resolveKeybinds(config.keybinds, report: report)
        return report.warnings
    }

    // The second key of an action ("" = none), see defaultSecondKeys.
    func currentSecondKey(for action: String) -> String {
        secondKeyNames(config?.keybinds ?? KeybindConfig())[action] ?? ""
    }

    func clearSecondKey(_ action: String) { setSecondKey(action, "") }

    // Writes the whole "second" section, so the defaults (the arrows)
    // are written out the first time any second key changes.
    private func setSecondKey(_ action: String, _ name: String) {
        let current = secondKeyNames(config?.keybinds ?? KeybindConfig())
        edit("set keybinds.second.\(action) = \(name)", touching: [["keybinds"]]) { tree in
            var keybinds = tree["keybinds"] as? [String: Any] ?? [:]
            var second = keybinds["second"] as? [String: Any] ?? current
            second[action] = name
            keybinds["second"] = second
            tree["keybinds"] = keybinds
        }
    }

    // Which action already uses this key, as main or second key, leaving
    // out the slot being recorded.
    private func actionUsing(_ code: Int64, except slot: String) -> String? {
        guard let config else { return nil }
        for action in keybindActions {
            if action.name != slot, keyCode(forName: config.keybinds[keyPath: action.keyPath]) == code { return action.name }
            if "second.\(action.name)" != slot, let name = secondKeyNames(config.keybinds)[action.name],
               keyCode(forName: name) == code { return action.name }
        }
        return nil
    }

    func startRecording(_ action: String) {
        stopRecording()
        recordingAction = action
        notice = nil
        // Only keys typed into AeroSwitcher's own windows reach this.
        // Returning nil swallows the key, so e.g. Cmd+W or Cmd+Q pressed
        // while recording don't close the window or quit the app.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.recorded(event) }
            return nil
        }
        logDebug("Settings: recording a key for \(action)")
    }

    func stopRecording() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        recordingAction = nil
        recordingWindowManagerKey = nil
    }

    private func recorded(_ event: NSEvent) {
        guard let action = recordingAction, let config else {
            stopRecording()
            return
        }
        stopRecording()
        let code = Int64(event.keyCode)
        logDebug("Settings: key pressed while recording \(action): code \(code)")
        guard let name = keyName(forCode: code) else {
            notice = "Can't use that key."
            NSSound.beep()
            return
        }
        if code == 48 {
            notice = "Tab is reserved for Cmd+Tab."
            NSSound.beep()
            return
        }
        // A second key: refused if anything else uses it (no swapping).
        if action.hasPrefix("second.") {
            let base = String(action.dropFirst("second.".count))
            if let other = actionUsing(code, except: action), other != base || keyCode(forName: currentKey(for: base)) == code {
                notice = "\(keyDisplayName(name)) is used by \(keybindDescriptions[other]?.title ?? other)."
                NSSound.beep()
                return
            }
            setSecondKey(base, name)
            return
        }
        // A main key that is some action's second key: refused too.
        if let other = keybindActions.first(where: { keyCode(forName: secondKeyNames(config.keybinds)[$0.name] ?? "") == code }) {
            notice = "\(keyDisplayName(name)) is the second key of \(keybindDescriptions[other.name]?.title ?? other.name)."
            NSSound.beep()
            return
        }
        // The key this action has now, or its default if what's in the file
        // isn't a real key. That's what the other action gets on a swap.
        let defaults = KeybindConfig()
        let actionPath = keybindActions.first { $0.name == action }!.keyPath
        let current = config.keybinds[keyPath: actionPath]
        let currentName = keyCode(forName: current) != nil ? current : defaults[keyPath: actionPath]

        let other = keybindActions.first { $0.name != action && keyCode(forName: config.keybinds[keyPath: $0.keyPath]) == code }
        if let other {
            let otherTitle = keybindDescriptions[other.name]?.title ?? other.name
            let alert = NSAlert()
            alert.messageText = "\(keyDisplayName(name)) is used by \(otherTitle)"
            alert.informativeText = "Swap them?"
            alert.addButton(withTitle: "Swap")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            edit("swap keybinds.\(action) = \(name) and keybinds.\(other.name) = \(currentName)", touching: [["keybinds"]]) { tree in
                var keybinds = tree["keybinds"] as? [String: Any] ?? [:]
                keybinds[action] = name
                keybinds[other.name] = currentName
                tree["keybinds"] = keybinds
            }
        } else {
            edit("set keybinds.\(action) = \(name)", touching: [["keybinds"]]) { tree in
                var keybinds = tree["keybinds"] as? [String: Any] ?? [:]
                keybinds[action] = name
                tree["keybinds"] = keybinds
            }
        }
        if name == "space" {
            notice = "Saved, but Cmd+Space opens Spotlight, so it may not work."
        }
    }

    // Asks first (design audit 2026-12-02): one click used to wipe every
    // key you had set, second keys included, with no way back. The red
    // button is macOS's own mark for "this throws something away".
    func resetKeybinds() {
        let alert = NSAlert()
        alert.messageText = "Reset all keys?"
        alert.informativeText = "Every key in this tab goes back to the default, and your second keys are removed."
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else {
            logDebug("Settings: kept the keybinds")
            return
        }
        let defaults = KeybindConfig()
        edit("reset keybinds to defaults", touching: [["keybinds"]]) { tree in
            // Unknown keys inside "keybinds" are left alone.
            var keybinds = tree["keybinds"] as? [String: Any] ?? [:]
            for action in keybindActions { keybinds[action.name] = defaults[keyPath: action.keyPath] }
            keybinds["second"] = nil  // back to the default second keys
            tree["keybinds"] = keybinds
        }
    }

    // MARK: Workspaces (the "windowManager" section)
    //
    // Everything the Workspaces tab changes lives in config.json's
    // "windowManager" section (see WindowManagerConfig in Config.swift for
    // what it looks like). The rows the tab SHOWS come from the decoded
    // config (model.config), but every change is made on the plain JSON
    // tree: the section is taken out of the freshly read file, changed, and
    // put back whole. Working on the plain tree means anything you typed
    // into the section by hand that AeroSwitcher doesn't know (an extra key
    // in a workspace, say) is kept instead of thrown away.
    //
    // The tab tries hard never to write something that would only produce a
    // warning (a rule with no app text, two workspaces with the same name or
    // key, a rule pointing at a workspace that's gone). A warning pops up
    // the config problems window, which would be a strange reply to a click
    // in Settings. Problems from hand edits are still listed in the tab.

    // nil = config.json has no "windowManager" section at all (the tab then
    // shows its empty state).
    var windowManagerConfig: WindowManagerConfig? { config?.windowManager }
    var windowManagerWorkspaces: [WindowManagerConfig.Workspace] { windowManagerConfig?.workspaces ?? [] }
    var windowManagerRules: [WindowManagerConfig.Rule] { windowManagerConfig?.rules ?? [] }
    var windowManagerWorkspaceNames: [String] { windowManagerWorkspaces.map(\.name) }

    // The window manager lines of the last load's problem list. Taken from
    // the report the app already made (settings.lastReport) instead of
    // checking again here, because checking again would write every
    // warning to the log once more on each redraw. All of these warnings
    // start with "windowManager" (see resolveWindowManager, Config.swift).
    var windowManagerWarnings: [String] {
        settings.lastReport.warnings.filter { $0.hasPrefix("windowManager") }
    }

    // How many rules send new windows to this workspace.
    func ruleCount(for workspace: String) -> Int {
        windowManagerRules.filter { $0.workspace == workspace }.count
    }

    // The one door every change in this tab goes through: takes the section
    // out of the file (or starts an empty one if there is none yet), lets
    // `change` edit it, and writes it back, all as one editConfigFile call
    // that only touches "windowManager".
    @discardableResult
    private func changeWindowManager(_ description: String, _ change: @escaping (inout [String: Any]) -> Void) -> Bool {
        edit(description, touching: [["windowManager"]]) { tree in
            var section = tree["windowManager"] as? [String: Any] ?? [:]
            change(&section)
            tree["windowManager"] = section
        }
    }

    // The section's "workspaces" or "rules" list as plain JSON entries.
    // Every entry is a { } group, the file wouldn't have loaded otherwise.
    private static func entries(_ key: String, in section: [String: Any]) -> [[String: Any]] {
        (section[key] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    // Remembers that `name` lost its workspace here while launcher tiles
    // still use it, for the note under the list (shown only while that
    // stays true, see WorkspacesTab).
    private func noteLeftoverTiles(for names: [String]) {
        for name in names where !tiles(in: name).isEmpty && !namesWithLeftoverTiles.contains(name) {
            namesWithLeftoverTiles.append(name)
        }
    }

    // "Workspace 1", or the next number that isn't taken. You rename it
    // straight after, the number only keeps the names different.
    func addWindowManagerWorkspace() {
        var number = windowManagerWorkspaces.count + 1
        while windowManagerWorkspaceNames.contains("Workspace \(number)") { number += 1 }
        let name = "Workspace \(number)"
        changeWindowManager("add window manager workspace \(name)") { section in
            var list = Self.entries("workspaces", in: section)
            list.append(["name": name])
            section["workspaces"] = list
        }
    }

    // nil = fine. Otherwise why the new name can't be used, shown at the
    // top of the window (the name field then puts the old name back).
    func renameProblem(_ newName: String, at index: Int) -> String? {
        let others = windowManagerWorkspaceNames.enumerated().filter { $0.offset != index }.map(\.element)
        if others.contains(where: { $0.caseInsensitiveCompare(newName) == .orderedSame }) {
            return "\(newName) already exists."
        }
        return nil
    }

    // Renames one workspace AND every rule that pointed at it, in the same
    // save, so no rule is ever left pointing at a name that no longer exists.
    func renameWindowManagerWorkspace(at index: Int, to newName: String) {
        guard let oldName = windowManagerWorkspaceNames[safe: index], oldName != newName else { return }
        let moved = ruleCount(for: oldName)
        let saved = changeWindowManager("rename window manager workspace \(oldName) to \(newName) (and \(moved) rules)") { section in
            var list = Self.entries("workspaces", in: section)
            guard list.indices.contains(index) else { return }
            list[index]["name"] = newName
            section["workspaces"] = list
            var rules = Self.entries("rules", in: section)
            for i in rules.indices where rules[i]["workspace"] as? String == oldName {
                rules[i]["workspace"] = newName
            }
            if section["rules"] != nil { section["rules"] = rules }
        }
        if saved { noteLeftoverTiles(for: [oldName]) }
    }

    // Removing a workspace that rules point at asks first, because those
    // rules have to go too (a rule needs a workspace to send windows to).
    func removeWindowManagerWorkspace(at index: Int) {
        guard let name = windowManagerWorkspaceNames[safe: index] else { return }
        let rules = ruleCount(for: name)
        if rules > 0 {
            let alert = NSAlert()
            alert.messageText = "Remove \(name)?"
            alert.informativeText = "Its \(rules) app\(rules == 1 ? "" : "s") will be removed too."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            alert.buttons[0].hasDestructiveAction = true  // red, like Reset above
            guard alert.runModal() == .alertFirstButtonReturn else {
                logDebug("Settings: kept window manager workspace \(name)")
                return
            }
        }
        let saved = changeWindowManager("remove window manager workspace \(name) (and \(rules) rules)") { section in
            var list = Self.entries("workspaces", in: section)
            guard list.indices.contains(index) else { return }
            list.remove(at: index)
            section["workspaces"] = list
            if section["rules"] != nil {
                section["rules"] = Self.entries("rules", in: section).filter { $0["workspace"] as? String != name }
            }
        }
        if saved { noteLeftoverTiles(for: [name]) }
    }

    // Moves a workspace one place up (-1) or down (+1): the order of
    // workspaces is the order they're shown in (menu, overview). Rules have
    // no order that matters any more (the longest match wins).
    func moveWindowManagerEntry(_ key: String, at index: Int, by offset: Int) {
        changeWindowManager("move windowManager.\(key)[\(index)] by \(offset)") { section in
            var list = Self.entries(key, in: section)
            let target = index + offset
            guard list.indices.contains(index), list.indices.contains(target) else { return }
            list.swapAt(index, target)
            section[key] = list
        }
    }

    // Drag and drop in the Workspaces tab: a workspace dropped on another
    // one takes that one's place.
    func moveWindowManagerWorkspace(from index: Int, to target: Int) {
        guard index != target else { return }
        changeWindowManager("move windowManager.workspaces[\(index)] to \(target)") { section in
            var list = Self.entries("workspaces", in: section)
            guard list.indices.contains(index), list.indices.contains(target) else { return }
            let entry = list.remove(at: index)
            list.insert(entry, at: target)
            section["workspaces"] = list
        }
    }

    // "+ App" on a workspace card: a rule for that app, sent to that
    // workspace. If the same text already has a rule, that rule is moved
    // here instead of adding a second one.
    func addWindowManagerRule(app: String, workspace: String) {
        changeWindowManager("add window manager rule \(app) -> \(workspace)") { section in
            var rules = Self.entries("rules", in: section)
            func same(_ rule: [String: Any]) -> Bool { (rule["app"] as? String)?.caseInsensitiveCompare(app) == .orderedSame }
            if isStaysWhereOpenedRule(app) {
                // Finder can be in several workspaces (see
                // isStaysWhereOpenedRule): add it here unless it already is.
                if !rules.contains(where: { same($0) && $0["workspace"] as? String == workspace }) {
                    rules.append(["app": app, "workspace": workspace])
                }
            } else if let i = rules.firstIndex(where: same) {
                rules[i]["workspace"] = workspace
            } else {
                rules.append(["app": app, "workspace": workspace])
            }
            section["rules"] = rules
        }
    }

    // How an app rule is shown: the app's real name and icon when an
    // installed app matches its text, else the text itself (without ".app")
    // and a plain app icon. "Whatsapp.app" shows as "WhatsApp" with its icon,
    // "Affinity" (a rule meant for several apps) as "Affinity". Remembered
    // per text, so redrawing the tab doesn't look icons up again.
    func ruleLook(_ text: String) -> (title: String, icon: NSImage) {
        if let known = ruleLooks[text] { return known }
        let lowered = text.lowercased()
        let bare = lowered.hasSuffix(".app") ? String(lowered.dropLast(4)) : lowered
        // The best app for the icon: one whose file name is exactly the
        // text, else the first whose place on disk contains the text (what
        // the rule really matches).
        let exact = installedAppsForIcons.first { $0.fileName.lowercased() == bare }
        let containing = installedAppsForIcons.first { $0.path.lowercased().contains(lowered) }
        let app = exact ?? containing
        let title = (exact != nil && lowered.hasSuffix(".app")) ? exact!.displayName
            : (text.lowercased().hasSuffix(".app") ? String(text.dropLast(4)) : text)
        let icon = app.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .applicationBundle)
        let look = (title, icon)
        // Only remembered once the app list has loaded, or every chip would
        // keep its plain icon.
        if installedAppsLoaded { ruleLooks[text] = look }
        return look
    }

    // The installed apps, looked up once in the background the first time
    // the Workspaces tab opens (the same scan the "Add app..." list uses).
    func loadInstalledAppsForIcons() async {
        guard !installedAppsLoaded else { return }
        let found = await Task.detached { scanInstalledApps() }.value
        installedAppsForIcons = found
        installedAppsLoaded = true
        ruleLooks = [:]
    }

    // One field ("app" or "workspace") of one rule.
    func setRuleField(_ field: String, to value: String, at index: Int) {
        changeWindowManager("set windowManager.rules[\(index)].\(field) = \(value)") { section in
            var rules = Self.entries("rules", in: section)
            guard rules.indices.contains(index) else { return }
            // Finder moved to a workspace that already has Finder: the two
            // would be the same, so the moved one just goes.
            if field == "workspace", let app = rules[index]["app"] as? String, isStaysWhereOpenedRule(app),
               rules.enumerated().contains(where: { $0.offset != index && ($0.element["app"] as? String)?.caseInsensitiveCompare(app) == .orderedSame && $0.element["workspace"] as? String == value }) {
                rules.remove(at: index)
                section["rules"] = rules
                return
            }
            rules[index][field] = value
            section["rules"] = rules
        }
    }

    func removeWindowManagerRule(at index: Int) {
        let app = windowManagerRules[safe: index]?.app ?? "?"
        changeWindowManager("remove window manager rule \(app)") { section in
            var rules = Self.entries("rules", in: section)
            guard rules.indices.contains(index) else { return }
            rules.remove(at: index)
            section["rules"] = rules
        }
    }

    func setMaximizeNewWindows(_ on: Bool) {
        changeWindowManager("set windowManager.maximizeNewWindows = \(on)") { $0["maximizeNewWindows"] = on }
    }

    // The key a target has in the file now (nil = none).
    func windowManagerKey(for target: WindowManagerKeyTarget) -> String? {
        let key: String?
        switch target {
        case .toggleMaximize: key = windowManagerConfig?.toggleMaximizeKey
        case .workspace(let name): key = windowManagerWorkspaces.first { $0.name == name }?.key
        }
        return (key?.isEmpty ?? true) ? nil : key
    }

    // Writes one target's key into a section (nil removes it). Shared by
    // "set a key" and "move a key from one target to another", so both
    // happen in a single save.
    private static func putKey(_ key: String?, for target: WindowManagerKeyTarget, in section: inout [String: Any]) {
        switch target {
        case .toggleMaximize:
            section["toggleMaximizeKey"] = key
        case .workspace(let name):
            var list = entries("workspaces", in: section)
            guard let i = list.firstIndex(where: { $0["name"] as? String == name }) else { return }
            list[i]["key"] = key
            section["workspaces"] = list
        }
    }

    func clearWindowManagerKey(for target: WindowManagerKeyTarget) {
        changeWindowManager("remove the key of \(target.logName)") { Self.putKey(nil, for: target, in: &$0) }
    }

    // Recording works like the Keys tab (a local monitor that only hears
    // keys typed into this window, removed after one key), but only letters
    // and digits are accepted: these keys are used with Option, and Option
    // with an arrow, Delete or Return already means something while typing
    // in almost every app (Option+Delete deletes a whole word), so taking
    // those over would get in the way.
    func startRecordingWindowManagerKey(_ target: WindowManagerKeyTarget) {
        stopRecording()
        recordingWindowManagerKey = target
        notice = nil
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.recordedWindowManagerKey(event) }
            return nil
        }
        logDebug("Settings: recording a key for \(target.logName)")
    }

    private func recordedWindowManagerKey(_ event: NSEvent) {
        guard let target = recordingWindowManagerKey else {
            stopRecording()
            return
        }
        stopRecording()
        let code = Int64(event.keyCode)
        logDebug("Settings: key pressed while recording \(target.logName): code \(code)")
        if code == 53 { return }  // Escape: just stop recording, nothing changes
        guard let name = keyName(forCode: code), name.count == 1 else {
            notice = "Use a letter or a digit."
            NSSound.beep()
            return
        }
        // Who has this key now, if anyone else: another workspace, or the
        // maximize toggle. Compared by key code, so "Q" and "q" are the same.
        var holders: [WindowManagerKeyTarget] = windowManagerWorkspaces.map { .workspace($0.name) }
        holders.append(.toggleMaximize)
        let other = holders.first { holder in
            holder != target && windowManagerKey(for: holder).flatMap { keyCode(forName: $0) } == code
        }
        if let other {
            // Keys here are optional, so the friendly fix is to MOVE the key
            // (the other one is left without), not to swap like the Keys tab.
            let alert = NSAlert()
            alert.messageText = "Option+\(keyDisplayName(name)) is used by \(other.title)"
            alert.informativeText = "Move it to \(target.title)?"
            alert.addButton(withTitle: "Use It Here")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            changeWindowManager("move key \(name) from \(other.logName) to \(target.logName)") { section in
                Self.putKey(nil, for: other, in: &section)
                Self.putKey(name, for: target, in: &section)
            }
        } else {
            changeWindowManager("set the key of \(target.logName) = \(name)") { Self.putKey(name, for: target, in: &$0) }
        }
    }

    // MARK: Icons

    struct IconRow: Identifiable {
        let key: String           // the name the icon is matched by
        let label: String         // shown in the window
        let customPath: String?   // the image file in use, if any
        let appIcon: NSImage      // the app's own icon, shown when there's no custom one
        // Every name this app goes by (tile name, match, open, running
        // name), for matching image file names in "Use icons from a folder".
        let names: [String]
        var id: String { key.lowercased() }
    }

    // Every app worth giving an icon: launcher tile apps, apps that
    // already have an "icons" entry, and every app running right now.
    func iconRows() -> [IconRow] {
        guard let config else { return [] }
        var rows: [IconRow] = []
        let allTiles = config.workspaces.keys.sorted().flatMap { config.workspaces[$0] ?? [] }
        for tile in allTiles where !rows.contains(where: { $0.key.caseInsensitiveCompare(tile.match) == .orderedSame }) {
            // A tile's own "icon" wins over the "icons" section, the same
            // order customIcon(forAppName:) in Config.swift checks them in.
            let tilePath = allTiles.first { $0.match == tile.match && $0.icon != nil }?.icon
            rows.append(IconRow(key: tile.match, label: tile.name, customPath: tilePath ?? config.icons?[tile.match],
                                appIcon: appIcon(match: tile.match, open: tile.open),
                                names: [tile.name, tile.match, tile.open]))
        }
        for (key, path) in (config.icons ?? [:]).sorted(by: { $0.key < $1.key })
        where !rows.contains(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame }) {
            rows.append(IconRow(key: key, label: key, customPath: path, appIcon: appIcon(match: key, open: key), names: [key]))
        }
        for running in NSWorkspace.shared.runningApplications where running.activationPolicy == .regular {
            guard let name = running.localizedName, !rows.contains(where: { namesMatch($0.key, name) }) else { continue }
            let icon = running.bundleURL.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? running.icon
            rows.append(IconRow(key: name, label: name, customPath: nil, appIcon: icon ?? NSWorkspace.shared.icon(for: .applicationBundle),
                                names: [name]))
        }
        return rows.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }

    // A tile that already has its own "icon" keeps it there (changed in
    // place); anything else goes in the top-level "icons" section, which
    // applies everywhere the app shows up.
    func setIcon(path: String?, for key: String) {
        setIcons([(key: key, path: path)])
    }

    // Several icons in ONE change to config.json (the folder import), so
    // it's one save, one reload and one backup, not one per app. A nil
    // path removes that app's custom icon.
    func setIcons(_ changes: [(key: String, path: String?)]) {
        let stored = changes.map { (key: $0.key, path: $0.path.map { ($0 as NSString).abbreviatingWithTildeInPath }) }
        let description = stored.count == 1
            ? "set icon for \(stored[0].key) = \(stored[0].path ?? "(removed)")"
            : "set \(stored.count) icons: " + stored.map { "\($0.key) = \($0.path ?? "(removed)")" }.joined(separator: ", ")
        edit(description, touching: [["icons"], ["workspaces"]]) { tree in
            var workspaces = tree["workspaces"] as? [String: Any] ?? [:]
            var icons = tree["icons"] as? [String: Any] ?? [:]
            for (key, path) in stored {
                var changedATile = false
                for (name, value) in workspaces {
                    guard var list = value as? [Any] else { continue }
                    for index in list.indices {
                        guard var entry = list[index] as? [String: Any],
                              entry["match"] as? String == key, entry["icon"] != nil else { continue }
                        entry["icon"] = path
                        list[index] = entry
                        changedATile = true
                    }
                    workspaces[name] = list
                }
                if path == nil || !changedATile {
                    icons[key] = path
                }
            }
            if tree["workspaces"] != nil { tree["workspaces"] = workspaces }
            if tree["icons"] != nil || !icons.isEmpty { tree["icons"] = icons }
        }
    }

    // The apps of one workspace for the Icons tab: its launcher tiles and
    // the apps its rules send there (Workspaces tab), each once.
    func iconRows(forWorkspace workspace: String) -> [IconRow] {
        guard let config else { return [] }
        var rows: [IconRow] = []
        // The same app from a tile and a rule only once ("Roblox Studio"
        // and "RobloxStudio" count as the same), compared without capitals,
        // spaces or punctuation.
        func simple(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        func add(_ row: IconRow) {
            let mine = Set((row.names + [row.key, row.label]).map(simple))
            if !rows.contains(where: { !mine.isDisjoint(with: ($0.names + [$0.key, $0.label]).map(simple)) }) { rows.append(row) }
        }
        let tiles = config.workspaces[workspace] ?? []
        for tile in tiles {
            add(IconRow(key: tile.match, label: tile.name, customPath: tile.icon ?? customIconPath(tile.match),
                        appIcon: appIcon(match: tile.match, open: tile.open), names: [tile.name, tile.match, tile.open]))
        }
        for rule in windowManagerRules where rule.workspace == workspace {
            let look = ruleLook(rule.app)
            add(IconRow(key: look.title, label: look.title, customPath: customIconPath(look.title),
                        appIcon: look.icon, names: [look.title, rule.app]))
        }
        return rows
    }

    // Apps with a custom icon or running now that no workspace lists.
    func otherIconRows() -> [IconRow] {
        let inWorkspaces = workspaceNames.flatMap { iconRows(forWorkspace: $0) }
        return iconRows().filter { row in !inWorkspaces.contains { namesMatch($0.key, row.key) } }
    }

    // The "icons" entry for an app name, ignoring capitals.
    private func customIconPath(_ name: String) -> String? {
        config?.icons?.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    // MARK: Icons from a folder

    struct IconFolderMatch: Identifiable {
        let row: IconRow
        let file: URL
        let exact: Bool  // false = only part of the name matched, worth a look
        var id: String { row.id }
    }

    // Matches the images in a folder to apps by file name, for "Use icons
    // from a folder...". Nothing is saved here, the sheet shows the result
    // first. Names are compared without capitals, spaces or punctuation,
    // so "vs code.png" matches the tile named "VS Code".
    //   Exact:  the file name IS one of the app's names ("calendar" for
    //           Calendar, "ableton" for the tile whose match is "Ableton").
    //   Close:  one contains the other ("settings" in "System Settings"),
    //           only for names of 4 letters or more, so a file called
    //           "go.png" doesn't land on every app with "go" in its name.
    // Each app gets at most one image: an exact match beats a close one,
    // then the shorter file name wins. Only the folder itself is looked
    // at, not folders inside it.
    func matchIcons(inFolder folder: URL, rows only: [IconRow]? = nil) -> (matches: [IconFolderMatch], unmatched: [String]) {
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentTypeKey], options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.conforms(to: .image) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        func simplified(_ name: String) -> String {
            name.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        var matches: [IconFolderMatch] = []
        for row in only ?? iconRows() {
            let names = row.names.map(simplified).filter { !$0.isEmpty }
            var best: (file: URL, exact: Bool)?
            for file in files {
                let fileName = simplified(file.deletingPathExtension().lastPathComponent)
                guard !fileName.isEmpty else { continue }
                let exact = names.contains(fileName)
                let close = !exact && names.contains { name in
                    min(name.count, fileName.count) >= 4 && (name.contains(fileName) || fileName.contains(name))
                }
                guard exact || close else { continue }
                if let current = best {
                    let better = (exact && !current.exact)
                        || (exact == current.exact && file.lastPathComponent.count < current.file.lastPathComponent.count)
                    if !better { continue }
                }
                best = (file, exact)
            }
            if let best { matches.append(IconFolderMatch(row: row, file: best.file, exact: best.exact)) }
        }
        let used = Set(matches.map { $0.file })
        let unmatched = files.filter { !used.contains($0) }.map { $0.lastPathComponent }
        logInfo("Settings: icon folder \(folder.path): \(files.count) images, \(matches.count) matched, unmatched: \(unmatched)")
        return (matches, unmatched)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// The things in the Workspaces tab that can have an Option+key: a workspace
// (by name, so the right row is still meant if the list changes while you
// record) or the maximize toggle.
enum WindowManagerKeyTarget: Equatable {
    case workspace(String)
    case toggleMaximize

    // How it's named in the window ("Core", "the maximize toggle").
    var title: String {
        switch self {
        case .workspace(let name): return name
        case .toggleMaximize: return "the maximize toggle"
        }
    }

    // How it's named in the log.
    var logName: String {
        switch self {
        case .workspace(let name): return "window manager workspace \(name)"
        case .toggleMaximize: return "windowManager.toggleMaximizeKey"
        }
    }
}

// MARK: The window

// Since the design audit (2026-12-02) this is macOS's standard settings
// layout: a row of tabs with icons in the toolbar, like Safari's or Mail's
// settings. AppKit's NSTabViewController (SettingsTabController below)
// draws that toolbar by itself and puts the open tab's name in the title
// bar ("General", "Keys", ...). What each tab shows is still the SwiftUI
// view it always was, wrapped in SettingsPane.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow?
    private var tabs: SettingsTabController?
    private let model = SettingsModel()

    func show() {
        installMenusIfNeeded()
        model.refresh()
        model.refreshToggles()
        model.loadManagedWorkspaces()
        if window == nil {
            let tabs = SettingsTabController(model: model)
            let window = NSWindow(contentViewController: tabs)
            // A close button only, no minimize or zoom, like other Mac
            // settings windows.
            window.styleMask = [.titled, .closable]
            // The centered "icon above its name" tabs of settings windows.
            window.toolbarStyle = .preference
            window.setContentSize(SettingsPane<EmptyView>.size)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.tabs = tabs
            self.window = window
        }
        // AeroSwitcher is a background app (no Dock icon). It has to become
        // the active app, or the window couldn't be typed into.
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        logInfo("Settings: window shown")
    }

    func windowWillClose(_ notification: Notification) {
        model.stopRecording()
        logInfo("Settings: window closed")
    }

    // Copy, paste, select all and undo in text fields are menu shortcuts on
    // macOS: a key press is matched against the app's menus. AeroSwitcher
    // has no menus of its own (it's a menu bar app), so without these the
    // shortcuts would do nothing in the window's text fields. macOS only
    // shows these menus while AeroSwitcher is the active app, which in
    // practice means while this window is in front.
    //
    // The app menu is laid out the way Apple asks (About, Settings…, Quit).
    // Quit has NO Cmd+Q on purpose: quitting AeroSwitcher by accident while
    // typing here would also turn off Cmd+Tab. Close (Cmd+W) is in a small
    // Window menu.
    private func installMenusIfNeeded() {
        guard NSApp.mainMenu == nil else { return }
        let mainMenu = NSMenu()

        // macOS shows this first menu under the app's name.
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(menuItem("About AeroSwitcher", #selector(aboutClicked)))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Settings…", #selector(settingsClicked), key: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Quit AeroSwitcher", #selector(quitClicked)))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    private func menuItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func aboutClicked() {
        logInfo("Settings menu: about")
        MenuBarController.showAbout()
    }

    @objc private func settingsClicked() {
        show()
    }

    @objc private func quitClicked() {
        logInfo("Settings menu: quit")
        NSApp.terminate(nil)
    }
}

// The tabs. Each tab has an id (its name in the code: saved as the last
// open tab, and what AEROSWITCHER_OPEN_SETTINGS takes), the name shown under
// its icon, and an SF Symbol. To change an icon, change the symbol name in
// init (names as in Apple's SF Symbols app).
//
// The Launcher Tiles tab only exists while the tiles are set by hand
// (tilesFromWorkspaces off, see the General tab). It's added and removed
// as that switch changes, see showLauncherTab.
@MainActor
final class SettingsTabController: NSTabViewController {
    private let model: SettingsModel
    private var tilesWatch: AnyCancellable?
    // False while the tabs are being set up, so picking the first tab then
    // doesn't overwrite the remembered one.
    private var ready = false
    private static let lastTabKey = "SettingsLastTab"
    private static let launcherTab = "Launcher tiles"

    init(model: SettingsModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
        // No crossfade between tabs, on purpose. With it, every tab shown
        // after the first got a blurred, toolbar-high strip over its top
        // (the first workspace card and the first keys were hidden under
        // it; seen in captures 2026-12-05 on macOS 26).
        transitionOptions = [.allowUserInteraction]
        addTabViewItem(item("General", "General", "gearshape", GeneralTab(model: model)))
        addTabViewItem(item("Workspaces", "Workspaces", "square.stack.3d.up", WorkspacesTab(model: model)))
        if !model.tilesFromWorkspaces { addTabViewItem(launcherItem()) }
        addTabViewItem(item("Keys", "Keys", "keyboard", KeysTab(model: model)))
        addTabViewItem(item("Icons", "Icons", "paintpalette", IconsTab(model: model)))
        // Opens on the tab used last time (Apple's advice for settings
        // windows), or the one a test copy asked for.
        select(testSettingsTab() ?? UserDefaults.standard.string(forKey: Self.lastTabKey) ?? "General")
        ready = true
        // compactMap: while config.json is broken (config is nil) the tab
        // stays as it was. receive(on:) runs the change after SwiftUI has
        // finished its own update.
        tilesWatch = model.$config
            .compactMap { $0 }
            .map { $0.tilesFromWorkspaces ?? true }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] fromWorkspaces in self?.showLauncherTab(!fromWorkspaces) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func item<Content: View>(_ id: String, _ title: String, _ symbol: String, _ content: Content) -> NSTabViewItem {
        let host = NSHostingController(rootView: SettingsPane(model: model) { content })
        host.title = title
        let item = NSTabViewItem(viewController: host)
        item.identifier = id
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        return item
    }

    private func launcherItem() -> NSTabViewItem {
        item(Self.launcherTab, "Launcher Tiles", "square.grid.2x2", LauncherTab(model: model))
    }

    private func index(of id: String) -> Int? {
        tabViewItems.firstIndex { ($0.identifier as? String) == id }
    }

    private func select(_ id: String) {
        if let index = index(of: id) { selectedTabViewItemIndex = index }
    }

    // Right after Workspaces, where it always was.
    private func showLauncherTab(_ show: Bool) {
        let current = index(of: Self.launcherTab)
        if show, current == nil {
            insertTabViewItem(launcherItem(), at: (index(of: "Workspaces") ?? 0) + 1)
        } else if !show, let current {
            if selectedTabViewItemIndex == current { select("Workspaces") }
            removeTabViewItem(tabViewItems[current])
        }
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard ready, let id = tabViewItem?.identifier as? String else { return }
        UserDefaults.standard.set(id, forKey: Self.lastTabKey)
    }
}

// What every tab shows: the notice bar on top while there is one (why a
// change wasn't saved, etc.), then the tab itself, or only the
// BrokenFileView while config.json can't be read. Every tab is the same
// size, so the window doesn't jump when switching tabs; the Workspaces
// cards were laid out for this size.
struct SettingsPane<Content: View>: View {
    static var size: NSSize { NSSize(width: 760, height: 560) }

    @ObservedObject var model: SettingsModel
    let content: () -> Content

    init(model: SettingsModel, @ViewBuilder content: @escaping () -> Content) {
        self.model = model
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            if let notice = model.notice {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(notice).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button("OK") { model.notice = nil }
                }
                .padding(10)
                .background(Color.yellow.opacity(0.15))
            }
            if let problem = model.fileProblem {
                BrokenFileView(problem: problem, retry: { model.refresh() })
            } else {
                content()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
    }
}

// Shown instead of the tabs while config.json can't be read. Nothing can be
// changed then, so a broken file is never overwritten: fix it first.
struct BrokenFileView: View {
    let problem: String
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("config.json has an error").font(.title2)
            Text("Fix it to make changes here. The last working settings are in use.")
                .foregroundStyle(.secondary)
            Text(problem)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("Open config.json") { NSWorkspace.shared.open(configFileURL()) }
                Button("Try Again", action: retry)
            }
            Spacer()
        }
        .padding(24)
    }
}

struct GeneralTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section("Switcher") {
                // On: each workspace's apps (Workspaces tab) are its grey
                // tiles. Off: a Launcher tiles tab appears to set them by hand.
                Toggle("Use workspace apps as tiles", isOn: Binding(
                    get: { model.tilesFromWorkspaces },
                    set: { model.setTopLevelBool("tilesFromWorkspaces", $0) }))
                    .help("Off: set the tiles yourself in the Launcher Tiles tab.")
                Toggle("Status text under tiles", isOn: Binding(
                    get: { model.config?.showTileStatusText ?? true },
                    set: { model.setTopLevelBool("showTileStatusText", $0) }))
            }
            // The window manager's own settings. Were under the cards in the
            // Workspaces tab until 2026-11-20; here they look like the rest.
            if model.windowManagerConfig != nil {
                Section("Windows") {
                    Toggle("New windows fill the screen", isOn: Binding(
                        get: { model.windowManagerConfig?.maximizeNewWindows ?? true },
                        set: { model.setMaximizeNewWindows($0) }))
                    LabeledContent("Resize key") {
                        WindowManagerKeyChip(model: model, target: .toggleMaximize)
                    }
                    .help("Flips a window between filling the screen and a smaller size.")
                }
            }
            Section("Menu Bar") {
                Toggle("Show workspaces in the menu", isOn: Binding(
                    get: { model.config?.showWorkspacesInMenu ?? true },
                    set: { model.setTopLevelBool("showWorkspacesInMenu", $0) }))
            }
            Section("AeroSwitcher") {
                Toggle("Open at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { _ in model.toggleLaunchAtLogin() }))
            }
            Section("Permissions") {
                Button("Check Permissions…") { SetupHelp.shared.show() }
            }
            Section("config.json") {
                Text(configFileURL().path).font(.callout).textSelection(.enabled)
                Toggle("Reload when saved", isOn: Binding(
                    get: { model.config?.autoReloadConfig ?? true },
                    set: { model.setTopLevelBool("autoReloadConfig", $0) }))
                HStack {
                    Button("Open") { NSWorkspace.shared.open(configFileURL()) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([configFileURL()]) }
                    // Same as the menu's Reload config.
                    Button("Reload") { settings.reloadAndReport() }
                }
            }
            Section("Log") {
                Text(logFileURL().path).font(.callout).textSelection(.enabled)
                Button("Show Log") {
                    // Selects the file in Finder, or opens the folder if nothing was written yet.
                    if FileManager.default.fileExists(atPath: logFileURL().path) {
                        NSWorkspace.shared.activateFileViewerSelecting([logFileURL()])
                    } else {
                        NSWorkspace.shared.open(logDirectoryURL())
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Shared pieces of the Workspaces, Launcher tiles and Icons tabs
//
// All three tabs show one card per workspace with its apps as small chips
// (icon, name, ✕), so they look and work the same. Change the card or
// chip look here and all three follow.

// The card behind one workspace. `targeted` lights the edge while
// something is dragged over it.
struct WorkspaceCardStyle: ViewModifier {
    var targeted = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Color.primary.opacity(targeted ? 0.09 : 0.045)))
            .overlay(shape.strokeBorder(targeted ? Color.accentColor : Color.primary.opacity(0.07), lineWidth: targeted ? 1.5 : 1))
    }
}

// One app as a chip: its icon, its name, and a ✕ when it can be removed.
struct AppChip: View {
    let title: String
    let icon: NSImage
    var warning = false
    var accent = false   // a small dot after the name (the Icons tab: a custom icon is set)
    var onRemove: (() -> Void)? = nil

    // The ✕ is a small 9 pt mark, but its click area is the whole right
    // end of the chip, 20 x 22 (design audit 2026-12-02: the bare mark was
    // about 8 pt wide, far below the 20 pt Apple gives as the smallest
    // thing to click). That's why the ✕ sits outside the padded part.
    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 16, height: 16)
                Text(title)
                    .lineLimit(1)
                if warning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                }
                if accent {
                    Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, onRemove == nil ? 9 : 0)
            .padding(.vertical, 3)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Remove \(title)")
                .accessibilityLabel("Remove \(title)")
            }
        }
        .background(Capsule().fill(Color.primary.opacity(0.09)))
        .contentShape(Capsule())
    }
}

// "+ App" at the end of a card's chips.
struct AddAppButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("App", systemImage: "plus").font(.callout)
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 3)
        .help("Add an app")
    }
}

// MARK: Launcher tiles tab

// One card per workspace with its grey tiles as chips. Click a chip for
// its details, drag it onto another card to move it there.
struct LauncherTab: View {
    @ObservedObject var model: SettingsModel
    @State private var pickingFor: String?
    @State private var dropTarget: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if model.workspaceNames.isEmpty {
                    Text("No workspaces yet. Add them in the Workspaces tab.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.workspaceNames, id: \.self) { workspace in
                    card(workspace)
                }
            }
            .padding(20)
        }
        .sheet(isPresented: Binding(get: { pickingFor != nil }, set: { if !$0 { pickingFor = nil } })) {
            if let pickingFor {
                AppPickerView(model: model, workspace: pickingFor,
                              isPresented: Binding(get: { self.pickingFor != nil }, set: { if !$0 { self.pickingFor = nil } }))
            }
        }
    }

    private func card(_ workspace: String) -> some View {
        let tiles = model.tiles(in: workspace)
        let known = model.managedWorkspaces.isEmpty || model.managedWorkspaces.contains(workspace)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(workspace).font(.system(size: 13, weight: .semibold))
                if !known {
                    Text("Not a workspace").font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Remove") { model.removeWorkspace(workspace) }.controlSize(.small)
                }
            }
            FlowLayout(spacing: 6) {
                ForEach(Array(tiles.enumerated()), id: \.offset) { index, tile in
                    TileChip(model: model, workspace: workspace, index: index, tile: tile)
                        .draggable("tile:\(index):\(workspace)") {
                            AppChip(title: tile.name, icon: model.icon(forTile: tile))
                        }
                }
                AddAppButton { pickingFor = workspace }
            }
        }
        .modifier(WorkspaceCardStyle(targeted: dropTarget == workspace))
        .dropDestination(for: String.self) { items, _ in
            guard let item = items.first, item.hasPrefix("tile:") else { return false }
            let parts = item.dropFirst("tile:".count).split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let index = Int(parts[0]) else { return false }
            model.moveTile(at: index, from: parts[1], to: workspace)
            return true
        } isTargeted: { targeted in
            if targeted { dropTarget = workspace } else if dropTarget == workspace { dropTarget = nil }
        }
    }
}

// One grey tile as a chip. Click it to change its name, match text, how
// it opens, or its new-window style.
struct TileChip: View {
    @ObservedObject var model: SettingsModel
    let workspace: String
    let index: Int
    let tile: LauncherAppConfig
    @State private var showingDetails = false

    var body: some View {
        AppChip(title: tile.name, icon: model.icon(forTile: tile),
                warning: model.helperWarning(forOpen: tile.open) != nil,
                onRemove: { model.removeTile(at: index, from: workspace) })
            .onTapGesture { showingDetails = true }
            .help("Click for details, drag to move")
            .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
                TileDetailsView(model: model, workspace: workspace, index: index, tile: tile)
                    .padding(14)
                    .frame(width: 380)
            }
    }
}

struct TileDetailsView: View {
    @ObservedObject var model: SettingsModel
    let workspace: String
    let index: Int
    let tile: LauncherAppConfig

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CommitTextField(label: "Name", value: tile.name, required: true, onRefused: { model.notice = $0 }) {
                model.setTileField("name", to: $0, at: index, in: workspace)
            }
            CommitTextField(label: "Match", value: tile.match, required: true, onRefused: { model.notice = $0 }) {
                model.setTileField("match", to: $0, at: index, in: workspace)
            }
            CommitTextField(label: "Open", value: tile.open, required: true, onRefused: { model.notice = $0 }) {
                model.setTileField("open", to: $0, at: index, in: workspace)
            }
            if let warning = model.helperWarning(forOpen: tile.open) {
                // The Roblox Studio problem: see helperAppInside, Config.swift.
                VStack(alignment: .leading, spacing: 4) {
                    Label("This opens a helper app, not \((warning.outerApp as NSString).lastPathComponent).",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Use \(warning.outerApp) Instead") {
                        model.setTileField("open", to: warning.outerApp, at: index, in: workspace)
                    }
                    .controlSize(.small)
                }
            }
            Picker("New window", selection: Binding(
                get: { tile.newWindowStyle?.lowercased() ?? "" },
                set: { model.setTileField("newWindowStyle", to: $0.isEmpty ? nil : $0, at: index, in: workspace) })) {
                Text("Normal").tag("")
                Text("Finder (always new)").tag("finder")
                Text("Terminal (always new)").tag("terminal")
            }
        }
    }
}

// MARK: Icons tab

// The same workspace cards, each app with the icon it shows now (a dot
// after the name = a custom icon). Click an app to pick an image,
// right-click to go back to its own icon. "From Folder…" on a card sets
// that workspace's icons from a folder of images named after the apps;
// the one at the top does every app.
struct IconsTab: View {
    @ObservedObject var model: SettingsModel
    // The folder being imported and which apps it may change.
    @State private var importing: (folder: URL, rows: [SettingsModel.IconRow]?)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Spacer()
                    Button("All from Folder…") { chooseFolder(rows: nil) }
                }
                ForEach(model.workspaceNames, id: \.self) { workspace in
                    card(title: workspace, rows: model.iconRows(forWorkspace: workspace))
                }
                let others = model.otherIconRows()
                if !others.isEmpty {
                    card(title: "Other Apps", rows: others)
                }
            }
            .padding(20)
        }
        .task { await model.loadInstalledAppsForIcons() }
        .sheet(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } })) {
            if let importing {
                IconFolderImportView(model: model, folder: importing.folder, rows: importing.rows) { self.importing = nil }
            }
        }
    }

    private func card(title: String, rows: [SettingsModel.IconRow]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                if !rows.isEmpty {
                    Button("From Folder…") { chooseFolder(rows: rows) }
                        .buttonStyle(.borderless)
                        .font(.callout)
                }
            }
            if rows.isEmpty {
                Text("No apps").font(.callout).foregroundStyle(.tertiary)
            } else {
                FlowLayout(spacing: 6) {
                    ForEach(rows) { row in
                        let custom = row.customPath.flatMap { NSImage(contentsOfFile: ($0 as NSString).expandingTildeInPath) }
                        AppChip(title: row.label, icon: custom ?? row.appIcon, warning: row.customPath != nil && custom == nil,
                                accent: custom != nil)
                            .onTapGesture { chooseImage(for: row.key) }
                            .help(row.customPath.map { "Custom icon: \($0). Click to change." } ?? "Click to choose an icon")
                            .contextMenu {
                                Button("Choose Image…") { chooseImage(for: row.key) }
                                if row.customPath != nil {
                                    Button("Use Default Icon") { model.setIcon(path: nil, for: row.key) }
                                }
                            }
                    }
                }
            }
        }
        .modifier(WorkspaceCardStyle())
    }

    // Pick a folder, then a sheet shows which image goes to which app
    // before anything is saved. rows nil = every app.
    private func chooseFolder(rows: [SettingsModel.IconRow]?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Images named after apps, like calendar.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importing = (url, rows)
    }

    private func chooseImage(for key: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Use"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.setIcon(path: url.path, for: key)
    }
}

// A text field that saves when you press Return or click elsewhere, not
// on every letter (every save is a reload).
struct CommitTextField: View {
    let label: String
    let value: String
    var required = false
    // false = no label in front of the field (the label is then only the
    // grey placeholder text inside it), for rows that sit under a heading,
    // like the app rules in the Workspaces tab.
    var showsLabel = true
    // An extra check before saving: returns why the new text can't be used
    // (shown through onRefused, and the old text is put back), or nil if
    // it's fine. Used to refuse a workspace name that's already taken.
    var problem: ((String) -> String?)? = nil
    // Called with a message when an empty value was refused.
    var onRefused: ((String) -> Void)? = nil
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            if showsLabel {
                Text(label).frame(width: 50, alignment: .leading)
            }
            field
        }
    }

    private var field: some View {
        TextField(label, text: $text)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 360)
            .focused($focused)
            .onAppear { text = value }
            .onChange(of: value) { _, newValue in
                if !focused { text = newValue }
            }
            .onSubmit { save() }
            .onChange(of: focused) { _, isFocused in
                if !isFocused { save() }
            }
    }

    private func save() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty && required {
            text = value  // can't be empty, put the old value back
            NSSound.beep()
            onRefused?("\(label) can't be empty, so the old value was put back.")
            return
        }
        if trimmed != value, let why = problem?(trimmed) {
            text = value
            NSSound.beep()
            onRefused?(why)
            return
        }
        if trimmed != value { commit(trimmed) }
    }
}

// The "Add app..." list: running apps first, then everything installed.
struct AppPickerView: View {
    @ObservedObject var model: SettingsModel
    let workspace: String
    @Binding var isPresented: Bool
    @State private var apps: [InstalledApp]?
    @State private var runningPaths = Set<String>()
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add an app to \(workspace)").font(.headline)
            TextField("Search", text: $search)
            if let apps {
                let shown = apps.filter { search.isEmpty || $0.displayName.localizedCaseInsensitiveContains(search) }
                List(shown) { app in
                    let alreadyAdded = model.tiles(in: workspace).contains { $0.open.caseInsensitiveCompare(app.fileName) == .orderedSame }
                    Button {
                        add(app)
                    } label: {
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 20, height: 20)
                            Text(app.displayName)
                            if runningPaths.contains(app.path) {
                                Text("running").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if alreadyAdded {
                                Text("added").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(alreadyAdded)
                }
            } else {
                ProgressView("Looking for apps…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("Other…") { chooseOther() }
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 460, height: 480)
        .task {
            let running = Set(NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap { $0.bundleURL?.standardizedFileURL.path })
            let started = Date()
            let found = await Task.detached { scanInstalledApps() }.value
            logInfo("Settings: found \(found.count) apps in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
            runningPaths = running
            apps = found.filter { running.contains($0.path) } + found.filter { !running.contains($0.path) }
        }
    }

    private func add(_ app: InstalledApp) {
        model.addTile(suggestedLauncherEntry(for: app), to: workspace)
        isPresented = false
    }

    // For an app somewhere the list doesn't look.
    private func chooseOther() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        add(installedApp(at: url.standardizedFileURL.path))
    }
}

struct KeysTab: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                ForEach(keybindActions.map { $0.name }, id: \.self) { name in
                    HStack(spacing: 10) {
                        Text(keybindDescriptions[name]?.title ?? name)
                        Spacer()
                        KeyChip(model: model, slot: name, key: model.currentKey(for: name), clearable: false)
                        KeyChip(model: model, slot: "second.\(name)", key: model.currentSecondKey(for: name), clearable: true) {
                            model.clearSecondKey(name)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("While holding ⌘")
                    Spacer()
                    Button("Reset") { model.resetKeybinds() }
                        .buttonStyle(.borderless)
                        .font(.callout)
                }
            }
            if !model.keybindWarnings.isEmpty {
                Section("Problems") {
                    ForEach(model.keybindWarnings, id: \.self) { Text($0).foregroundStyle(.orange) }
                }
            }
            Section("Fixed") {
                fixedRow("Open switcher", ["⌘", "Tab"])
                fixedRow("Open switcher, backwards", ["⌘", "⇧", "Tab"])
                fixedRow("Overview", ["⌘", "`"])
            }
        }
        .formStyle(.grouped)
    }

    private func fixedRow(_ title: String, _ keys: [String]) -> some View {
        HStack {
            Text(title)
            Spacer()
            HStack(spacing: 4) {
                ForEach(keys, id: \.self) { Keycap(label: $0).opacity(0.7) }
            }
        }
    }
}

// One key drawn like a key on a keyboard.
struct Keycap: View {
    let label: String
    var highlighted = false

    var body: some View {
        Text(label)
            .font(.system(size: 12, weight: .medium))
            .frame(minWidth: 22)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(highlighted ? 0.14 : 0.07)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(highlighted ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: 1))
    }
}

// A key in the Keys tab: click it, then press the new key. A second key
// can be empty ("+") and has an ✕ to clear it.
struct KeyChip: View {
    @ObservedObject var model: SettingsModel
    let slot: String
    let key: String
    let clearable: Bool
    var onClear: () -> Void = {}

    var body: some View {
        let recording = model.recordingAction == slot
        HStack(spacing: 2) {
            Button {
                recording ? model.stopRecording() : model.startRecording(slot)
            } label: {
                Keycap(label: recording ? "Press a key" : (key.isEmpty ? "+" : keyDisplayName(key)), highlighted: recording)
                    .foregroundStyle(key.isEmpty && !recording ? .secondary : .primary)
            }
            .buttonStyle(.plain)
            .help(recording ? "Press a key, or click to stop" : "Click to change")
            if clearable {
                // 20 x 20 click area around the small mark (design audit
                // 2026-12-02, it used to be just the 9 pt mark itself).
                Button(action: onClear) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove the second key")
                .opacity(key.isEmpty ? 0 : 1)
                .disabled(key.isEmpty)
                .help("Remove")
            }
        }
        .frame(width: clearable ? 110 : 96, alignment: .trailing)
    }
}

// The "Use icons from a folder…" sheet. Lists every app an image was
// matched to, each with a tick (all ticked to start with), and the images
// that didn't match any app. Only "Use" saves anything, all in one change.
struct IconFolderImportView: View {
    @ObservedObject var model: SettingsModel
    let folder: URL
    // Only these apps (one workspace's), nil = every app.
    var rows: [SettingsModel.IconRow]? = nil
    let close: () -> Void
    @State private var matches: [SettingsModel.IconFolderMatch] = []
    @State private var unmatched: [String] = []
    @State private var chosen = Set<String>()
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Icons from \((folder.path as NSString).abbreviatingWithTildeInPath)").font(.headline)
            Text("Matched by file name.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                if loaded && matches.isEmpty {
                    Text("No images match your apps.").foregroundStyle(.secondary)
                }
                ForEach(matches) { match in
                    HStack {
                        Toggle("", isOn: Binding(
                            get: { chosen.contains(match.id) },
                            set: { if $0 { chosen.insert(match.id) } else { chosen.remove(match.id) } }))
                            .labelsHidden()
                        Image(nsImage: currentIcon(match.row)).resizable().frame(width: 24, height: 24)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Image(nsImage: NSImage(contentsOf: match.file) ?? match.row.appIcon).resizable().frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(match.row.label)
                            Text(match.file.lastPathComponent
                                 + (match.exact ? "" : ", close match")
                                 + (match.row.customPath != nil ? ", replaces the current custom icon" : ""))
                                .font(.caption)
                                .foregroundStyle(match.exact ? Color.secondary : Color.orange)
                        }
                    }
                }
                if !unmatched.isEmpty {
                    Section("Not matched") {
                        Text(unmatched.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Use \(chosen.count) icon\(chosen.count == 1 ? "" : "s")") {
                    model.setIcons(matches.filter { chosen.contains($0.id) }.map { (key: $0.row.key, path: $0.file.path) })
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 520, height: 480)
        .onAppear {
            let result = model.matchIcons(inFolder: folder, rows: rows)
            matches = result.matches
            unmatched = result.unmatched
            chosen = Set(result.matches.map { $0.id })
            loaded = true
        }
    }

    private func currentIcon(_ row: SettingsModel.IconRow) -> NSImage {
        row.customPath.flatMap { NSImage(contentsOfFile: ($0 as NSString).expandingTildeInPath) } ?? row.appIcon
    }
}

// The Workspaces tab: AeroSwitcher's own window manager settings, the
// "windowManager" section of config.json. Every button and field here saves
// at once through the model's changeWindowManager (text fields when you
// press Return or click elsewhere), like the other tabs. The wording of
// everything you see is in this struct; the rules about what may be saved
// are in the model (MARK: Workspaces).
//
// Layout (redone 2026-11-17 after the owner's "make it nice and simple"):
// ONE card per workspace, so everything fits without scrolling:
//
//   [Core      ]  [⌥ Q ✕]   (icon) WhatsApp ✕  (icon) Spotify ✕  [+ App]   ↑ ↓ 🗑
//
//   - the name field (no "Name" label, the card says what it is)
//   - the key chip: click it and press a letter to change the key, ✕ to
//     remove the key (this replaced the "Record" and "None" buttons)
//   - the apps whose new windows open in this workspace, each with its icon
//     and ✕; right-click one to move it to another workspace or edit its
//     match text; "+ App" picks an app
//   - arrows to change the order, the bin removes the workspace
// The apps are the "rules" of config.json, grouped by workspace. That only
// works because a rule's order no longer matters (the longest match wins,
// see WindowManagerSettings in Config.swift).
//
// To change the sizes: the name field width is in `card` (.frame(width:)),
// the chip look in AppRuleChip and WindowManagerKeyChip below.
struct WorkspacesTab: View {
    @ObservedObject var model: SettingsModel
    // The card something is being dragged over, lit up.
    @State private var dropTarget: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if model.windowManagerConfig == nil {
                    emptyState
                } else {
                    let workspaces = model.windowManagerWorkspaces
                    ForEach(Array(workspaces.enumerated()), id: \.offset) { index, workspace in
                        card(index: index, workspace: workspace, count: workspaces.count)
                    }
                    addRow
                    if !model.tilesFromWorkspaces { leftoverNotes }
                    problems
                }
            }
            // Less space above and below than at the sides: with 20 all
            // round, six workspaces were a few points too tall for the
            // window and the tab scrolled by that much.
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        // Only scrolls when the cards really don't fit (a seventh workspace).
        .scrollBounceBehavior(.basedOnSize)
        .task { await model.loadInstalledAppsForIcons() }
    }

    // MARK: One workspace

    private func card(index: Int, workspace: WindowManagerConfig.Workspace, count: Int) -> some View {
        // This workspace's apps, with their place in the full rules list
        // (the model changes rules by that number).
        let rules = model.windowManagerRules.enumerated().filter { $0.element.workspace == workspace.name }
        let otherNames = model.windowManagerWorkspaceNames.filter { $0 != workspace.name }
        return HStack(alignment: .top, spacing: 10) {
            // Drag this handle onto another card to change the order.
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .frame(width: 14, height: 22)
                .contentShape(Rectangle())
                .help("Drag to reorder")
                .draggable("workspace:\(index)") {
                    Text(workspace.name).padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                }
            CommitTextField(label: "Workspace name", value: workspace.name, required: true, showsLabel: false,
                            problem: { model.renameProblem($0, at: index) },
                            onRefused: { model.notice = $0 }) {
                model.renameWindowManagerWorkspace(at: index, to: $0)
            }
            .frame(width: 120)
            WindowManagerKeyChip(model: model, target: .workspace(workspace.name))
                .frame(width: 78, alignment: .leading)
            FlowLayout(spacing: 6) {
                ForEach(rules, id: \.offset) { ruleIndex, rule in
                    let look = model.ruleLook(rule.app)
                    AppRuleChip(title: look.title, icon: look.icon, matchText: rule.app, otherWorkspaces: otherNames,
                                onRemove: { model.removeWindowManagerRule(at: ruleIndex) },
                                onMove: { model.setRuleField("workspace", to: $0, at: ruleIndex) },
                                onEdit: { editMatchText(rule.app, at: ruleIndex) })
                        // Drag an app onto another card to move it there.
                        .draggable("rule:\(ruleIndex)") { AppChip(title: look.title, icon: look.icon) }
                }
                addAppMenu(workspace: workspace.name, hasFinder: rules.contains { isStaysWhereOpenedRule($0.element.app) })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            iconButton("trash", help: "Remove this workspace", label: "Remove \(workspace.name)", disabled: false) {
                model.removeWindowManagerWorkspace(at: index)
            }
            .padding(.top, 3)
        }
        .modifier(WorkspaceCardStyle(targeted: dropTarget == workspace.name))
        // What can be dropped on a card: an app (moves it to this
        // workspace) or another card's handle (takes this card's place).
        .dropDestination(for: String.self) { items, _ in
            guard let item = items.first else { return false }
            if item.hasPrefix("rule:"), let ruleIndex = Int(item.dropFirst("rule:".count)) {
                model.setRuleField("workspace", to: workspace.name, at: ruleIndex)
                return true
            }
            if item.hasPrefix("workspace:"), let from = Int(item.dropFirst("workspace:".count)) {
                model.moveWindowManagerWorkspace(from: from, to: index)
                return true
            }
            return false
        } isTargeted: { targeted in
            if targeted { dropTarget = workspace.name } else if dropTarget == workspace.name { dropTarget = nil }
        }
    }

    private func iconButton(_ symbol: String, help: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(label)
    }

    // MARK: Below the cards

    // Under the last card: an empty, dashed card that adds a workspace
    // (same size and corners as the cards, so it reads as "one more"). The
    // switches that used to sit here are in the General tab now.
    private var addRow: some View {
        HStack(spacing: 10) {
            Button {
                model.addWindowManagerWorkspace()
            } label: {
                Label("Add Workspace", systemImage: "plus")
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        }
    }

    // Renamed or removed workspaces whose launcher tiles are still in
    // config.json under the old name (and no workspace has that name
    // again), see noteLeftoverTiles in the model.
    private var leftoverNotes: some View {
        let leftovers = model.namesWithLeftoverTiles.filter {
            !model.tiles(in: $0).isEmpty && !model.windowManagerWorkspaceNames.contains($0)
        }
        return ForEach(leftovers, id: \.self) { name in
            Text("\(name) still has launcher tiles.")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    // Problems from hand edits of config.json (the tab itself never saves
    // anything that would cause one).
    private var problems: some View {
        ForEach(model.windowManagerWarnings, id: \.self) {
            Text($0).font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // config.json has no "windowManager" section at all yet.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No workspaces yet").font(.headline)
            Button("Add Workspace") { model.addWindowManagerWorkspace() }
        }
    }

    // MARK: Asking for an app or a text

    // "+ App": pick an app. Its rule text is the app's name without ".app"
    // ("Google Chrome"), which is part of its place on disk on every Mac.
    // "+ App" in a workspace card: a small menu, because Finder lives in a
    // hidden system folder the app picker doesn't show. Finder can be in
    // several workspaces (isStaysWhereOpenedRule in Config.swift), so it's
    // only left out where it already is.
    private func addAppMenu(workspace: String, hasFinder: Bool) -> some View {
        Menu {
            Button("Choose App…") { chooseApp(for: workspace) }
            if !hasFinder {
                Button("Finder") { model.addWindowManagerRule(app: "Finder", workspace: workspace) }
            }
        } label: {
            Label("App", systemImage: "plus").font(.callout)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.vertical, 3)
        .help("Add an app")
    }

    private func chooseApp(for workspace: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        panel.message = "Pick an app. Its new windows will open in \(workspace)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.addWindowManagerRule(app: url.deletingPathExtension().lastPathComponent, workspace: workspace)
    }

    // Right-click > Edit Match Text...: for a rule that should catch more
    // than one app ("Affinity" catches every Affinity app).
    private func editMatchText(_ current: String, at index: Int) {
        let alert = NSAlert()
        alert.messageText = "Match text"
        alert.informativeText = "Apps whose path contains this text open here."
        let field = NSTextField(string: current)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text != current else { return }
        model.setRuleField("app", to: text, at: index)
    }
}

// One app of a workspace: its icon, its name and a ✕. Right-click for Move
// to (another workspace) and Edit Match Text.
struct AppRuleChip: View {
    let title: String
    let icon: NSImage
    let matchText: String
    let otherWorkspaces: [String]
    let onRemove: () -> Void
    let onMove: (String) -> Void
    let onEdit: () -> Void

    var body: some View {
        AppChip(title: title, icon: icon, onRemove: onRemove)
            .help("Drag to another workspace, or right-click")
            .contextMenu {
                Menu("Move to") {
                    ForEach(otherWorkspaces, id: \.self) { name in
                        Button(name) { onMove(name) }
                    }
                }
                .disabled(otherWorkspaces.isEmpty)
                Button("Edit Match Text…", action: onEdit)
                Divider()
                Button("Remove", action: onRemove)
            }
    }
}

// The key of one workspace or of the maximize toggle, as one small chip:
// "⌥ Q ✕". Click the letter, then press a letter or digit to change it
// (Escape stops); the ✕ removes the key. "Add key" when there is none.
struct WindowManagerKeyChip: View {
    @ObservedObject var model: SettingsModel
    let target: WindowManagerKeyTarget

    var body: some View {
        let key = model.windowManagerKey(for: target)
        let recording = model.recordingWindowManagerKey == target
        let showsRemove = key != nil && !recording
        // The padding is inside each button, so the whole chip can be
        // clicked: the left part changes the key, the right end (20 x 22,
        // design audit 2026-12-02; it used to be just the 9 pt ✕ itself)
        // removes it.
        HStack(spacing: 0) {
            Button {
                if recording { model.stopRecording() } else { model.startRecordingWindowManagerKey(target) }
            } label: {
                Text(recording ? "Press a key" : key.map { "⌥ \(keyDisplayName($0))" } ?? "Add key")
                    .font(key == nil || recording ? .callout : .body.monospaced())
                    .foregroundStyle(recording ? Color.accentColor : (key == nil ? .secondary : .primary))
                    .padding(.leading, 7)
                    .padding(.trailing, showsRemove ? 0 : 7)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(recording ? "Press a letter or digit, Escape to stop" : "Click, then press a letter or digit. ⌥ is the Option key.")
            if showsRemove {
                Button {
                    model.clearWindowManagerKey(for: target)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Remove key")
                .accessibilityLabel("Remove the key of \(target.title)")
            }
        }
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(recording ? 0.15 : 0.09)))
    }
}

// Lays its pieces out left to right and starts a new line when the next one
// doesn't fit, like words in a paragraph. Used for a workspace's app chips.
// (SwiftUI has no built-in one; this is the standard small Layout.)
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// TEST ONLY: a test copy (AEROSWITCHER_CONFIG_DIR set) started with
// AEROSWITCHER_OPEN_SETTINGS=<tab name> ("Workspaces", "Keys", ...) opens
// Settings on that tab at launch (main.swift), so a picture of it can be
// taken without clicking through the menu. nil for every normal run.
func testSettingsTab() -> String? {
    let environment = ProcessInfo.processInfo.environment
    guard environment["AEROSWITCHER_CONFIG_DIR"] != nil,
          let tab = environment["AEROSWITCHER_OPEN_SETTINGS"], !tab.isEmpty else { return nil }
    return tab
}

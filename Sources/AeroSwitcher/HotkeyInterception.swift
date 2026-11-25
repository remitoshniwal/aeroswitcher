import Cocoa

// MARK: - Cmd+Tab interception

// @MainActor because everything it eventually touches on the controller
// (SwitcherWindowController) is itself MainActor-isolated, and because the
// tap's run loop source below is added to whichever run loop is "current"
// at the moment start() runs — since start() is only ever called from a
// MainActor Task at launch, that's the main thread's run loop, so the
// callback genuinely does fire on the main thread every time.
@MainActor
class HotkeyManager {
    var eventTap: CFMachPort?
    let controller: SwitcherWindowController
    // Read fresh on every key press rather than kept from launch, so a
    // changed keybind in config.json works the moment it's reloaded (see
    // SettingsStore in Config.swift). Cheap: it's already worked out.
    var keybinds: ResolvedKeybinds { settings.current.keybinds }
    // Whether Cmd was down at the last modifier change, so the moment Cmd
    // goes DOWN can be told apart from other modifier changes (Shift added
    // while Cmd is held, for example). See the flagsChanged block below.
    private var cmdWasDown = false

    init(controller: SwitcherWindowController) {
        self.controller = controller
    }

    // True once the tap exists. The setup help window reads this.
    var isRunning: Bool { eventTap != nil }

    // `retry` is the setup help window trying again after the user granted
    // Input Monitoring. It does nothing when the tap already exists (a
    // second tap would handle every key twice), and stays quiet when it
    // fails again, since it can be called every couple of seconds.
    func start(retry: Bool = false) {
        guard eventTap == nil else { return }
        // TEST ONLY: a test copy (AEROSWITCHER_CONFIG_DIR set) started with
        // AEROSWITCHER_NO_HOTKEYS=1 never makes the hook, so it can't catch
        // the owner's real Cmd+Tab or Option keys while it runs (it happened
        // once, see CLAUDE.md). The window manager test drives it through
        // AEROSWITCHER_WM_COMMAND_FILE instead (WorkspaceManager.swift).
        let environment = ProcessInfo.processInfo.environment
        if environment["AEROSWITCHER_CONFIG_DIR"] != nil, environment["AEROSWITCHER_NO_HOTKEYS"] == "1" {
            if !retry { logInfo("TEST: AEROSWITCHER_NO_HOTKEYS is set, Cmd+Tab and the Option keys are NOT handled by this copy") }
            return
        }
        // keyUp is only needed for one thing: knowing when S/W is let go
        // after holding it to glide through the overview (see the keyUp
        // block in handle()). Every other key release passes straight
        // through untouched.
        let eventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passRetained(event) }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
            // The C callback itself isn't statically known to Swift as
            // running on the main thread, but it always is here (see the
            // note above) — assumeIsolated lets us call straight into the
            // @MainActor handle() synchronously instead of scheduling it
            // for "sometime later" with Task{}, which is what let session
            // state and the actual keypress drift out of sync before.
            return MainActor.assumeIsolated {
                manager.handle(type: type, event: event)
            }
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(eventMask),
            callback: callback,
            userInfo: selfPtr
        ) else {
            if !retry {
                logError("Could not create the event tap. Check System Settings > Privacy & Security > Input Monitoring, AeroSwitcher needs to be allowed there.")
                logPermissionState(tapCreated: false)
            }
            return
        }

        self.eventTap = tap
        if !retry { logPermissionState(tapCreated: true) }
        let runLoopSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        logInfo("Cmd+Tab is now handled by AeroSwitcher. Press Ctrl+C here to stop and restore normal Cmd+Tab.")
    }

    // What macOS says about the permissions next to whether the tap could be
    // made. Printed at launch so it's possible to see, from a copy where a
    // permission really is missing, which of them the tap actually depends
    // on. All three are look-only calls: none of them can pop a dialog
    // (AXIsProcessTrusted without the "prompt" option never does).
    private func logPermissionState(tapCreated: Bool) {
        logInfo("Setup check at launch: Input Monitoring preflight=\(CGPreflightListenEventAccess()), Accessibility trusted=\(AXIsProcessTrusted()), event tap created=\(tapCreated)")
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // macOS will automatically switch the tap off if it ever decides
        // our callback was too slow to respond — even one slow moment while
        // your Mac is busy with something else is enough. Without this,
        // that's permanent: nothing crashes, there's no error, Cmd+Tab and
        // Escape just silently stop doing anything until the app is
        // relaunched. This turns it back on the instant that happens, so a
        // one-off hiccup never turns into "it stopped working."
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passRetained(event)
        }

        // Option keys belong to the window manager: Option+workspace key
        // switches, Option+Shift+key moves a window, Option+toggle key
        // resizes (handleWindowManagerKey, below). Any other key with
        // Option held is handed straight back untouched, before any other
        // logic below even looks at it, so Option shortcuts in other apps
        // and typing special characters keep working.
        //
        // Only for key presses and releases, not for modifier changes:
        // letting go of Cmd while Option is still held must still close the
        // Cmd+Tab panel (the flagsChanged block at the bottom).
        if type != .flagsChanged && event.flags.contains(.maskAlternate) {
            if type == .keyDown, handleWindowManagerKey(event) {
                return nil
            }
            return Unmanaged.passRetained(event)
        }

        if type == .keyDown {
            // A second key (the arrows by default) counts as its action's
            // main key from here on, see ResolvedKeybinds.primary.
            let keyCode = keybinds.primary(event.getIntegerValueField(.keyboardEventKeycode))

            if keyCode == 48 && event.flags.contains(.maskCommand) { // Tab key while Cmd held
                let reverse = event.flags.contains(.maskShift)
                controller.handleTabPress(reverse: reverse)
                return nil // swallow so the system switcher never sees it
            }

            // ` (backtick, keycode 50) while Cmd held, with no Shift —
            // opens the all-workspaces overview. Fixed, like Tab, not
            // configurable: it's how you OPEN a panel, not a navigation
            // action inside one already open, same category as Cmd+Tab.
            if keyCode == 50 && event.flags.contains(.maskCommand) && !event.flags.contains(.maskShift) {
                controller.handleOverviewKey()
                return nil
            }

            // Every other switcher key only matters while the panel is
            // actually open — this used to go through a local NSEvent
            // monitor on the panel's own window, which needed that window
            // to be the genuine OS-level key window to ever fire. For a
            // background/accessory app that turned out to be unreliable:
            // the app could report itself as active and key internally
            // while the WindowServer silently didn't agree, so the local
            // monitor just never ran, even though Tab and Cmd-release
            // (handled here, in the tap, all along) kept working fine.
            // Handling these here too sidesteps that entirely.
            //
            // Requiring Cmd to still be held matters a lot here: without
            // it, this would swallow Q/W/E/A/S/D/F/Escape/Page-Up/Down
            // globally, for every app on the Mac, any time the panel
            // happened to still be open — including AeroSpace's own
            // Alt+Q/W/E/A/S/D workspace switching, which uses the exact
            // same letters with a different modifier. Checking for Cmd
            // means this can only ever fire during a real Cmd+Tab session.
            if controller.isOpen && event.flags.contains(.maskCommand) {
                // The overview is read-only, so only paging, scrolling,
                // confirm and cancel mean anything there. There's no greyed
                // row here, so enterGreyedRow/exitGreyedRow (S/W) are reused
                // to scroll the rare page that's taller than the panel (they
                // do nothing on a normal page, see overviewScrollPressed).
                // Page Up/Down (Q/E) aren't used either: paging reuses
                // cycleNext/cyclePrevious (A/D) instead, the same physical
                // keys Tab/Shift+Tab already page with (see
                // handleTabPress), so there's exactly one pair of keys for
                // "move through this panel" instead of two unrelated ones.
                if controller.showingAllWorkspaces {
                    switch keyCode {
                    case keybinds.cyclePrevious: controller.overviewPageUp(); return nil
                    case keybinds.cycleNext: controller.overviewPageDown(); return nil
                    // macOS key repeats (the extra keyDowns sent while a
                    // key is held) are swallowed but ignored: holding is
                    // handled by the glide engine itself, from the first
                    // press until the keyUp, which is much smoother than
                    // reacting to repeats that start after a delay and
                    // then arrive in jerky steps.
                    case keybinds.enterGreyedRow:
                        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { controller.overviewScrollPressed(direction: 1) }
                        return nil
                    case keybinds.exitGreyedRow:
                        if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { controller.overviewScrollPressed(direction: -1) }
                        return nil
                    case keybinds.confirm: controller.confirmSelection(); return nil
                    case keybinds.cancel: controller.cancelSession(); return nil
                    default: break
                    }
                } else {
                    switch keyCode {
                    case keybinds.cycleNext: controller.cycleForward(); return nil
                    case keybinds.cyclePrevious: controller.cycleBackward(); return nil
                    case keybinds.enterGreyedRow: controller.enterGreyedRow(); return nil
                    case keybinds.exitGreyedRow: controller.exitGreyedRow(); return nil
                    case keybinds.pageUp: controller.jumpPage(by: -1); return nil
                    case keybinds.pageDown: controller.jumpPage(by: 1); return nil
                    case keybinds.confirm: controller.confirmSelection(); return nil
                    case keybinds.cancel: controller.cancelSession(); return nil
                    default: break
                    }
                }
            }
        }

        // Letting go of S/W while the overview is open ends a hold-to-glide
        // (see overviewScrollReleased). Swallowed so the app underneath
        // never sees a stray key release it never saw pressed. Any other
        // key release, or any release while the overview isn't open, is
        // passed through untouched below.
        if type == .keyUp && controller.isOpen && controller.showingAllWorkspaces {
            let keyCode = keybinds.primary(event.getIntegerValueField(.keyboardEventKeycode))
            if keyCode == keybinds.enterGreyedRow || keyCode == keybinds.exitGreyedRow {
                controller.overviewScrollReleased()
                return nil
            }
        }

        if type == .flagsChanged {
            let cmdDown = event.flags.contains(.maskCommand)
            // Cmd just went down: Cmd+Tab may be coming, so start fetching
            // macOS's window list now (prefetchLists, WindowController.swift).
            // Only starts background work and returns at once, this tap
            // must never wait.
            if cmdDown && !cmdWasDown {
                controller.prefetchLists()
            }
            cmdWasDown = cmdDown
            if !cmdDown {
                controller.endSession()
            }
        }

        return Unmanaged.passRetained(event)
    }

    // The window manager's keys (only when AeroSwitcher is its own window
    // manager), set in config.json's "windowManager" section or Settings >
    // Workspaces:
    //   Option + a workspace's key           show that workspace
    //   Option + Shift + a workspace's key   send the focused window there
    //   Option + the toggle key              maximized <-> centered 70%
    // true = it was one of them, swallow it so the app in front never sees
    // it. Cmd or Ctrl held too means it's some other shortcut, left alone.
    // A key held down repeats; only the first press counts, so holding
    // Option+Q doesn't switch over and over.
    private func handleWindowManagerKey(_ event: CGEvent) -> Bool {
        if event.flags.contains(.maskCommand) || event.flags.contains(.maskControl) { return false }
        // Paused (AeroSpace running, no workspaces...): the keys go through
        // untouched, so whoever else wants them still gets them.
        guard WorkspaceManager.shared.isManaging else { return false }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let rules = windowManagerSettings
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let manager = WorkspaceManager.shared
        if let name = rules.workspace(forKeyCode: keyCode) {
            if !isRepeat {
                if event.flags.contains(.maskShift) {
                    manager.moveFocusedWindow(to: name)
                } else {
                    manager.switchTo(name)
                }
            }
            return true
        }
        if keyCode == rules.toggleMaximizeKeyCode, !event.flags.contains(.maskShift) {
            if !isRepeat { manager.toggleMaximize() }
            return true
        }
        return false
    }
}

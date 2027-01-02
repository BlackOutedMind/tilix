/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.shortcuts;

struct Shortcut {
    string action;
    /// Settings key that holds the accelerator
    string key;
    string title;
}

struct ShortcutGroup {
    string title;
    const(Shortcut)[] shortcuts;
}

/// All actions that can have a shortcut
immutable ShortcutGroup[] shortcutGroups = [
    ShortcutGroup("Application", [
        Shortcut("win.new-window", "app-new-window", "Open a new window"),
        Shortcut("win.new-session", "app-new-session", "Open a new session"),
        Shortcut("app.preferences", "app-preferences", "Open preferences")
    ]),
    ShortcutGroup("Window", [
        Shortcut("win.fullscreen", "win-fullscreen", "Toggle fullscreen mode"),
        sameName("win-view-sidebar", "View session sidebar"),
        sameName("win-switch-to-next-session", "Switch to next session"),
        sameName("win-switch-to-previous-session", "Switch to previous session"),
        sameName("win-reorder-next-session", "Reorder to next session"),
        sameName("win-reorder-previous-session", "Reorder to previous session")
    ] ~ numbered("win-switch-to-session-", "Switch to session ")),
    ShortcutGroup("Session", [
        sameName("session-close", "Close the current session"),
        sameName("session-save", "Save the current session"),
        sameName("session-save-as", "Save the current session with new filename"),
        sameName("session-open", "Open a saved session"),
        sameName("session-name", "Edit the session name"),
        sameName("session-synchronize-input", "Synchronize the input"),
        sameName("session-add-right", "Add terminal right"),
        sameName("session-add-down", "Add terminal down"),
        sameName("session-add-auto", "Add terminal automatically"),
        sameName("session-resize-terminal-up", "Resize the terminal up"),
        sameName("session-resize-terminal-down", "Resize the terminal down"),
        sameName("session-resize-terminal-left", "Resize the terminal left"),
        sameName("session-resize-terminal-right", "Resize the terminal right"),
        sameName("session-switch-to-next-terminal", "Switch to next terminal"),
        sameName("session-switch-to-previous-terminal", "Switch to previous terminal"),
        sameName("session-switch-to-terminal-up", "Switch to the terminal up"),
        sameName("session-switch-to-terminal-down", "Switch to the terminal down"),
        sameName("session-switch-to-terminal-left", "Switch to the terminal left"),
        sameName("session-switch-to-terminal-right", "Switch to the terminal right")
    ] ~ numbered("session-switch-to-terminal-", "Switch to terminal ")),
    ShortcutGroup("Terminal", [
        Shortcut("win.copy", "terminal-copy", "Copy"),
        Shortcut("win.copy-as-html", "terminal-copy-as-html", "Copy as HTML"),
        Shortcut("win.paste", "terminal-paste", "Paste"),
        Shortcut("win.paste-primary", "terminal-paste-primary", "Paste selection"),
        Shortcut("win.select-all", "terminal-select-all", "Select all"),
        Shortcut("win.zoom-in", "terminal-zoom-in", "Zoom in"),
        Shortcut("win.zoom-out", "terminal-zoom-out", "Zoom out"),
        Shortcut("win.zoom-normal", "terminal-zoom-normal", "Zoom normal size"),
        sameName("terminal-close", "Close terminal"),
        sameName("terminal-maximize", "Maximize terminal"),
        sameName("terminal-profile-preference", "Current profile preferences"),
        Shortcut("win.reset", "terminal-reset", "Reset the terminal"),
        Shortcut("win.reset-and-clear", "terminal-reset-and-clear", "Reset and clear the terminal"),
        sameName("terminal-read-only", "Toggle read only"),
        sameName("terminal-title-style", "Cycle title style"),
        sameName("terminal-sync-input-override", "Override input synchronization")
    ])
];

/// For window actions that are named like their key
private immutable(Shortcut) sameName(string key, string title) pure {
    return immutable Shortcut("win." ~ key, key, title);
}

private immutable(Shortcut)[] numbered(string prefix, string title) pure {
    immutable(Shortcut)[] result;
    // In the order of the keyboard, 0 stands for 10
    foreach (digit; "1234567890") result ~= sameName(prefix ~ digit, title ~ (digit == '0' ? "10" : [digit]));
    return result;
}

bool isShortcutEnabled(string accelerator) {
    return accelerator.length > 0 && accelerator != "disabled";
}

/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.application;

import std.path : absolutePath, buildNormalizedPath;

import gid.gdk.display : Display;
import gid.gio.application_command_line : ApplicationCommandLine;
import gid.gio.settings : Settings;
import gid.gio.types : ApplicationFlags;
import gid.glib.types : OptionArg, OptionFlags;
import gid.glib.variant_dict : VariantDict;
import gid.gtk.application : Application;
import gid.gtk.css_provider : CssProvider;
import gid.gtk.settings : GtkSettings = Settings;
import gid.gtk.style_context : StyleContext;
import gid.gtk.types : STYLE_PROVIDER_PRIORITY_APPLICATION;

import gx.tilix.appwindow;
import gx.tilix.preferences;

// Differs from the GTK 3 version so that both can run at the same time
enum APPLICATION_ID = "com.gexperts.Tilix.Gtk4";

private enum CMD_WORKING_DIRECTORY = "working-directory";
private enum CMD_COMMAND = "command";
private enum CMD_SESSION = "session";
private enum CMD_QUAKE = "quake";

private struct Shortcut {
    string action;
    string key;
}

// Actions and the settings key that holds their shortcut
private immutable Shortcut[] shortcuts = [
    Shortcut("win.new-window", "app-new-window"),
    Shortcut("win.fullscreen", "win-fullscreen"),
    Shortcut("win.copy", "terminal-copy"),
    Shortcut("win.copy-as-html", "terminal-copy-as-html"),
    Shortcut("win.paste", "terminal-paste"),
    Shortcut("win.paste-primary", "terminal-paste-primary"),
    Shortcut("win.select-all", "terminal-select-all"),
    Shortcut("win.reset", "terminal-reset"),
    Shortcut("win.reset-and-clear", "terminal-reset-and-clear"),
    Shortcut("win.zoom-in", "terminal-zoom-in"),
    Shortcut("win.zoom-out", "terminal-zoom-out"),
    Shortcut("win.zoom-normal", "terminal-zoom-normal"),
    Shortcut("win.new-session", "app-new-session"),
] ~ sameNameShortcuts(["terminal-close", "terminal-maximize", "terminal-read-only",
    "terminal-sync-input-override", "terminal-title-style", "session-add-right", "session-add-down", "session-add-auto",
    "session-close", "session-name", "session-open", "session-save", "session-save-as", "session-synchronize-input",
    "session-switch-to-next-terminal", "session-switch-to-previous-terminal",
    "session-switch-to-terminal-up", "session-switch-to-terminal-down",
    "session-switch-to-terminal-left", "session-switch-to-terminal-right",
    "session-resize-terminal-up", "session-resize-terminal-down",
    "session-resize-terminal-left", "session-resize-terminal-right",
    "win-view-sidebar", "win-switch-to-next-session", "win-switch-to-previous-session",
    "win-reorder-next-session", "win-reorder-previous-session"])
    ~ numberedShortcuts("session-switch-to-terminal-") ~ numberedShortcuts("win-switch-to-session-");

/// For window actions that are named like their key
private Shortcut[] sameNameShortcuts(const string[] keys) pure {
    Shortcut[] result;
    foreach (key; keys) result ~= Shortcut("win." ~ key, key);
    return result;
}

private Shortcut[] numberedShortcuts(string prefix) pure {
    string[] keys;
    foreach (digit; "0123456789") keys ~= prefix ~ digit;
    return sameNameShortcuts(keys);
}

class Tilix : Application {

private:
    Settings gsSettings;
    Settings gsShortcuts;
    Settings gsDesktop;

    void onStartup() {
        gsSettings = new Settings(SETTINGS_ID);
        gsSettings.connectChanged("theme-variant", delegate(string key) { updateThemeVariant(); });
        gsDesktop = getDesktopSettings("color-scheme");
        if (gsDesktop !is null) {
            gsDesktop.connectChanged("color-scheme", delegate(string key) { updateThemeVariant(); });
        }
        updateThemeVariant();

        CssProvider css = new CssProvider();
        css.loadFromResource("/com/gexperts/Tilix/Gtk4/tilix.css");
        StyleContext.addProviderForDisplay(Display.getDefault(), css, STYLE_PROVIDER_PRIORITY_APPLICATION);

        gsShortcuts = new Settings(SETTINGS_KEY_BINDINGS_ID);
        gsShortcuts.connectChanged(null, delegate(string key) {
            foreach (shortcut; shortcuts) {
                if (shortcut.key == key) updateShortcut(shortcut);
            }
        });
        foreach (shortcut; shortcuts) updateShortcut(shortcut);
    }

    void updateShortcut(Shortcut shortcut) {
        string accelerator = gsShortcuts.getString(shortcut.key);
        bool disabled = accelerator.length == 0 || accelerator == "disabled";
        setAccelsForAction(shortcut.action, disabled ? [] : [accelerator]);
    }

    void updateThemeVariant() {
        int variant = gsSettings.getEnum("theme-variant");
        bool dark = variant == ThemeVariant.DARK;
        if (variant == ThemeVariant.SYSTEM) {
            dark = gsDesktop !is null && gsDesktop.getString("color-scheme") == "prefer-dark";
        }
        GtkSettings.getDefault().gtkApplicationPreferDarkTheme = dark;
    }

    AppWindow getQuakeWindow() {
        foreach (window; getWindows()) {
            AppWindow appWindow = cast(AppWindow) window;
            if (appWindow !is null && appWindow.isQuake) return appWindow;
        }
        return null;
    }

    int onCommandLine(ApplicationCommandLine commandLine) {
        VariantDict options = commandLine.getOptionsDict();
        bool quake = options.contains(CMD_QUAKE);
        AppWindow quakeWindow = quake ? getQuakeWindow() : null;
        if (quakeWindow !is null) {
            quakeWindow.toggleQuake();
            commandLine.done();
            return 0;
        }
        string cwd = commandLine.getCwd();
        if (options.contains(CMD_WORKING_DIRECTORY)) {
            // Relative to where the command was run, which can be another process
            cwd = buildNormalizedPath(absolutePath(options.lookupValue(CMD_WORKING_DIRECTORY).getString(), cwd));
        }
        string command = options.contains(CMD_COMMAND) ? options.lookupValue(CMD_COMMAND).getString() : null;
        string[] sessionFiles;
        if (options.contains(CMD_SESSION)) {
            foreach (file; options.lookupValue(CMD_SESSION).getStrv()) {
                sessionFiles ~= buildNormalizedPath(absolutePath(file, commandLine.getCwd()));
            }
        }
        AppWindow window = new AppWindow(this, cwd, command, sessionFiles, quake);
        if (quake) window.toggleQuake();
        else window.present();
        // When run from another process that one waits for this. By default it happens when the object
        // is freed, but that is up to the garbage collector here.
        commandLine.done();
        return 0;
    }

public:

    this() {
        super(APPLICATION_ID, ApplicationFlags.HandlesCommandLine);
        addMainOption(CMD_WORKING_DIRECTORY, 'w', OptionFlags.None, OptionArg.String,
            "Set the working directory of the terminal", "DIRECTORY");
        addMainOption(CMD_COMMAND, 'e', OptionFlags.None, OptionArg.String,
            "Run the command in the terminal instead of the shell", "COMMAND");
        addMainOption(CMD_SESSION, 's', OptionFlags.None, OptionArg.StringArray,
            "Open a saved session, can be used more than once", "FILE");
        addMainOption(CMD_QUAKE, 'q', OptionFlags.None, OptionArg.None,
            "Show or hide the window in Quake mode, it is created if there is none", null);
        connectStartup(&onStartup);
        connectCommandLine(&onCommandLine);
    }
}

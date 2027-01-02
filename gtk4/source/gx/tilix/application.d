/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.application;

import std.path : absolutePath, buildNormalizedPath;

import gid.gdk.display : Display;
import gid.gio.application_command_line : ApplicationCommandLine;
import gid.gio.settings : Settings;
import gid.gio.simple_action : SimpleAction;
import gid.gio.types : ApplicationFlags;
import gid.glib.types : OptionArg, OptionFlags;
import gid.glib.variant : Variant;
import gid.glib.variant_dict : VariantDict;
import gid.glib.variant_type : VariantType;
import gid.gtk.application : Application;
import gid.gtk.css_provider : CssProvider;
import gid.gtk.settings : GtkSettings = Settings;
import gid.gtk.style_context : StyleContext;
import gid.gtk.types : STYLE_PROVIDER_PRIORITY_APPLICATION;

import gx.tilix.appwindow;
import gx.tilix.prefeditor.prefwindow;
import gx.tilix.preferences;
import gx.tilix.shortcuts;

// Differs from the GTK 3 version so that both can run at the same time
enum APPLICATION_ID = "com.gexperts.Tilix.Gtk4";

private enum CMD_WORKING_DIRECTORY = "working-directory";
private enum CMD_COMMAND = "command";
private enum CMD_SESSION = "session";
private enum CMD_QUAKE = "quake";
private enum CMD_PREFERENCES = "preferences";

class Tilix : Application {

private:
    Settings gsSettings;
    Settings gsShortcuts;
    Settings gsDesktop;
    PreferencesWindow preferencesWindow;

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
            updateShortcuts(key);
        });
        updateShortcuts(null);

        SimpleAction preferences = new SimpleAction("preferences");
        preferences.connectActivate(delegate(Variant parameter) { showPreferences(); });
        addAction(preferences);
        SimpleAction editProfile = new SimpleAction("edit-profile", new VariantType("s"));
        editProfile.connectActivate(delegate(Variant parameter) { showPreferences(parameter.getString()); });
        addAction(editProfile);
    }

    /// Updates the shortcut with the given key, or all of them if it is null
    void updateShortcuts(string key) {
        foreach (group; shortcutGroups) {
            foreach (shortcut; group.shortcuts) {
                if (key !is null && shortcut.key != key) continue;
                string accelerator = gsShortcuts.getString(shortcut.key);
                setAccelsForAction(shortcut.action, isShortcutEnabled(accelerator) ? [accelerator] : []);
            }
        }
    }

    /// Shows the preferences, with the profile selected if it is not null
    void showPreferences(string profileUUID = null) {
        // It could cover the window
        AppWindow quakeWindow = getQuakeWindow();
        if (quakeWindow !is null && quakeWindow.getVisible()) quakeWindow.toggleQuake();
        if (preferencesWindow is null) preferencesWindow = new PreferencesWindow(this);
        preferencesWindow.present(profileUUID);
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
        if (options.contains(CMD_PREFERENCES)) {
            showPreferences();
            commandLine.done();
            return 0;
        }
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
        addMainOption(CMD_PREFERENCES, '\0', OptionFlags.None, OptionArg.None,
            "Show the preferences instead of opening a window", null);
        connectStartup(&onStartup);
        connectCommandLine(&onCommandLine);
    }
}

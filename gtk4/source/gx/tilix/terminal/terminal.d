/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.terminal.terminal;

import std.algorithm : clamp;
import std.experimental.logger;
import std.typecons : Yes;
import std.uuid : randomUUID;

import gid.core.basictypes : gulong;
import gid.gdk.rgba : RGBA;
import gid.gio.file : File;
import gid.gio.menu : Menu;
import gid.gio.settings : Settings;
import gid.glib.error : ErrorWrap;
import gid.glib.global : shellParseArgv;
import gid.glib.types : Pid, SpawnFlags;
import gid.gobject.global : signalHandlerDisconnect;
import gid.gobject.object : ObjectWrap;
import gid.gtk.box : Box;
import gid.gtk.scrolled_window : ScrolledWindow;
import gid.gtk.settings : GtkSettings = Settings;
import gid.gtk.types : Orientation, PolicyType;
import gid.pango.font_description : FontDescription;
import gid.vte.terminal : VTE = Terminal;
import gid.vte.types;

import gx.tilix.preferences;
import gx.tilix.terminal.util : getUserShell;

private enum PALETTE_SIZE = 16;

private enum ZOOM_FACTOR = 1.2;
private enum ZOOM_MIN = 0.25;
private enum ZOOM_MAX = 4.0;

/**
 * A terminal configured by a profile, changes to the profile apply immediately.
 */
class Terminal : Box {

private:
    VTE vte;
    ScrolledWindow scrolledWindow;

    Settings gsProfile;
    Settings gsDesktop;

    // Used to run the command again if the profile is set to restart it
    string workingDir;
    string command;

    void createUI() {
        vte = new VTE();
        vte.setHexpand(true);
        vte.setVexpand(true);
        vte.setEnableFallbackScrolling(false);

        Menu menu = new Menu();
        menu.append("Copy", "win.copy");
        menu.append("Paste", "win.paste");
        menu.append("Select All", "win.select-all");
        vte.setContextMenuModel(menu);

        vte.connectWindowTitleChanged(delegate() {
            if (onTitleChanged !is null) onTitleChanged(vte.getWindowTitle());
        });
        vte.connectChildExited(&onChildExited);

        scrolledWindow = new ScrolledWindow();
        // Otherwise the window would not use the size in columns and rows of the terminal
        scrolledWindow.setPropagateNaturalWidth(true);
        scrolledWindow.setPropagateNaturalHeight(true);
        scrolledWindow.setChild(vte);
        append(scrolledWindow);
    }

    void onChildExited(int status) {
        tracef("Child exited with status %d", status);
        final switch (cast(ExitAction) gsProfile.getEnum("exit-action")) {
            case ExitAction.CLOSE:
                if (onClose !is null) onClose();
                break;
            case ExitAction.RESTART:
                spawn(workingDir, command);
                break;
            case ExitAction.HOLD:
                showMessage("The process has exited");
                break;
        }
    }

    void showMessage(string message) {
        vte.feed(cast(ubyte[]) ("\r\n\x1b[1m" ~ message ~ "\x1b[0m\r\n").dup);
    }

    RGBA getColor(string key) {
        RGBA color;
        string value = gsProfile.getString(key);
        if (!color.parse(value)) warningf("Invalid color '%s' for %s", value, key);
        return color;
    }

    void updateColors() {
        RGBA foreground, background;
        // Themes are not required to define these colors
        if (!gsProfile.getBoolean("use-theme-colors")
                || !vte.getStyleContext().lookupColor("theme_text_color", foreground)
                || !vte.getStyleContext().lookupColor("theme_base_color", background)) {
            foreground = getColor("foreground-color");
            background = getColor("background-color");
        }
        RGBA[] palette;
        foreach (value; gsProfile.getStrv("palette")) {
            RGBA color;
            if (color.parse(value)) palette ~= color;
        }
        if (palette.length != PALETTE_SIZE) {
            warning("Palette of the profile is invalid, using the default one");
            palette = null;
        }
        vte.setColors(&foreground, &background, palette);

        // Setting the colors above resets these
        updateOptionalColor("bold-color-set", "bold-color", &vte.setColorBold);
        updateOptionalColor("cursor-colors-set", "cursor-background-color", &vte.setColorCursor);
        updateOptionalColor("cursor-colors-set", "cursor-foreground-color", &vte.setColorCursorForeground);
        updateOptionalColor("highlight-colors-set", "highlight-background-color", &vte.setColorHighlight);
        updateOptionalColor("highlight-colors-set", "highlight-foreground-color", &vte.setColorHighlightForeground);
    }

    void updateOptionalColor(string enabledKey, string key, void delegate(RGBA*) nothrow setter) {
        if (gsProfile.getBoolean(enabledKey)) {
            RGBA color = getColor(key);
            setter(&color);
        } else {
            setter(null);
        }
    }

    void updateFont() {
        string font;
        if (gsProfile.getBoolean("use-system-font")) {
            font = gsDesktop is null ? "Monospace 11" : gsDesktop.getString("monospace-font-name");
        } else {
            font = gsProfile.getString("font");
        }
        vte.setFont(FontDescription.fromString(font));
    }

    void applyPreference(string key) {
        switch (key) {
            case "use-theme-colors", "foreground-color", "background-color", "palette", "bold-color-set", "bold-color",
                "cursor-colors-set", "cursor-background-color", "cursor-foreground-color",
                "highlight-colors-set", "highlight-background-color", "highlight-foreground-color":
                updateColors();
                break;
            case "use-system-font", "font":
                updateFont();
                break;
            case "terminal-bell":
                int bell = gsProfile.getEnum(key);
                vte.setAudibleBell(bell == BellMode.SOUND || bell == BellMode.ICON_SOUND);
                break;
            case "scrollback-lines", "scrollback-unlimited":
                vte.setScrollbackLines(gsProfile.getBoolean("scrollback-unlimited") ? -1 : gsProfile.getInt("scrollback-lines"));
                break;
            case "show-scrollbar":
                // External keeps scrolling with the mouse wheel working, unlike never
                scrolledWindow.setPolicy(PolicyType.Never, gsProfile.getBoolean(key) ? PolicyType.Automatic : PolicyType.External);
                break;
            // The values of the enums in the schema match those of VTE
            case "cursor-shape":
                vte.setCursorShape(cast(CursorShape) gsProfile.getEnum(key));
                break;
            case "cursor-blink-mode":
                vte.setCursorBlinkMode(cast(CursorBlinkMode) gsProfile.getEnum(key));
                break;
            case "text-blink-mode":
                vte.setTextBlinkMode(cast(TextBlinkMode) gsProfile.getEnum(key));
                break;
            case "backspace-binding":
                vte.setBackspaceBinding(cast(EraseBinding) gsProfile.getEnum(key));
                break;
            case "delete-binding":
                vte.setDeleteBinding(cast(EraseBinding) gsProfile.getEnum(key));
                break;
            case "cjk-utf8-ambiguous-width":
                vte.setCjkAmbiguousWidth(gsProfile.getEnum(key));
                break;
            case "bold-is-bright":
                vte.setBoldIsBright(gsProfile.getBoolean(key));
                break;
            case "scroll-on-keystroke":
                vte.setScrollOnKeystroke(gsProfile.getBoolean(key));
                break;
            case "scroll-on-output":
                vte.setScrollOnOutput(gsProfile.getBoolean(key));
                break;
            case "cell-height-scale":
                vte.setCellHeightScale(gsProfile.getDouble(key));
                break;
            case "cell-width-scale":
                vte.setCellWidthScale(gsProfile.getDouble(key));
                break;
            case "select-by-word-chars":
                vte.setWordCharExceptions(gsProfile.getString(key));
                break;
            default:
                break;
        }
    }

    void applyPreferences() {
        foreach (key; ["use-theme-colors", "font", "terminal-bell", "scrollback-lines", "show-scrollbar",
            "cursor-shape", "cursor-blink-mode", "text-blink-mode", "backspace-binding", "delete-binding",
            "cjk-utf8-ambiguous-width", "bold-is-bright", "scroll-on-keystroke", "scroll-on-output",
            "cell-height-scale", "cell-width-scale", "select-by-word-chars"]) {
            applyPreference(key);
        }
        vte.setSize(gsProfile.getInt("default-size-columns"), gsProfile.getInt("default-size-rows"));
    }

    /**
     * The settings objects can outlive the terminal, without this they would keep
     * it in memory and update it after its window has been closed.
     */
    void disconnectOnDestroy(ObjectWrap object, gulong[] handlers) {
        connectDestroy(delegate() {
            foreach (handler; handlers) signalHandlerDisconnect(object, handler);
        });
    }

    void zoom(double scale) {
        vte.setFontScale(clamp(scale, ZOOM_MIN, ZOOM_MAX));
    }

public:

    /// Called when the program in the terminal sets the title
    void delegate(string title) onTitleChanged;

    /// Called when the process has exited and the terminal should be closed
    void delegate() onClose;

    this() {
        super(Orientation.Vertical, 0);
        gsProfile = getDefaultProfileSettings();
        gsDesktop = getDesktopSettings("monospace-font-name");
        createUI();
        applyPreferences();

        gulong[] handlers = [gsProfile.connectChanged(null, delegate(string key) { applyPreference(key); })];
        disconnectOnDestroy(gsProfile, handlers);
        if (gsDesktop !is null) {
            handlers = [gsDesktop.connectChanged("monospace-font-name", delegate(string key) { updateFont(); })];
            disconnectOnDestroy(gsDesktop, handlers);
        }
        GtkSettings settings = GtkSettings.getDefault();
        handlers = [
            settings.connectNotify("gtk-application-prefer-dark-theme", delegate() { updateColors(); }, Yes.After),
            settings.connectNotify("gtk-theme-name", delegate() { updateColors(); }, Yes.After)
        ];
        disconnectOnDestroy(settings, handlers);
    }

    /**
     * Start a process in the terminal
     *
     * Params:
     *  workingDir = Directory to start in
     *  command = Command to run, if empty the one from the profile or else the shell of the user is used
     */
    void spawn(string workingDir, string command) {
        this.workingDir = workingDir;
        this.command = command;

        string[] args;
        SpawnFlags flags = SpawnFlags.SearchPath;
        try {
            if (command.length > 0) {
                shellParseArgv(command, args);
            } else if (gsProfile.getBoolean("use-custom-command")) {
                shellParseArgv(gsProfile.getString("custom-command"), args);
            } else {
                string shell = getUserShell(null);
                args = [shell];
                if (gsProfile.getBoolean("login-shell")) {
                    // The second argument becomes argv[0], a leading dash means login shell
                    args ~= "-" ~ shell;
                    flags |= SpawnFlags.FileAndArgvZero;
                }
            }
        } catch (ErrorWrap e) {
            showMessage(e.msg);
            return;
        }

        string[] env = ["TILIX_ID=" ~ randomUUID().toString()];
        // So that the shell shows the directory as entered if it is a symlink
        if (workingDir.length > 0) env ~= "PWD=" ~ workingDir;

        vte.spawnAsync(PtyFlags.Default, workingDir, args, env, flags, null, -1, null,
            delegate(VTE terminal, Pid pid, ErrorWrap error) {
                if (error !is null) showMessage(error.msg);
            });
    }

    /**
     * Directory reported by the shell, falls back to the one it was started in
     */
    @property string currentDirectory() {
        string uri = vte.getCurrentDirectoryUri();
        string path = uri.length > 0 ? File.newForUri(uri).getPath() : null;
        return path.length > 0 ? path : workingDir;
    }

    void focusTerminal() {
        vte.grabFocus();
    }

    void copy() {
        // Would clear the clipboard otherwise
        if (vte.getHasSelection()) vte.copyClipboardFormat(Format.Text);
    }

    void copyAsHtml() {
        if (vte.getHasSelection()) vte.copyClipboardFormat(Format.Html);
    }

    void paste() {
        vte.pasteClipboard();
    }

    void pastePrimary() {
        vte.pastePrimary();
    }

    void selectAll() {
        vte.selectAll();
    }

    void reset(bool clear) {
        vte.reset(true, clear);
    }

    void zoomIn() {
        zoom(vte.getFontScale() * ZOOM_FACTOR);
    }

    void zoomOut() {
        zoom(vte.getFontScale() / ZOOM_FACTOR);
    }

    void zoomNormal() {
        zoom(1.0);
    }
}

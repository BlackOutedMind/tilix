/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.terminal.terminal;

import core.sys.posix.signal : kill, SIGHUP;
import core.sys.posix.sys.types : pid_t;

import std.algorithm : clamp;
import std.array : replace, split;
import std.conv : to;
import std.experimental.logger;
import std.file : readLink, readText;
import std.json;
import std.process : environment;
import std.regex : matchFirst, regex;
import std.socket : Socket;
import std.string : lastIndexOf, strip;
import std.typecons : Yes;
import std.uuid : randomUUID;

import gid.core.basictypes : gulong;
import gid.gdk.rgba : RGBA;
import gid.gio.file : File;
import gid.gio.menu : Menu;
import gid.gio.settings : Settings;
import gid.glib.error : ErrorWrap;
import gid.glib.global : idleAdd, shellParseArgv;
import gid.glib.types : Pid, PRIORITY_DEFAULT_IDLE, SOURCE_REMOVE, SpawnFlags;
import gid.gobject.global : signalHandlerDisconnect;
import gid.gobject.object : ObjectWrap;
import gid.gtk.box : Box;
import gid.gtk.event_controller_focus : EventControllerFocus;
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
 * Whether the terminal itself sent this to the program in it. This is for example the cursor position
 * or a color that the program asked for, or that the focus has changed.
 */
private bool isTerminalReply(string text) {
    // A cursor position in the first row looks the same as F3 with a modifier
    return !text.matchFirst(regex(
        `^\x1b(\[[?>=][\d;:]*(\$y|[a-zA-Z])|\[[\d;]*(\$y|[nct])|\[([2-9]|\d{2,});\d+R|\[[IO]$|[\]P])`)).empty;
}

unittest {
    foreach (reply; ["\x1b[24;80R", "\x1b[2;2R", "\x1b[?65;1;9c", "\x1b[>65;7600;1c", "\x1b[0n", "\x1b[I", "\x1b[O",
        "\x1b[?2026;2$y", "\x1b]11;rgb:0000/0000/0000\x1b\\", "\x1bP1$r0m\x1b\\"]) {
        assert(isTerminalReply(reply), reply[1 .. $]);
    }
    foreach (input; ["a", "\r", "\x1b", "\x1b[A", "\x1bOP", "\x1b[1;2R", "\x1b[3;5~", "\x1b[200~text\x1b[201~", "\x1b[27;5;9~", "\x1b\x1b"]) {
        assert(!isTerminalReply(input), input);
    }
}

/**
 * A terminal configured by a profile, changes to the profile apply immediately.
 */
class Terminal : Box {

private:
    VTE vte;
    ScrolledWindow scrolledWindow;

    Settings gsProfile;
    Settings gsDesktop;

    string uuid;
    string _profileUUID;

    // Used to run the command again if the profile is set to restart it
    string workingDir;
    string command;

    // Process started in the terminal, -1 if there is none
    pid_t childPid = -1;
    bool closed;
    // VTE must not be disposed until it is done with this
    bool spawning;

    void delegate()[] disconnectors;

    // Parts of a saved session that are not supported yet, so that saving it again doesn't lose them
    JSONValue[string] unsupported;

    void createUI() {
        vte = new VTE();
        vte.setHexpand(true);
        vte.setVexpand(true);
        vte.setEnableFallbackScrolling(false);

        Menu menu = new Menu();
        menu.append("Copy", "win.copy");
        menu.append("Paste", "win.paste");
        menu.append("Select All", "win.select-all");
        Menu splitMenu = new Menu();
        splitMenu.append("Split Right", "win.session-add-right");
        splitMenu.append("Split Down", "win.session-add-down");
        splitMenu.append("Maximize or Restore", "win.terminal-maximize");
        menu.appendSection(null, splitMenu);
        Menu sessionMenu = new Menu();
        sessionMenu.append("New Session", "win.new-session");
        sessionMenu.append("Rename Session…", "win.session-name");
        sessionMenu.append("Open Session…", "win.session-open");
        sessionMenu.append("Save Session", "win.session-save");
        sessionMenu.append("Synchronize Input", "win.session-synchronize-input");
        menu.appendSection(null, sessionMenu);
        Menu closeMenu = new Menu();
        closeMenu.append("Close", "win.terminal-close");
        menu.appendSection(null, closeMenu);
        vte.setContextMenuModel(menu);

        vte.connectWindowTitleChanged(delegate() {
            if (onTitleChanged !is null) onTitleChanged();
        });
        vte.connectCurrentDirectoryUriChanged(delegate() {
            if (onTitleChanged !is null) onTitleChanged();
        });
        vte.connectCommit(delegate(string text) {
            if (onInput !is null && !isTerminalReply(text)) onInput(text);
        });
        EventControllerFocus focus = new EventControllerFocus();
        focus.connectEnter(delegate() {
            if (onFocused !is null) onFocused();
        });
        vte.addController(focus);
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
        childPid = -1;
        if (closed) return;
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
     * it in memory and update it after it has been closed.
     */
    void disconnectOnShutdown(ObjectWrap object, gulong[] handlers) {
        disconnectors ~= delegate() {
            foreach (handler; handlers) signalHandlerDisconnect(object, handler);
        };
    }

    /**
     * Closes the terminal device, which programs in the background notice too. Setting the PTY to null
     * should do that as well but crashes, at least in VTE 0.76.
     */
    void disposeVTE() {
        // Not immediately as this can be called from a signal of it
        idleAdd(PRIORITY_DEFAULT_IDLE, delegate() {
            vte.runDispose();
            return SOURCE_REMOVE;
        });
    }

    void hangUp() {
        if (childPid == -1) return;
        kill(childPid, SIGHUP);
        childPid = -1;
    }

    void zoom(double scale) {
        vte.setFontScale(clamp(scale, ZOOM_MIN, ZOOM_MAX));
    }

public:

    /// Called when the program in the terminal sets the title
    void delegate() onTitleChanged;

    /// Called when the terminal receives the focus
    void delegate() onFocused;

    /// Called with what the user types or pastes
    void delegate(string text) onInput;

    /// Called when the process has exited and the terminal should be closed
    void delegate() onClose;

    /// Position in the session, starts at 1
    size_t terminalID;

    /**
     * Params:
     *  profileUUID = Profile to use, the default one if it is null or doesn't exist
     */
    this(string profileUUID = null) {
        super(Orientation.Vertical, 0);
        uuid = randomUUID().toString();
        if (profileUUID.length > 0 && !isProfile(profileUUID)) {
            warningf("The profile %s does not exist, using the default one", profileUUID);
            profileUUID = null;
        }
        _profileUUID = profileUUID.length > 0 ? profileUUID : getDefaultProfileUUID();
        gsProfile = getProfileSettings(_profileUUID);
        gsDesktop = getDesktopSettings("monospace-font-name");
        createUI();
        applyPreferences();

        gulong[] handlers = [gsProfile.connectChanged(null, delegate(string key) { applyPreference(key); })];
        disconnectOnShutdown(gsProfile, handlers);
        if (gsDesktop !is null) {
            handlers = [gsDesktop.connectChanged("monospace-font-name", delegate(string key) { updateFont(); })];
            disconnectOnShutdown(gsDesktop, handlers);
        }
        GtkSettings settings = GtkSettings.getDefault();
        handlers = [
            settings.connectNotify("gtk-application-prefer-dark-theme", delegate() { updateColors(); }, Yes.After),
            settings.connectNotify("gtk-theme-name", delegate() { updateColors(); }, Yes.After)
        ];
        disconnectOnShutdown(settings, handlers);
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

        string[] env = ["TILIX_ID=" ~ uuid];
        // So that the shell shows the directory as entered if it is a symlink
        if (workingDir.length > 0) env ~= "PWD=" ~ workingDir;

        spawning = true;
        vte.spawnAsync(PtyFlags.Default, workingDir, args, env, flags, null, -1, null,
            delegate(VTE terminal, Pid pid, ErrorWrap error) {
                spawning = false;
                if (error is null) childPid = pid;
                else if (!closed) showMessage(error.msg);
                if (closed) {
                    hangUp();
                    disposeVTE();
                }
            });
    }

    /// Starts what the terminal was set up for by deserialize
    void spawn() {
        spawn(workingDir, command);
    }

    /**
     * Ends the process and releases the resources. The terminal can't be used afterwards, this
     * doesn't happen on its own before the garbage collector runs.
     */
    void shutdown() {
        if (closed) return;
        closed = true;
        onTitleChanged = null;
        onFocused = null;
        onInput = null;
        onClose = null;
        foreach (disconnect; disconnectors) disconnect();
        disconnectors = null;
        hangUp();
        scrolledWindow.setChild(null);
        if (!spawning) disposeVTE();
    }

    JSONValue serialize() {
        JSONValue value = JSONValue(unsupported.dup);
        value["profile"] = _profileUUID;
        value["directory"] = currentDirectory;
        value["width"] = getWidth();
        value["height"] = getHeight();
        value["uuid"] = uuid;
        value["readOnly"] = !vte.getInputEnabled();
        if (command.length > 0) value["overrideCommand"] = command;
        return value;
    }

    /// Restores everything except for the profile, which has to be passed to the constructor
    void deserialize(JSONValue value) {
        workingDir = value["directory"].str;
        if ("uuid" in value) uuid = value["uuid"].str;
        if ("overrideCommand" in value) command = value["overrideCommand"].str;
        if ("readOnly" in value) vte.setInputEnabled(!value["readOnly"].boolean);
        foreach (key; ["title", "badge", "synchronizedInput"]) {
            if (key in value) unsupported[key] = value[key];
        }
    }

    /**
     * Name of the program that runs in the foreground of the shell, null if there is none
     */
    @property string runningProcess() {
        if (childPid == -1) return null;
        try {
            string stat = readText("/proc/" ~ childPid.to!string ~ "/stat");
            // The name is in parentheses and can contain anything. The fields after it are
            // state, parent, process group, session, terminal and its foreground process group.
            pid_t foreground = stat[stat.lastIndexOf(')') + 1 .. $].split()[5].to!pid_t;
            if (foreground <= 0 || foreground == childPid) return null;
            string name = readText("/proc/" ~ foreground.to!string ~ "/comm").strip();
            return name.length > 0 ? name : "Unknown";
        } catch (Exception e) {
            // It can exit at any time
            tracef("Could not get the process: %s", e.msg);
            return null;
        }
    }

    /// Replaces variables like ${title} with their values
    string getDisplayText(string text) {
        string title = vte.getWindowTitle();
        return text
            .replace("${title}", title.length > 0 ? title : "Terminal")
            .replace("${iconTitle}", vte.getIconTitle())
            .replace("${id}", terminalID.to!string)
            .replace("${columns}", vte.getColumnCount().to!string)
            .replace("${rows}", vte.getRowCount().to!string)
            .replace("${directory}", currentDirectory)
            .replace("${hostname}", Socket.hostName)
            .replace("${username}", environment.get("USER", ""))
            .replace("${process}", runningProcess)
            .replace("${status.readonly}", (!vte.getInputEnabled()).to!string)
            .replace("${status.silence}", "false")
            .replace("${status.input-sync}", "false");
    }

    /// Sends text as if it was typed
    void sendInput(string text) {
        if (vte.getInputEnabled()) vte.feedChild(cast(ubyte[]) text.dup);
    }

    @property bool isClosed() {
        return closed;
    }

    @property string profileUUID() {
        return _profileUUID;
    }

    /**
     * Directory reported by the shell. Many are not set up to do so, then it is the one of the process
     * or as the last resort the one it was started in.
     */
    @property string currentDirectory() {
        string uri = vte.getCurrentDirectoryUri();
        string path = uri.length > 0 ? File.newForUri(uri).getPath() : null;
        if (path.length > 0) return path;
        if (childPid == -1) return workingDir;
        try {
            return readLink("/proc/" ~ childPid.to!string ~ "/cwd");
        } catch (Exception e) {
            tracef("Could not get the directory: %s", e.msg);
            return workingDir;
        }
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

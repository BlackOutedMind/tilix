/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.terminal.terminal;

import core.sys.posix.signal : kill, SIGHUP;
import core.sys.posix.sys.types : pid_t;

import std.algorithm : clamp, min;
import std.array : replace, split;
import std.conv : to;
import std.experimental.logger;
import std.file : readLink, readText;
import std.json;
import std.math : abs;
import std.process : environment;
import std.regex : matchFirst, regex;
import std.socket : Socket;
import std.string : lastIndexOf, strip;
import std.typecons : Yes;
import std.uuid : randomUUID;

import gid.cairo.context : Context;
import gid.core.basictypes : gulong;
import gid.gdk.content_provider : ContentProvider;
import gid.gdk.drag : Drag;
import gid.gdk.paintable : Paintable;
import gid.gdk.rgba : RGBA;
import gid.gdk.types : BUTTON_MIDDLE, BUTTON_PRIMARY, DragAction, DragCancelReason;
import gid.gio.file : File;
import gid.gio.menu : Menu;
import gid.gio.menu_item : MenuItem;
import gid.gio.settings : Settings;
import gid.gio.simple_action : SimpleAction;
import gid.gio.simple_action_group : SimpleActionGroup;
import gid.glib.error : ErrorWrap;
import gid.glib.global : idleAdd, markupEscapeText, shellParseArgv;
import gid.glib.types : Pid, PRIORITY_DEFAULT_IDLE, SOURCE_REMOVE, SpawnFlags;
import gid.glib.variant : Variant;
import gid.glib.variant_type : VariantType;
import gid.gobject.global : signalHandlerDisconnect;
import gid.gobject.object : DigSubclass, ObjectWrap;
import gid.gobject.value : Value;
import gid.gtk.adjustment : Adjustment;
import gid.gtk.box : Box;
import gid.gtk.drag_source : DragSource;
import gid.gtk.drawing_area : DrawingArea;
import gid.gtk.drop_target : DropTarget;
import gid.gtk.event_controller_focus : EventControllerFocus;
import gid.gtk.gesture_click : GestureClick;
import gid.gtk.overlay : Overlay;
import gid.gtk.scrolled_window : ScrolledWindow;
import gid.gtk.settings : GtkSettings = Settings;
import gid.gtk.snapshot : Snapshot;
import gid.gtk.types : Orientation, PolicyType, PropagationPhase;
import gid.gtk.widget_paintable : WidgetPaintable;
import gid.gtk.window : Window;
import gid.pango.font_description : FontDescription;
import gid.vte.terminal : VTE = Terminal;
import gid.vte.types;

import gx.tilix.dialogs;
import gx.tilix.preferences;
import gx.tilix.terminal.titlebar;
import gx.tilix.terminal.util : getUserShell;

private enum PALETTE_SIZE = 16;

private enum ZOOM_FACTOR = 1.2;
private enum ZOOM_MIN = 0.25;
private enum ZOOM_MAX = 4.0;

/// For changes that are not possible from within a signal
private void runWhenIdle(void delegate() callback) {
    idleAdd(PRIORITY_DEFAULT_IDLE, delegate() {
        callback();
        return SOURCE_REMOVE;
    });
}

/// Side of a terminal that another one is placed at
enum Side { LEFT, RIGHT, TOP, BOTTOM }

/// Side that is closest to a position, which is relative to the size
private Side getSide(double x, double y) {
    double dx = x - 0.5, dy = y - 0.5;
    if (abs(dx) > abs(dy)) return dx < 0 ? Side.LEFT : Side.RIGHT;
    return dy < 0 ? Side.TOP : Side.BOTTOM;
}

unittest {
    assert(getSide(0.1, 0.4) == Side.LEFT);
    assert(getSide(0.9, 0.6) == Side.RIGHT);
    assert(getSide(0.4, 0.1) == Side.TOP);
    assert(getSide(0.6, 0.9) == Side.BOTTOM);
}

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

    // The type identifies terminals that are dragged
    mixin DigSubclass;

private:
    enum DRAG_ICON_WIDTH = 300;

    VTE vte;
    ScrolledWindow scrolledWindow;
    TitleBar titleBar;
    // On top of the terminal, highlights where a dragged one will be placed
    DrawingArea dropArea;
    bool dropHighlighted;
    // Set when this terminal was dropped, moving the widget earlier disturbs the end of the drag
    void delegate() moveAfterDrag;
    Side dropSide;

    Menu profileMenu;
    SimpleAction profileAction;
    SimpleAction readOnlyAction;
    SimpleAction synchronizeInputAction;
    SimpleAction maximizeAction;

    Settings gsSettings;
    gulong profileHandler;
    Settings gsProfile;
    Settings gsDesktop;

    string uuid;
    string _profileUUID;

    // Replaces the title of the profile if it is not empty
    string overrideTitle;

    size_t _terminalID;
    bool single = true;
    bool synchronizeSession;
    bool synchronizeThis = true;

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
        Menu closeMenu = new Menu();
        closeMenu.append("Close", "win.terminal-close");
        menu.appendSection(null, closeMenu);
        vte.setContextMenuModel(menu);

        vte.connectWindowTitleChanged(delegate() { updateTitle(); });
        vte.connectCurrentDirectoryUriChanged(delegate() { updateTitle(); });
        vte.connectBell(delegate() {
            int bell = gsProfile.getEnum("terminal-bell");
            if (bell == BellMode.ICON || bell == BellMode.ICON_SOUND) titleBar.ringBell();
        });
        vte.connectContentsChanged(delegate() {
            if (!isScrolledToEnd()) titleBar.setNewOutput(true);
        });
        vte.connectCommit(delegate(string text) {
            if (onInput !is null && !isTerminalReply(text)) onInput(text);
        });
        EventControllerFocus focus = new EventControllerFocus();
        focus.connectEnter(delegate() {
            titleBar.setFocused(true);
            if (onFocused !is null) onFocused();
        });
        focus.connectLeave(delegate() { titleBar.setFocused(false); });
        vte.addController(focus);
        vte.connectChildExited(&onChildExited);

        scrolledWindow = new ScrolledWindow();
        // Otherwise the window would not use the size in columns and rows of the terminal
        scrolledWindow.setPropagateNaturalWidth(true);
        scrolledWindow.setPropagateNaturalHeight(true);
        scrolledWindow.setChild(vte);
        scrolledWindow.getVadjustment().connectValueChanged(delegate() {
            if (isScrolledToEnd()) titleBar.setNewOutput(false);
        });

        dropArea = new DrawingArea();
        dropArea.setCanTarget(false);
        dropArea.setDrawFunc(&drawDropArea);
        dropArea.connectResize(delegate(int width, int height) {
            // The title can contain the size, but can't be changed while sizes are being assigned
            runWhenIdle({
                if (!closed) updateTitle();
            });
        });
        Overlay overlay = new Overlay();
        overlay.setChild(scrolledWindow);
        overlay.addOverlay(dropArea);

        createTitleBar();
        append(titleBar);
        append(overlay);
        createDropTarget();
    }

    bool isScrolledToEnd() {
        Adjustment adjustment = scrolledWindow.getVadjustment();
        return adjustment.getValue() >= adjustment.getUpper() - adjustment.getPageSize();
    }

    SimpleAction addTerminalAction(SimpleActionGroup group, SimpleAction action, void delegate(Variant parameter) callback) {
        action.connectActivate(callback);
        group.addAction(action);
        return action;
    }

    /// The actions that the title bar needs for its terminal, which is not always the one with the focus
    void createActions() {
        SimpleActionGroup group = new SimpleActionGroup();
        addTerminalAction(group, new SimpleAction("close"), (parameter) { activateForThis("win.terminal-close"); });
        maximizeAction = addTerminalAction(group, new SimpleAction("maximize"),
            (parameter) { activateForThis("win.terminal-maximize"); });
        profileAction = addTerminalAction(group,
            SimpleAction.newStateful("profile", new VariantType("s"), new Variant(_profileUUID)),
            (parameter) { setProfile(parameter.getString()); });
        readOnlyAction = addTerminalAction(group, SimpleAction.newStateful("read-only", null, new Variant(false)),
            (parameter) { toggleReadOnly(); });
        synchronizeInputAction = addTerminalAction(group,
            SimpleAction.newStateful("synchronize-input", null, new Variant(true)),
            (parameter) { toggleSynchronizeInput(); });
        addTerminalAction(group, new SimpleAction("title"), (parameter) {
            promptText(cast(Window) getRoot(), "Terminal Title",
                overrideTitle.length > 0 ? overrideTitle : gsProfile.getString("terminal-title"), (title) {
                    overrideTitle = title;
                    updateTitle();
                });
        });
        addTerminalAction(group, new SimpleAction("reset-title"), (parameter) {
            overrideTitle = null;
            updateTitle();
        });
        insertActionGroup("terminal", group);
    }

    /// Runs an action of the window, these use the active terminal
    void activateForThis(string action) {
        if (onFocused !is null) onFocused();
        focusTerminal();
        activateAction(action);
    }

    void createTitleBar() {
        profileMenu = new Menu();
        Menu titleMenu = new Menu();
        titleMenu.append("Change Title…", "terminal.title");
        titleMenu.append("Use Title of Profile", "terminal.reset-title");
        Menu stateMenu = new Menu();
        stateMenu.append("Read-Only", "terminal.read-only");
        stateMenu.append("Synchronize Input", "terminal.synchronize-input");
        Menu menu = new Menu();
        menu.appendSection("Profile", profileMenu);
        menu.appendSection(null, titleMenu);
        menu.appendSection(null, stateMenu);
        titleBar = new TitleBar(menu, &updateProfileMenu, {
            runWhenIdle({
                if (!closed) focusTerminal();
            });
        });

        GestureClick click = new GestureClick();
        click.setButton(0);
        click.connectPressed(delegate(int count, double x, double y) {
            uint button = click.getCurrentButton();
            if (button == BUTTON_MIDDLE && gsSettings.getBoolean("middle-click-close")) {
                activateForThis("win.terminal-close");
            } else if (button == BUTTON_PRIMARY && count == 2 && !single) {
                activateForThis("win.terminal-maximize");
            } else {
                focusTerminal();
            }
        });
        titleBar.addController(click);

        DragSource source = new DragSource();
        source.setActions(DragAction.Move);
        // The title is a button, which would keep the event for itself
        source.setPropagationPhase(PropagationPhase.Capture);
        source.connectPrepare(delegate ContentProvider(double x, double y) {
            // The constructor for objects uses GObject as the type
            Value value = new Value();
            value.init_(Terminal._getGType());
            value.setObject(this);
            return ContentProvider.newForValue(value);
        });
        // Not taking the drag as a parameter avoids a reference to it, see below
        source.connectDragBegin(delegate() {
            Paintable icon = createDragIcon();
            if (icon !is null) source.setIcon(icon, 0, 0);
        });
        source.connectDragCancel(delegate bool(Drag drag, DragCancelReason reason) {
            tracef("Drag ended without a target: %s", reason);
            // Wayland doesn't tell why a drag was cancelled, GTK reports it as an error
            bool detach = reason != DragCancelReason.UserCancelled;
            runWhenIdle({
                // The picture stays on the screen for as long as the drag exists, so don't leave that to
                // the garbage collector
                destroy(drag);
                // The widget can't be moved while it handles the signal
                if (detach && !closed && onDetach !is null) onDetach();
            });
            return detach;
        });
        source.connectDragEnd(delegate() {
            void delegate() move = moveAfterDrag;
            moveAfterDrag = null;
            if (move !is null) runWhenIdle(move);
        });
        titleBar.addController(source);
    }

    void updateProfileMenu() {
        profileMenu.removeAll();
        foreach (profile; getProfileUUIDs()) {
            string name = getProfileSettings(profile).getString("visible-name");
            MenuItem item = new MenuItem(name.replace("_", "__"), null);
            item.setActionAndTargetValue("terminal.profile", new Variant(profile));
            profileMenu.appendItem(item);
        }
    }

    /// Picture of the terminal as it is now, null if there is nothing to show
    Paintable createDragIcon() {
        int width = getWidth(), height = getHeight();
        if (width <= 0 || height <= 0) return null;
        double scale = min(1.0, DRAG_ICON_WIDTH / cast(double) width);
        Snapshot snapshot = new Snapshot();
        new WidgetPaintable(this).getCurrentImage().snapshot(snapshot, width * scale, height * scale);
        return snapshot.toPaintable();
    }

    void createDropTarget() {
        DropTarget target = new DropTarget(Terminal._getGType(), DragAction.Move);
        // Needed to know whether it is this terminal before it is dropped
        target.setPreload(true);

        DragAction update(double x, double y) {
            Value value = target.getValue();
            dropHighlighted = value is null || value.get!Terminal !is this;
            dropSide = getSide(x / getWidth(), y / getHeight());
            dropArea.queueDraw();
            return DragAction.Move;
        }

        target.connectEnter(&update);
        target.connectMotion(&update);
        target.connectLeave(delegate() {
            dropHighlighted = false;
            dropArea.queueDraw();
        });
        target.connectDrop(delegate bool(Value value, double x, double y) {
            Terminal source = value.get!Terminal;
            Side side = getSide(x / getWidth(), y / getHeight());
            dropHighlighted = false;
            dropArea.queueDraw();
            // Accept it nevertheless, otherwise it would be detached
            if (source is this) return true;
            source.moveAfterDrag = delegate() {
                if (!closed && !source.closed && onDropped !is null) onDropped(source, side);
            };
            return true;
        });
        addController(target);
    }

    void drawDropArea(DrawingArea area, Context cr, int width, int height) {
        if (!dropHighlighted) return;
        double x = dropSide == Side.RIGHT ? width / 2.0 : 0;
        double y = dropSide == Side.BOTTOM ? height / 2.0 : 0;
        bool horizontal = dropSide == Side.LEFT || dropSide == Side.RIGHT;
        cr.rectangle(x, y, horizontal ? width / 2.0 : width, horizontal ? height : height / 2.0);
        cr.setSourceRgba(0.2, 0.5, 0.9, 0.35);
        cr.fill();
    }

    void updateTitle() {
        titleBar.setTitle(expandVariables(
            overrideTitle.length > 0 ? overrideTitle : gsProfile.getString("terminal-title"), true));
        // Notify in any case, other titles can contain different variables
        if (onTitleChanged !is null) onTitleChanged();
    }

    void updateTitleBar() {
        int style = gsSettings.getEnum("terminal-title-style");
        titleBar.setVisible(style != TitleStyle.NONE
            && (!single || gsSettings.getBoolean("terminal-title-show-when-single")));
        if (style == TitleStyle.SMALL) titleBar.addCssClass("compact");
        else titleBar.removeCssClass("compact");
    }

    void setInputEnabled(bool enabled) {
        vte.setInputEnabled(enabled);
        readOnlyAction.setState(new Variant(!enabled));
        titleBar.setReadOnly(!enabled);
        updateTitle();
    }

    void setSynchronizeThis(bool value) {
        synchronizeThis = value;
        synchronizeInputAction.setState(new Variant(value));
        updateTitle();
    }

    void connectProfile() {
        gsProfile = getProfileSettings(_profileUUID);
        profileHandler = gsProfile.connectChanged(null, delegate(string key) { applyPreference(key); });
    }

    void setProfile(string profileUUID) {
        if (profileUUID == _profileUUID) return;
        signalHandlerDisconnect(gsProfile, profileHandler);
        _profileUUID = profileUUID;
        profileAction.setState(new Variant(profileUUID));
        connectProfile();
        applyPreferences();
    }

    string expandVariables(string text, bool markup) {
        string value(string text) {
            return markup && text.length > 0 ? markupEscapeText(text) : text;
        }

        string title = vte.getWindowTitle();
        return text
            .replace("${title}", value(title.length > 0 ? title : "Terminal"))
            .replace("${iconTitle}", value(vte.getIconTitle()))
            .replace("${id}", terminalID.to!string)
            .replace("${columns}", vte.getColumnCount().to!string)
            .replace("${rows}", vte.getRowCount().to!string)
            .replace("${directory}", value(currentDirectory))
            .replace("${hostname}", value(Socket.hostName))
            .replace("${username}", value(environment.get("USER", "")))
            .replace("${process}", value(runningProcess))
            .replace("${status.readonly}", (!vte.getInputEnabled()).to!string)
            .replace("${status.silence}", "false")
            .replace("${status.input-sync}", synchronizeInput.to!string);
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
            case "terminal-title":
                updateTitle();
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
            "cell-height-scale", "cell-width-scale", "select-by-word-chars", "terminal-title"]) {
            applyPreference(key);
        }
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
        runWhenIdle({ vte.runDispose(); });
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

    /// Called when another terminal, possibly from a different session, should be placed next to this one
    void delegate(Terminal source, Side side) onDropped;

    /// Called when the terminal should move to a new window
    void delegate() onDetach;

    /**
     * Params:
     *  profileUUID = Profile to use, the default one if it is null or doesn't exist
     */
    this(string profileUUID = null) {
        super(_newDSubclassGObject(_dSubclassGType), Yes.Take);
        setOrientation(Orientation.Vertical);
        uuid = randomUUID().toString();
        if (profileUUID.length > 0 && !isProfile(profileUUID)) {
            warningf("The profile %s does not exist, using the default one", profileUUID);
            profileUUID = null;
        }
        _profileUUID = profileUUID.length > 0 ? profileUUID : getDefaultProfileUUID();
        gsSettings = new Settings(SETTINGS_ID);
        gsDesktop = getDesktopSettings("monospace-font-name");
        connectProfile();
        disconnectors ~= delegate() { signalHandlerDisconnect(gsProfile, profileHandler); };
        createActions();
        createUI();
        applyPreferences();
        vte.setSize(gsProfile.getInt("default-size-columns"), gsProfile.getInt("default-size-rows"));
        updateTitleBar();

        gulong[] handlers = [
            gsSettings.connectChanged("terminal-title-style", delegate(string key) { updateTitleBar(); }),
            gsSettings.connectChanged("terminal-title-show-when-single", delegate(string key) { updateTitleBar(); })
        ];
        disconnectOnShutdown(gsSettings, handlers);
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
        clearCallbacks();
        foreach (disconnect; disconnectors) disconnect();
        disconnectors = null;
        hangUp();
        scrolledWindow.setChild(null);
        if (!spawning) disposeVTE();
    }

    /// For when the terminal is taken out of its session
    void clearCallbacks() {
        onTitleChanged = null;
        onFocused = null;
        onInput = null;
        onClose = null;
        onDropped = null;
        onDetach = null;
    }

    /**
     * Tells the terminal about the session it is in
     *
     * Params:
     *  terminalID = Position in the session, starts at 1
     *  single = Whether it is the only terminal
     *  maximized = Whether it is maximized
     *  synchronizeSession = Whether the input of the session is synchronized
     */
    void updateSessionState(size_t terminalID, bool single, bool maximized, bool synchronizeSession) {
        _terminalID = terminalID;
        this.single = single;
        this.synchronizeSession = synchronizeSession;
        maximizeAction.setEnabled(!single);
        titleBar.setMaximized(maximized);
        titleBar.setSynchronizeInputVisible(synchronizeSession);
        updateTitleBar();
        updateTitle();
    }

    void toggleReadOnly() {
        setInputEnabled(!vte.getInputEnabled());
    }

    void toggleSynchronizeInput() {
        setSynchronizeThis(!synchronizeThis);
    }

    JSONValue serialize() {
        JSONValue value = JSONValue(unsupported.dup);
        value["profile"] = _profileUUID;
        value["directory"] = currentDirectory;
        value["width"] = getWidth();
        value["height"] = getHeight();
        value["uuid"] = uuid;
        value["readOnly"] = !vte.getInputEnabled();
        value["synchronizedInput"] = synchronizeThis;
        if (command.length > 0) value["overrideCommand"] = command;
        if (overrideTitle.length > 0) value["title"] = overrideTitle;
        return value;
    }

    /// Restores everything except for the profile, which has to be passed to the constructor
    void deserialize(JSONValue value) {
        workingDir = value["directory"].str;
        if ("uuid" in value) uuid = value["uuid"].str;
        if ("overrideCommand" in value) command = value["overrideCommand"].str;
        if ("readOnly" in value) setInputEnabled(!value["readOnly"].boolean);
        if ("synchronizedInput" in value) setSynchronizeThis(value["synchronizedInput"].boolean);
        if ("title" in value) overrideTitle = value["title"].str;
        if ("badge" in value) unsupported["badge"] = value["badge"];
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
        return expandVariables(text, false);
    }

    /// Sends text as if it was typed
    void sendInput(string text) {
        if (vte.getInputEnabled()) vte.feedChild(cast(ubyte[]) text.dup);
    }

    /// Position in the session, starts at 1
    @property size_t terminalID() {
        return _terminalID;
    }

    /// Whether input is passed to and from the other terminals
    @property bool synchronizeInput() {
        return synchronizeSession && synchronizeThis;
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

/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.appwindow;

import std.array : join, replace;
import std.conv : text, to;
import std.experimental.logger;
import std.file : readText, write;
import std.json;
import std.typecons : Yes;

import gid.core.basictypes : gulong;
import gid.gio.async_result : AsyncResult;
import gid.gio.file : File;
import gid.gio.list_store : ListStore;
import gid.gio.menu : Menu;
import gid.gio.settings : Settings;
import gid.gio.simple_action : SimpleAction;
import gid.glib.error : ErrorWrap;
import gid.glib.variant : Variant;
import gid.gobject.global : signalHandlerDisconnect;
import gid.gobject.object : ObjectWrap;
import gid.gtk.application : Application;
import gid.gtk.application_window : ApplicationWindow;
import gid.gtk.box : Box;
import gid.gtk.button : Button;
import gid.gtk.event_controller_scroll : EventControllerScroll;
import gid.gtk.file_dialog : FileDialog;
import gid.gtk.file_filter : FileFilter;
import gid.gtk.header_bar : HeaderBar;
import gid.gtk.image : Image;
import gid.gtk.label : Label;
import gid.gtk.menu_button : MenuButton;
import gid.gtk.notebook : Notebook;
import gid.gtk.overlay : Overlay;
import gid.gtk.toggle_button : ToggleButton;
import gid.gtk.types : EventControllerScrollFlags, Orientation, PositionType;
import gid.gtk.widget : Widget;
import gid.gtk.window : Window;
import gid.pango.types : EllipsizeMode;

import gx.tilix.dialogs;
import gx.tilix.preferences;
import gx.tilix.quake;
import gx.tilix.session;
import gx.tilix.sidebar;
import gx.tilix.terminal.terminal;
import gx.tilix.util;

private enum APPLICATION_NAME = "Tilix";

/**
 * Application window with sessions. The user switches between them with tabs or a sidebar.
 */
class AppWindow : ApplicationWindow {

private:
    Notebook notebook;
    Settings gsSettings;
    gulong settingsHandler;
    SimpleAction synchronizeInputAction;

    // Without these if tabs are used
    SideBar sidebar;
    SideBarBackdrop sidebarBackdrop;
    SimpleAction sidebarAction;
    Label sessionPosition;

    // Null for regular windows
    Quake quake;
    HeaderBar quakeHeader;

    // Set once the user has confirmed to close the window
    bool closeConfirmed;

    void addWindowAction(string name, void delegate() callback) {
        SimpleAction action = new SimpleAction(name);
        action.connectActivate(delegate(Variant parameter) { callback(); });
        addAction(action);
    }

    void addSessionAction(string name, void delegate(Session session) callback) {
        addWindowAction(name, {
            Session session = currentSession;
            if (session !is null) callback(session);
        });
    }

    void addTerminalAction(string name, void delegate(Terminal terminal) callback) {
        addSessionAction(name, (session) { callback(session.activeTerminal); });
    }

    void createActions() {
        addTerminalAction("new-window", (terminal) {
            new AppWindow(getApplication(), terminal.currentDirectory).present();
        });
        addWindowAction("fullscreen", {
            if (quake !is null) quake.toggleFullscreen();
            else if (isFullscreen()) unfullscreen();
            else fullscreen();
        });

        addTerminalAction("copy", (terminal) { terminal.copy(); });
        addTerminalAction("copy-as-html", (terminal) { terminal.copyAsHtml(); });
        addTerminalAction("paste", (terminal) { terminal.paste(); });
        addTerminalAction("paste-primary", (terminal) { terminal.pastePrimary(); });
        addTerminalAction("select-all", (terminal) { terminal.selectAll(); });
        addTerminalAction("reset", (terminal) { terminal.reset(false); });
        addTerminalAction("reset-and-clear", (terminal) { terminal.reset(true); });
        addTerminalAction("zoom-in", (terminal) { terminal.zoomIn(); });
        addTerminalAction("zoom-out", (terminal) { terminal.zoomOut(); });
        addTerminalAction("zoom-normal", (terminal) { terminal.zoomNormal(); });
        addSessionAction("terminal-close", &confirmCloseTerminal);
        addSessionAction("terminal-maximize", (session) { session.toggleMaximized(); });

        addTerminalAction("terminal-read-only", (terminal) { terminal.toggleReadOnly(); });
        addTerminalAction("terminal-sync-input-override", (terminal) { terminal.toggleSynchronizeInput(); });
        addTerminalAction("terminal-profile-preference", (terminal) {
            activateAction("app.edit-profile", new Variant(terminal.profileUUID));
        });
        addWindowAction("terminal-title-style", {
            gsSettings.setEnum("terminal-title-style", (gsSettings.getEnum("terminal-title-style") + 1) % (TitleStyle.max + 1));
        });

        addSessionAction("session-add-right", (session) { session.splitTerminal(Orientation.Horizontal); });
        addSessionAction("session-add-down", (session) { session.splitTerminal(Orientation.Vertical); });
        addSessionAction("session-add-auto", (session) { session.splitTerminalAuto(); });
        addSessionAction("session-switch-to-next-terminal", (session) { session.focusNext(); });
        addSessionAction("session-switch-to-previous-terminal", (session) { session.focusPrevious(); });
        addDirectionActions("up", Direction.UP);
        addDirectionActions("down", Direction.DOWN);
        addDirectionActions("left", Direction.LEFT);
        addDirectionActions("right", Direction.RIGHT);
        foreach (i; 0 .. 10) addNumberActions(i);

        addSessionAction("new-session", (session) {
            addSession(createSession(session.activeTerminal.profileUUID, session.activeTerminal.currentDirectory));
        });
        addSessionAction("session-close", &confirmCloseSession);
        addSessionAction("session-name", (session) {
            promptText(this, "Rename Session", session.sessionName, (name) { session.sessionName = name; });
        });
        addSessionAction("session-open", (session) { chooseSessionToOpen(); });
        addSessionAction("session-save", (session) { saveSession(session, false); });
        addSessionAction("session-save-as", (session) { saveSession(session, true); });
        synchronizeInputAction = SimpleAction.newStateful("session-synchronize-input", null, new Variant(false));
        synchronizeInputAction.connectActivate(delegate(Variant parameter) {
            Session session = currentSession;
            if (session is null) return;
            session.synchronizeInput = !session.synchronizeInput;
            synchronizeInputAction.setState(new Variant(session.synchronizeInput));
        });
        addAction(synchronizeInputAction);

        if (!gsSettings.getBoolean("use-tabs")) {
            sidebarAction = SimpleAction.newStateful("win-view-sidebar", null, new Variant(false));
            sidebarAction.connectActivate(delegate(Variant parameter) { showSidebar(!isSidebarShown); });
            addAction(sidebarAction);
        }
        addWindowAction("win-switch-to-next-session", { switchSession(1); });
        addWindowAction("win-switch-to-previous-session", { switchSession(-1); });
        addSessionAction("win-reorder-next-session", (session) { moveSession(session, 1); });
        addSessionAction("win-reorder-previous-session", (session) { moveSession(session, -1); });
    }

    void addDirectionActions(string name, Direction direction) {
        addSessionAction("session-switch-to-terminal-" ~ name, (session) { session.focusDirection(direction); });
        addSessionAction("session-resize-terminal-" ~ name, (session) { session.resizeTerminal(direction); });
    }

    void addNumberActions(int number) {
        // The keys are in the order of the keyboard, where 0 comes after 9
        int id = number == 0 ? 10 : number;
        addSessionAction("session-switch-to-terminal-" ~ number.to!string, (session) { session.focusTerminal(id); });
        addWindowAction("win-switch-to-session-" ~ number.to!string, {
            if (id <= notebook.getNPages()) notebook.setCurrentPage(id - 1);
        });
    }

    void switchSession(int offset) {
        int count = notebook.getNPages();
        if (count > 1) notebook.setCurrentPage((notebook.getCurrentPage() + offset + count) % count);
    }

    void moveSession(Session session, int offset) {
        int position = notebook.pageNum(session) + offset;
        if (position >= 0 && position < notebook.getNPages()) notebook.reorderChild(session, position);
    }

    Session getSession(int page) {
        return cast(Session) notebook.getNthPage(page);
    }

    Session createSession(string profileUUID, string workingDir, string command = null) {
        return new Session(gsSettings.getString("session-name"), gsSettings.getBoolean("enable-wide-handle"),
            profileUUID, workingDir, command);
    }

    void addSession(Session session) {
        Label label = new Label();
        label.setEllipsize(EllipsizeMode.End);
        label.setWidthChars(10);
        label.setMaxWidthChars(30);
        label.setHexpand(true);
        Button close = Button.newFromIconName("window-close-symbolic");
        close.setHasFrame(false);
        close.setFocusable(false);
        close.setTooltipText("Close Session");
        close.connectClicked(delegate() { confirmCloseSession(session); });
        Box tab = new Box(Orientation.Horizontal, 6);
        tab.append(label);
        tab.append(close);

        session.onChanged = delegate() {
            string name = session.displayName;
            if (label.getText() != name) label.setText(name);
            if (isSidebarShown) sidebar.updateName(session);
            if (session is currentSession) updateTitle();
        };
        session.onClose = delegate() { closeSession(session); };
        session.onDetachTerminal = delegate(Terminal terminal) { detachTerminal(session, terminal); };

        // Show the new session instead
        showSidebar(false);
        int page = notebook.appendPage(session, tab);
        notebook.setTabReorderable(session, true);
        session.onChanged();
        onSessionsChanged();
        notebook.setCurrentPage(page);
        session.focusRestore();
    }

    void detachTerminal(Session session, Terminal terminal) {
        // It already has its own window
        if (session.terminalCount == 1 && notebook.getNPages() == 1) return;
        string name = session.sessionName;
        session.takeTerminal(terminal);
        new AppWindow(getApplication(), new Session(name, gsSettings.getBoolean("enable-wide-handle"), terminal)).present();
    }

    void detachSession(Session session) {
        // It already has its own window
        if (notebook.getNPages() == 1) return;
        showSidebar(false);
        notebook.removePage(notebook.pageNum(session));
        onSessionsChanged();
        new AppWindow(getApplication(), session).present();
    }

    Button createHeaderButton(string icon, string tooltip, string action) {
        Button button = Button.newFromIconName(icon);
        button.setFocusOnClick(false);
        button.setTooltipText(tooltip);
        button.setActionName(action);
        return button;
    }

    HeaderBar createHeaderBar() {
        Menu menu = new Menu();
        menu.append("New Window", "win.new-window");
        Menu fileMenu = new Menu();
        fileMenu.append("Open Session…", "win.session-open");
        fileMenu.append("Save Session", "win.session-save");
        fileMenu.append("Save Session As…", "win.session-save-as");
        menu.appendSection(null, fileMenu);
        Menu sessionMenu = new Menu();
        sessionMenu.append("Rename Session…", "win.session-name");
        sessionMenu.append("Synchronize Input", "win.session-synchronize-input");
        sessionMenu.append("Close Session", "win.session-close");
        menu.appendSection(null, sessionMenu);
        Menu applicationMenu = new Menu();
        applicationMenu.append("Preferences", "app.preferences");
        menu.appendSection(null, applicationMenu);
        MenuButton menuButton = new MenuButton();
        menuButton.setIconName("open-menu-symbolic");
        menuButton.setTooltipText("Menu");
        menuButton.setFocusOnClick(false);
        menuButton.setMenuModel(menu);
        menuButton.getPopover().connectClosed(delegate() {
            // After the menu gave the focus back to the button
            runWhenIdle({
                Session session = currentSession;
                if (session !is null && !isSidebarShown) session.focusRestore();
            });
        });

        HeaderBar header = new HeaderBar();
        if (sidebar is null) {
            header.packStart(createHeaderButton("tab-new-symbolic", "New Session", "win.new-session"));
        } else {
            Box sessionButtons = new Box(Orientation.Horizontal, 0);
            sessionButtons.addCssClass("linked");
            sessionButtons.append(createSidebarButton());
            sessionButtons.append(createHeaderButton("list-add-symbolic", "New Session", "win.new-session"));
            header.packStart(sessionButtons);
        }
        header.packStart(createHeaderButton("tilix-add-horizontal-symbolic", "Split Right", "win.session-add-right"));
        header.packStart(createHeaderButton("tilix-add-vertical-symbolic", "Split Down", "win.session-add-down"));
        header.packEnd(menuButton);
        return header;
    }

    /// Shows the position of the session and opens the sidebar
    Widget createSidebarButton() {
        sessionPosition = new Label();
        Box content = new Box(Orientation.Horizontal, 6);
        content.append(sessionPosition);
        content.append(Image.newFromIconName("pan-down-symbolic"));
        ToggleButton button = new ToggleButton();
        button.setChild(content);
        button.setFocusOnClick(false);
        button.setTooltipText("View Sessions");
        button.setActionName("win.win-view-sidebar");

        EventControllerScroll scroll = new EventControllerScroll(
            EventControllerScrollFlags.Vertical | EventControllerScrollFlags.Discrete);
        scroll.connectScroll(delegate bool(double dx, double dy) {
            if (dy != 0) switchSession(dy > 0 ? 1 : -1);
            return true;
        });
        button.addController(scroll);
        return button;
    }

    /// Puts the sidebar on top of the sessions and returns the widget that contains both
    Widget createSidebar() {
        sidebar = new SideBar();
        sidebar.setOnRight(gsSettings.getBoolean("sidebar-on-right"));
        sidebar.onDismiss = delegate() { showSidebar(false); };
        sidebar.onSelected = delegate(Session session) {
            showSidebar(false);
            notebook.setCurrentPage(notebook.pageNum(session));
        };
        sidebar.onClose = &confirmCloseSession;
        sidebar.onReorder = delegate(Session source, Session target) {
            notebook.reorderChild(source, notebook.pageNum(target));
        };
        sidebar.onDetach = &detachSession;
        sidebarBackdrop = new SideBarBackdrop({ showSidebar(false); });

        Overlay overlay = new Overlay();
        overlay.setChild(notebook);
        overlay.addOverlay(sidebarBackdrop);
        overlay.addOverlay(sidebar);
        return overlay;
    }

    @property bool isSidebarShown() {
        return sidebar !is null && sidebar.getRevealChild();
    }

    void showSidebar(bool show) {
        if (sidebar is null || show == isSidebarShown) return;
        sidebarAction.setState(new Variant(show));
        sidebarBackdrop.setVisible(show);
        if (show) {
            currentSession.updatePreview();
            sidebar.setRevealChild(true);
            updateSidebar();
        } else {
            sidebar.setRevealChild(false);
            if (currentSession !is null) currentSession.focusRestore();
        }
    }

    void updateSidebar() {
        Session[] sessions;
        foreach (i; 0 .. notebook.getNPages()) sessions ~= getSession(i);
        sidebar.update(sessions, currentSession, notebook.getWidth(), notebook.getHeight());
        sidebar.focusSelected();
    }

    /// For when sessions were added, removed or moved
    void onSessionsChanged() {
        if (sidebar is null) notebook.setShowTabs(notebook.getNPages() > 1);
        else if (isSidebarShown && notebook.getNPages() > 0) updateSidebar();
        updateTitle();
    }

    /// Places the header bar and the sessions as chosen in the preferences
    void createUI() {
        notebook = new Notebook();
        notebook.setShowBorder(false);
        notebook.setScrollable(true);
        // Keyboard input belongs in the terminals
        notebook.setFocusable(false);
        // Hidden sessions can't be drawn, so this has to happen before the switch
        notebook.connectSwitchPage(delegate(Widget page, uint index) {
            if (sidebar !is null && currentSession !is null) currentSession.updatePreview();
        });
        notebook.connectSwitchPage(delegate(Widget page, uint index) { onSessionSwitched(); }, Yes.After);
        notebook.connectPageReordered(delegate(Widget page, uint index) { onSessionsChanged(); });

        Widget content = notebook;
        // Tabs are shown once there are several
        notebook.setShowTabs(false);
        if (!gsSettings.getBoolean("use-tabs")) content = createSidebar();
        content.setVexpand(true);

        if (quake !is null && quake.isPlaced) {
            quakeHeader = createHeaderBar();
            quakeHeader.addCssClass("tilix-toolbar");
            quakeHeader.setShowTitleButtons(false);
            Box box = new Box(Orientation.Vertical, 0);
            box.addCssClass("tilix-quake-frame");
            box.append(quakeHeader);
            box.append(content);
            setChild(box);
            applyPreference("quake-hide-headerbar");
            return;
        }

        final switch (cast(WindowStyle) gsSettings.getEnum("window-style")) {
            case WindowStyle.NORMAL:
                setTitlebar(createHeaderBar());
                setChild(content);
                break;
            case WindowStyle.DISABLE_CSD:
                HeaderBar header = createHeaderBar();
                header.addCssClass("tilix-toolbar");
                header.setShowTitleButtons(false);
                // The decoration already shows the title
                header.setTitleWidget(new Label());
                Box box = new Box(Orientation.Vertical, 0);
                box.append(header);
                box.append(content);
                setChild(box);
                break;
            case WindowStyle.DISABLE_CSD_HIDE_TOOLBAR:
                setChild(content);
                break;
            case WindowStyle.BORDERLESS:
                setDecorated(false);
                setChild(content);
                break;
        }
    }

    void closeSession(Session session) {
        string profileUUID, workingDir;
        bool last = notebook.getNPages() == 1;
        if (last && session.activeTerminal !is null) {
            profileUUID = session.activeTerminal.profileUUID;
            workingDir = session.activeTerminal.currentDirectory;
        }
        session.shutdown();
        notebook.removePage(notebook.pageNum(session));
        onSessionsChanged();
        if (!last) return;
        if (gsSettings.getBoolean("close-with-last-session")) {
            close();
        } else {
            addSession(createSession(profileUUID, workingDir));
        }
    }

    /// Calls the delegate if nothing runs in the session or the user wants to end it
    void confirmProcesses(string[] processes, string message, void delegate() onAccept) {
        if (processes.length == 0 || !gsSettings.getBoolean("prompt-on-close-process")) {
            onAccept();
            return;
        }
        confirm(this, message, "Still running: " ~ processes.join(", "), "Close", onAccept);
    }

    void confirmCloseTerminal(Session session) {
        Terminal terminal = session.activeTerminal;
        string process = terminal.runningProcess;
        confirmProcesses(process.length > 0 ? [process] : [], "Close the terminal?", {
            // It can have exited while the dialog was open
            if (!terminal.isClosed) session.closeTerminal(terminal);
        });
    }

    void confirmCloseSession(Session session) {
        confirmProcesses(session.getRunningProcesses(), "Close the session?", {
            if (session.activeTerminal !is null) closeSession(session);
        });
    }

    /// Returns true to keep the window open
    bool onCloseRequest() {
        if (!closeConfirmed) {
            void delegate() onAccept = {
                closeConfirmed = true;
                close();
            };
            string[] processes;
            foreach (i; 0 .. notebook.getNPages()) processes ~= getSession(i).getRunningProcesses();
            if (processes.length > 0 && gsSettings.getBoolean("prompt-on-close-process")) {
                confirmProcesses(processes, "Close the window?", onAccept);
                return true;
            }
            if (processes.length == 0 && notebook.getNPages() > 1 && gsSettings.getBoolean("prompt-on-close")) {
                confirm(this, "Close the window?", "There are multiple sessions open.", "Close", onAccept);
                return true;
            }
        }
        signalHandlerDisconnect(gsSettings, settingsHandler);
        if (sidebar !is null) sidebar.clear();
        foreach (i; 0 .. notebook.getNPages()) getSession(i).shutdown();
        return false;
    }

    FileDialog createFileDialog(string title) {
        FileFilter json = new FileFilter();
        json.setName("JSON");
        json.addPattern("*.json");
        FileFilter all = new FileFilter();
        all.setName("All Files");
        all.addPattern("*");
        ListStore filters = new ListStore(FileFilter._getGType());
        filters.append(json);
        filters.append(all);

        FileDialog dialog = new FileDialog();
        dialog.setTitle(title);
        dialog.setFilters(filters);
        return dialog;
    }

    void chooseSessionToOpen() {
        FileDialog dialog = createFileDialog("Open Session");
        Window parent = quake is null ? this : quake.setFileDialogOpen(true);
        dialog.open(parent, null, delegate(ObjectWrap source, AsyncResult result) {
            if (quake !is null) quake.setFileDialogOpen(false);
            try {
                File file = dialog.openFinish(result);
                if (file !is null) openSession(file.getPath());
            } catch (ErrorWrap e) {
                // Also thrown if the user cancels
                infof("No session opened: %s", e.msg);
            }
        });
    }

    /// Returns false after showing an error if that is not possible
    bool openSession(string filename) {
        try {
            JSONValue value = parseJSON(readText(filename));
            Session session = new Session(value, gsSettings.getBoolean("enable-wide-handle"));
            session.filename = filename;
            if (notebook.getNPages() == 0 && "width" in value && "height" in value) {
                setDefaultSize(value["width"].get!int, value["height"].get!int);
            }
            addSession(session);
            return true;
        } catch (Exception e) {
            errorf("Could not open session %s: %s", filename, e.msg);
            showError(this, "Could not open the session", filename ~ "\n" ~ e.msg);
            return false;
        }
    }

    void saveSession(Session session, bool chooseFile) {
        if (session.filename.length > 0 && !chooseFile) {
            writeSession(session, session.filename);
            return;
        }
        FileDialog dialog = createFileDialog("Save Session");
        if (session.filename.length > 0) {
            dialog.setInitialFile(File.newForPath(session.filename));
        } else {
            dialog.setInitialName(session.displayName.replace("/", "-") ~ ".json");
        }
        Window parent = quake is null ? this : quake.setFileDialogOpen(true);
        dialog.save(parent, null, delegate(ObjectWrap source, AsyncResult result) {
            if (quake !is null) quake.setFileDialogOpen(false);
            try {
                File file = dialog.saveFinish(result);
                if (file !is null) writeSession(session, file.getPath());
            } catch (ErrorWrap e) {
                infof("Session not saved: %s", e.msg);
            }
        });
    }

    void writeSession(Session session, string filename) {
        // Closed while the dialog was open
        if (session.activeTerminal is null) return;
        try {
            write(filename, session.serialize().toPrettyString());
            session.filename = filename;
        } catch (Exception e) {
            errorf("Could not save session %s: %s", filename, e.msg);
            showError(this, "Could not save the session", e.msg);
        }
    }

    void onSessionSwitched() {
        Session session = currentSession;
        if (session is null || session.activeTerminal is null) return;
        synchronizeInputAction.setState(new Variant(session.synchronizeInput));
        if (isSidebarShown) updateSidebar();
        else session.focusRestore();
        updateTitle();
    }

    void updateTitle() {
        Session session = currentSession;
        if (session is null || session.activeTerminal is null) return;
        if (sessionPosition !is null) {
            sessionPosition.setText(text(notebook.getCurrentPage() + 1, " / ", notebook.getNPages()));
        }
        string title = gsSettings.getString("app-title")
            .replace("${appName}", APPLICATION_NAME)
            .replace("${sessionNumber}", (notebook.getCurrentPage() + 1).to!string)
            .replace("${sessionCount}", notebook.getNPages().to!string)
            .replace("${sessionName}", session.sessionName);
        title = session.getDisplayText(title);
        if (getTitle() != title) setTitle(title);
    }

    void applyPreference(string key) {
        switch (key) {
            case "app-title":
                updateTitle();
                break;
            case "tab-position", "quake-tab-position":
                // The values in the schema match those of GTK
                string positionKey = quake is null ? "tab-position" : "quake-tab-position";
                notebook.setTabPos(cast(PositionType) gsSettings.getEnum(positionKey));
                break;
            case "quake-hide-headerbar":
                if (quakeHeader !is null) {
                    quakeHeader.setVisible(!gsSettings.getBoolean(key)
                        && gsSettings.getEnum("window-style") < WindowStyle.DISABLE_CSD_HIDE_TOOLBAR);
                }
                break;
            case "sidebar-on-right":
                if (sidebar !is null) sidebar.setOnRight(gsSettings.getBoolean(key));
                break;
            case "enable-wide-handle":
                foreach (i; 0 .. notebook.getNPages()) getSession(i).setWideHandle(gsSettings.getBoolean(key));
                break;
            default:
                if (quake !is null) quake.applyPreference(key);
                break;
        }
    }

    @property Session currentSession() {
        return getSession(notebook.getCurrentPage());
    }

    /// Creates a window without sessions, which has to get one right away
    this(Application application, bool isQuake = false) {
        super(application);
        setTitle(APPLICATION_NAME);
        // F10 would open a menu instead of reaching the program in the terminal
        setHandleMenubarAccel(false);
        gsSettings = new Settings(SETTINGS_ID);
        settingsHandler = gsSettings.connectChanged(null, delegate(string key) { applyPreference(key); });
        if (isQuake) quake = new Quake(this, gsSettings);
        createActions();
        createUI();
        applyPreference("tab-position");
        connectCloseRequest(&onCloseRequest);
    }

public:

    /// Create a window for an existing session
    this(Application application, Session session) {
        this(application);
        addSession(session);
    }

    /**
     * Params:
     *  application = The application
     *  workingDir = Directory to start the terminal in
     *  command = Command to run in the terminal instead of the shell, or null
     *  sessionFiles = Saved sessions to open instead of a new one
     *  isQuake = Whether to create a Quake window, use toggleQuake instead of present to show it
     */
    this(Application application, string workingDir, string command = null, string[] sessionFiles = null,
            bool isQuake = false) {
        this(application, isQuake);
        foreach (file; sessionFiles) openSession(file);
        if (notebook.getNPages() == 0) addSession(createSession(null, workingDir, command));
    }

    @property bool isQuake() {
        return quake !is null;
    }

    /// Shows or hides a Quake window
    void toggleQuake() {
        quake.toggle();
        if (getVisible() && !isSidebarShown) currentSession.focusRestore();
    }
}

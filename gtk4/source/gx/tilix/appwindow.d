/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.appwindow;

import std.array : join, replace;
import std.conv : to;
import std.experimental.logger;
import std.file : readText, write;
import std.json;
import std.typecons : Yes;

import gid.core.basictypes : gulong;
import gid.gio.async_result : AsyncResult;
import gid.gio.file : File;
import gid.gio.list_store : ListStore;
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
import gid.gtk.file_dialog : FileDialog;
import gid.gtk.file_filter : FileFilter;
import gid.gtk.label : Label;
import gid.gtk.notebook : Notebook;
import gid.gtk.types : Orientation, PositionType;
import gid.gtk.widget : Widget;
import gid.pango.types : EllipsizeMode;

import gx.tilix.dialogs;
import gx.tilix.preferences;
import gx.tilix.session;
import gx.tilix.terminal.terminal;

private enum APPLICATION_NAME = "Tilix";

/**
 * Application window with sessions, which are shown as tabs if there are several.
 */
class AppWindow : ApplicationWindow {

private:
    Notebook notebook;
    Settings gsSettings;
    gulong settingsHandler;
    SimpleAction synchronizeInputAction;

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
            if (isFullscreen()) unfullscreen();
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
            if (session is currentSession) updateTitle();
        };
        session.onClose = delegate() { closeSession(session); };

        int page = notebook.appendPage(session, tab);
        notebook.setTabReorderable(session, true);
        session.onChanged();
        notebook.setShowTabs(notebook.getNPages() > 1);
        notebook.setCurrentPage(page);
        session.focusRestore();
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
        notebook.setShowTabs(notebook.getNPages() > 1);
        if (!last) {
            updateTitle();
        } else if (gsSettings.getBoolean("close-with-last-session")) {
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
        dialog.open(this, null, delegate(ObjectWrap source, AsyncResult result) {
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
        dialog.save(this, null, delegate(ObjectWrap source, AsyncResult result) {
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
        session.focusRestore();
        updateTitle();
    }

    void updateTitle() {
        Session session = currentSession;
        if (session is null || session.activeTerminal is null) return;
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
            case "tab-position":
                // The values in the schema match those of GTK
                notebook.setTabPos(cast(PositionType) gsSettings.getEnum(key));
                break;
            case "enable-wide-handle":
                foreach (i; 0 .. notebook.getNPages()) getSession(i).setWideHandle(gsSettings.getBoolean(key));
                break;
            default:
                break;
        }
    }

    @property Session currentSession() {
        return getSession(notebook.getCurrentPage());
    }

public:

    /**
     * Params:
     *  application = The application
     *  workingDir = Directory to start the terminal in
     *  command = Command to run in the terminal instead of the shell, or null
     *  sessionFiles = Saved sessions to open instead of a new one
     */
    this(Application application, string workingDir, string command = null, string[] sessionFiles = null) {
        super(application);
        setTitle(APPLICATION_NAME);
        createActions();

        notebook = new Notebook();
        notebook.setShowBorder(false);
        notebook.setScrollable(true);
        // Keyboard input belongs in the terminals
        notebook.setFocusable(false);
        notebook.connectSwitchPage(delegate(Widget page, uint index) { onSessionSwitched(); }, Yes.After);
        notebook.connectPageReordered(delegate(Widget page, uint index) { updateTitle(); });
        setChild(notebook);

        gsSettings = new Settings(SETTINGS_ID);
        settingsHandler = gsSettings.connectChanged(null, delegate(string key) { applyPreference(key); });
        applyPreference("tab-position");
        connectCloseRequest(&onCloseRequest);

        foreach (file; sessionFiles) openSession(file);
        if (notebook.getNPages() == 0) addSession(createSession(null, workingDir, command));
    }
}

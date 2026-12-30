/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.appwindow;

import gid.gio.simple_action : SimpleAction;
import gid.glib.variant : Variant;
import gid.gtk.application : Application;
import gid.gtk.application_window : ApplicationWindow;

import gx.tilix.terminal.terminal;

/**
 * Application window, for now with a single terminal
 */
class AppWindow : ApplicationWindow {

private:
    Terminal terminal;

    void addWindowAction(string name, void delegate() callback) {
        SimpleAction action = new SimpleAction(name);
        action.connectActivate(delegate(Variant parameter) { callback(); });
        addAction(action);
    }

    void createActions() {
        addWindowAction("new-window", {
            new AppWindow(getApplication(), terminal.currentDirectory).present();
        });
        addWindowAction("fullscreen", {
            if (isFullscreen()) unfullscreen();
            else fullscreen();
        });
        addWindowAction("copy", { terminal.copy(); });
        addWindowAction("copy-as-html", { terminal.copyAsHtml(); });
        addWindowAction("paste", { terminal.paste(); });
        addWindowAction("paste-primary", { terminal.pastePrimary(); });
        addWindowAction("select-all", { terminal.selectAll(); });
        addWindowAction("reset", { terminal.reset(false); });
        addWindowAction("reset-and-clear", { terminal.reset(true); });
        addWindowAction("zoom-in", { terminal.zoomIn(); });
        addWindowAction("zoom-out", { terminal.zoomOut(); });
        addWindowAction("zoom-normal", { terminal.zoomNormal(); });
    }

public:

    this(Application application, string workingDir, string command = null) {
        super(application);
        setTitle("Tilix");
        createActions();

        terminal = new Terminal();
        terminal.onTitleChanged = delegate(string title) {
            setTitle(title.length > 0 ? title : "Tilix");
        };
        terminal.onClose = delegate() { close(); };
        setChild(terminal);
        terminal.spawn(workingDir, command);
        terminal.focusTerminal();
    }
}

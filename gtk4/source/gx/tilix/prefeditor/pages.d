/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * The pages with settings that are not part of a profile. Settings that don't have an effect yet are left out.
 */
module gx.tilix.prefeditor.pages;

import std.conv : to;

import gid.gdk.display : Display;
import gid.gdk.monitor : MonitorWrap;
import gid.gio.list_model : ListModel;
import gid.gtk.drop_down : DropDown;
import gid.gtk.label : Label;
import gid.gtk.string_list : StringList;
import gid.gtk.types : Align;
import gid.gtk.widget : Widget;

import gx.tilix.layershell : isLayerShellSupported;
import gx.tilix.prefeditor.form;
import gx.tilix.util : isX11;

Widget createGlobalPage(SettingsBinder binder) {
    Form form = new Form(binder);
    form.addHeading("Behavior");
    form.addCheck("Close terminal by clicking middle mouse button on title", "middle-click-close");
    form.addCheck("Close window when last session is closed", "close-with-last-session");
    form.addHeading("Confirmations");
    form.addCheck("Ask before closing a window with several sessions", "prompt-on-close");
    form.addCheck("Ask before closing terminals with running processes", "prompt-on-close-process");
    form.addCheck("Ask before deleting a profile", "prompt-on-delete-profile");
    return form.createPage();
}

Widget createAppearancePage(SettingsBinder binder) {
    Form form = new Form(binder);
    form.addRow("Theme variant", binder.createChoice(["Default", "Light", "Dark"], "theme-variant"));
    form.addRow("Terminal title style", binder.createChoice(["Normal", "Small", "None"], "terminal-title-style"));
    form.addRow("Default session name", binder.createTitle("session-name", sessionVariables));
    form.addRow("Application title", binder.createTitle("app-title", windowVariables));
    form.addCheck("Show the terminal title even if it's the only terminal", "terminal-title-show-when-single");
    form.addCheck("Use a wide handle for splitters", "enable-wide-handle");
    form.addCheck("Place the sidebar on the right", "sidebar-on-right");

    form.addHeading("Windows");
    form.addRow("Window style",
        binder.createChoice(["Normal", "Disable CSD", "Disable CSD, hide toolbar", "Borderless"], "window-style"));
    form.addCheck("Use tabs instead of sidebar", "use-tabs");
    form.addNote("The style and the use of tabs only change for new windows");
    DropDown tabPosition = createTabPosition(binder, "tab-position");
    binder.bindSensitive(tabPosition, "use-tabs");
    form.addRow("Tab position", tabPosition);
    return form.createPage();
}

private DropDown createTabPosition(SettingsBinder binder, string key) {
    return binder.createChoice(["Left", "Right", "Top", "Bottom"], key);
}

/**
 * Params:
 *  binder = Binder for the settings
 *  updateMonitors = Set to a function that has to be called when the page is shown
 */
Widget createQuakePage(SettingsBinder binder, out void delegate() updateMonitors) {
    Form form = new Form(binder);
    bool x11 = isX11();
    bool placed = x11 || isLayerShellSupported();
    if (!placed) {
        form.addNote("A regular window is used because the compositor doesn't support the layer shell protocol or "
            ~ "gtk4-layer-shell is not installed. Most of these settings have no effect then.");
    }
    form.addHeading("Size");
    form.addRow("Height percent", binder.createInteger("quake-height-percent", 10, 100));
    form.addRow("Width percent", binder.createInteger("quake-width-percent", 10, 100));
    form.addRow("Alignment", binder.createChoice(["Left", "Center", "Right"], "quake-alignment"));
    form.addRow("Window position", binder.createChoice(["Top", "Bottom"], "quake-window-position"));
    form.addRow("Tab position", createTabPosition(binder, "quake-tab-position"));

    form.addHeading("Options");
    if (x11) {
        form.addCheck("Show terminal on all workspaces", "quake-show-on-all-workspaces");
        form.addCheck("Always keep window on top", "quake-keep-on-top");
    }
    form.addCheck("Hide the toolbar of the window", "quake-hide-headerbar");
    form.addCheck("Hide window when focus is lost", "quake-hide-lose-focus");
    Widget delay = binder.createInteger("quake-hide-lose-focus-delay", 0, 5000, 50);
    binder.bindSensitive(delay, "quake-hide-lose-focus");
    form.addRow("Delay hiding window by (ms)", delay);

    form.addCheck("Display terminal on active monitor", "quake-active-monitor");
    // Filled when the page is shown
    DropDown monitor = DropDown.newFromStrings([]);
    int monitors;
    monitor.setHalign(Align.Start);
    binder.bindSensitive(monitor, "quake-active-monitor", false);
    void select() {
        int index = binder.settings.getInt("quake-specific-monitor");
        // The first item is used for everything that is not a monitor
        monitor.setSelected(index >= 0 && index + 1 < monitors ? index + 1 : 0);
    }

    updateMonitors = {
        ListModel model = Display.getDefault().getMonitors();
        string[] names = ["Automatic"];
        foreach (i; 0 .. model.getNItems()) {
            string connector = (cast(MonitorWrap) model.getItem(i)).getConnector();
            names ~= "Monitor " ~ (i + 1).to!string ~ (connector.length > 0 ? " (" ~ connector ~ ")" : "");
        }
        // Keeps the setting if the monitor is currently missing
        binder.withoutStoring({
            monitors = cast(int) names.length;
            monitor.setModel(new StringList(names));
            select();
        });
    };
    binder.onLoad(["quake-specific-monitor"], &select);
    monitor.connectNotify("selected", delegate() {
        binder.store({ binder.settings.setInt("quake-specific-monitor", cast(int) monitor.getSelected() - 1); });
    });
    form.addRow("Display on specific monitor", monitor);
    return form.createPage();
}

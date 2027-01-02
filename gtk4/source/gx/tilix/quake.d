/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Quake mode, a window at the edge of the screen that a command shows and hides
 */
module gx.tilix.quake;

import std.experimental.logger;
import std.typecons : Yes;

import gid.gdk.display : Display;
import gid.gdk.monitor : MonitorWrap;
import gid.gdk.rectangle : Rectangle;
import gid.gio.application : GioApplication = Application;
import gid.gio.list_model : ListModel;
import gid.gio.settings : Settings;
import gid.glib.global : timeoutAdd;
import gid.glib.types : PRIORITY_DEFAULT, SOURCE_REMOVE;
import gid.gtk.application : Application;
import gid.gtk.window : Window;
import gid.gtk4layershell.global : setAnchor, setExclusiveZone, setKeyboardMode, setLayer;
import gid.gtk4layershell.types : Edge, KeyboardMode, Layer;

import gx.tilix.layershell;
import gx.tilix.util;
import gx.tilix.x11;

/**
 * Area of a Quake window
 *
 * Params:
 *  screen = Available area of the monitor
 *  widthPercent = Width relative to the available one
 *  heightPercent = Height relative to the available one
 *  alignment = Where to put it horizontally: left, center or right
 *  bottom = Whether to put it at the bottom instead of the top
 */
Rectangle getQuakeArea(Rectangle screen, int widthPercent, int heightPercent, string alignment, bool bottom) {
    Rectangle area = screen;
    area.width = screen.width * widthPercent / 100;
    area.height = screen.height * heightPercent / 100;
    if (alignment == "center") area.x += (screen.width - area.width) / 2;
    else if (alignment == "right") area.x += screen.width - area.width;
    if (bottom) area.y += screen.height - area.height;
    return area;
}

unittest {
    // The second monitor with a panel at the top
    Rectangle screen = Rectangle(1000, 30, 800, 600);
    assert(getQuakeArea(screen, 100, 40, "center", false) == Rectangle(1000, 30, 800, 240));
    assert(getQuakeArea(screen, 50, 40, "left", false) == Rectangle(1000, 30, 400, 240));
    assert(getQuakeArea(screen, 50, 40, "center", true) == Rectangle(1200, 390, 400, 240));
    assert(getQuakeArea(screen, 50, 100, "right", true) == Rectangle(1400, 30, 400, 600));
}

/// Whether the window used last, which can be one that is being created, is a Quake window
bool isQuakeActive() {
    Application application = cast(Application) GioApplication.getDefault();
    Window window = application is null ? null : application.getActiveWindow();
    return window !is null && window.hasCssClass(CSS_CLASS);
}

private enum CSS_CLASS = "tilix-quake";

/**
 * Makes a window behave as a Quake window. Where it can't be placed it stays a regular one that can be hidden.
 */
class Quake {

private:
    enum Placement { NONE, X11, LAYER_SHELL }

    Window window;
    Settings gsSettings;
    Placement placement;

    // Layer surfaces don't have that state
    bool layerFullscreen;

    // What to bring back when the window is shown again
    bool restoreFullscreen;
    Window[] hiddenDialogs;

    // Whether a file dialog is open, which can belong to another process
    bool fileDialogOpen;

    // Increased to cancel hiding the window after it lost the focus
    int focusChanges;

    MonitorWrap getConfiguredMonitor() {
        if (gsSettings.getBoolean("quake-active-monitor")) return null;
        ListModel monitors = Display.getDefault().getMonitors();
        int index = gsSettings.getInt("quake-specific-monitor");
        if (index < 0 || index >= monitors.getNItems()) return null;
        return cast(MonitorWrap) monitors.getItem(index);
    }

    Rectangle getArea(Rectangle screen) {
        return getQuakeArea(screen, gsSettings.getInt("quake-width-percent"), gsSettings.getInt("quake-height-percent"),
            gsSettings.getString("quake-alignment"), gsSettings.getString("quake-window-position") == "bottom");
    }

    MonitorWrap getX11Monitor() {
        MonitorWrap monitor = getConfiguredMonitor();
        if (monitor !is null) return monitor;
        ListModel monitors = Display.getDefault().getMonitors();
        if (gsSettings.getBoolean("quake-active-monitor")) {
            int x, y;
            getPointerPosition(window, x, y);
            foreach (i; 0 .. monitors.getNItems()) {
                MonitorWrap candidate = cast(MonitorWrap) monitors.getItem(i);
                Rectangle area;
                candidate.getGeometry(area);
                if (x >= area.x && x < area.x + area.width && y >= area.y && y < area.y + area.height) return candidate;
            }
        }
        monitor = getPrimaryMonitor();
        return monitor !is null ? monitor : cast(MonitorWrap) monitors.getItem(0);
    }

    void layoutX11() {
        if (window.isFullscreen()) return;
        MonitorWrap monitor = getX11Monitor();
        if (monitor is null) return;
        Rectangle area = getArea(getWorkArea(monitor));
        window.setDefaultSize(area.width, area.height);
        moveResize(window, area);
    }

    /// The compositor places the window depending on the edges it is attached to
    void layoutLayerShell() {
        MonitorWrap monitor = getConfiguredMonitor();
        setLayerShellMonitor(window, monitor);
        // If the compositor chooses the monitor, it is only known once the window is visible
        if (monitor is null) monitor = getWindowMonitor(window);
        if (monitor is null) monitor = cast(MonitorWrap) Display.getDefault().getMonitors().getItem(0);
        if (monitor is null) return;
        Rectangle screen;
        monitor.getGeometry(screen);
        Rectangle area = getArea(screen);

        string alignment = gsSettings.getString("quake-alignment");
        bool bottom = gsSettings.getString("quake-window-position") == "bottom";
        bool fillWidth = layerFullscreen || area.width == screen.width;
        bool fillHeight = layerFullscreen || area.height == screen.height;
        // Opposite edges stretch the window, without any it is centered
        setAnchor(window, Edge.Left, fillWidth || alignment == "left");
        setAnchor(window, Edge.Right, fillWidth || alignment == "right");
        setAnchor(window, Edge.Top, fillHeight || !bottom);
        setAnchor(window, Edge.Bottom, fillHeight || bottom);
        // Only cover panels in fullscreen
        setExclusiveZone(window, layerFullscreen ? -1 : 0);
        // File dialogs are regular windows, they have to be above this one
        setLayer(window, fileDialogOpen ? Layer.Bottom : layerFullscreen ? Layer.Overlay : Layer.Top);
        setKeyboardMode(window, fileDialogOpen ? KeyboardMode.None : KeyboardMode.Exclusive);
        window.setDefaultSize(area.width, area.height);
    }

    void layout() {
        final switch (placement) {
            case Placement.NONE:
                break;
            case Placement.X11:
                if (window.getRealized()) layoutX11();
                break;
            case Placement.LAYER_SHELL:
                layoutLayerShell();
                break;
        }
    }

    void updateX11State() {
        if (placement != Placement.X11 || !window.getMapped()) return;
        setWindowState(window, "_NET_WM_STATE_ABOVE", gsSettings.getBoolean("quake-keep-on-top"));
        setOnAllWorkspaces(window, gsSettings.getBoolean("quake-show-on-all-workspaces"));
    }

    Window[] getDialogs() {
        Window[] dialogs;
        foreach (widget; Window.listToplevels()) {
            Window dialog = cast(Window) widget;
            if (dialog !is null && dialog.getVisible() && dialog.getTransientFor() is window) dialogs ~= dialog;
        }
        return dialogs;
    }

    void hide() {
        // They would stay on the screen
        hiddenDialogs = getDialogs();
        foreach (dialog; hiddenDialogs) dialog.setVisible(false);
        // GTK forgets this when the window is hidden
        restoreFullscreen = placement != Placement.LAYER_SHELL && window.isFullscreen();
        window.setVisible(false);
    }

    void onActiveChanged() {
        int change = ++focusChanges;
        if (window.isActive() || !gsSettings.getBoolean("quake-hide-lose-focus")) return;
        timeoutAdd(PRIORITY_DEFAULT, gsSettings.getInt("quake-hide-lose-focus-delay"), delegate() {
            if (change == focusChanges && window.getVisible() && !fileDialogOpen && getDialogs().length == 0) hide();
            return SOURCE_REMOVE;
        });
    }

public:

    /// Has to be created before the window is shown
    this(Window window, Settings gsSettings) {
        this.window = window;
        this.gsSettings = gsSettings;
        window.addCssClass(CSS_CLASS);
        if (isX11()) {
            if (isX11PlacementSupported()) placement = Placement.X11;
        } else if (isLayerShellSupported()) {
            placement = Placement.LAYER_SHELL;
        }

        final switch (placement) {
            case Placement.NONE:
                warning("Quake mode needs a compositor with the layer shell protocol and gtk4-layer-shell on Wayland, using a regular window");
                break;
            case Placement.X11:
                window.setDecorated(false);
                window.connectRealize(delegate() {
                    setSkipTaskbar(window);
                    layoutX11();
                }, Yes.After);
                window.connectMap(delegate() {
                    // Window managers choose a position when the window appears
                    layoutX11();
                    updateX11State();
                }, Yes.After);
                break;
            case Placement.LAYER_SHELL:
                initLayerShell(window, "tilix-quake", Layer.Top);
                window.connectRealize(delegate() {
                    window.getSurface().connectEnterMonitor(delegate() {
                        // The size depends on the monitor
                        runWhenIdle({ if (window.getMapped()) layoutLayerShell(); });
                    });
                }, Yes.After);
                layoutLayerShell();
                break;
        }
        window.connectNotify("is-active", delegate() { onActiveChanged(); });
    }

    /// Whether the window is at the edge of the screen, it has no decoration then
    @property bool isPlaced() {
        return placement != Placement.NONE;
    }

    void show() {
        layout();
        if (placement == Placement.X11) presentForced(window);
        else window.present();
        if (restoreFullscreen) window.fullscreen();
        restoreFullscreen = false;
        foreach (dialog; hiddenDialogs) dialog.present();
        hiddenDialogs = null;
    }

    void toggle() {
        if (window.getVisible()) hide();
        else show();
    }

    void toggleFullscreen() {
        if (placement == Placement.LAYER_SHELL) {
            layerFullscreen = !layerFullscreen;
            layoutLayerShell();
        } else if (window.isFullscreen()) {
            window.unfullscreen();
        } else {
            window.fullscreen();
        }
    }

    /**
     * Has to be called before and after a file dialog is shown
     *
     * Returns: The parent to use for the dialog
     */
    Window setFileDialogOpen(bool open) {
        fileDialogOpen = open;
        if (placement != Placement.LAYER_SHELL) return window;
        layoutLayerShell();
        // GTK would ask the compositor for a handle of the window to pass on, which is a fatal error for layer surfaces
        return null;
    }

    void applyPreference(string key) {
        switch (key) {
            case "quake-width-percent", "quake-height-percent", "quake-active-monitor", "quake-specific-monitor",
                    "quake-alignment", "quake-window-position":
                layout();
                break;
            case "quake-keep-on-top", "quake-show-on-all-workspaces":
                updateX11State();
                break;
            default:
                break;
        }
    }
}

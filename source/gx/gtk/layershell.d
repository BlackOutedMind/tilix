/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Minimal binding to gtk-layer-shell, which lets a GTK 3 window be placed on a
 * Wayland output using the wlr-layer-shell protocol. Regular Wayland windows
 * cannot position themselves, so this is what makes Quake mode possible there.
 *
 * The library is loaded at runtime and is optional. Use isLayerShellSupported
 * before calling anything else in this module.
 */
module gx.gtk.layershell;

import std.experimental.logger;
import std.string;

import gdk.MonitorG;

import glib.c.functions: g_get_monotonic_time;

import gobject.Signals;
import gobject.Type;

import gtk.Widget;
import gtk.Window;

import gtkc.Loader;
import gtkc.gdktypes;
import gtkc.gobjecttypes;
import gtkc.gtktypes;

import gx.gtk.util;

enum LIBRARY_LAYER_SHELL = "libgtk-layer-shell.so.0";

enum LayerShellLayer {
    BACKGROUND = 0,
    BOTTOM = 1,
    TOP = 2,
    OVERLAY = 3
}

enum LayerShellEdge {
    LEFT = 0,
    RIGHT = 1,
    TOP = 2,
    BOTTOM = 3
}

/**
 * Returns true if GTK is running on Wayland, gtk-layer-shell is installed and
 * the compositor implements the protocol (GNOME Shell, notably, does not).
 */
bool isLayerShellSupported() {
    return libraryLoaded && isWayland(null) && gtk_layer_is_supported() != 0;
}

/**
 * Turns window into a layer surface, must be called before it is mapped.
 */
void initLayerShell(Window window, string namespace, LayerShellLayer layer) {
    initLayerSurface(window.getWindowStruct(), namespace, layer);
    addTransientHook();
}

/**
 * Returns true if initLayerShell was called for the window.
 */
bool isLayerShellWindow(Window window) {
    return libraryLoaded && gtk_layer_is_layer_window(window.getWindowStruct()) != 0;
}

void setLayerShellLayer(Window window, LayerShellLayer layer) {
    gtk_layer_set_layer(window.getWindowStruct(), layer);
}

void setLayerShellAnchor(Window window, LayerShellEdge edge, bool anchor) {
    gtk_layer_set_anchor(window.getWindowStruct(), edge, anchor);
}

/**
 * Space reserved by the window. 0 keeps the window clear of panels, -1 lets it
 * extend underneath or over them.
 */
void setLayerShellExclusiveZone(Window window, int zone) {
    gtk_layer_set_exclusive_zone(window.getWindowStruct(), zone);
}

/**
 * Sets the monitor to show the window on, null lets the compositor choose which
 * is normally the focused monitor. A mapped window is remapped by this so it
 * does nothing if the monitor is unchanged.
 */
void setLayerShellMonitor(Window window, MonitorG monitor) {
    GdkMonitor* monitorStruct = (monitor is null) ? null : monitor.getMonitorGStruct();
    if (gtk_layer_get_monitor(window.getWindowStruct()) != monitorStruct) {
        gtk_layer_set_monitor(window.getWindowStruct(), monitorStruct);
    }
}

private:

enum KEYBOARD_MODE_EXCLUSIVE = 1;
enum KEYBOARD_MODE_ON_DEMAND = 2;

// First version of the protocol that supports on demand keyboard focus
enum ON_DEMAND_PROTOCOL_VERSION = 4;

__gshared bool libraryLoaded = false;
bool hookAdded = false;

void initLayerSurface(GtkWindow* window, string namespace, LayerShellLayer layer) {
    gtk_layer_init_for_window(window);
    gtk_layer_set_namespace(window, toStringz(namespace));
    gtk_layer_set_layer(window, layer);
    gtk_layer_set_keyboard_mode(window, KEYBOARD_MODE_EXCLUSIVE);
    if (gtk_layer_get_protocol_version() >= ON_DEMAND_PROTOCOL_VERSION) {
        Signals.connectData(window, "focus-in-event", cast(GCallback) &onFocusIn, null, null, cast(ConnectFlags) 0);
        Signals.connectData(window, "focus-out-event", cast(GCallback) &onFocusOut, null, null, cast(ConnectFlags) 0);
        Signals.connectData(window, "unmap", cast(GCallback) &onUnmap, null, null, cast(ConnectFlags) 0);
    }
}

/*
 * Keyboard focus handling. Exclusive focus guarantees that the user can type in
 * the window as soon as it is shown, but prevents switching to other windows. On
 * demand focus allows that, so windows are changed to it once they have the focus.
 *
 * Some compositors, Sway at least up to 1.11, take the focus away from on demand
 * windows unprompted. When that is detected exclusive focus is used from then on.
 */
bool onDemandUnreliable = false;
long onDemandTime = 0;

// Losing the focus this soon after changing to on demand (us) isn't the user's doing
enum ON_DEMAND_GRACE_PERIOD = 200_000;

extern(C) int onFocusIn(GtkWindow* window, void* event, void* data) {
    if (!onDemandUnreliable && gtk_layer_get_keyboard_mode(window) == KEYBOARD_MODE_EXCLUSIVE) {
        onDemandTime = g_get_monotonic_time();
        gtk_layer_set_keyboard_mode(window, KEYBOARD_MODE_ON_DEMAND);
    }
    return 0;
}

extern(C) int onFocusOut(GtkWindow* window, void* event, void* data) {
    if (gtk_layer_get_keyboard_mode(window) == KEYBOARD_MODE_ON_DEMAND && g_get_monotonic_time() - onDemandTime < ON_DEMAND_GRACE_PERIOD) {
        trace("Compositor does not keep focus on demand, using exclusive focus");
        onDemandUnreliable = true;
        gtk_layer_set_keyboard_mode(window, KEYBOARD_MODE_EXCLUSIVE);
    }
    return 0;
}

extern(C) void onUnmap(GtkWindow* window, void* data) {
    gtk_layer_set_keyboard_mode(window, KEYBOARD_MODE_EXCLUSIVE);
}

/**
 * Layer surfaces are stacked above all regular windows, so a dialog belonging to
 * one would open hidden behind it. The hook turns such dialogs into layer
 * surfaces as well, no matter which part of the application creates them.
 */
void addTransientHook() {
    if (hookAdded) return;
    hookAdded = true;
    Signals.addEmissionHook(Signals.lookup("realize", Widget.getType()), 0, &onRealizeHook, null, null);
}

extern(C) int onRealizeHook(GSignalInvocationHint* hint, uint paramCount, GValue* params, void* data) {
    import gobject.c.functions: g_value_get_object, g_type_check_instance_is_a;
    import gdk.c.functions: gdk_display_get_monitor_at_window, gdk_window_get_display;
    import gtk.c.functions: gtk_widget_get_window, gtk_window_get_decorated, gtk_window_get_transient_for,
        gtk_window_get_window_type, gtk_window_set_decorated;

    GTypeInstance* instance = cast(GTypeInstance*) g_value_get_object(params);
    if (g_type_check_instance_is_a(instance, Window.getType()) == 0) return 1;

    GtkWindow* window = cast(GtkWindow*) instance;
    // Menus, popovers and tooltips are positioned by gtk-layer-shell itself
    if (gtk_window_get_window_type(window) != GtkWindowType.TOPLEVEL) return 1;
    if (gtk_layer_is_layer_window(window)) return 1;

    GtkWindow* parent = gtk_window_get_transient_for(window);
    if (parent !is null && gtk_layer_is_layer_window(parent)) {
        // gtk-layer-shell removes the decorations, but dialogs have their buttons in the header bar
        int decorated = gtk_window_get_decorated(window);
        initLayerSurface(window, "tilix-dialog", LayerShellLayer.OVERLAY);
        gtk_window_set_decorated(window, decorated);
        // Open on the same monitor as the parent, which isn't necessarily the focused one
        GdkWindow* parentWindow = gtk_widget_get_window(cast(GtkWidget*) parent);
        if (parentWindow !is null) {
            gtk_layer_set_monitor(window, gdk_display_get_monitor_at_window(gdk_window_get_display(parentWindow), parentWindow));
        }
    }
    // Returning false would remove the hook
    return 1;
}

shared static this() {
    // Not an error when missing, most desktops don't need it
    try {
        Linker.loadLibrary(LIBRARY_LAYER_SHELL);
    } catch (Exception e) {
        return;
    }
    Linker.link(gtk_layer_is_supported, "gtk_layer_is_supported", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_get_protocol_version, "gtk_layer_get_protocol_version", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_init_for_window, "gtk_layer_init_for_window", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_is_layer_window, "gtk_layer_is_layer_window", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_set_namespace, "gtk_layer_set_namespace", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_set_layer, "gtk_layer_set_layer", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_set_monitor, "gtk_layer_set_monitor", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_get_monitor, "gtk_layer_get_monitor", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_set_anchor, "gtk_layer_set_anchor", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_set_exclusive_zone, "gtk_layer_set_exclusive_zone", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_set_keyboard_mode, "gtk_layer_set_keyboard_mode", LIBRARY_LAYER_SHELL);
    Linker.link(gtk_layer_get_keyboard_mode, "gtk_layer_get_keyboard_mode", LIBRARY_LAYER_SHELL);
    // Releases before 0.6 lack some of these
    libraryLoaded = Linker.getLoadFailures(LIBRARY_LAYER_SHELL).length == 0;
    if (!libraryLoaded) warningf("%s is too old, version 0.6 or later is required", LIBRARY_LAYER_SHELL);
}

__gshared extern(C) {
    int function() gtk_layer_is_supported;
    uint function() gtk_layer_get_protocol_version;
    void function(GtkWindow* window) gtk_layer_init_for_window;
    int function(GtkWindow* window) gtk_layer_is_layer_window;
    void function(GtkWindow* window, const(char)* namespace) gtk_layer_set_namespace;
    void function(GtkWindow* window, int layer) gtk_layer_set_layer;
    void function(GtkWindow* window, GdkMonitor* monitor) gtk_layer_set_monitor;
    GdkMonitor* function(GtkWindow* window) gtk_layer_get_monitor;
    void function(GtkWindow* window, int edge, int anchor) gtk_layer_set_anchor;
    void function(GtkWindow* window, int zone) gtk_layer_set_exclusive_zone;
    void function(GtkWindow* window, int mode) gtk_layer_set_keyboard_mode;
    int function(GtkWindow* window) gtk_layer_get_keyboard_mode;
}

/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Places windows on X11. GTK 4 has no functions for that, so this talks to the window manager directly.
 */
module gx.tilix.x11;

import core.stdc.config : c_long, c_ulong;
import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_NOW;

import std.experimental.logger;
import std.meta : AliasSeq;
import std.typecons : No;

import gid.gdk.c.types : GdkDisplay, GdkMonitor, GdkRectangle, GdkSurface;
import gid.gdk.display : Display;
import gid.gdk.monitor : MonitorWrap;
import gid.gdk.rectangle : Rectangle;
import gid.gobject.object : ObjectWrap;
import gid.gtk.window : Window;

/// Whether the functions needed by this module are there
bool isX11PlacementSupported() {
    static bool loaded, supported;
    if (!loaded) {
        loaded = true;
        supported = loadFunctions();
        if (!supported) warning("libX11 or the X11 support of GTK is missing");
    }
    return supported;
}

/// Part of the monitor that is not covered by panels
Rectangle getWorkArea(MonitorWrap monitor) {
    GdkRectangle area;
    gdk_x11_monitor_get_workarea(cast(GdkMonitor*) monitor._cPtr, &area);
    return Rectangle(area.x, area.y, area.width, area.height);
}

/// The monitor set as the primary one, can be null
MonitorWrap getPrimaryMonitor() {
    void* monitor = gdk_x11_display_get_primary_monitor(cast(GdkDisplay*) Display.getDefault()._cPtr);
    return ObjectWrap._getDObject!MonitorWrap(monitor, No.Take);
}

/// Position of the mouse pointer in the coordinates of GTK
void getPointerPosition(Window window, out int x, out int y) {
    XDisplay* display = xDisplay;
    c_ulong root, child;
    int windowX, windowY;
    uint mask;
    XQueryPointer(display, XDefaultRootWindow(display), &root, &child, &x, &y, &windowX, &windowY, &mask);
    int scale = window.getSurface().getScaleFactor();
    x /= scale;
    y /= scale;
}

/// Moves and resizes a window, which has to be realized
void moveResize(Window window, Rectangle area) {
    int scale = window.getSurface().getScaleFactor();
    XMoveResizeWindow(xDisplay, getXid(window), area.x * scale, area.y * scale, area.width * scale,
        area.height * scale);
    XFlush(xDisplay);
}

/// Keeps a window out of task bars, has to be realized
void setSkipTaskbar(Window window) {
    gdk_x11_surface_set_skip_taskbar_hint(getSurface(window), 1);
    gdk_x11_surface_set_skip_pager_hint(getSurface(window), 1);
}

/// Changes a state like _NET_WM_STATE_ABOVE, the window has to be mapped
void setWindowState(Window window, string state, bool enabled) {
    sendToWindowManager(window, "_NET_WM_STATE", [enabled ? 1 : 0, getAtom(state), 0, SOURCE_APPLICATION]);
}

/// Shows a window on all workspaces or only on the current one, has to be mapped
void setOnAllWorkspaces(Window window, bool enabled) {
    setWindowState(window, "_NET_WM_STATE_STICKY", enabled);
    if (enabled) sendToWindowManager(window, "_NET_WM_DESKTOP", [ALL_DESKTOPS, SOURCE_APPLICATION]);
    else gdk_x11_surface_move_to_current_desktop(getSurface(window));
}

/**
 * Shows a window and gives it the focus
 *
 * Window managers refuse that for programs the user didn't interact with last, which is the case if a global shortcut
 * runs a command that tells this process to show the window.
 */
void presentForced(Window window) {
    window.present();
    GdkSurface* surface = getSurface(window);
    uint time = gdk_x11_get_server_time(surface);
    gdk_x11_surface_set_user_time(surface, time);
    sendToWindowManager(window, "_NET_ACTIVE_WINDOW", [SOURCE_PAGER, time, 0]);
}

private:

enum SOURCE_APPLICATION = 1;
enum SOURCE_PAGER = 2;
enum c_long ALL_DESKTOPS = 0xFFFFFFFF;

enum CLIENT_MESSAGE = 33;
enum SUBSTRUCTURE_MASK = (1 << 19) | (1 << 20);

struct XDisplay;

struct XClientMessageEvent {
    int type;
    c_ulong serial;
    int sendEvent;
    XDisplay* display;
    c_ulong window;
    c_ulong messageType;
    int format;
    c_long[5] data;
}

union XEvent {
    XClientMessageEvent client;
    c_long[24] padding;
}

__gshared extern (C) {
    XDisplay* function(GdkDisplay* display) gdk_x11_display_get_xdisplay;
    GdkMonitor* function(GdkDisplay* display) gdk_x11_display_get_primary_monitor;
    void function(GdkMonitor* monitor, GdkRectangle* area) gdk_x11_monitor_get_workarea;
    c_ulong function(GdkSurface* surface) gdk_x11_surface_get_xid;
    uint function(GdkSurface* surface) gdk_x11_get_server_time;
    void function(GdkSurface* surface, uint time) gdk_x11_surface_set_user_time;
    void function(GdkSurface* surface, int skip) gdk_x11_surface_set_skip_taskbar_hint;
    void function(GdkSurface* surface, int skip) gdk_x11_surface_set_skip_pager_hint;
    void function(GdkSurface* surface) gdk_x11_surface_move_to_current_desktop;

    c_ulong function(XDisplay* display) XDefaultRootWindow;
    c_ulong function(XDisplay* display, const(char)* name, int onlyIfExists) XInternAtom;
    int function(XDisplay* display, c_ulong window, int x, int y, uint width, uint height) XMoveResizeWindow;
    int function(XDisplay* display, c_ulong window, int propagate, c_long mask, XEvent* event) XSendEvent;
    int function(XDisplay* display, c_ulong window, c_ulong* root, c_ulong* child, int* rootX, int* rootY,
        int* windowX, int* windowY, uint* mask) XQueryPointer;
    int function(XDisplay* display) XFlush;
}

bool loadFunctions() {
    void* xlib = dlopen("libX11.so.6", RTLD_NOW);
    if (xlib is null) return false;
    // GTK is already loaded, null searches everything that is
    static foreach (name; AliasSeq!("gdk_x11_display_get_xdisplay", "gdk_x11_display_get_primary_monitor",
            "gdk_x11_monitor_get_workarea", "gdk_x11_surface_get_xid", "gdk_x11_get_server_time",
            "gdk_x11_surface_set_user_time", "gdk_x11_surface_set_skip_taskbar_hint",
            "gdk_x11_surface_set_skip_pager_hint", "gdk_x11_surface_move_to_current_desktop")) {
        mixin(name ~ " = cast(typeof(" ~ name ~ ")) dlsym(null, name);");
        if (mixin(name) is null) return false;
    }
    static foreach (name; AliasSeq!("XDefaultRootWindow", "XInternAtom", "XMoveResizeWindow", "XSendEvent",
            "XQueryPointer", "XFlush")) {
        mixin(name ~ " = cast(typeof(" ~ name ~ ")) dlsym(xlib, name);");
        if (mixin(name) is null) return false;
    }
    return true;
}

@property XDisplay* xDisplay() {
    return gdk_x11_display_get_xdisplay(cast(GdkDisplay*) Display.getDefault()._cPtr);
}

GdkSurface* getSurface(Window window) {
    return cast(GdkSurface*) (cast(ObjectWrap) window.getSurface())._cPtr;
}

c_ulong getXid(Window window) {
    return gdk_x11_surface_get_xid(getSurface(window));
}

c_long getAtom(string name) {
    import std.string : toStringz;

    return XInternAtom(xDisplay, name.toStringz, 0);
}

void sendToWindowManager(Window window, string message, c_long[] data) {
    XEvent event;
    event.client.type = CLIENT_MESSAGE;
    event.client.window = getXid(window);
    event.client.messageType = getAtom(message);
    event.client.format = 32;
    event.client.data[] = 0;
    event.client.data[0 .. data.length] = data[];
    XSendEvent(xDisplay, XDefaultRootWindow(xDisplay), 0, SUBSTRUCTURE_MASK, &event);
    XFlush(xDisplay);
}

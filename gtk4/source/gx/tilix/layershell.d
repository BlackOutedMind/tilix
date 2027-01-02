/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Uses gtk4-layer-shell to place windows on Wayland, where applications can't position regular windows.
 *
 * The library is optional and loaded at runtime. Use isLayerShellSupported before anything else in this module.
 */
module gx.tilix.layershell;

import core.stdc.stdlib : getenv;
import core.sys.posix.dlfcn : dlopen, RTLD_GLOBAL, RTLD_NOW;

import std.datetime.stopwatch : AutoStart, StopWatch;
import std.experimental.logger;
import std.typecons : No, Yes;

import gid.core.loader : isLibAvailable;
import gid.gdk.monitor : MonitorWrap;
import gid.gobject.c.functions : c_g_signal_add_emission_hook, c_g_value_get_object;
import gid.gobject.c.types : GSignalInvocationHint, GValue;
import gid.gobject.global : signalLookup;
import gid.gobject.object : ObjectWrap;
import gid.gtk.box : Box;
import gid.gtk.header_bar : HeaderBar;
import gid.gtk.types : DirectionType, Orientation;
import gid.gtk.widget : Widget;
import gid.gtk.window : Window;
import gid.gtk4layershell.global;
import gid.gtk4layershell.types;

import gx.tilix.util;

/// Whether the library is installed and the compositor implements the protocol, which GNOME Shell doesn't
bool isLayerShellSupported() {
    return !isX11() && isLibAvailable("gid.gtk4layershell1") && isSupported();
}

/// Turns a window into a layer surface, has to be called before it is shown
void initLayerShell(Window window, string namespace, Layer layer) {
    initForWindow(window);
    setNamespace(window, namespace);
    setLayer(window, layer);
    setKeyboardMode(window, KeyboardMode.Exclusive);
    if (getProtocolVersion() >= ON_DEMAND_PROTOCOL_VERSION) {
        window.connectNotify("is-active", delegate() { updateKeyboardMode(window); });
        window.connectUnmap(delegate() { setKeyboardMode(window, KeyboardMode.Exclusive); });
    }
    addDialogHook();
}

/// Changes the monitor, null lets the compositor choose. That shows the window again, so only do it if necessary.
void setLayerShellMonitor(Window window, MonitorWrap monitor) {
    if (getMonitor(window) !is monitor) setMonitor(window, monitor);
}

private:

// First version of the protocol with keyboard focus on demand
enum ON_DEMAND_PROTOCOL_VERSION = 4;

// Losing the focus this soon (ms) after changing to on demand isn't the user's doing
enum ON_DEMAND_GRACE_PERIOD = 200;

/*
 * Exclusive focus guarantees that the user can type as soon as the window is shown but prevents switching to other
 * windows. Focus on demand allows that, so windows change to it once they have the focus.
 *
 * Some compositors, Sway at least up to 1.11, then take the focus away unprompted. When that happens exclusive focus
 * is used from then on.
 */
bool onDemandUnreliable;
StopWatch onDemandTime;

void updateKeyboardMode(Window window) {
    KeyboardMode mode = getKeyboardMode(window);
    if (window.isActive()) {
        if (!onDemandUnreliable && mode == KeyboardMode.Exclusive) {
            onDemandTime = StopWatch(AutoStart.yes);
            setKeyboardMode(window, KeyboardMode.OnDemand);
        }
    } else if (window.getMapped() && mode == KeyboardMode.OnDemand
            && onDemandTime.peek.total!"msecs" < ON_DEMAND_GRACE_PERIOD) {
        trace("The compositor does not keep the focus on demand, using exclusive focus");
        onDemandUnreliable = true;
        setKeyboardMode(window, KeyboardMode.Exclusive);
    }
}

/*
 * Layer surfaces are above regular windows, so dialogs would open behind the window they belong to. This turns them
 * into layer surfaces too. GTK creates some of the dialogs itself, so it has to be done for every window.
 */
void addDialogHook() {
    static bool added;
    if (added) return;
    added = true;
    c_g_signal_add_emission_hook(signalLookup("realize", Widget._getGType()), 0, &onRealize, null, null);
}

extern (C) int onRealize(GSignalInvocationHint* hint, uint count, const(GValue)* values, void* data) nothrow {
    try {
        Window window = cast(Window) ObjectWrap._getDObject!ObjectWrap(c_g_value_get_object(values), No.Take);
        if (window !is null && !isLayerWindow(window)) {
            Window parent = window.getTransientFor();
            if (parent !is null && isLayerWindow(parent)) {
                initLayerShell(window, "tilix-dialog", Layer.Overlay);
                moveTitlebar(window);
                window.connectUnmap(delegate() {
                    // Compositors don't always give the focus back to a window that has it on demand
                    if (parent.getMapped()) setKeyboardMode(parent, KeyboardMode.Exclusive);
                });
                // Not necessarily the focused one
                setLayerShellMonitor(window, getWindowMonitor(parent));
            }
        }
    } catch (Exception e) {
        // Nothing can be thrown into GTK, the dialog is a regular window then
    }
    // Keeps the hook
    return 1;
}

/**
 * Makes the title bar part of the content
 *
 * Dialogs have their buttons there, but GTK hides it because the library reports that layer surfaces are fullscreen and
 * not decorated.
 */
void moveTitlebar(Window window) {
    Widget titlebar = window.getTitlebar();
    Widget content = window.getChild();
    // Others don't have buttons there
    if (cast(HeaderBar) titlebar is null || content is null) return;

    // Removing it isn't possible anymore at this point, but replacing it is
    window.setTitlebar(new Box(Orientation.Horizontal, 0));
    window.setChild(null);
    content.setVexpand(true);
    Box box = new Box(Orientation.Vertical, 0);
    box.append(titlebar);
    box.append(content);
    window.setChild(box);

    // Otherwise the first button in the title bar gets the focus
    window.connectMap(delegate() { content.childFocus(DirectionType.TabForward); }, Yes.After);
}

/*
 * The library replaces functions of libwayland, which requires that it is loaded first. The bindings load GTK before
 * main, in the constructors of D modules. This runs even earlier, where the D runtime can't be used yet.
 */
pragma(crt_constructor) extern (C) void loadLayerShell() {
    if (getenv("WAYLAND_DISPLAY") !is null) dlopen("libgtk4-layer-shell.so.0", RTLD_NOW | RTLD_GLOBAL);
}

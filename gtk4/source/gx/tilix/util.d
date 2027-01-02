/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.util;

import std.math : round;
import std.string : fromStringz;

import gid.gdk.content_provider : ContentProvider;
import gid.gdk.display : Display;
import gid.gdk.drag : Drag;
import gid.gdk.monitor : MonitorWrap;
import gid.gdk.paintable : Paintable;
import gid.gdk.surface : Surface;
import gid.gdk.types : DragAction, DragCancelReason;
import gid.glib.global : idleAdd;
import gid.glib.types : PRIORITY_DEFAULT_IDLE, SOURCE_REMOVE;
import gid.gobject.c.functions : c_g_type_name_from_instance;
import gid.gobject.c.types : GTypeInstance;
import gid.gobject.object : ObjectWrap;
import gid.gobject.value : Value;
import gid.graphene.size : Size;
import gid.gsk.render_node : RenderNode;
import gid.gtk.drag_source : DragSource;
import gid.gtk.snapshot : Snapshot;
import gid.gtk.types : PropagationPhase;
import gid.gtk.widget : Widget;
import gid.gtk.widget_paintable : WidgetPaintable;
import gid.gtk.window : Window;

/// Whether GTK uses X11, otherwise it is Wayland
bool isX11() {
    // The bindings have no class for it
    void* display = Display.getDefault()._cPtr;
    return fromStringz(c_g_type_name_from_instance(cast(GTypeInstance*) display)) == "GdkX11Display";
}

/// The monitor that shows most of a window, null if it is not visible
MonitorWrap getWindowMonitor(Window window) {
    Surface surface = window.getSurface();
    if (surface is null || !surface.getMapped()) return null;
    return Display.getDefault().getMonitorAtSurface(surface);
}

/// For changes that are not possible from within a signal
void runWhenIdle(void delegate() callback) {
    idleAdd(PRIORITY_DEFAULT_IDLE, delegate() {
        callback();
        return SOURCE_REMOVE;
    });
}

/**
 * Takes pictures of a widget
 *
 * GTK can't draw a widget that waits for being redrawn, which is often the case for terminals. This has to exist while
 * the widget is shown, it then remembers how it looked last.
 */
class WidgetCamera {

private:
    Widget widget;
    WidgetPaintable source;

public:
    this(Widget widget) {
        this.widget = widget;
        source = new WidgetPaintable(widget);
    }

    /// Picture of the widget with its proportions kept, null if there is none
    Paintable takePicture(double width) {
        if (!widget.getMapped() || widget.getWidth() <= 0 || widget.getHeight() <= 0) return null;
        double height = round(widget.getHeight() * width / widget.getWidth());
        Snapshot snapshot = new Snapshot();
        source.getCurrentImage().snapshot(snapshot, width, height);
        RenderNode node = snapshot.toNode();
        if (node is null) return null;
        Snapshot result = new Snapshot();
        result.appendNode(node);
        Size size;
        size.width = width;
        size.height = height;
        return result.toPaintable(&size);
    }
}

/**
 * Creates the controller to drag something within the application
 *
 * Params:
 *  object = What is dragged, its class needs its own type so that only places made for it accept it
 *  createIcon = Creates the picture to show while dragging, can return null
 *  onEnd = Called after it was dropped or cancelled
 *  onDetach = Called after it was dropped where nothing accepts it
 */
DragSource createDragSource(ObjectWrap object, Paintable delegate() createIcon, void delegate() onEnd,
        void delegate() onDetach) {
    DragSource source = new DragSource();
    source.setActions(DragAction.Move);
    // There can be buttons, which would keep the event for themselves
    source.setPropagationPhase(PropagationPhase.Capture);
    source.connectPrepare(delegate ContentProvider(double x, double y) {
        // The constructor for objects uses GObject as the type
        Value value = new Value();
        value.init_(object._gType);
        value.setObject(object);
        return ContentProvider.newForValue(value);
    });
    // Not taking the drag as a parameter avoids a reference to it, see below
    source.connectDragBegin(delegate() {
        Paintable icon = createIcon();
        if (icon !is null) source.setIcon(icon, 0, 0);
    });
    source.connectDragCancel(delegate bool(Drag drag, DragCancelReason reason) {
        // Wayland doesn't tell why a drag was cancelled, GTK reports it as an error
        bool detach = reason != DragCancelReason.UserCancelled;
        runWhenIdle({
            // The picture stays on the screen for as long as the drag exists, so don't leave that to
            // the garbage collector
            destroy(drag);
            // Widgets can't be moved while they handle the signal
            if (detach) onDetach();
        });
        return detach;
    });
    source.connectDragEnd(delegate() { runWhenIdle(onEnd); });
    return source;
}

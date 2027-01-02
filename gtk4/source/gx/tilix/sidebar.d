/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.sidebar;

import std.algorithm : canFind, clamp;
import std.conv : to;

import gid.gdk.frame_clock : FrameClock;
import gid.gdk.types : DragAction, ModifierType, KEY_0, KEY_9, KEY_Escape, KEY_KP_0, KEY_KP_9;
import gid.gobject.object : DigSubclass;
import gid.gobject.value : Value;
import gid.gtk.box : Box;
import gid.gtk.button : Button;
import gid.gtk.drop_target : DropTarget;
import gid.gtk.event_controller_key : EventControllerKey;
import gid.gtk.gesture_click : GestureClick;
import gid.gtk.label : Label;
import gid.gtk.list_box : ListBox;
import gid.gtk.list_box_row : ListBoxRow;
import gid.gtk.overlay : Overlay;
import gid.gtk.picture : Picture;
import gid.gtk.revealer : Revealer;
import gid.gtk.scrolled_window : ScrolledWindow;
import gid.gtk.types : Align, ContentFit, Orientation, PolicyType, PropagationPhase, RevealerTransitionType, SelectionMode;
import gid.gtk.viewport : Viewport;
import gid.gtk.widget : Widget;
import gid.pango.types : EllipsizeMode;

import gx.tilix.session;
import gx.tilix.util;

/**
 * Covers what is next to the sidebar while it is open, a click there closes it
 */
class SideBarBackdrop : Box {

    this(void delegate() onDismiss) {
        super(Orientation.Horizontal, 0);
        setVisible(false);

        GestureClick click = new GestureClick();
        click.setButton(0);
        // When it is hidden on pressing the button, the release goes to another widget, which GTK warns about
        click.connectReleased(delegate(int count, double x, double y) { runWhenIdle(onDismiss); });
        addController(click);

        // Dropping a session here changes nothing, only outside of the window it gets a new one
        DropTarget target = new DropTarget(SideBarRow._getGType(), DragAction.Move);
        target.connectDrop(delegate bool(Value value, double x, double y) { return true; });
        addController(target);
    }
}

/**
 * List of the sessions with a picture of each
 */
class SideBar : Revealer {

private:
    enum PREVIEW_SCALE = 0.2;
    enum PREVIEW_WIDTH_MIN = 140;
    enum PREVIEW_WIDTH_MAX = 320;

    ListBox list;
    Viewport viewport;
    SideBarRow[] rows;

    bool onKeyPressed(uint key, uint code, ModifierType state) {
        if (key == KEY_Escape) {
            onDismiss();
            return true;
        }
        if (state & (ModifierType.ControlMask | ModifierType.AltMask | ModifierType.ShiftMask)) return false;
        int number = key >= KEY_0 && key <= KEY_9 ? key - KEY_0 : key >= KEY_KP_0 && key <= KEY_KP_9 ? key - KEY_KP_0 : -1;
        if (number == -1) return false;
        // In the order of the keyboard, where 0 comes after 9
        size_t index = number == 0 ? 9 : number - 1;
        if (index < rows.length) onSelected(rows[index].session);
        return true;
    }

    void createRow() {
        SideBarRow row = new SideBarRow();
        row.onClose = delegate(Session session) { onClose(session); };
        // Sessions can have been closed while they were dragged
        row.onDetach = delegate(Session session) {
            if (contains(session)) onDetach(session);
        };
        row.onDropped = delegate(Session source, Session target) {
            if (source !is target && contains(source) && contains(target)) onReorder(source, target);
        };
        rows ~= row;
        list.append(row);
    }

    bool contains(Session session) {
        return rows.canFind!(row => row.session is session);
    }

    /// Scrolls to the selected session once the rows have their position
    void scrollToSelected() {
        int frames;
        list.addTickCallback(delegate bool(Widget widget, FrameClock clock) {
            // The first one is before the layout is done
            if (++frames < 2) return true;
            ListBoxRow row = list.getSelectedRow();
            if (row !is null) viewport.scrollTo(row);
            return false;
        });
    }

public:

    /// Called with the session that the user has chosen
    void delegate(Session session) onSelected;

    /// Called when the sidebar should be closed without choosing a session
    void delegate() onDismiss;

    /// Called when the user wants to close a session
    void delegate(Session session) onClose;

    /// Called when a session should move to the position of another one
    void delegate(Session source, Session target) onReorder;

    /// Called when a session should move to a new window
    void delegate(Session session) onDetach;

    this() {
        super();
        setValign(Align.Fill);

        list = new ListBox();
        list.setSelectionMode(SelectionMode.Browse);
        list.connectRowActivated(delegate(ListBoxRow row) {
            Session session = (cast(SideBarRow) row).session;
            // GTK can't handle that the row is hidden while it still processes the click
            runWhenIdle({
                if (contains(session)) onSelected(session);
            });
        });
        EventControllerKey key = new EventControllerKey();
        key.setPropagationPhase(PropagationPhase.Capture);
        key.connectKeyPressed(&onKeyPressed);
        list.addController(key);

        ScrolledWindow scrolledWindow = new ScrolledWindow();
        scrolledWindow.addCssClass("tilix-session-sidebar");
        scrolledWindow.setPolicy(PolicyType.Never, PolicyType.Automatic);
        viewport = new Viewport();
        viewport.setChild(list);
        scrolledWindow.setChild(viewport);
        setChild(scrolledWindow);
    }

    void setOnRight(bool right) {
        setHalign(right ? Align.End : Align.Start);
        setTransitionType(right ? RevealerTransitionType.SlideLeft : RevealerTransitionType.SlideRight);
    }

    /**
     * Shows the given sessions
     *
     * Params:
     *  sessions = All sessions in their order
     *  current = The one to select
     *  width = Width of the sessions
     *  height = Height of the sessions
     */
    void update(Session[] sessions, Session current, int width, int height) {
        // Rows are used again because GTK can't handle that one is removed while it is pressed
        while (rows.length < sessions.length) createRow();
        while (rows.length > sessions.length) {
            list.remove(rows[$ - 1]);
            rows = rows[0 .. $ - 1];
        }

        double previewWidth = clamp(width * PREVIEW_SCALE, PREVIEW_WIDTH_MIN, PREVIEW_WIDTH_MAX);
        double previewHeight = width > 0 ? height * previewWidth / width : 0;
        foreach (i, row; rows) {
            row.update(sessions[i], i + 1, cast(int) previewWidth, cast(int) previewHeight);
            if (row.session is current) list.selectRow(row);
        }
        scrollToSelected();
    }

    void updateName(Session session) {
        foreach (row; rows) {
            if (row.session is session) row.updateName();
        }
    }

    void focusSelected() {
        ListBoxRow row = list.getSelectedRow();
        if (row !is null) row.grabFocus();
    }

    /// Releases the sessions, which would be kept in memory otherwise
    void clear() {
        foreach (row; rows) list.remove(row);
        rows = null;
    }
}

private:

class SideBarRow : ListBoxRow {

    // The type identifies sessions that are dragged
    mixin DigSubclass;

private:
    Session _session;
    Picture picture;
    Label name;
    Label index;

    // The row can show another session by the time it is dropped
    Session dragged;

    // Set when this row was dropped on another one
    void delegate() moveAfterDrag;

    void createUI() {
        picture = new Picture();
        picture.setContentFit(ContentFit.Contain);
        picture.addCssClass("frame");

        name = new Label();
        name.setEllipsize(EllipsizeMode.End);
        name.setHexpand(true);
        name.setHalign(Align.Center);
        name.addCssClass("tilix-session-name");
        index = new Label();
        index.addCssClass("tilix-session-index");
        Box bottom = new Box(Orientation.Horizontal, 4);
        bottom.setValign(Align.End);
        bottom.append(name);
        bottom.append(index);

        Button close = Button.newFromIconName("window-close-symbolic");
        close.addCssClass("tilix-sidebar-close-button");
        close.setTooltipText("Close Session");
        close.setFocusable(false);
        close.setHalign(Align.End);
        close.setValign(Align.Start);
        close.connectClicked(delegate() { onClose(_session); });

        Overlay overlay = new Overlay();
        overlay.setChild(picture);
        overlay.addOverlay(bottom);
        overlay.addOverlay(close);
        setChild(overlay);
    }

    void createDragAndDrop() {
        WidgetCamera camera = new WidgetCamera(this);
        addController(createDragSource(this, {
            dragged = _session;
            return camera.takePicture(getWidth());
        }, {
            void delegate() move = moveAfterDrag;
            moveAfterDrag = null;
            dragged = null;
            if (move !is null) move();
        }, { onDetach(dragged); }));

        DropTarget target = new DropTarget(SideBarRow._getGType(), DragAction.Move);
        target.connectDrop(delegate bool(Value value, double x, double y) {
            SideBarRow source = value.get!SideBarRow;
            Session session = source.dragged;
            Session destination = _session;
            source.moveAfterDrag = { onDropped(session, destination); };
            return true;
        });
        addController(target);
    }

public:
    void delegate(Session session) onClose;
    void delegate(Session session) onDetach;
    void delegate(Session source, Session target) onDropped;

    this() {
        super();
        createUI();
        createDragAndDrop();
    }

    void update(Session session, size_t number, int width, int height) {
        _session = session;
        index.setText(number.to!string);
        picture.setSizeRequest(width, height);
        picture.setPaintable(session.preview);
        updateName();
    }

    void updateName() {
        string value = session.displayName;
        if (name.getText() != value) name.setText(value);
    }

    @property Session session() {
        return _session;
    }
}

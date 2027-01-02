/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.terminalpaned;

import std.algorithm : clamp, max;
import std.math : lround;
import std.typecons : Yes;

import gid.gobject.object : DigSubclass;
import gid.graphene.rect : Rect;
import gid.gtk.gesture_click : GestureClick;
import gid.gtk.paned : Paned;
import gid.gtk.settings : GtkSettings = Settings;
import gid.gtk.types : Orientation, PropagationPhase;
import gid.gtk.widget : Widget;

/**
 * Paned that keeps the proportion of its children when it is resized.
 *
 * Paned itself can do so too, but it calculates from the current position every time. The rounding adds up, and
 * the proportion is lost once a child has been limited by its minimum size.
 */
class TerminalPaned : Paned {

    mixin DigSubclass;

private:
    // Distance from the handle that still counts as the handle, the same as in GTK
    enum HANDLE_EXTRA_SIZE = 6;

    double _ratio = 0.5;
    // Size the position was last calculated for
    int lastSize;
    bool allocating;

    Widget handle;
    uint lastPressTime;

    bool isHorizontal() {
        return getOrientation() == Orientation.Horizontal;
    }

    void onPositionChanged() {
        // Only when the user or a shortcut moved it
        if (allocating || lastSize <= handleSize) return;
        _ratio = clamp(getPosition() / cast(double) (lastSize - handleSize), 0.0, 1.0);
    }

    bool isOnHandle(double x, double y) {
        Rect bounds;
        if (!handle.computeBounds(this, bounds)) return false;
        return x >= bounds.origin.x - HANDLE_EXTRA_SIZE
            && x <= bounds.origin.x + bounds.size.width + HANDLE_EXTRA_SIZE
            && y >= bounds.origin.y - HANDLE_EXTRA_SIZE
            && y <= bounds.origin.y + bounds.size.height + HANDLE_EXTRA_SIZE;
    }

    void createGesture() {
        GestureClick click = new GestureClick();
        click.setPropagationPhase(PropagationPhase.Capture);
        // The gesture of Paned claims the press, which resets the press count of this one
        click.connectPressed(delegate(int count, double x, double y) {
            if (!isOnHandle(x, y)) {
                lastPressTime = 0;
                return;
            }
            uint time = click.getCurrentEventTime();
            bool isDouble = lastPressTime != 0
                && time - lastPressTime <= GtkSettings.getDefault().gtkDoubleClickTime;
            lastPressTime = isDouble ? 0 : time;
            if (isDouble && onHandleDoubleClick !is null) onHandleDoubleClick(this);
        });
        addController(click);
    }

protected:

    override void vfuncSizeAllocate(int width, int height, int baseline) {
        int size = isHorizontal ? width : height;
        allocating = true;
        scope (exit) allocating = false;
        // While a terminal is maximized its siblings are hidden and there is nothing to divide
        if (size != lastSize && getStartChild().getVisible() && getEndChild().getVisible()) {
            lastSize = size;
            setPosition(cast(int) lround(_ratio * max(0, size - handleSize)));
        }
        super.vfuncSizeAllocate(width, height, baseline);
    }

public:

    /// Called when the handle is double clicked
    void delegate(TerminalPaned) onHandleDoubleClick;

    this(Orientation orientation) {
        super(_newDSubclassGObject(_dSubclassGType), Yes.Take);
        setOrientation(orientation);
        // The only child until others are added
        handle = getFirstChild();
        // With these Paned leaves the position alone when it is resized
        setResizeStartChild(false);
        setResizeEndChild(true);
        setShrinkStartChild(false);
        setShrinkEndChild(false);
        connectNotify("position", delegate() { onPositionChanged(); }, Yes.After);
        createGesture();
    }

    /// Share of the available space that the first child gets
    @property double ratio() {
        return _ratio;
    }

    @property void ratio(double value) {
        _ratio = clamp(value, 0.0, 1.0);
        lastSize = 0;
        queueAllocate();
    }

    @property int handleSize() {
        int minimum, natural, minimumBaseline, naturalBaseline;
        handle.measure(getOrientation(), -1, minimum, natural, minimumBaseline, naturalBaseline);
        return natural;
    }

    /// Size in the direction of the split
    @property int size() {
        return isHorizontal ? getWidth() : getHeight();
    }
}

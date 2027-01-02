/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.session;

import std.algorithm : canFind, max, min, remove;
import std.array : replace;
import std.conv : to;
import std.json;
import std.uuid : randomUUID;

import gid.gdk.paintable : Paintable;
import gid.graphene.rect : Rect;
import gid.gtk.box : Box;
import gid.gtk.types : Orientation;
import gid.gtk.widget : Widget;
import gid.gtk.window : Window;

import gx.tilix.terminal.terminal;
import gx.tilix.terminalpaned;
import gx.tilix.util;

enum Direction { UP, DOWN, LEFT, RIGHT }

/**
 * A group of terminals that share a page of the window.
 *
 * The only child is a terminal, or a TerminalPaned with terminals and more of them in it.
 */
class Session : Box {

private:
    // Pixels that a shortcut moves a splitter by
    enum RESIZE_INCREMENT = 10;
    enum PREVIEW_WIDTH = 320;

    WidgetCamera camera;

    string _name;
    string uuid;
    bool _synchronizeInput;
    bool synchronizing;
    bool wideHandle;

    // In the order of their IDs
    Terminal[] terminals;
    // The most recently used one comes last
    Terminal[] mruTerminals;
    Terminal currentTerminal;
    Terminal maximizedTerminal;

    void notifyChanged() {
        if (onChanged !is null) onChanged();
    }

    Terminal createTerminal(string profileUUID) {
        Terminal terminal = new Terminal(profileUUID);
        addTerminal(terminal);
        return terminal;
    }

    /// Makes the terminal part of the session, except for placing it
    void addTerminal(Terminal terminal) {
        terminal.onTitleChanged = delegate() {
            if (terminal is currentTerminal) notifyChanged();
        };
        terminal.onFocused = delegate() {
            // Moving widgets can briefly focus one that is hidden
            if (maximizedTerminal !is null && terminal !is maximizedTerminal) return;
            currentTerminal = terminal;
            mruTerminals = mruTerminals.remove!(t => t is terminal) ~ terminal;
            notifyChanged();
        };
        terminal.onClose = delegate() { closeTerminal(terminal); };
        terminal.onInput = delegate(string text) { onTerminalInput(terminal, text); };
        terminal.onDropped = delegate(Terminal source, Side side) { moveTerminal(source, terminal, side); };
        terminal.onDetach = delegate() {
            if (onDetachTerminal !is null) onDetachTerminal(terminal);
        };
        terminals ~= terminal;
        if (currentTerminal is null) currentTerminal = terminal;
        updateTerminals();
    }

    /// Tells the terminals about everything in the session that they show
    void updateTerminals() {
        foreach (i, terminal; terminals) {
            terminal.updateSessionState(i + 1, terminals.length == 1, terminal is maximizedTerminal, _synchronizeInput);
        }
    }

    /// Splits the space of a terminal to place another one next to it
    void insertTerminal(Terminal terminal, Terminal destination, Side side) {
        TerminalPaned paned = createPaned(side == Side.LEFT || side == Side.RIGHT
            ? Orientation.Horizontal : Orientation.Vertical);
        bool first = side == Side.LEFT || side == Side.TOP;
        replaceWidget(destination, paned);
        paned.setStartChild(first ? terminal : destination);
        paned.setEndChild(first ? destination : terminal);
    }

    /// Moves a terminal, which can be from a different session, next to one of this session
    void moveTerminal(Terminal source, Terminal destination, Side side) {
        if (source is destination) return;
        if (terminals.canFind!(t => t is source)) {
            restore();
            unparentTerminal(source);
        } else {
            Session session = getSession(source);
            if (session is null) return;
            restore();
            session.takeTerminal(source);
            addTerminal(source);
        }
        insertTerminal(source, destination, side);
        source.focusTerminal();
    }

    static Session getSession(Widget widget) {
        while (widget !is null) {
            Session session = cast(Session) widget;
            if (session !is null) return session;
            widget = widget.getParent();
        }
        return null;
    }

    /// Takes the widget out, the splitter it was in is replaced by what was next to it
    void unparentTerminal(Terminal terminal) {
        // GTK can't handle that the focused widget is taken out of a splitter. The caller focuses a terminal afterwards.
        Window window = cast(Window) getRoot();
        if (window !is null && getMapped()) window.setFocus(null);

        TerminalPaned paned = cast(TerminalPaned) terminal.getParent();
        if (paned is null) {
            remove(terminal);
            return;
        }
        Widget other = paned.getStartChild() is terminal ? paned.getEndChild() : paned.getStartChild();
        paned.setStartChild(null);
        paned.setEndChild(null);
        replaceWidget(paned, other);
    }

    void removeTerminal(Terminal terminal) {
        Terminal maximized = maximizedTerminal;
        restore();

        size_t index = terminal.terminalID - 1;
        bool wasCurrent = terminal is currentTerminal;
        terminals = terminals.remove(index);
        mruTerminals = mruTerminals.remove!(t => t is terminal);

        // Decide this first, removing the widget can move the focus
        Terminal next = currentTerminal;
        if (terminals.length == 0) {
            next = null;
        } else if (wasCurrent) {
            next = mruTerminals.length > 0 ? mruTerminals[$ - 1] : terminals[min(index, $ - 1)];
        }

        unparentTerminal(terminal);
        terminal.clearCallbacks();

        currentTerminal = next;
        if (next is null) return;
        updateTerminals();
        if (maximized !is null && maximized !is terminal) maximize(maximized);
        // Moving the sibling takes the focus away from it. Don't take it from other sessions though.
        if (getMapped()) focusTerminal(next);
        notifyChanged();
    }

    TerminalPaned createPaned(Orientation orientation) {
        TerminalPaned paned = new TerminalPaned(orientation);
        paned.setWideHandle(wideHandle);
        paned.onHandleDoubleClick = &redistribute;
        return paned;
    }

    /// Puts a widget in the place of another one, which can be used somewhere else afterwards
    void replaceWidget(Widget old, Widget replacement) {
        TerminalPaned paned = cast(TerminalPaned) old.getParent();
        if (paned is null) {
            remove(old);
            append(replacement);
        } else if (paned.getStartChild() is old) {
            paned.setStartChild(replacement);
        } else {
            paned.setEndChild(replacement);
        }
    }

    /// Calls the delegate for each splitter that a widget is in, from inner to outer until it returns false
    void walkPanes(Widget widget, bool delegate(TerminalPaned paned, Widget child) callback) {
        while (true) {
            TerminalPaned paned = cast(TerminalPaned) widget.getParent();
            if (paned is null || !callback(paned, widget)) return;
            widget = paned;
        }
    }

    /// Gives all terminals next to each other in the direction of the splitter the same size
    void redistribute(TerminalPaned paned) {
        Orientation orientation = paned.getOrientation();
        walkPanes(paned, delegate(TerminalPaned parent, Widget child) {
            if (parent.getOrientation() != orientation) return false;
            paned = parent;
            return true;
        });

        int count(Widget widget) {
            TerminalPaned p = cast(TerminalPaned) widget;
            if (p is null || p.getOrientation() != orientation) return 1;
            return count(p.getStartChild()) + count(p.getEndChild());
        }

        int total = count(paned);
        int handleSize = paned.handleSize;
        double terminalSize = (paned.size - handleSize * (total - 1)) / cast(double) total;
        if (terminalSize <= 0) return;

        double sizeOf(int count) {
            return count * terminalSize + (count - 1) * handleSize;
        }

        void update(Widget widget) {
            TerminalPaned p = cast(TerminalPaned) widget;
            if (p is null || p.getOrientation() != orientation) return;
            int start = count(p.getStartChild());
            int end = count(p.getEndChild());
            p.ratio = sizeOf(start) / (sizeOf(start + end) - handleSize);
            update(p.getStartChild());
            update(p.getEndChild());
        }

        update(paned);
    }

    void onTerminalInput(Terminal source, string text) {
        // Passing it on counts as input of the other terminals too
        if (!_synchronizeInput || synchronizing || !source.synchronizeInput || source !is currentTerminal) return;
        synchronizing = true;
        scope (exit) synchronizing = false;
        foreach (terminal; terminals) {
            if (terminal !is source && terminal.synchronizeInput) terminal.sendInput(text);
        }
    }

    void maximize(Terminal terminal) {
        if (terminals.length < 2) return;
        maximizedTerminal = terminal;
        setSiblingsVisible(terminal, false);
        updateTerminals();
        notifyChanged();
    }

    void restore() {
        if (maximizedTerminal is null) return;
        setSiblingsVisible(maximizedTerminal, true);
        maximizedTerminal = null;
        updateTerminals();
        notifyChanged();
    }

    /// The terminal gets all of the space if everything beside it is hidden
    void setSiblingsVisible(Terminal terminal, bool visible) {
        walkPanes(terminal, delegate(TerminalPaned paned, Widget child) {
            Widget start = paned.getStartChild();
            (start is child ? paned.getEndChild() : start).setVisible(visible);
            return true;
        });
    }

    void focusTerminal(Terminal terminal) {
        if (maximizedTerminal !is null && maximizedTerminal !is terminal) {
            restore();
            maximize(terminal);
        }
        terminal.focusTerminal();
    }

// Saving and loading, the format is the one of the GTK 3 version
private:

    JSONValue serializeWidget(Widget widget) {
        Terminal terminal = cast(Terminal) widget;
        if (terminal !is null) {
            JSONValue value = terminal.serialize();
            value["type"] = "Terminal";
            if (terminal is maximizedTerminal) value["maximized"] = true;
            return value;
        }

        TerminalPaned paned = cast(TerminalPaned) widget;
        int sessionSize = paned.getOrientation() == Orientation.Horizontal ? getWidth() : getHeight();
        JSONValue value = ["type": "Paned"];
        value["orientation"] = cast(int) paned.getOrientation();
        value["ratio"] = paned.ratio;
        // Percentage of the size of the session, older versions only have this one
        value["position"] = sessionSize > 0 ? paned.getPosition() * 100 / sessionSize : 50;
        value["child1"] = serializeWidget(paned.getStartChild());
        value["child2"] = serializeWidget(paned.getEndChild());
        return value;
    }

    /**
     * Creates the widgets for a node
     *
     * Params:
     *  value = The node
     *  width = Share of the width of the session that is available for it
     *  height = The same for the height
     *  maximized = Set to the terminal that is maximized if there is one
     */
    Widget parseNode(JSONValue value, double width, double height, ref Terminal maximized) {
        if (value["type"].str == "Terminal") {
            Terminal terminal = createTerminal(value["profile"].str);
            terminal.deserialize(value);
            if ("maximized" in value && value["maximized"].boolean) maximized = terminal;
            return terminal;
        }

        int orientation = value["orientation"].get!int;
        if (orientation != Orientation.Horizontal && orientation != Orientation.Vertical) {
            throw new Exception("Invalid orientation " ~ orientation.to!string);
        }
        TerminalPaned paned = createPaned(cast(Orientation) orientation);
        bool horizontal = orientation == Orientation.Horizontal;
        double ratio;
        if ("ratio" in value) {
            ratio = value["ratio"].get!double;
        } else {
            double position = value["position"].get!double;
            // Very old files have a fraction instead of a percentage
            if (value["position"].type != JSONType.float_) position /= 100;
            ratio = position / (horizontal ? width : height);
        }
        // Negated to catch NaN as well
        if (!(ratio > 0 && ratio < 1)) ratio = 0.5;
        paned.ratio = ratio;
        paned.setStartChild(parseNode(value["child1"],
            horizontal ? width * ratio : width, horizontal ? height : height * ratio, maximized));
        paned.setEndChild(parseNode(value["child2"],
            horizontal ? width * (1 - ratio) : width, horizontal ? height : height * (1 - ratio), maximized));
        return paned;
    }

    this(string name, bool wideHandle) {
        super(Orientation.Vertical, 0);
        _name = name;
        uuid = randomUUID().toString();
        camera = new WidgetCamera(this);
        this.wideHandle = wideHandle;
    }

public:

    /// Called when something changed that can be part of a title
    void delegate() onChanged;

    /// Called when the last terminal has been closed
    void delegate() onClose;

    /// Called when a terminal should move to a new window
    void delegate(Terminal terminal) onDetachTerminal;

    /// Picture of the session from when it was last visible, null if there is none yet
    Paintable preview;

    /// File that the session was loaded from or saved to
    string filename;

    /**
     * Create a session with one terminal
     *
     * Params:
     *  name = Name of the session, can contain variables like ${title}
     *  wideHandle = Whether splitters have a wide handle
     *  profileUUID = Profile for the terminal, or null for the default one
     *  workingDir = Directory to start in
     *  command = Command to run instead of the shell, or null
     */
    this(string name, bool wideHandle, string profileUUID, string workingDir, string command = null) {
        this(name, wideHandle);
        Terminal terminal = createTerminal(profileUUID);
        append(terminal);
        terminal.spawn(workingDir, command);
    }

    /// Create a session with a terminal that was taken from another one
    this(string name, bool wideHandle, Terminal terminal) {
        this(name, wideHandle);
        addTerminal(terminal);
        append(terminal);
    }

    /**
     * Create a session from a saved one
     *
     * Throws: Exception if it is invalid
     */
    this(JSONValue value, bool wideHandle) {
        this(value["name"].str, wideHandle);
        // Without this processes of a file that is only partially valid would stay around
        scope (failure) shutdown();
        if ("uuid" in value) uuid = value["uuid"].str;
        if ("synchronizedInput" in value) _synchronizeInput = value["synchronizedInput"].boolean;
        Terminal maximized;
        append(parseNode(value["child"], 1, 1, maximized));
        foreach (terminal; terminals) terminal.spawn();
        if (maximized !is null) {
            currentTerminal = maximized;
            maximize(maximized);
        }
    }

    JSONValue serialize() {
        JSONValue value = ["version": "1.0", "type": "Session"];
        value["name"] = _name;
        value["uuid"] = uuid;
        value["synchronizedInput"] = _synchronizeInput;
        value["width"] = getWidth();
        value["height"] = getHeight();
        value["child"] = serializeWidget(getFirstChild());
        return value;
    }

    /// Stops everything that runs in the session, which can't be used afterwards
    void shutdown() {
        onChanged = null;
        onClose = null;
        onDetachTerminal = null;
        preview = null;
        foreach (terminal; terminals) terminal.shutdown();
        terminals = null;
        mruTerminals = null;
        currentTerminal = null;
        maximizedTerminal = null;
    }

    void updatePreview() {
        // Large enough for the sidebar on screens with a high resolution
        Paintable picture = camera.takePicture(PREVIEW_WIDTH);
        if (picture !is null) preview = picture;
    }

    void splitTerminal(Orientation orientation) {
        // Splitting a maximized terminal would hide the result
        restore();
        Terminal source = currentTerminal;
        Terminal terminal = createTerminal(source.profileUUID);
        insertTerminal(terminal, source, orientation == Orientation.Horizontal ? Side.RIGHT : Side.BOTTOM);
        terminal.spawn(source.currentDirectory, null);
        terminal.focusTerminal();
    }

    /// Splits in the direction in which the terminal is larger
    void splitTerminalAuto() {
        splitTerminal(currentTerminal.getHeight() < currentTerminal.getWidth()
            ? Orientation.Horizontal : Orientation.Vertical);
    }

    void closeTerminal(Terminal terminal) {
        removeTerminal(terminal);
        terminal.shutdown();
        if (terminals.length == 0 && onClose !is null) onClose();
    }

    /// Removes a terminal without ending what runs in it
    void takeTerminal(Terminal terminal) {
        removeTerminal(terminal);
        if (terminals.length == 0 && onClose !is null) onClose();
    }

    void toggleMaximized() {
        if (maximizedTerminal is null) maximize(currentTerminal);
        else restore();
        focusRestore();
    }

    /// Focuses the terminal that had it last
    void focusRestore() {
        if (currentTerminal !is null) currentTerminal.focusTerminal();
    }

    /// Focuses a terminal by its ID, which starts at 1
    void focusTerminal(size_t terminalID) {
        if (terminalID >= 1 && terminalID <= terminals.length) focusTerminal(terminals[terminalID - 1]);
    }

    void focusNext() {
        focusTerminal(terminals[currentTerminal.terminalID % $]);
    }

    void focusPrevious() {
        focusTerminal(terminals[(currentTerminal.terminalID + terminals.length - 2) % $]);
    }

    /// Focuses the closest terminal in a direction, where there are several the one that is level with the top or left
    void focusDirection(Direction direction) {
        Rect current;
        // The others have no position while one is maximized
        if (maximizedTerminal !is null || !currentTerminal.computeBounds(this, current)) return;
        bool horizontal = direction == Direction.LEFT || direction == Direction.RIGHT;

        static struct Span {
            double start, end;
        }

        Span along(Rect r) {
            return horizontal ? Span(r.origin.x, r.origin.x + r.size.width) : Span(r.origin.y, r.origin.y + r.size.height);
        }

        Span across(Rect r) {
            return horizontal ? Span(r.origin.y, r.origin.y + r.size.height) : Span(r.origin.x, r.origin.x + r.size.width);
        }

        Terminal best;
        double bestDistance, bestOffset;
        foreach (terminal; terminals) {
            Rect bounds;
            if (terminal is currentTerminal || !terminal.computeBounds(this, bounds)) continue;
            double distance = direction == Direction.LEFT || direction == Direction.UP
                ? along(current).start - along(bounds).end : along(bounds).start - along(current).end;
            bool overlaps = across(bounds).start < across(current).end && across(bounds).end > across(current).start;
            if (distance < 0 || !overlaps) continue;
            double offset = max(0.0, across(bounds).start - across(current).start);
            if (best is null || distance < bestDistance || (distance == bestDistance && offset < bestOffset)) {
                best = terminal;
                bestDistance = distance;
                bestOffset = offset;
            }
        }
        if (best !is null) focusTerminal(best);
    }

    /// Moves the closest splitter that can move in a direction
    void resizeTerminal(Direction direction) {
        if (maximizedTerminal !is null) return;
        Orientation orientation = direction == Direction.LEFT || direction == Direction.RIGHT
            ? Orientation.Horizontal : Orientation.Vertical;
        int increment = direction == Direction.UP || direction == Direction.LEFT ? -RESIZE_INCREMENT : RESIZE_INCREMENT;
        walkPanes(currentTerminal, delegate(TerminalPaned paned, Widget child) {
            if (paned.getOrientation() != orientation) return true;
            paned.setPosition(max(0, paned.getPosition() + increment));
            return false;
        });
    }

    void setWideHandle(bool wide) {
        wideHandle = wide;

        void update(Widget widget) {
            TerminalPaned paned = cast(TerminalPaned) widget;
            if (paned is null) return;
            paned.setWideHandle(wide);
            // The handle takes part in the calculation
            paned.ratio = paned.ratio;
            update(paned.getStartChild());
            update(paned.getEndChild());
        }

        update(getFirstChild());
    }

    /// Names of the programs that run in the shells of the session
    string[] getRunningProcesses() {
        string[] result;
        foreach (terminal; terminals) {
            string process = terminal.runningProcess;
            if (process.length > 0) result ~= process;
        }
        return result;
    }

    /// Replaces variables like ${title} with their values for the active terminal
    string getDisplayText(string text) {
        text = text.replace("${terminalCount}", terminals.length.to!string);
        if (currentTerminal is null) return text;
        return currentTerminal.getDisplayText(text
            .replace("${terminalNumber}", "${id}")
            .replace("${activeTerminalTitle}", "${title}"));
    }

    @property string displayName() {
        return getDisplayText(_name);
    }

    @property string sessionName() {
        return _name;
    }

    @property void sessionName(string value) {
        if (value.length == 0) return;
        _name = value;
        notifyChanged();
    }

    @property bool synchronizeInput() {
        return _synchronizeInput;
    }

    @property void synchronizeInput(bool value) {
        _synchronizeInput = value;
        updateTerminals();
    }

    @property size_t terminalCount() {
        return terminals.length;
    }

    /// Null only once the session has been closed
    @property Terminal activeTerminal() {
        return currentTerminal;
    }
}

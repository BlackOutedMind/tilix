/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Widgets that show and change settings
 */
module gx.tilix.prefeditor.form;

import std.algorithm : canFind;
import std.math : isClose;

import gid.core.basictypes : gulong;
import gid.gdk.rgba : RGBA;
import gid.gio.settings : Settings;
import gid.gobject.global : signalHandlerDisconnect;
import gid.gobject.object : ObjectWrap;
import gid.gtk.box : Box;
import gid.gtk.button : Button;
import gid.gtk.check_button : CheckButton;
import gid.gtk.color_dialog : ColorDialog;
import gid.gtk.color_dialog_button : ColorDialogButton;
import gid.gtk.custom_filter : CustomFilter;
import gid.gtk.drop_down : DropDown;
import gid.gtk.entry : Entry;
import gid.gtk.font_dialog : FontDialog;
import gid.gtk.font_dialog_button : FontDialogButton;
import gid.gtk.grid : Grid;
import gid.gtk.label : Label;
import gid.gtk.menu_button : MenuButton;
import gid.gtk.popover : Popover;
import gid.gtk.scrolled_window : ScrolledWindow;
import gid.gtk.spin_button : SpinButton;
import gid.gtk.types : Align, Orientation, PolicyType;
import gid.gtk.widget : Widget;
import gid.pango.font_description : FontDescription;
import gid.pango.font_face : FontFace;
import gid.pango.font_family : FontFamily;

import gx.tilix.colorschemes : toHex;

/**
 * Keeps widgets and settings in sync. The settings can be replaced, which is how one set of widgets serves all profiles.
 */
class SettingsBinder {

private:
    struct Loader {
        string[] keys;
        void delegate() load;
    }

    Settings _settings;
    gulong handler;
    Loader[] loaders;
    bool loading;

    void load(string key) {
        withoutStoring({
            foreach (loader; loaders) {
                if (key is null || loader.keys.canFind(key)) loader.load();
            }
        });
        if (onChanged !is null) onChanged();
    }

public:

    /// Called after the widgets were updated
    void delegate() onChanged;

    @property Settings settings() {
        return _settings;
    }

    @property void settings(Settings value) {
        if (_settings !is null) signalHandlerDisconnect(_settings, handler);
        _settings = value;
        handler = value.connectChanged(null, delegate(string key) { load(key); });
        load(null);
    }

    /// Adds a function that updates a widget, it is called if one of the keys changes or the settings are replaced
    void onLoad(string[] keys, void delegate() load) {
        loaders ~= Loader(keys, load);
    }

    /// Calls a function that changes the settings, unless the widget only changed because the settings did
    void store(void delegate() callback) {
        if (!loading && _settings !is null) callback();
    }

    /// For changing widgets, calls a function during which store does nothing
    void withoutStoring(void delegate() callback) {
        bool nested = loading;
        loading = true;
        scope(exit) loading = nested;
        callback();
    }

    /// Makes a widget only sensitive if a setting has the given value
    void bindSensitive(Widget widget, string key, bool value = true) {
        onLoad([key], { widget.setSensitive(settings.getBoolean(key) == value); });
    }

    CheckButton createCheck(string label, string key) {
        CheckButton check = CheckButton.newWithLabel(label);
        onLoad([key], { check.setActive(settings.getBoolean(key)); });
        check.connectToggled(delegate() { store({ settings.setBoolean(key, check.getActive()); }); });
        return check;
    }

    /// Creates a list for an enum, whose values have to be consecutive and start with firstValue
    DropDown createChoice(string[] names, string key, int firstValue = 0) {
        DropDown choice = DropDown.newFromStrings(names);
        choice.setHalign(Align.Start);
        onLoad([key], { choice.setSelected(settings.getEnum(key) - firstValue); });
        choice.connectNotify("selected", delegate() {
            store({ settings.setEnum(key, cast(int) choice.getSelected() + firstValue); });
        });
        return choice;
    }

    SpinButton createInteger(string key, int min, int max, int step = 1) {
        SpinButton spin = SpinButton.newWithRange(min, max, step);
        spin.setHalign(Align.Start);
        onLoad([key], { spin.setValue(settings.getInt(key)); });
        spin.connectValueChanged(delegate() { store({ settings.setInt(key, spin.getValueAsInt()); }); });
        return spin;
    }

    SpinButton createDecimal(string key, double min, double max, double step) {
        SpinButton spin = SpinButton.newWithRange(min, max, step);
        spin.setHalign(Align.Start);
        onLoad([key], { spin.setValue(settings.getDouble(key)); });
        spin.connectValueChanged(delegate() {
            store({
                if (!isClose(settings.getDouble(key), spin.getValue())) settings.setDouble(key, spin.getValue());
            });
        });
        return spin;
    }

    Entry createText(string key) {
        Entry entry = new Entry();
        entry.setHexpand(true);
        onLoad([key], {
            // Would move the cursor while typing
            if (entry.getText() != settings.getString(key)) entry.setText(settings.getString(key));
        });
        entry.connectChanged(delegate() { store({ settings.setString(key, entry.getText()); }); });
        return entry;
    }

    /// Creates an entry with a menu to insert variables
    Box createTitle(string key, const Variable[] variables) {
        Entry entry = createText(key);
        Box list = new Box(Orientation.Vertical, 0);
        Popover popover = new Popover();
        foreach (variable; variables) list.append(createVariableButton(entry, popover, variable));
        ScrolledWindow scroll = new ScrolledWindow();
        scroll.setPolicy(PolicyType.Never, PolicyType.Automatic);
        // The content gets the focus instead
        scroll.setFocusable(false);
        scroll.setPropagateNaturalHeight(true);
        scroll.setMaxContentHeight(320);
        scroll.setChild(list);
        popover.setChild(scroll);
        MenuButton menu = new MenuButton();
        menu.setIconName("list-add-symbolic");
        menu.setTooltipText("Insert Variable");
        menu.setPopover(popover);
        Box box = new Box(Orientation.Horizontal, 0);
        box.addCssClass("linked");
        box.append(entry);
        box.append(menu);
        return box;
    }

    ColorDialogButton createColor(string title, string key) {
        ColorDialog dialog = new ColorDialog();
        dialog.setTitle(title);
        dialog.setWithAlpha(false);
        return createColor(dialog, title, [key], () => settings.getString(key),
            (color) { settings.setString(key, color); });
    }

    ColorDialogButton createPaletteColor(string title, int index) {
        ColorDialog dialog = new ColorDialog();
        dialog.setTitle(title);
        dialog.setWithAlpha(false);
        return createColor(dialog, title, ["palette"], delegate string() {
            string[] palette = settings.getStrv("palette");
            return index < palette.length ? palette[index] : "#000000";
        }, (color) {
            string[] palette = settings.getStrv("palette");
            if (palette.length != 16) {
                // Terminals don't use an invalid one either
                palette = settings.getDefaultValue("palette").getStrv();
            }
            palette[index] = color;
            settings.setStrv("palette", palette);
        });
    }

    FontDialogButton createFont(string title, string key) {
        FontDialog dialog = new FontDialog();
        dialog.setTitle(title);
        dialog.setFilter(new CustomFilter(delegate bool(ObjectWrap item) {
            FontFace face = cast(FontFace) item;
            FontFamily family = face is null ? cast(FontFamily) item : face.getFamily();
            return family is null || family.isMonospace();
        }));
        FontDialogButton button = new FontDialogButton(dialog);
        button.setHalign(Align.Start);
        onLoad([key], { button.setFontDesc(FontDescription.fromString(settings.getString(key))); });
        button.connectNotify("font-desc", delegate() {
            store({
                FontDescription font = button.getFontDesc();
                if (font !is null) settings.setString(key, font.toString_());
            });
        });
        return button;
    }

private:

    ColorDialogButton createColor(ColorDialog dialog, string title, string[] keys, string delegate() get,
            void delegate(string color) set) {
        ColorDialogButton button = new ColorDialogButton(dialog);
        button.setTooltipText(title);
        button.setHalign(Align.Start);
        button.setValign(Align.Center);
        onLoad(keys, {
            RGBA color;
            if (color.parse(get())) button.setRgba(color);
        });
        button.connectNotify("rgba", delegate() { store({ set(toHex(button.getRgba())); }); });
        return button;
    }

    Button createVariableButton(Entry entry, Popover popover, Variable variable) {
        Button button = new Button();
        Label label = new Label(variable.title);
        label.setHalign(Align.Start);
        button.setChild(label);
        button.setHasFrame(false);
        button.setTooltipText(variable.name);
        button.connectClicked(delegate() {
            popover.popdown();
            int position = entry.getPosition();
            entry.insertText(variable.name, position);
            entry.grabFocusWithoutSelecting();
            entry.setPosition(position);
        });
        return button;
    }
}

struct Variable {
    string title;
    string name;
}

immutable Variable[] terminalVariables = [
    Variable("Title", "${title}"),
    Variable("Icon title", "${iconTitle}"),
    Variable("ID", "${id}"),
    Variable("Directory", "${directory}"),
    Variable("Hostname", "${hostname}"),
    Variable("Username", "${username}"),
    Variable("Columns", "${columns}"),
    Variable("Rows", "${rows}"),
    Variable("Process", "${process}"),
    Variable("Status: Read-Only", "${status.readonly}"),
    Variable("Status: Input Sync", "${status.input-sync}")
];

immutable Variable[] sessionVariables = terminalVariables ~ [
    Variable("Session terminal count", "${terminalCount}"),
    Variable("Session active terminal number", "${terminalNumber}")
];

immutable Variable[] windowVariables = sessionVariables ~ [
    Variable("Session name", "${sessionName}"),
    Variable("Session number", "${sessionNumber}"),
    Variable("Session count", "${sessionCount}"),
    Variable("Application name", "${appName}")
];

/**
 * Page with rows that have a label and a widget
 */
class Form {

private:
    Grid grid;
    int row;

public:
    SettingsBinder binder;

    this(SettingsBinder binder) {
        this.binder = binder;
        grid = new Grid();
        grid.setRowSpacing(6);
        grid.setColumnSpacing(12);
        grid.setMarginTop(18);
        grid.setMarginBottom(18);
        grid.setMarginStart(18);
        grid.setMarginEnd(18);
    }

    void addHeading(string text) {
        Label label = new Label(text);
        label.addCssClass("heading");
        label.setHalign(Align.Start);
        if (row > 0) label.setMarginTop(12);
        addWide(label);
    }

    /// Explanation for the setting above
    void addNote(string text) {
        Label label = new Label(text);
        label.addCssClass("dim-label");
        label.setWrap(true);
        label.setXalign(0);
        addWide(label);
    }

    void addWide(Widget widget) {
        grid.attach(widget, 0, row++, 2, 1);
    }

    /// Adds a row, several widgets are placed next to each other
    void addRow(string text, Widget[] widgets...) {
        Label label = new Label(text);
        label.setHalign(Align.Start);
        label.setMnemonicWidget(widgets[0]);
        addRow(label, widgets);
    }

    void addRow(Widget label, Widget[] widgets...) {
        Widget content = widgets[0];
        if (widgets.length > 1) {
            Box box = new Box(Orientation.Horizontal, 6);
            foreach (widget; widgets) box.append(widget);
            content = box;
        }
        content.setHexpand(true);
        grid.attach(label, 0, row, 1, 1);
        grid.attach(content, 1, row++, 1, 1);
    }

    /// Adds a check button that takes the whole row
    CheckButton addCheck(string label, string key) {
        CheckButton check = binder.createCheck(label, key);
        addWide(check);
        return check;
    }

    /// The page, to be called once
    Widget createPage() {
        ScrolledWindow scroll = new ScrolledWindow();
        scroll.setPolicy(PolicyType.Never, PolicyType.Automatic);
        // The content gets the focus instead
        scroll.setFocusable(false);
        scroll.setChild(grid);
        scroll.setHexpand(true);
        scroll.setVexpand(true);
        return scroll;
    }
}

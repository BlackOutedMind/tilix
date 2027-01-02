/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Page to change the keyboard shortcuts
 */
module gx.tilix.prefeditor.shortcutspage;

import std.algorithm : canFind;
import std.format : format;
import std.typecons : No;
import std.uni : toLower;

import gid.gdk.global : keyvalToLower, keyvalToUnicode;
import gid.gdk.key_event : KeyEvent;
import gid.gdk.types : KEY_BackSpace, KEY_Escape, KEY_F1, KEY_F35, KEY_ISO_Left_Tab, KEY_Tab, ModifierType;
import gid.gio.settings : Settings;
import gid.gtk.box : Box;
import gid.gtk.button : Button;
import gid.gtk.event_controller_key : EventControllerKey;
import gid.gtk.global : acceleratorGetDefaultModMask, acceleratorGetLabel, acceleratorName, acceleratorParse, acceleratorValid;
import gid.gtk.header_bar : HeaderBar;
import gid.gtk.label : Label;
import gid.gtk.list_box : ListBox;
import gid.gtk.list_box_row : ListBoxRow;
import gid.gtk.scrolled_window : ScrolledWindow;
import gid.gtk.search_entry : SearchEntry;
import gid.gtk.types : Align, Orientation, PolicyType, PropagationPhase, SelectionMode;
import gid.gtk.widget : Widget;
import gid.gtk.window : Window;

import gx.tilix.dialogs;
import gx.tilix.prefeditor.form;
import gx.tilix.shortcuts;

private struct ShortcutRow {
    string group;
    Shortcut shortcut;
    ListBoxRow widget;
}

private string getLabel(string accelerator) {
    uint key;
    ModifierType modifiers;
    if (!isShortcutEnabled(accelerator) || !acceleratorParse(accelerator, key, modifiers)) return "Disabled";
    return acceleratorGetLabel(key, modifiers);
}

/// Whether both stand for the same keys, which can be written in different ways
private bool isSameAccelerator(string a, string b) {
    return isShortcutEnabled(a) && isShortcutEnabled(b) && getLabel(a) == getLabel(b);
}

/**
 * Returns the accelerator for a pressed key, null if it can't be used as one
 */
string getAccelerator(uint key, ModifierType modifiers, ModifierType consumed) {
    enum MAIN_MODIFIERS = ModifierType.ControlMask | ModifierType.AltMask | ModifierType.SuperMask
        | ModifierType.HyperMask | ModifierType.MetaMask;
    enum FIRST_MULTIMEDIA_KEY = 0x10080000;

    // GTK expects these without the change by Shift, for others like a plus sign it is not part of the shortcut
    uint original = key == KEY_ISO_Left_Tab ? KEY_Tab : keyvalToLower(key);
    if (original != key) consumed &= ~ModifierType.ShiftMask;
    modifiers &= acceleratorGetDefaultModMask() & ~consumed;

    // Otherwise it would not be possible to type it
    bool needed = original < FIRST_MULTIMEDIA_KEY && (original < KEY_F1 || original > KEY_F35);
    bool printable = keyvalToUnicode(original) != 0;
    if (needed && (modifiers & MAIN_MODIFIERS) == 0 && (printable || (modifiers & ModifierType.ShiftMask) == 0)) return null;
    // GTK considers Tab invalid even though it works, the default shortcuts use it
    return original == KEY_Tab || acceleratorValid(original, modifiers) ? acceleratorName(original, modifiers) : null;
}

/// Lets the user press keys, onAccept gets "disabled" for the backspace key
private void promptShortcut(Window parent, string title, void delegate(string accelerator) onAccept) {
    Window dialog = new Window();
    dialog.setTitle("Set Shortcut");
    dialog.setTransientFor(parent);
    dialog.setModal(true);
    dialog.setDestroyWithParent(true);
    dialog.setResizable(false);
    HeaderBar header = new HeaderBar();
    header.setShowTitleButtons(false);
    Button cancel = Button.newWithLabel("Cancel");
    // The keyboard is used for the shortcut
    cancel.setFocusable(false);
    cancel.connectClicked(delegate() { dialog.close(); });
    header.packStart(cancel);
    dialog.setTitlebar(header);

    Label text = new Label(format("Press the new shortcut for “%s”", title));
    Label hint = new Label("Escape to cancel, Backspace to disable the shortcut");
    hint.addCssClass("dim-label");
    Box box = new Box(Orientation.Vertical, 12);
    box.setMarginTop(36);
    box.setMarginBottom(36);
    box.setMarginStart(36);
    box.setMarginEnd(36);
    box.append(text);
    box.append(hint);
    dialog.setChild(box);

    EventControllerKey controller = new EventControllerKey();
    controller.setPropagationPhase(PropagationPhase.Capture);
    controller.connectKeyPressed(delegate bool(uint key, uint code, ModifierType state) {
        // The bindings only know that it is an event
        KeyEvent event = new KeyEvent(controller.getCurrentEvent()._cPtr(), No.Take);
        if (event.isModifier()) return true;
        bool plain = (state & acceleratorGetDefaultModMask()) == 0;
        if (plain && key == KEY_Escape) {
            dialog.close();
            return true;
        }
        string accelerator = plain && key == KEY_BackSpace ? "disabled"
            : getAccelerator(key, state, event.getConsumedModifiers());
        if (accelerator is null) {
            hint.setText("This key needs to be combined with Control, Alt or Super");
            return true;
        }
        dialog.close();
        onAccept(accelerator);
        return true;
    });
    dialog.addController(controller);
    dialog.present();
}

/// Creates the page, the binder has to be for the shortcuts
Widget createShortcutsPage(SettingsBinder binder) {
    ListBox list = new ListBox();
    list.setSelectionMode(SelectionMode.None);
    list.addCssClass("rich-list");
    ShortcutRow[] rows;

    void change(Shortcut shortcut, string accelerator) {
        Settings settings = binder.settings;
        Window window = cast(Window) list.getRoot();
        foreach (group; shortcutGroups) {
            foreach (other; group.shortcuts) {
                if (other.key == shortcut.key || !isSameAccelerator(accelerator, settings.getString(other.key))) continue;
                string otherKey = other.key;
                confirm(window, "Overwrite Existing Shortcut",
                    format("The shortcut %s is already assigned to “%s”. Disable it there and use it for “%s” instead?",
                        getLabel(accelerator), other.title, shortcut.title), "Overwrite", {
                            settings.setString(otherKey, "disabled");
                            // Looks for more than one conflict
                            change(shortcut, accelerator);
                        });
                return;
            }
        }
        settings.setString(shortcut.key, accelerator);
    }

    void addRow(string group, Shortcut shortcut) {
        Label title = new Label(shortcut.title);
        title.setHalign(Align.Start);
        title.setHexpand(true);
        Label accelerator = new Label();
        Button reset = Button.newFromIconName("edit-undo-symbolic");
        reset.setHasFrame(false);
        reset.setValign(Align.Center);
        reset.setTooltipText("Restore default shortcut for this action");
        reset.connectClicked(delegate() {
            change(shortcut, binder.settings.getDefaultValue(shortcut.key).getString());
        });
        Box box = new Box(Orientation.Horizontal, 12);
        box.append(title);
        box.append(accelerator);
        box.append(reset);
        ListBoxRow row = new ListBoxRow();
        row.setChild(box);
        list.append(row);
        rows ~= ShortcutRow(group, shortcut, row);
        binder.onLoad([shortcut.key], {
            string value = binder.settings.getString(shortcut.key);
            accelerator.setText(getLabel(value));
            if (isShortcutEnabled(value)) accelerator.removeCssClass("dim-label");
            else accelerator.addCssClass("dim-label");
            bool isDefault = value == binder.settings.getDefaultValue(shortcut.key).getString();
            // Keeps its space so that the shortcuts are aligned
            reset.setOpacity(isDefault ? 0 : 1);
            reset.setSensitive(!isDefault);
        });
    }

    foreach (group; shortcutGroups) {
        foreach (shortcut; group.shortcuts) addRow(group.title, shortcut);
    }

    SearchEntry search = new SearchEntry();
    search.setMarginTop(12);
    search.setMarginBottom(12);
    search.setMarginStart(18);
    search.setMarginEnd(18);
    search.connectSearchChanged(delegate() { list.invalidateFilter(); });
    list.setFilterFunc(delegate bool(ListBoxRow row) {
        string text = search.getText().toLower();
        ShortcutRow data = rows[row.getIndex()];
        return data.shortcut.title.toLower().canFind(text)
            || getLabel(binder.settings.getString(data.shortcut.key)).toLower().canFind(text);
    });
    list.setHeaderFunc(delegate(ListBoxRow row, ListBoxRow before) {
        string group = rows[row.getIndex()].group;
        if (before !is null && rows[before.getIndex()].group == group) {
            row.setHeader(null);
            return;
        }
        Label header = new Label(group);
        header.addCssClass("heading");
        header.setHalign(Align.Start);
        header.setMarginTop(12);
        header.setMarginBottom(6);
        header.setMarginStart(12);
        row.setHeader(header);
    });
    list.connectRowActivated(delegate(ListBoxRow row) {
        Shortcut shortcut = rows[row.getIndex()].shortcut;
        promptShortcut(cast(Window) list.getRoot(), shortcut.title, (accelerator) { change(shortcut, accelerator); });
    });

    ScrolledWindow scroll = new ScrolledWindow();
    scroll.setPolicy(PolicyType.Never, PolicyType.Automatic);
    // The content gets the focus instead
    scroll.setFocusable(false);
    scroll.setChild(list);
    scroll.setVexpand(true);
    scroll.setHexpand(true);
    Box page = new Box(Orientation.Vertical, 0);
    page.append(search);
    page.append(scroll);
    return page;
}

unittest {
    enum CONTROL = ModifierType.ControlMask, SHIFT = ModifierType.ShiftMask, NONE = ModifierType.NoModifierMask;
    assert(getAccelerator('C', CONTROL | SHIFT, SHIFT) == "<Shift><Control>c");
    assert(getAccelerator('+', CONTROL | SHIFT, SHIFT) == "<Control>plus");
    assert(getAccelerator(KEY_ISO_Left_Tab, CONTROL | SHIFT, SHIFT) == "<Shift><Control>Tab");
    assert(getAccelerator(KEY_F1, NONE, NONE) == "F1");
    assert(getAccelerator('A', SHIFT, SHIFT) is null);
    assert(getAccelerator('a', NONE, NONE) is null);
}

/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Editor for the settings of a profile. Settings that don't have an effect yet are left out.
 */
module gx.tilix.prefeditor.profileeditor;

import std.experimental.logger : errorf, infof;
import std.file : mkdirRecurse;

import gid.gio.async_result : AsyncResult;
import gid.gio.file : File;
import gid.glib.error : ErrorWrap;
import gid.gobject.object : ObjectWrap;
import gid.gtk.box : Box;
import gid.gtk.button : Button;
import gid.gtk.check_button : CheckButton;
import gid.gtk.drop_down : DropDown;
import gid.gtk.entry : Entry;
import gid.gtk.file_dialog : FileDialog;
import gid.gtk.font_dialog_button : FontDialogButton;
import gid.gtk.grid : Grid;
import gid.gtk.label : Label;
import gid.gtk.spin_button : SpinButton;
import gid.gtk.stack : Stack;
import gid.gtk.stack_switcher : StackSwitcher;
import gid.gtk.string_list : StringList;
import gid.gtk.types : Align, Orientation, StateFlags;
import gid.gtk.widget : Widget;
import gid.gtk.window : Window;

import gx.tilix.colorschemes;
import gx.tilix.dialogs : showError;
import gx.tilix.preferences;
import gx.tilix.prefeditor.form;

class ProfileEditor {

private:
    SettingsBinder binder;
    Box page;
    string _profileUUID;

    ColorScheme[] schemes;
    DropDown schemeChoice;

    Widget createGeneralPage() {
        Form form = new Form(binder);
        Entry name = new Entry();
        binder.onLoad(["visible-name"], {
            string value = getProfileName(_profileUUID);
            // Not while it is empty to type a new one
            if (onRenamed !is null) onRenamed(value);
            if (name.getText() != value && !((name.getStateFlags() & StateFlags.FocusWithin) != 0 && name.getText().length == 0)) name.setText(value);
        });
        name.connectChanged(delegate() {
            string value = name.getText();
            if (value.length > 0) binder.store({ binder.settings.setString("visible-name", value); });
        });
        form.addRow("Profile name", name);
        form.addRow("Terminal title", binder.createTitle("terminal-title", terminalVariables));

        form.addHeading("Text Appearance");
        form.addRow("Terminal size", binder.createInteger("default-size-columns", 16, 511), new Label("columns"),
            binder.createInteger("default-size-rows", 4, 511), new Label("rows"),
            createReset(["default-size-columns", "default-size-rows"]));
        form.addRow("Cell spacing", binder.createDecimal("cell-width-scale", 1, 2, 0.1), new Label("width"),
            binder.createDecimal("cell-height-scale", 1, 2, 0.1), new Label("height"),
            createReset(["cell-width-scale", "cell-height-scale"]));
        form.addRow("Text blink mode",
            binder.createChoice(["Never", "Focused", "Unfocused", "Always"], "text-blink-mode"));
        CheckButton customFont = CheckButton.newWithLabel("Custom font");
        binder.onLoad(["use-system-font"], { customFont.setActive(!binder.settings.getBoolean("use-system-font")); });
        customFont.connectToggled(delegate() {
            binder.store({ binder.settings.setBoolean("use-system-font", !customFont.getActive()); });
        });
        FontDialogButton font = binder.createFont("Choose A Terminal Font", "font");
        binder.bindSensitive(font, "use-system-font", false);
        form.addRow(customFont, font);
        form.addRow("Word-wise select chars", binder.createText("select-by-word-chars"));

        form.addHeading("Cursor");
        form.addRow("Cursor", binder.createChoice(["Block", "IBeam", "Underline"], "cursor-shape"));
        form.addRow("Cursor blink mode", binder.createChoice(["System", "On", "Off"], "cursor-blink-mode"));

        form.addHeading("Notification");
        form.addRow("Terminal bell", binder.createChoice(["None", "Sound", "Icon", "Icon and sound"], "terminal-bell"));
        return form.createPage();
    }

    Button createReset(string[] keys) {
        Button button = Button.newWithLabel("Reset");
        button.connectClicked(delegate() {
            foreach (key; keys) binder.settings.reset(key);
        });
        return button;
    }

    Widget createCommandPage() {
        Form form = new Form(binder);
        form.addCheck("Run command as a login shell", "login-shell");
        form.addCheck("Run a custom command instead of my shell", "use-custom-command");
        Entry command = binder.createText("custom-command");
        binder.bindSensitive(command, "use-custom-command");
        form.addRow("Command", command);
        form.addRow("When command exits", binder.createChoice(
            ["Exit the terminal", "Restart the command", "Hold the terminal open"], "exit-action"));
        return form.createPage();
    }

    Widget createColorPage() {
        Form form = new Form(binder);
        schemeChoice = new DropDown();
        schemeChoice.setHalign(Align.Start);
        schemeChoice.connectNotify("selected", delegate() {
            binder.store({
                size_t index = schemeChoice.getSelected();
                if (index < schemes.length) schemes[index].apply(binder.settings);
            });
            // Selecting "Custom" doesn't change anything, so show the matching one again
            selectScheme();
        });
        Button exportButton = Button.newWithLabel("Export");
        exportButton.connectClicked(&exportScheme);
        form.addRow("Color scheme", schemeChoice, exportButton);
        // Any of the keys may be part of it
        binder.onChanged = &selectScheme;

        form.addHeading("Color palette");
        form.addCheck("Use theme colors for foreground/background", "use-theme-colors");
        Widget foreground = binder.createColor("Select Foreground Color", "foreground-color");
        Widget background = binder.createColor("Select Background Color", "background-color");
        binder.bindSensitive(foreground, "use-theme-colors", false);
        binder.bindSensitive(background, "use-theme-colors", false);
        form.addRow("Foreground", foreground);
        form.addRow("Background", background);

        Grid palette = new Grid();
        palette.setRowSpacing(6);
        palette.setColumnSpacing(6);
        immutable string[8] names = ["Black", "Red", "Green", "Orange", "Blue", "Purple", "Turquoise", "Grey"];
        foreach (int i, name; names) {
            palette.attach(binder.createPaletteColor("Select " ~ name ~ " Color", i), i, 0, 1, 1);
            palette.attach(binder.createPaletteColor("Select " ~ name ~ " Light Color", i + 8), i, 1, 1, 1);
        }
        form.addWide(palette);

        form.addHeading("Options");
        form.addCheck("Show bold text in bright colors", "bold-is-bright");
        addOptionalColors(form, "Bold", "bold-color-set",
            binder.createColor("Select Bold Color", "bold-color"));
        addOptionalColors(form, "Cursor", "cursor-colors-set",
            binder.createColor("Select Cursor Foreground Color", "cursor-foreground-color"),
            binder.createColor("Select Cursor Background Color", "cursor-background-color"));
        addOptionalColors(form, "Highlight", "highlight-colors-set",
            binder.createColor("Select Highlight Foreground Color", "highlight-foreground-color"),
            binder.createColor("Select Highlight Background Color", "highlight-background-color"));
        return form.createPage();
    }

    /// Adds colors for the text and optionally the background
    void addOptionalColors(Form form, string label, string key, Widget[] colors...) {
        foreach (color; colors) binder.bindSensitive(color, key);
        form.addRow(binder.createCheck(label, key), colors);
    }

    void selectScheme() {
        binder.withoutStoring({
            uint index = cast(uint) schemes.length;
            try {
                ColorScheme current = ColorScheme.fromSettings(binder.settings);
                foreach (i, scheme; schemes) {
                    if (!scheme.looksLike(current)) continue;
                    index = cast(uint) i;
                    break;
                }
            } catch (Exception e) {
                infof("The colors of the profile are invalid: %s", e.msg);
            }
            if (schemeChoice.getSelected() != index) schemeChoice.setSelected(index);
        });
    }

    void exportScheme() {
        Window window = cast(Window) page.getRoot();
        ColorScheme scheme;
        try {
            scheme = ColorScheme.fromSettings(binder.settings);
            // New schemes are only found there
            mkdirRecurse(getUserSchemesDir());
        } catch (Exception e) {
            showError(window, "Could not export the color scheme", e.msg);
            return;
        }
        FileDialog dialog = new FileDialog();
        dialog.setTitle("Export Color Scheme");
        dialog.setInitialFolder(File.newForPath(getUserSchemesDir()));
        dialog.setInitialName("Custom.json");
        dialog.save(window, null, delegate(ObjectWrap source, AsyncResult result) {
            try {
                File file = dialog.saveFinish(result);
                if (file is null) return;
                saveColorScheme(scheme, file.getPath());
                updateSchemes();
            } catch (ErrorWrap e) {
                infof("Color scheme not exported: %s", e.msg);
            } catch (Exception e) {
                errorf("Could not export the color scheme: %s", e.msg);
                showError(window, "Could not export the color scheme", e.msg);
            }
        });
    }

    Widget createScrollingPage() {
        Form form = new Form(binder);
        form.addCheck("Show scrollbar", "show-scrollbar");
        form.addCheck("Scroll on output", "scroll-on-output");
        form.addCheck("Scroll on keystroke", "scroll-on-keystroke");
        CheckButton limit = CheckButton.newWithLabel("Limit scrollback to:");
        binder.onLoad(["scrollback-unlimited"], {
            limit.setActive(!binder.settings.getBoolean("scrollback-unlimited"));
        });
        limit.connectToggled(delegate() {
            binder.store({ binder.settings.setBoolean("scrollback-unlimited", !limit.getActive()); });
        });
        SpinButton lines = binder.createInteger("scrollback-lines", 256, int.max, 256);
        binder.bindSensitive(lines, "scrollback-unlimited", false);
        form.addRow(limit, lines, new Label("lines"));
        return form.createPage();
    }

    Widget createCompatibilityPage() {
        Form form = new Form(binder);
        string[] keys = ["Automatic", "Control-H", "ASCII DEL", "Escape sequence", "TTY"];
        form.addRow("Backspace key generates", binder.createChoice(keys, "backspace-binding"));
        form.addRow("Delete key generates", binder.createChoice(keys, "delete-binding"));
        form.addRow("Ambiguous-width characters",
            binder.createChoice(["Narrow", "Wide"], "cjk-utf8-ambiguous-width", 1));
        return form.createPage();
    }

public:

    /// Called with the name of the profile when it changes or another one is shown
    void delegate(string name) onRenamed;

    this() {
        binder = new SettingsBinder();
        Stack stack = new Stack();
        stack.addTitled(createGeneralPage(), "general", "General");
        stack.addTitled(createCommandPage(), "command", "Command");
        stack.addTitled(createColorPage(), "color", "Color");
        stack.addTitled(createScrollingPage(), "scrolling", "Scrolling");
        stack.addTitled(createCompatibilityPage(), "compatibility", "Compatibility");
        StackSwitcher switcher = new StackSwitcher();
        switcher.setStack(stack);
        switcher.setHalign(Align.Center);
        switcher.setMarginTop(12);
        page = new Box(Orientation.Vertical, 0);
        page.append(switcher);
        page.append(stack);
    }

    @property Widget widget() {
        return page;
    }

    @property string profileUUID() {
        return _profileUUID;
    }

    /// Shows another profile
    @property void profileUUID(string value) {
        if (value == _profileUUID) return;
        _profileUUID = value;
        binder.settings = getProfileSettings(value);
    }

    /// Loads the color schemes from their files again
    void updateSchemes() {
        schemes = loadColorSchemes();
        string[] names;
        foreach (scheme; schemes) names ~= scheme.name;
        binder.withoutStoring({ schemeChoice.setModel(new StringList(names ~ "Custom")); });
        if (binder.settings !is null) selectScheme();
    }
}

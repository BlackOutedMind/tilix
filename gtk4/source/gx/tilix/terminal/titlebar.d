/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

module gx.tilix.terminal.titlebar;

import gid.gio.menu : Menu;
import gid.glib.error : ErrorWrap;
import gid.glib.global : timeoutAddSeconds;
import gid.glib.types : PRIORITY_DEFAULT, SOURCE_REMOVE;
import gid.gtk.box : Box;
import gid.gtk.button : Button;
import gid.gtk.image : Image;
import gid.gtk.label : Label;
import gid.gtk.menu_button : MenuButton;
import gid.gtk.spinner : Spinner;
import gid.gtk.toggle_button : ToggleButton;
import gid.gtk.types : Align, Orientation;
import gid.pango.attr_list : AttrList;
import gid.pango.global : parseMarkup;
import gid.pango.types : EllipsizeMode;

/**
 * Shows the title and state of a terminal. The actions are provided by the terminal it is in.
 */
class TitleBar : Box {

private:
    enum BELL_SECONDS = 5;

    Label label;
    Spinner bell;
    Image newOutput;
    Image readOnly;
    ToggleButton synchronizeInput;
    Button maximize;

    string title;
    // Identifies the last bell, only that one hides the spinner
    uint bellCount;

    Button createButton(string icon, string tooltip, string action) {
        Button button = Button.newFromIconName(icon);
        button.setHasFrame(false);
        button.setFocusOnClick(false);
        button.setTooltipText(tooltip);
        button.setActionName(action);
        return button;
    }

    Image createImage(string icon, string tooltip) {
        Image image = Image.newFromIconName(icon);
        image.setTooltipText(tooltip);
        image.setVisible(false);
        return image;
    }

public:

    /**
     * Params:
     *  menu = Menu to show for the title
     *  onMenuOpening = Called before it is shown
     *  onMenuClosed = Called after it was closed, should focus the terminal
     */
    this(Menu menu, void delegate() onMenuOpening, void delegate() onMenuClosed) {
        super(Orientation.Horizontal, 0);
        addCssClass("terminal-titlebar");

        label = new Label();
        // The end tends to be more specific, for example if it is a path
        label.setEllipsize(EllipsizeMode.Start);
        Box content = new Box(Orientation.Horizontal, 6);
        content.append(label);
        content.append(Image.newFromIconName("pan-down-symbolic"));
        MenuButton menuButton = new MenuButton();
        menuButton.setHasFrame(false);
        menuButton.setFocusOnClick(false);
        menuButton.setChild(content);
        menuButton.setMenuModel(menu);
        // Otherwise the button keeps the focus
        menuButton.getPopover().connectClosed(delegate() { onMenuClosed(); });
        menuButton.setCreatePopupFunc(delegate(MenuButton button) { onMenuOpening(); });
        // The rest stays free as a place to drag or click
        menuButton.setHexpand(true);
        menuButton.setHalign(Align.Start);
        append(menuButton);

        bell = new Spinner();
        bell.setTooltipText("Terminal bell");
        bell.setVisible(false);
        append(bell);
        newOutput = createImage("insert-text-symbolic", "New output");
        append(newOutput);
        readOnly = createImage("changes-prevent-symbolic", "Read-only");
        append(readOnly);

        synchronizeInput = new ToggleButton();
        synchronizeInput.setIconName("input-keyboard-symbolic");
        synchronizeInput.setHasFrame(false);
        synchronizeInput.setFocusOnClick(false);
        synchronizeInput.setTooltipText("Synchronize input of this terminal");
        synchronizeInput.setActionName("terminal.synchronize-input");
        synchronizeInput.setVisible(false);
        append(synchronizeInput);

        maximize = createButton("window-maximize-symbolic", "Maximize", "terminal.maximize");
        append(maximize);
        append(createButton("window-close-symbolic", "Close", "terminal.close"));
    }

    /// Sets the title, which can contain Pango markup
    void setTitle(string value) {
        if (value == title) return;
        title = value;
        try {
            AttrList attributes;
            string text;
            dchar accelerator;
            parseMarkup(value, 0, attributes, text, accelerator);
            label.setMarkup(value);
        } catch (ErrorWrap e) {
            label.setText(value);
        }
    }

    void setFocused(bool focused) {
        if (focused) addCssClass("focused");
        else removeCssClass("focused");
    }

    void setMaximized(bool maximized) {
        maximize.setIconName(maximized ? "window-restore-symbolic" : "window-maximize-symbolic");
        maximize.setTooltipText(maximized ? "Restore" : "Maximize");
    }

    void setReadOnly(bool value) {
        readOnly.setVisible(value);
    }

    void setNewOutput(bool value) {
        if (newOutput.getVisible() != value) newOutput.setVisible(value);
    }

    /// Whether to show the button for it, its state is the one of the action
    void setSynchronizeInputVisible(bool value) {
        synchronizeInput.setVisible(value);
    }

    /// Shows for some time that the bell rang
    void ringBell() {
        bell.setVisible(true);
        bell.start();
        uint current = ++bellCount;
        timeoutAddSeconds(PRIORITY_DEFAULT, BELL_SECONDS, delegate() {
            if (current == bellCount) {
                bell.stop();
                bell.setVisible(false);
            }
            return SOURCE_REMOVE;
        });
    }
}

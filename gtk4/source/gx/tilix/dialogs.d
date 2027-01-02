/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Dialogs, these return immediately and report the result later.
 */
module gx.tilix.dialogs;

import std.string : strip;

import gid.gdk.types : KEY_Escape, ModifierType;
import gid.gio.async_result : AsyncResult;
import gid.glib.error : ErrorWrap;
import gid.glib.global : idleAdd;
import gid.glib.types : PRIORITY_DEFAULT_IDLE, SOURCE_REMOVE;
import gid.gobject.object : ObjectWrap;
import gid.gtk.alert_dialog : AlertDialog;
import gid.gtk.button : Button;
import gid.gtk.entry : Entry;
import gid.gtk.event_controller_key : EventControllerKey;
import gid.gtk.header_bar : HeaderBar;
import gid.gtk.window : Window;

void showError(Window parent, string message, string detail) {
    AlertDialog dialog = AlertDialog.builder().build();
    dialog.setMessage(message);
    dialog.setDetail(detail);
    // The window may not be visible yet, the dialog would not be attached to it then
    idleAdd(PRIORITY_DEFAULT_IDLE, delegate() {
        dialog.show(parent);
        return SOURCE_REMOVE;
    });
}

/**
 * Asks for confirmation
 *
 * Params:
 *  parent = Window to show the dialog for
 *  message = The question
 *  detail = Further explanation
 *  acceptLabel = Label of the button to go ahead
 *  onAccept = Called if the user chose that button
 */
void confirm(Window parent, string message, string detail, string acceptLabel, void delegate() onAccept) {
    AlertDialog dialog = AlertDialog.builder().build();
    dialog.setMessage(message);
    dialog.setDetail(detail);
    dialog.setButtons(["Cancel", acceptLabel]);
    dialog.setCancelButton(0);
    dialog.setDefaultButton(1);
    dialog.choose(parent, null, delegate(ObjectWrap source, AsyncResult result) {
        int button;
        try {
            button = dialog.chooseFinish(result);
        } catch (ErrorWrap e) {
            return;
        }
        if (button == 1) onAccept();
    });
}

/**
 * Asks for a text, onAccept is not called if it is empty
 */
void promptText(Window parent, string title, string text, void delegate(string text) onAccept) {
    Window dialog = new Window();
    dialog.setTitle(title);
    dialog.setTransientFor(parent);
    dialog.setModal(true);
    dialog.setDestroyWithParent(true);

    Entry entry = new Entry();
    entry.setText(text);
    entry.setWidthChars(40);
    entry.setMarginTop(18);
    entry.setMarginBottom(18);
    entry.setMarginStart(18);
    entry.setMarginEnd(18);
    dialog.setChild(entry);

    Button cancel = Button.newWithLabel("Cancel");
    cancel.connectClicked(delegate() { dialog.close(); });
    Button accept = Button.newWithLabel("OK");
    accept.addCssClass("suggested-action");
    void delegate() onDone = {
        string value = entry.getText().strip();
        dialog.close();
        if (value.length > 0) onAccept(value);
    };
    accept.connectClicked(onDone);
    entry.connectActivate(onDone);

    EventControllerKey key = new EventControllerKey();
    key.connectKeyPressed(delegate bool(uint keyval, uint keycode, ModifierType state) {
        if (keyval != KEY_Escape) return false;
        dialog.close();
        return true;
    });
    dialog.addController(key);

    HeaderBar header = new HeaderBar();
    header.setShowTitleButtons(false);
    header.packStart(cancel);
    header.packEnd(accept);
    dialog.setTitlebar(header);
    dialog.present();
}

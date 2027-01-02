/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * The window to change the preferences
 */
module gx.tilix.prefeditor.prefwindow;

import gid.gio.settings : Settings;
import gid.gtk.application : Application;
import gid.gtk.box : Box;
import gid.gtk.button : Button;
import gid.gtk.header_bar : HeaderBar;
import gid.gtk.image : Image;
import gid.gtk.label : Label;
import gid.gtk.list_box : ListBox;
import gid.gtk.list_box_row : ListBoxRow;
import gid.gtk.scrolled_window : ScrolledWindow;
import gid.gtk.separator : Separator;
import gid.gtk.stack : Stack;
import gid.gtk.types : Align, Orientation, PolicyType;
import gid.gtk.widget : Widget;
import gid.gtk.window : Window;
import gid.pango.types : EllipsizeMode;

import gx.tilix.dialogs : confirm;
import gx.tilix.preferences;
import gx.tilix.prefeditor.form;
import gx.tilix.prefeditor.pages;
import gx.tilix.prefeditor.profileeditor;
import gx.tilix.prefeditor.shortcutspage;

private enum PROFILE_PAGE = "profile";

/**
 * Creates its window once and then only hides it, changes apply immediately
 */
class PreferencesWindow {

private:
    Application application;
    Window window;
    Stack stack;
    ListBox list;
    Settings gsSettings;
    Settings gsProfileList;
    void delegate() updateMonitors;

    // Names of the pages, the profiles follow after them in the list
    string[] pages;
    string[] profiles;
    Label[] profileLabels;
    ProfileEditor profileEditor;
    Button useButton;
    Button deleteButton;

    void addPage(string title, Widget page) {
        pages ~= title;
        stack.addNamed(page, title);
        list.append(createRow(new Label(title)));
    }

    ListBoxRow createRow(Label label, Widget icon = null) {
        label.setHalign(Align.Start);
        label.setHexpand(true);
        label.setEllipsize(EllipsizeMode.End);
        Box box = new Box(Orientation.Horizontal, 6);
        box.setMarginTop(6);
        box.setMarginBottom(6);
        box.append(label);
        if (icon !is null) box.append(icon);
        ListBoxRow row = new ListBoxRow();
        row.setChild(box);
        return row;
    }

    /// Updates the list, keeps the selected profile unless it is gone
    void updateProfiles() {
        ListBoxRow selected = list.getSelectedRow();
        bool isProfileSelected = selected !is null && selected.getIndex() >= pages.length;
        // Selecting another row while they are removed would load its profile
        string current = profileEditor.profileUUID;
        profiles = null;
        profileLabels = null;
        for (ListBoxRow row; (row = list.getRowAtIndex(cast(int) pages.length)) !is null;) list.remove(row);

        string defaultProfile = getDefaultProfileUUID();
        foreach (uuid; getProfileUUIDs()) {
            Image icon;
            if (uuid == defaultProfile) {
                icon = Image.newFromIconName("object-select-symbolic");
                icon.setTooltipText("Used for new terminals");
            }
            Label label = new Label(getProfileName(uuid));
            profiles ~= uuid;
            profileLabels ~= label;
            list.append(createRow(label, icon));
        }
        if (isProfileSelected) selectProfile(current);
        updateButtons();
    }

    void updateButtons() {
        useButton.setSensitive(profileEditor.profileUUID != getDefaultProfileUUID());
        deleteButton.setSensitive(profiles.length > 1);
    }

    void selectProfile(string uuid) {
        size_t index;
        foreach (i, profile; profiles) {
            if (profile == uuid) index = i;
        }
        list.selectRow(list.getRowAtIndex(cast(int) (pages.length + index)));
    }

    void onRowSelected(ListBoxRow row) {
        if (row is null) return;
        size_t index = row.getIndex();
        if (index < pages.length) {
            stack.setVisibleChildName(pages[index]);
            window.setTitle(pages[index]);
            return;
        }
        index -= pages.length;
        if (index >= profiles.length) return;
        profileEditor.profileUUID = profiles[index];
        stack.setVisibleChildName(PROFILE_PAGE);
        updateButtons();
        updateProfileTitle();
    }

    void updateProfileTitle() {
        window.setTitle("Profile: " ~ getProfileName(profileEditor.profileUUID));
    }

    void onProfileRenamed(string name) {
        foreach (i, uuid; profiles) {
            if (uuid == profileEditor.profileUUID) profileLabels[i].setText(name);
        }
        ListBoxRow row = list.getSelectedRow();
        if (row !is null && row.getIndex() >= pages.length) updateProfileTitle();
    }

    void confirmDelete() {
        string uuid = profileEditor.profileUUID;
        if (!gsSettings.getBoolean("prompt-on-delete-profile")) {
            deleteProfile(uuid);
            return;
        }
        confirm(window, "Delete the profile “" ~ getProfileName(uuid) ~ "”?",
            "Terminals that use it switch to the default profile.", "Delete", { deleteProfile(uuid); });
    }

    Widget createProfilePage() {
        profileEditor = new ProfileEditor();
        profileEditor.onRenamed = &onProfileRenamed;
        useButton = Button.newWithLabel("Use for New Terminals");
        useButton.connectClicked(delegate() { setDefaultProfile(profileEditor.profileUUID); });
        Button clone = Button.newWithLabel("Clone");
        clone.connectClicked(delegate() {
            string uuid = profileEditor.profileUUID;
            selectProfile(createProfile(getProfileName(uuid) ~ " (Copy)", uuid));
        });
        deleteButton = Button.newWithLabel("Delete");
        deleteButton.connectClicked(&confirmDelete);
        Box buttons = new Box(Orientation.Horizontal, 6);
        buttons.setMarginTop(6);
        buttons.setMarginBottom(6);
        buttons.setMarginStart(6);
        buttons.setMarginEnd(6);
        deleteButton.setHexpand(true);
        deleteButton.setHalign(Align.End);
        buttons.append(useButton);
        buttons.append(clone);
        buttons.append(deleteButton);

        Box page = new Box(Orientation.Vertical, 0);
        page.append(profileEditor.widget);
        page.append(new Separator(Orientation.Horizontal));
        page.append(buttons);
        return page;
    }

    Widget createProfilesHeader() {
        Label label = new Label("Profiles");
        label.addCssClass("heading");
        label.setHalign(Align.Start);
        label.setHexpand(true);
        Button add = Button.newFromIconName("list-add-symbolic");
        add.setHasFrame(false);
        add.setTooltipText("Add profile");
        add.connectClicked(delegate() { selectProfile(createProfile("New Profile")); });
        Box box = new Box(Orientation.Horizontal, 6);
        box.setMarginTop(12);
        box.setMarginStart(8);
        box.append(label);
        box.append(add);
        return box;
    }

    void createUI() {
        stack = new Stack();
        list = new ListBox();
        list.addCssClass("navigation-sidebar");

        SettingsBinder binder = new SettingsBinder();
        addPage("Global", createGlobalPage(binder));
        addPage("Appearance", createAppearancePage(binder));
        addPage("Quake", createQuakePage(binder, updateMonitors));
        binder.settings = gsSettings;
        SettingsBinder shortcutBinder = new SettingsBinder();
        addPage("Shortcuts", createShortcutsPage(shortcutBinder));
        shortcutBinder.settings = new Settings(SETTINGS_KEY_BINDINGS_ID);
        stack.addNamed(createProfilePage(), PROFILE_PAGE);
        profileEditor.profileUUID = getDefaultProfileUUID();

        list.setHeaderFunc(delegate(ListBoxRow row, ListBoxRow before) {
            row.setHeader(row.getIndex() == pages.length ? createProfilesHeader() : null);
        });
        list.connectRowSelected(&onRowSelected);

        ScrolledWindow scroll = new ScrolledWindow();
        scroll.setPolicy(PolicyType.Never, PolicyType.Automatic);
        // The content gets the focus instead
        scroll.setFocusable(false);
        scroll.setSizeRequest(200, -1);
        scroll.setChild(list);
        Box content = new Box(Orientation.Horizontal, 0);
        content.append(scroll);
        content.append(new Separator(Orientation.Vertical));
        content.append(stack);
        window = new Window();
        window.setDefaultSize(860, 620);
        window.setTitlebar(new HeaderBar());
        window.setChild(content);
        window.connectCloseRequest(delegate bool() {
            window.setVisible(false);
            // Otherwise the application would keep running because of it
            window.setApplication(null);
            return true;
        });
    }

public:

    this(Application application) {
        this.application = application;
        gsSettings = new Settings(SETTINGS_ID);
        createUI();
        gsProfileList = new Settings(SETTINGS_PROFILE_LIST_ID);
        gsProfileList.connectChanged(null, delegate(string key) { updateProfiles(); });
        updateProfiles();
        list.selectRow(list.getRowAtIndex(0));
    }

    /**
     * Shows the window
     *
     * Params:
     *  profileUUID = Profile to select, or null to keep the page
     */
    void present(string profileUUID = null) {
        if (!window.getVisible()) {
            // These could have changed
            updateMonitors();
            profileEditor.updateSchemes();
            window.setApplication(application);
        }
        if (profileUUID !is null) selectProfile(profileUUID);
        window.present();
    }
}

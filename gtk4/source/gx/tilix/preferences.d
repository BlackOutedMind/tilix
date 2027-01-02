/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Access to the settings, these are the same ones the GTK 3 version uses so that
 * profiles and shortcuts carry over.
 */
module gx.tilix.preferences;

import std.algorithm : canFind;

import gid.gio.settings : Settings;
import gid.gio.settings_schema_source : SettingsSchemaSource;

enum SETTINGS_ID = "com.gexperts.Tilix.Settings";
enum SETTINGS_KEY_BINDINGS_ID = "com.gexperts.Tilix.Keybindings";
enum SETTINGS_PROFILE_LIST_ID = "com.gexperts.Tilix.ProfilesList";
enum SETTINGS_PROFILE_ID = "com.gexperts.Tilix.Profile";
enum SETTINGS_PROFILE_PATH = "/com/gexperts/Tilix/profiles/";
enum SETTINGS_DESKTOP_ID = "org.gnome.desktop.interface";

// Values of the enums in the settings schema
enum ThemeVariant { SYSTEM = 0, LIGHT = 1, DARK = 2 }
enum BellMode { NONE = 0, SOUND = 1, ICON = 2, ICON_SOUND = 3 }
enum TitleStyle { NORMAL = 0, SMALL = 1, NONE = 2 }
enum WindowStyle { NORMAL = 0, DISABLE_CSD = 1, DISABLE_CSD_HIDE_TOOLBAR = 2, BORDERLESS = 3 }
enum ExitAction { CLOSE = 0, RESTART = 1, HOLD = 2 }

string getDefaultProfileUUID() {
    return new Settings(SETTINGS_PROFILE_LIST_ID).getString("default");
}

string[] getProfileUUIDs() {
    return new Settings(SETTINGS_PROFILE_LIST_ID).getStrv("list");
}

bool isProfile(string uuid) {
    return getProfileUUIDs().canFind(uuid);
}

Settings getProfileSettings(string uuid) {
    return Settings.newWithPath(SETTINGS_PROFILE_ID, SETTINGS_PROFILE_PATH ~ uuid ~ "/");
}

/**
 * Returns the GNOME desktop settings, or null on systems that don't have
 * the schema or an old version of it without the key.
 */
Settings getDesktopSettings(string requiredKey) {
    auto schema = SettingsSchemaSource.getDefault().lookup(SETTINGS_DESKTOP_ID, true);
    if (schema is null || !schema.hasKey(requiredKey)) return null;
    return new Settings(SETTINGS_DESKTOP_ID);
}

/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Access to the settings, these are the same ones the GTK 3 version uses so that
 * profiles and shortcuts carry over.
 */
module gx.tilix.preferences;

import std.algorithm : canFind, filter;
import std.array : array;
import std.uuid : randomUUID;

import gid.gio.settings : Settings;
import gid.gio.settings_schema_source : SettingsSchemaSource;
import gid.glib.variant : Variant;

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

// The profile that exists if the user didn't create any, it has no name then
private enum INITIAL_PROFILE_UUID = "2b7c4080-0ddd-46c5-8f23-563fd3ba789d";

private Settings getProfileList() {
    return new Settings(SETTINGS_PROFILE_LIST_ID);
}

string getDefaultProfileUUID() {
    string uuid = getProfileList().getString("default");
    string[] uuids = getProfileUUIDs();
    return uuids.length == 0 || uuids.canFind(uuid) ? uuid : uuids[0];
}

void setDefaultProfile(string uuid) {
    getProfileList().setString("default", uuid);
}

string[] getProfileUUIDs() {
    return getProfileList().getStrv("list");
}

bool isProfile(string uuid) {
    return getProfileUUIDs().canFind(uuid);
}

Settings getProfileSettings(string uuid) {
    return Settings.newWithPath(SETTINGS_PROFILE_ID, SETTINGS_PROFILE_PATH ~ uuid ~ "/");
}

string getProfileName(string uuid) {
    Settings settings = getProfileSettings(uuid);
    if (uuid == INITIAL_PROFILE_UUID && settings.getUserValue("visible-name") is null) return "Default";
    return settings.getString("visible-name");
}

/**
 * Creates a profile and returns its UUID
 *
 * Params:
 *  name = Name of the profile
 *  sourceUUID = Profile to copy the settings from, or null for the default values
 */
string createProfile(string name, string sourceUUID = null) {
    string uuid = randomUUID().toString();
    Settings settings = getProfileSettings(uuid);
    if (sourceUUID !is null) {
        Settings source = getProfileSettings(sourceUUID);
        foreach (key; source.settingsSchema.listKeys()) {
            Variant value = source.getUserValue(key);
            // Each shortcut can only be for one profile
            if (value !is null && key != "shortcut") settings.setValue(key, value);
        }
    }
    settings.setString("visible-name", name);
    getProfileList().setStrv("list", getProfileUUIDs() ~ uuid);
    return uuid;
}

/// Deletes a profile, the last one is kept
void deleteProfile(string uuid) {
    string[] uuids = getProfileUUIDs().filter!(other => other != uuid).array;
    if (uuids.length == 0) return;
    // First, because terminals switch to it when the profile is gone
    if (getDefaultProfileUUID() == uuid) setDefaultProfile(uuids[0]);
    getProfileList().setStrv("list", uuids);
    // The path can't be removed, but it is empty without any values
    Settings settings = getProfileSettings(uuid);
    foreach (key; settings.settingsSchema.listKeys()) settings.reset(key);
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

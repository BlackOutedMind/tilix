/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

import std.stdio : stderr;

import gid.gio.global : resourcesRegister;
import gid.gio.resource : Resource;
import gid.gio.settings_schema_source : SettingsSchemaSource;
import gid.glib.bytes : Bytes;

import gx.tilix.application : Tilix;
import gx.tilix.preferences : SETTINGS_ID;

int main(string[] args) {
    // GSettings aborts the process when a schema is missing, so give a usable message instead
    SettingsSchemaSource source = SettingsSchemaSource.getDefault();
    if (source is null || source.lookup(SETTINGS_ID, true) is null) {
        stderr.writeln("The Tilix settings schema is not installed, see gtk4/README.md");
        return 1;
    }
    resourcesRegister(Resource.newFromData(new Bytes(cast(ubyte[]) import("tilix-gtk4.gresource").dup)));
    return new Tilix().run(args);
}

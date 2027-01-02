/*
 * This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not
 * distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.
 */

/**
 * Color schemes, the files have the same format as in the GTK 3 version.
 */
module gx.tilix.colorschemes;

import std.algorithm : canFind, filter, sort;
import std.array : array;
import std.exception : enforce;
import std.experimental.logger : warningf;
import std.file : SpanMode, dirEntries, exists, isDir, readText, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.math : round;
import std.path : baseName, buildPath, stripExtension;
import std.string : format, toLower;

import gid.gdk.rgba : RGBA;
import gid.gio.settings : Settings;
import gid.glib.global : getSystemDataDirs, getUserConfigDir;

enum PALETTE_SIZE = 16;

/// Colors that are only used if they are enabled, the key for that has different names in files and settings
private struct OptionalColors {
    string fileKey;
    string settingsKey;
    string[] colorKeys;
}

private immutable OptionalColors[] optionalColors = [
    OptionalColors("use-bold-color", "bold-color-set", ["bold-color"]),
    OptionalColors("use-badge-color", "badge-color-set", ["badge-color"]),
    OptionalColors("use-highlight-color", "highlight-colors-set", ["highlight-foreground-color", "highlight-background-color"]),
    OptionalColors("use-cursor-color", "cursor-colors-set", ["cursor-foreground-color", "cursor-background-color"])
];

private immutable string[] textColorKeys = ["foreground-color", "background-color"];

/// Returns the color as #RRGGBB
string toHex(RGBA color) {
    int value(float component) {
        return cast(int) round(component * 255);
    }

    return format("#%02X%02X%02X", value(color.red), value(color.green), value(color.blue));
}

private string normalizeColor(string text) {
    RGBA color;
    enforce(color.parse(text), "Invalid color " ~ text);
    return toHex(color);
}

struct ColorScheme {
    string name;
    bool useThemeColors;
    string[] palette;
    /// By their key
    string[string] colors;
    /// The optional colors in use, by the key in the settings
    bool[string] enabled;

    static ColorScheme fromSettings(Settings settings) {
        ColorScheme scheme;
        scheme.useThemeColors = settings.getBoolean("use-theme-colors");
        foreach (color; settings.getStrv("palette")) scheme.palette ~= normalizeColor(color);
        foreach (key; textColorKeys) scheme.colors[key] = normalizeColor(settings.getString(key));
        foreach (optional; optionalColors) {
            scheme.enabled[optional.settingsKey] = settings.getBoolean(optional.settingsKey);
            foreach (key; optional.colorKeys) scheme.colors[key] = normalizeColor(settings.getString(key));
        }
        return scheme;
    }

    static ColorScheme fromJson(string content) {
        JSONValue root = parseJSON(content);
        ColorScheme scheme;
        scheme.name = root["name"].str;
        scheme.useThemeColors = root["use-theme-colors"].type == JSONType.true_;
        foreach (color; root["palette"].array) scheme.palette ~= normalizeColor(color.str);
        enforce(scheme.palette.length == PALETTE_SIZE, "The palette needs 16 colors");

        bool readColor(string key) {
            auto color = key in root;
            if (color is null || color.str.length == 0) return false;
            scheme.colors[key] = normalizeColor(color.str);
            return true;
        }

        foreach (key; textColorKeys) enforce(readColor(key) || scheme.useThemeColors, key ~ " is missing");
        foreach (optional; optionalColors) {
            auto enabled = optional.fileKey in root;
            scheme.enabled[optional.settingsKey] = enabled !is null && enabled.type == JSONType.true_;
            foreach (key; optional.colorKeys) readColor(key);
        }
        return scheme;
    }

    string toJson() const {
        JSONValue root = ["name": name];
        root["comment"] = "";
        root["use-theme-colors"] = useThemeColors;
        root["palette"] = palette;
        foreach (key, color; colors) root[key] = color;
        foreach (optional; optionalColors) root[optional.fileKey] = enabled.get(optional.settingsKey, false);
        return root.toPrettyString();
    }

    void apply(Settings settings) const {
        settings.setBoolean("use-theme-colors", useThemeColors);
        settings.setStrv("palette", palette.dup);
        if (!useThemeColors) {
            foreach (key; textColorKeys) settings.setString(key, colors[key]);
        }
        foreach (optional; optionalColors) {
            bool use = enabled.get(optional.settingsKey, false);
            if (use) {
                foreach (key; optional.colorKeys) {
                    if (key in colors) settings.setString(key, colors[key]);
                }
            }
            settings.setBoolean(optional.settingsKey, use);
        }
    }

    /// Whether both look the same, which ignores colors that are not used
    bool looksLike(const ColorScheme other) const {
        bool sameColor(string key) {
            return colors.get(key, null) == other.colors.get(key, null);
        }

        if (useThemeColors != other.useThemeColors || palette != other.palette) return false;
        if (!useThemeColors) {
            foreach (key; textColorKeys) {
                if (!sameColor(key)) return false;
            }
        }
        foreach (optional; optionalColors) {
            bool use = enabled.get(optional.settingsKey, false);
            if (use != other.enabled.get(optional.settingsKey, false)) return false;
            if (!use) continue;
            foreach (key; optional.colorKeys) {
                // Files don't need to have all of them, the previous color is kept then
                if (key in colors && key in other.colors && !sameColor(key)) return false;
            }
        }
        return true;
    }
}

/// Where the color schemes of the user are
string getUserSchemesDir() {
    return buildPath(getUserConfigDir(), "tilix", "schemes");
}

ColorScheme[] loadColorSchemes() {
    ColorScheme[] schemes;
    string[] directories;
    foreach (directory; getSystemDataDirs()) directories ~= buildPath(directory, "tilix", "schemes");
    directories ~= getUserSchemesDir();
    foreach (i, directory; directories) {
        if (directories[0 .. i].canFind(directory) || !directory.exists || !directory.isDir) continue;
        foreach (file; dirEntries(directory, "*.json", SpanMode.shallow)) {
            try {
                schemes ~= ColorScheme.fromJson(readText(file.name));
            } catch (Exception e) {
                warningf("%s is not a valid color scheme: %s", file.name, e.msg);
            }
        }
    }
    schemes.sort!((a, b) => a.name.toLower() < b.name.toLower());
    return schemes;
}

/// Saves a color scheme, it is named like the file
void saveColorScheme(ColorScheme scheme, string filename) {
    scheme.name = filename.baseName.stripExtension;
    write(filename, scheme.toJson());
}

unittest {
    string content = `{"name": "Test", "use-theme-colors": false, "foreground-color": "#839496",
        "background-color": "#00002B2B3636", "use-cursor-color": true, "cursor-background-color": "#ff0000", "palette": [`;
    foreach (i; 0 .. PALETTE_SIZE) content ~= (i > 0 ? "," : "") ~ `"#0000CCCC0000"`;
    ColorScheme scheme = ColorScheme.fromJson(content ~ "]}");
    assert(scheme.colors["background-color"] == "#002B36");
    assert(scheme.palette[15] == "#00CC00");
    assert(scheme.enabled["cursor-colors-set"] && !scheme.enabled["bold-color-set"]);

    ColorScheme copy = ColorScheme.fromJson(scheme.toJson());
    assert(copy.looksLike(scheme));
    copy.colors["bold-color"] = "#123456";
    assert(copy.looksLike(scheme));
    copy.enabled["bold-color-set"] = true;
    assert(!copy.looksLike(scheme));
    copy = ColorScheme.fromJson(scheme.toJson());
    copy.colors["foreground-color"] = "#000000";
    assert(!copy.looksLike(scheme));
    copy.useThemeColors = scheme.useThemeColors = true;
    assert(copy.looksLike(scheme));
}

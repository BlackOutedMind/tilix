# Tilix GTK 4 port

Work in progress port of Tilix to GTK 4. It lives next to the GTK 3 version, which remains the one to use, until it can
replace it. GtkD doesn't support GTK 4 so this uses [giD](https://github.com/Kymorphia/gid) for the bindings instead.

## Building

GLib >= 2.80, GTK 4 and the GTK 4 version of VTE (`libvte-2.91-gtk4`) are required, along with a D compiler, dub and
`glib-compile-resources`, which is part of the development files of GLib:

```
cd gtk4
dub build
./tilix-gtk4
```

The settings schema has to be installed, which is the case if Tilix itself is. Settings are shared with the GTK 3 version,
including profiles and shortcuts, but both can run at the same time.

## Status

- [x] Window with a single terminal using the default profile
- [x] Copy, paste, zoom, reset and fullscreen with the configured shortcuts
- [x] Options `--working-directory`, `--command` and `--session`
- [x] Splitting, resizing and maximizing terminals, double click on a splitter to give them the same size
- [x] Sessions as tabs, which are always used for now even if the settings say to use the sidebar
- [x] Saving and opening sessions, in the same format as the GTK 3 version
- [x] Synchronized input
- [x] Header bar and terminal title bars, including switching profiles and the window styles
- [x] Moving terminals by dragging their title bar, to other sessions and windows or out of the window
- [ ] Sidebar
- [ ] Find, editing the window title, selecting the encoding
- [ ] Transparency, background image, badges
- [ ] Custom links, triggers, notifications, password manager, bookmarks
- [ ] Preferences
- [ ] Quake mode
- [ ] Translations, Flatpak support, Meson build

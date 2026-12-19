--8<-- "espanso/shortcuts/README.md"

## GNOME custom keybindings

`distro_config/set_custom_shortcuts.sh` binds these global GNOME shortcuts:

| Shortcut | Action |
|----------|--------|
| Super+E | Open the file manager (`nautilus --new-window`) |
| Super+R | Restart the PC |
| Super+T | Shut down the PC |
| Super+Ctrl+S | Open Settings |
| Ctrl+Shift+Esc | Open Mission Center (task manager) |
| Super+C | Open GNOME Characters |
| Super+Shift+B | Back up AI state (`ai-state-sync push`) |
| Super+J | Show the shortcut cheat-sheet (rofi popup) |
| Super+Alt+B | Restore AI state (`ai-state-sync pull`) |

### Copy file paths (Files only)

Super+Shift+C copies the paths of the files selected in Files (Nautilus), one
per line. Paste them with the normal paste key of the app you are in. The same
action is in the right-click menu: Scripts > Copy Path. A notification shows the
copied paths, or says that nothing was copied.

This key works only while a Files window has the focus. It is not a GNOME custom
keybinding, because only Nautilus tells the script which files are selected. The
script is `~/.local/bin/copy-path.sh`, linked as
`~/.local/share/nautilus/scripts/Copy Path`, and its key is this line in
`~/.config/nautilus/scripts-accels`:

```text
<Super><Shift>c Copy Path
```

Nautilus reads that file once per process. Run `nautilus -q` after the first
setup, or after you change the key, then open Files again.

The script uses `wl-copy` (package `wl-clipboard`) on Wayland and `xclip` on X11.

Until #1262 this was a pair of global shortcuts, copy and paste, that did nothing
on Wayland. The setup script removes both from machines that still have them.
Do not move the key to a global Ctrl+Shift+C: that is the copy key of Ptyxis and
GNOME Terminal, and a global binding is grabbed by the shell before any app sees
it (#1220).

### Conflict check

Before it applies anything, the script can check for conflicts. It compares
each shortcut, including the Files one, with the GNOME media-keys defaults and with the installed terminal
shortcut schemas (`org.gnome.Ptyxis.Shortcuts`,
`org.gnome.Terminal.Legacy.Keybindings`). The comparison ignores case and
modifier order, and treats `<Control>`/`<Primary>` as `<Ctrl>`. A schema that is
not installed is skipped.

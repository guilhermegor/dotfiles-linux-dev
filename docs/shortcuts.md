--8<-- "espanso/shortcuts/README.md"

## GNOME custom keybindings

`distro_config/set_custom_shortcuts.sh` binds these global GNOME shortcuts:

| Shortcut | Action |
|----------|--------|
| Super+E | Open the file manager (`nautilus --new-window`) |
| Super+R | Restart the PC |
| Super+T | Shut down the PC |
| Super+Ctrl+S | Open Settings |
| Super+Shift+C | Copy the selected file paths (`~/.local/bin/copy-path.sh`) |
| Super+Shift+V | Paste the last copied paths (`copy-path.sh --paste`) |
| Ctrl+Shift+Esc | Open Mission Center (task manager) |
| Super+C | Open GNOME Characters |
| Super+Shift+B | Back up AI state (`ai-state-sync push`) |
| Super+J | Show the shortcut cheat-sheet (rofi popup) |
| Super+Alt+B | Restore AI state (`ai-state-sync pull`) |

Copy-path used Ctrl+Shift+C/V until #1220. Those are the copy and paste keys of
Ptyxis (the Ubuntu 25.10 terminal) and GNOME Terminal, and a global binding is
grabbed by the shell before any app sees it, so terminal copy and paste stopped
working. It now uses Super+Shift+C/V.

Before it applies anything, the script can check for conflicts. It compares
each shortcut with the GNOME media-keys defaults and with the installed terminal
shortcut schemas (`org.gnome.Ptyxis.Shortcuts`,
`org.gnome.Terminal.Legacy.Keybindings`). The comparison ignores case and
modifier order, and treats `<Control>`/`<Primary>` as `<Ctrl>`. A schema that is
not installed is skipped.

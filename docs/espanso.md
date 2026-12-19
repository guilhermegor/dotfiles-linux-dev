--8<-- "espanso/CLAUDE.md"

## The `~/bin` PATH line

Every `setup.sh` that creates terminal wrappers in `~/bin` appends this exact
line to `~/.profile` (always), `~/.bashrc` and `~/.zshrc` (only if they exist):

```bash
export PATH="$HOME/bin:$PATH"
```

Before appending, each script checks for that line as a fixed string:

```bash
grep -qF 'export PATH="$HOME/bin:$PATH"' "$rc"
```

The check is the same literal inline in every script, not a shared helper.
`make install_espanso_packages` copies each package directory on its own, so a
helper would have to be duplicated into every package anyway (or the Makefile
taught to ship a shared one); one inline line keeps each package
self-contained. `tests/espanso_setup_path_idempotent.bats` checks that every
script uses this exact check and runs each script twice against a temporary
`$HOME` to make sure each rc file ends up with the line exactly once.

### Removing duplicates left by older versions

Older versions of `git_sync_origin` and `gitpull_safe` used a check that
never matched (dotfiles-linux-dev#1222), so every install appended one more
copy of the line. The setup scripts do not rewrite existing rc files. To keep
only the first copy, run this once (it saves each file as `<file>.bak` first):

```bash
for rc in ~/.profile ~/.bashrc ~/.zshrc; do [ -f "$rc" ] || continue; cp "$rc" "$rc.bak" && awk -v l='export PATH="$HOME/bin:$PATH"' '$0 != l || !seen++' "$rc.bak" > "$rc"; done
```

Open a new terminal afterwards. `$PATH` in shells that are already open still
holds the repeated entries.

## Keyboard layout on Wayland

GNOME stores a layout and its variant as one string, `us+alt-intl`. On
Wayland, Espanso reads that string as a layout name, xkbcommon cannot find
`symbols/alt-intl`, and the service restarts every few seconds. The fix is
Espanso's own `keyboard_layout` option, with `layout` and `variant` kept apart
(dotfiles-linux-dev#1278):

```yaml
# us+alt-intl, split for Espanso on Wayland (dotfiles-linux-dev espanso layout fix)
keyboard_layout:
  layout: us
  variant: alt-intl
```

`make run` (the Espanso install step) and `make setup_keyboard` write this block
to `~/.config/espanso/config/default.yml` from the first GNOME input source, on
Wayland only. A plain `us` source writes `layout: us` with no variant.

- Every other line of the file is kept. Only the block that carries the comment
  above is ever replaced.
- A `keyboard_layout:` key without that comment is yours and is never changed.
- `setup_keyboard.sh` restarts Espanso when it changed the block.

After starting the service, the step checks that `espanso status` reports it
running now and again a few seconds later. If not, the step fails and prints the
last line of `espanso log`.

## Installing Espanso

On apt systems the `.deb` from the GitHub releases (Wayland or X11 build, by
session type) is installed first; the X11 AppImage in `~/opt` is the fallback.
The old `curl | sh` installer is gone: its host name no longer resolves, and
piping a script from a name nobody owns into `sh` would run whatever its next
owner publishes.

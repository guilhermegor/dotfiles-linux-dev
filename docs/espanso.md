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

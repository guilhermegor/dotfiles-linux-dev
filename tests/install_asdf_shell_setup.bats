#!/usr/bin/env bats
#
# dotfiles-linux-dev#1281: asdf 0.16+ (Go) ships no libexec/asdf.sh, yet install_asdf appended a
# line sourcing it, so every new terminal printed "No such file or directory" and the shims were
# never on PATH. Strategy: throwaway $HOME and a PATH holding only an asdf stub plus coreutils.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export HOME="$TMP/home" LOG_FILE="$TMP/log"
    unset NVM_DIR ASDF_DATA_DIR PYENV_ROOT
    mkdir -p "$HOME" "$TMP/bin"
    printf '#!/bin/bash\necho "asdf version 0.20.2"\n' > "$TMP/bin/asdf"
    chmod +x "$TMP/bin/asdf"
    export PATH="$TMP/bin:/usr/bin:/bin"
    export TOOLCHAIN_BREW_PREFIXES="$TMP/brewprefix"

    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    source "$REPO_ROOT/distro_config/install_coding_lib/bootstrappers.sh"

    DEAD='. $(brew --prefix asdf)/libexec/asdf.sh'
    SHIMS='export PATH="$PATH:${ASDF_DATA_DIR:-$HOME/.asdf}/shims"'
}

teardown() {
    rm -rf "$TMP"
}

_write_rc() {
    printf 'alias ll="ls -l"\n\n# asdf version manager\n%s\nexport EDITOR=vim\n' "$DEAD" > "$HOME/.bashrc"
    cp "$HOME/.bashrc" "$HOME/.profile"
}

@test "the dead asdf.sh line is replaced once by the shims line, other lines untouched" {
    _write_rc
    run install_asdf
    [ "$status" -eq 0 ]
    for rc in .bashrc .profile; do
        run grep -Fxc "$SHIMS" "$HOME/$rc"
        [ "$output" = "1" ]
        run grep -Fc "asdf.sh" "$HOME/$rc"
        [ "$output" = "0" ]
        printf 'alias ll="ls -l"\n\n# asdf version manager\n%s\nexport EDITOR=vim\n' "$SHIMS" > "$TMP/expected"
        cmp "$HOME/$rc" "$TMP/expected"
    done
}

@test "a second run changes nothing" {
    _write_rc
    install_asdf
    cp "$HOME/.bashrc" "$TMP/bashrc.1"
    cp "$HOME/.profile" "$TMP/profile.1"
    install_asdf
    cmp "$HOME/.bashrc" "$TMP/bashrc.1"
    cmp "$HOME/.profile" "$TMP/profile.1"
}

@test "an owner-fixed shims line is recognised and not duplicated" {
    printf '# asdf version manager\n%s\n' "$SHIMS" > "$HOME/.bashrc"
    cp "$HOME/.bashrc" "$HOME/.profile"
    install_asdf
    run grep -Fxc "$SHIMS" "$HOME/.bashrc"
    [ "$output" = "1" ]
    run grep -c "shims" "$HOME/.profile"
    [ "$output" = "1" ]
}

@test "a dead line next to an existing shims line is simply dropped" {
    printf '%s\n%s\n' "$DEAD" "$SHIMS" > "$HOME/.bashrc"
    cp "$HOME/.bashrc" "$HOME/.profile"
    install_asdf
    run cat "$HOME/.bashrc"
    [ "${#lines[@]}" -eq 1 ]
    [ "${lines[0]}" = "$SHIMS" ]
}

@test "rc files without any asdf line get the shims line appended" {
    printf 'alias x=y\n' > "$HOME/.bashrc"
    install_asdf
    run grep -Fxc "$SHIMS" "$HOME/.bashrc"
    [ "$output" = "1" ]
    run grep -Fxc "$SHIMS" "$HOME/.profile"
    [ "$output" = "1" ]
}

@test "a legacy asdf that still ships asdf.sh keeps being sourced" {
    mkdir -p "$HOME/.asdf"
    : > "$HOME/.asdf/asdf.sh"
    _write_rc
    install_asdf
    run grep -Fxc "$DEAD" "$HOME/.bashrc"
    [ "$output" = "1" ]
    run grep -c "shims" "$HOME/.bashrc"
    [ "$output" = "0" ]
}

@test "nvm's Node still comes first once the shims are on PATH" {
    mkdir -p "$HOME/.asdf/shims" "$HOME/.nvm/versions/node/v22/bin"
    export ASDF_DATA_DIR="$HOME/.asdf"
    export PATH="$HOME/.nvm/versions/node/v22/bin:$PATH"
    load_toolchain_env
    [[ "$PATH" == "$HOME/.nvm/versions/node/v22/bin:"* ]]
    [[ "$PATH" == *":$HOME/.asdf/shims" ]]
}

@test "load_toolchain_env adds the asdf shims once, and only when they exist" {
    load_toolchain_env
    [[ ":$PATH:" != *":$HOME/.asdf/shims:"* ]]
    mkdir -p "$HOME/.asdf/shims"
    load_toolchain_env
    load_toolchain_env
    run grep -c "^$HOME/.asdf/shims$" <<< "${PATH//:/$'\n'}"
    [ "$output" = "1" ]
}

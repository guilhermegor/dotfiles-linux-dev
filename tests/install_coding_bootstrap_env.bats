#!/usr/bin/env bats
#
# dotfiles-linux-dev#1244: run_install runs each step in a subshell, so the
# PATH that install_homebrew / install_pyenv set died with the step and the next
# step installed Homebrew a second time. Both steps also printed success after a
# failed test / an empty ~/.pyenv/versions. `brew`, `pyenv` and `curl` are stubs;
# no real installer, package manager or network is touched.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    HOME="$TMP/home"
    mkdir -p "$HOME" "$TMP/bin" "$TMP/stubs"
    export HOME TMP LOG_FILE="$TMP/log"
    # No real brew/pyenv from the host PATH or prefixes.
    export PATH="$TMP/bin:/usr/bin:/bin"
    export TOOLCHAIN_BREW_PREFIXES="$TMP/brewprefix"
    unset PYENV_ROOT
    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    # shellcheck source=../distro_config/install_coding_lib/bootstrappers.sh
    source "$REPO_ROOT/distro_config/install_coding_lib/bootstrappers.sh"
    PACKAGE_MANAGER="apt"
    INSTALL_CMD="true"

    cat > "$TMP/stubs/brew" <<'STUB'
#!/bin/bash
case "$1" in
    shellenv) echo "export PATH=\"$TMP/brewprefix/bin:\$PATH\"" ;;
    --version) echo "Homebrew 9.9.9" ;;
    config) exit "${BREW_CONFIG_RC:-0}" ;;
    update) echo update >> "$TMP/brew_updates"; exit "${BREW_UPDATE_RC:-0}" ;;
    install) exit "${BREW_INSTALL_RC:-0}" ;;
esac
exit 0
STUB
    cat > "$TMP/stubs/pyenv" <<'STUB'
#!/bin/bash
case "$1" in
    init) echo "export PATH=\"$HOME/.pyenv/shims:\$PATH\"" ;;
    root) echo "$HOME/.pyenv" ;;
    install)
        echo install >> "$TMP/pyenv_installs"
        echo "python-build: stub build output"
        if [ "${PYENV_CREATES_PYTHON:-0}" = "1" ]; then
            mkdir -p "$HOME/.pyenv/versions/3.12.8/bin"
            printf '#!/bin/sh\n' > "$HOME/.pyenv/versions/3.12.8/bin/python"
            chmod +x "$HOME/.pyenv/versions/3.12.8/bin/python"
        fi
        exit "${PYENV_INSTALL_RC:-0}"
        ;;
esac
exit 0
STUB
    # The Homebrew install.sh stand-in: lays brew down under the prefix.
    cat > "$TMP/bin/curl" <<'STUB'
#!/bin/bash
echo "mkdir -p '$TMP/brewprefix/bin' && cp '$TMP/stubs/brew' '$TMP/brewprefix/bin/brew'"
STUB
    chmod +x "$TMP/stubs/brew" "$TMP/stubs/pyenv" "$TMP/bin/curl"
}

teardown() {
    rm -rf "$TMP"
}

_lay_down_brew() {
    mkdir -p "$TMP/brewprefix/bin"
    cp "$TMP/stubs/brew" "$TMP/brewprefix/bin/brew"
}

_lay_down_pyenv() {
    mkdir -p "$HOME/.pyenv/bin"
    cp "$TMP/stubs/pyenv" "$HOME/.pyenv/bin/pyenv"
}

_step_installs_brew() {
    _lay_down_brew
    eval "$("$TMP/brewprefix/bin/brew" shellenv)"
}

_step_installs_pyenv() {
    _lay_down_pyenv
    export PATH="$HOME/.pyenv/bin:$PATH"
}

_step_records_tools() {
    command -v brew > "$TMP/seen_brew" || true
    command -v pyenv > "$TMP/seen_pyenv" || true
}

@test "a later step sees brew installed by an earlier step" {
    run_install _step_installs_brew "brew"
    run_install _step_records_tools "probe"
    [ "$(cat "$TMP/seen_brew")" = "$TMP/brewprefix/bin/brew" ]
}

@test "a later step sees pyenv installed by an earlier step" {
    run_install _step_installs_pyenv "pyenv"
    run_install _step_records_tools "probe"
    [ "$(cat "$TMP/seen_pyenv")" = "$HOME/.pyenv/bin/pyenv" ]
}

@test "load_toolchain_env adds each toolchain dir to PATH only once" {
    _lay_down_brew
    _lay_down_pyenv
    load_toolchain_env
    load_toolchain_env
    run grep -o "$TMP/brewprefix/bin" <<< "${PATH//:/$'\n'}"
    [ "${#lines[@]}" -eq 1 ]
    run grep -o "$HOME/.pyenv/shims" <<< "${PATH//:/$'\n'}"
    [ "${#lines[@]}" -eq 1 ]
}

@test "install_homebrew fails when the hello test fails, with no success line" {
    BREW_INSTALL_RC=1 run install_homebrew
    [ "$status" -ne 0 ]
    [[ "$output" == *"test failed"* ]]
    [[ "$output" != *"Homebrew configured successfully"* ]]
}

@test "run_install records a failed Homebrew test in INSTALL_FAILURES" {
    export BREW_INSTALL_RC=1
    run_install install_homebrew "Homebrew"
    [ "${INSTALL_FAILURES[0]}" = "Homebrew" ]
}

@test "install_homebrew retries brew update once" {
    BREW_UPDATE_RC=1 run install_homebrew
    [ "$(wc -l < "$TMP/brew_updates")" -eq 2 ]
}

@test "install_homebrew succeeds and writes the shellenv line when brew works" {
    run install_homebrew
    [ "$status" -eq 0 ]
    [[ "$output" == *"Homebrew configured successfully"* ]]
    grep -q "$TMP/brewprefix/bin/brew shellenv" "$HOME/.bashrc"
}

@test "install_homebrew fails when an already-installed brew cannot run" {
    _lay_down_brew
    load_toolchain_env
    BREW_CONFIG_RC=1 run install_homebrew
    [ "$status" -ne 0 ]
    [[ "$output" == *"broken"* ]]
}

@test "install_pyenv fails when pyenv install fails" {
    _lay_down_pyenv
    load_toolchain_env
    PYENV_INSTALL_RC=1 run install_pyenv
    [ "$status" -ne 0 ]
    [[ "$output" != *"pyenv installed with Python"* ]]
    grep -q "python-build: stub build output" "$LOG_FILE"
}

@test "install_pyenv fails when pyenv install leaves no interpreter" {
    _lay_down_pyenv
    load_toolchain_env
    run install_pyenv
    [ "$status" -ne 0 ]
    [[ "$output" == *"left no interpreter"* ]]
}

@test "install_pyenv succeeds once the interpreter exists" {
    _lay_down_pyenv
    load_toolchain_env
    PYENV_CREATES_PYTHON=1 run install_pyenv
    [ "$status" -eq 0 ]
    [[ "$output" == *"pyenv installed with Python 3.12.8"* ]]
}

@test "install_pyenv skips the build when the interpreter is already there" {
    _lay_down_pyenv
    mkdir -p "$HOME/.pyenv/versions/3.12.8/bin"
    printf '#!/bin/sh\n' > "$HOME/.pyenv/versions/3.12.8/bin/python"
    chmod +x "$HOME/.pyenv/versions/3.12.8/bin/python"
    load_toolchain_env
    run install_pyenv
    [ "$status" -eq 0 ]
    [ ! -e "$TMP/pyenv_installs" ]
}

@test "install_pyenv wires an on-disk ~/.pyenv into the rc files" {
    _lay_down_pyenv
    PYENV_CREATES_PYTHON=1 run install_pyenv
    [ "$status" -eq 0 ]
    grep -q "PYENV_ROOT" "$HOME/.bashrc"
    grep -q "PYENV_ROOT" "$HOME/.profile"
}

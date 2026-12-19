#!/usr/bin/env bats
#
# Idempotency of the ~/bin PATH line written by espanso/*/setup.sh (#1222).
#
# The old check, `grep -q "export PATH=.*\\$HOME/bin"`, sat inside double
# quotes: `\\` became `\` and $HOME expanded, so grep looked for the user's
# absolute home path and never matched the literal `$HOME/bin` line the script
# writes. Every `make install_espanso_packages` appended one more line.
#
# Strategy: discover every setup.sh that writes the line, run each one TWICE
# against a throwaway $HOME, and assert each rc file holds the line exactly
# once. `lsof` is stubbed (kill_port/setup.sh would otherwise try to install it)
# and `sudo` is stubbed to fail, so no test can touch the real system.
#
# Run locally: bats tests/espanso_setup_path_idempotent.bats

PATH_LINE='export PATH="$HOME/bin:$PATH"'
CHECK_LINE="grep -qF 'export PATH=\"\$HOME/bin:\$PATH\"' \"\$rc\" 2>/dev/null"

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TEST_HOME="$BATS_TEST_TMPDIR/home"
    STUB_DIR="$BATS_TEST_TMPDIR/stubs"
    mkdir -p "$TEST_HOME" "$STUB_DIR"
    printf '#!/bin/sh\nexit 0\n' > "$STUB_DIR/lsof"
    printf '#!/bin/sh\necho "sudo called in test" >&2\nexit 1\n' > "$STUB_DIR/sudo"
    chmod +x "$STUB_DIR/lsof" "$STUB_DIR/sudo"
}

# Every espanso setup.sh that appends the PATH line, one path per line.
path_writing_scripts() {
    grep -lF "echo '$PATH_LINE'" "$REPO_ROOT"/espanso/*/setup.sh
}

run_setup() {
    HOME="$TEST_HOME" PATH="$STUB_DIR:$PATH" bash "$1" </dev/null >/dev/null 2>&1
}

line_count() {
    grep -cxF "$PATH_LINE" "$1" || true
}

reset_home() {
    rm -rf "$TEST_HOME"
    mkdir -p "$TEST_HOME"
    echo '# existing bashrc' > "$TEST_HOME/.bashrc"
    echo '# existing zshrc' > "$TEST_HOME/.zshrc"
}

@test "at least the known PATH-writing packages are discovered" {
    run path_writing_scripts
    [ "$status" -eq 0 ]
    [[ "$output" == *"espanso/git_sync_origin/setup.sh"* ]]
    [[ "$output" == *"espanso/gitpull_safe/setup.sh"* ]]
    [[ "$output" == *"espanso/gpg_apt_generate/setup.sh"* ]]
    [[ "$output" == *"espanso/kill_port/setup.sh"* ]]
}

@test "every PATH-writing setup.sh uses the same fixed-string check" {
    local script missing=""
    while IFS= read -r script; do
        grep -qF "$CHECK_LINE" "$script" || missing+=" $script"
    done < <(path_writing_scripts)
    [ -z "$missing" ] || { echo "missing fixed-string check:$missing"; false; }
}

@test "no setup.sh keeps the expanding double-quoted regex check" {
    run grep -lE 'grep -q "export PATH=' "$REPO_ROOT"/espanso/*/setup.sh
    [ "$status" -eq 1 ]
}

@test "running each setup.sh twice leaves exactly one PATH line per rc file" {
    local script rc count failures=""
    while IFS= read -r script; do
        reset_home
        run_setup "$script" || failures+=" $script(run1-exit)"
        run_setup "$script" || failures+=" $script(run2-exit)"
        for rc in .profile .bashrc .zshrc; do
            count="$(line_count "$TEST_HOME/$rc")"
            [ "$count" -eq 1 ] || failures+=" $script:$rc=$count"
        done
    done < <(path_writing_scripts)
    [ -z "$failures" ] || { echo "failures:$failures"; false; }
}

@test "an rc file that already holds the line is not appended to" {
    local script failures=""
    while IFS= read -r script; do
        reset_home
        printf '%s\n' "$PATH_LINE" > "$TEST_HOME/.profile"
        printf '%s\n' "$PATH_LINE" >> "$TEST_HOME/.bashrc"
        run_setup "$script" || failures+=" $script(exit)"
        [ "$(line_count "$TEST_HOME/.profile")" -eq 1 ] || failures+=" $script:.profile"
        [ "$(line_count "$TEST_HOME/.bashrc")" -eq 1 ] || failures+=" $script:.bashrc"
    done < <(path_writing_scripts)
    [ -z "$failures" ] || { echo "failures:$failures"; false; }
}

@test "an absent .zshrc is not created, an absent .profile is" {
    local script failures=""
    while IFS= read -r script; do
        rm -rf "$TEST_HOME"
        mkdir -p "$TEST_HOME"
        run_setup "$script" || failures+=" $script(exit)"
        [ -f "$TEST_HOME/.profile" ] || failures+=" $script:no-profile"
        if [ -e "$TEST_HOME/.zshrc" ]; then failures+=" $script:zshrc-created"; fi
    done < <(path_writing_scripts)
    [ -z "$failures" ] || { echo "failures:$failures"; false; }
}

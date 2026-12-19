#!/usr/bin/env bats
#
# The asdf-based language steps report asdf's real result and keep ~/.tool-versions valid (#1255).
#
# Measured 2026-12-19: with asdf missing, `if asdf install ... | tee` tested tee's status, both
# steps reported success, and ~/.tool-versions ended up as `nodejs latest` / `rust [2026-12-19`.
#
# Strategy: throwaway $HOME and a PATH holding only stubs plus the system coreutils. The asdf stub
# keeps its state in $ASDF_STATE: `plugins`, and one `<tool>.versions` file per tool.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export HOME="$TMP/home" LOG_FILE="$TMP/log" CALLS="$TMP/calls" ASDF_STATE="$TMP/state"
    unset NVM_DIR ASDF_DATA_DIR DRY_RUN
    mkdir -p "$HOME" "$TMP/bin" "$ASDF_STATE"
    touch "$CALLS" "$ASDF_STATE/plugins"
    TOOL_VERSIONS="$HOME/.tool-versions"

    cat > "$TMP/bin/asdf" <<'ASDF'
#!/bin/bash
echo "asdf $*" >> "$CALLS"
case "$1 $2" in
"--version ") echo "asdf version 0.18.0" ;;
"plugin list") cat "$ASDF_STATE/plugins" ;;
"plugin add") [ -z "$PLUGIN_FAILS" ] || exit 1; echo "$3" >> "$ASDF_STATE/plugins" ;;
"list "*)
    if [ -s "$ASDF_STATE/$2.versions" ]; then
        sed 's/^/  /' "$ASDF_STATE/$2.versions"
    else
        echo "  No versions installed"
    fi ;;
"install "*)
    echo "Installing $3 from the stub"
    [ -z "$INSTALL_FAILS" ] || exit 1
    [ -n "$INSTALL_LISTS_NOTHING" ] || echo "9.8.7" >> "$ASDF_STATE/$2.versions" ;;
"reshim "*) : ;;
*) exit 64 ;;
esac
ASDF
    chmod +x "$TMP/bin/asdf"
    export PATH="$TMP/bin:/usr/bin:/bin"

    source "$REPO_ROOT/lib/common.sh"
    source "$REPO_ROOT/distro_config/install_coding_lib/languages.sh"

    # Host copies of these tools must not decide a test: only stubs in $TMP count.
    command_exists() {
        case "$1" in
        asdf|node|npm|npx|rustc|cargo|tsc|nest) [[ "$(command -v "$1")" == "$TMP"/* ]] ;;
        *) command -v "$1" &> /dev/null ;;
        esac
    }
}

teardown() {
    rm -rf "$TMP"
}

installed() {
    local tool="$1"
    shift
    echo "$tool" >> "$ASDF_STATE/plugins"
    printf '%s\n' "$@" > "$ASDF_STATE/$tool.versions"
}

stub_bin() {
    printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\n' "$1" > "$TMP/bin/$1"
    chmod +x "$TMP/bin/$1"
}

@test "missing asdf fails both steps and writes nothing" {
    rm "$TMP/bin/asdf"
    local step
    for step in install_nodejs install_rust; do
        run "$step"
        [ "$status" -eq 1 ]
        [[ "$output" == *"asdf version manager is not installed"* ]]
        [[ "$output" != *"[✓]"* ]]
    done
    [ ! -e "$TOOL_VERSIONS" ]
}

@test "a plugin that cannot be added fails the step before any install" {
    PLUGIN_FAILS=1 run install_rust
    [ "$status" -eq 1 ]
    [[ "$output" != *"plugin added"* ]]
    run grep -c "asdf install" "$CALLS"
    [ "$output" = "0" ]
}

@test "a failed install fails the step and leaves .tool-versions untouched" {
    printf 'python 3.12.8\nrust [2026-12-19\nnodejs latest\n' > "$TOOL_VERSIONS"
    cp "$TOOL_VERSIONS" "$TMP/before"
    local step
    for step in install_nodejs install_rust; do
        INSTALL_FAILS=1 run "$step"
        [ "$status" -eq 1 ]
        [[ "$output" == *"Failed to install"* ]]
        cmp "$TOOL_VERSIONS" "$TMP/before"
    done
}

@test "an install after which asdf lists nothing fails and writes nothing" {
    INSTALL_LISTS_NOTHING=1 run install_rust
    [ "$status" -eq 1 ]
    [[ "$output" == *"lists no installed Rust version"* ]]
    [ ! -e "$TOOL_VERSIONS" ]
}

@test "the happy path sets the version asdf lists" {
    run install_nodejs
    [ "$status" -eq 0 ]
    run install_rust
    [ "$status" -eq 0 ]
    [ "$(cat "$TOOL_VERSIONS")" = "$(printf 'nodejs 9.8.7\nrust 9.8.7')" ]
}

@test "corrupt entries are repaired in place and other lines kept" {
    installed nodejs 9.11.2 24.1.0 20.14.0
    installed rust 1.91.0
    printf '# mine\npython 3.12.8\nnodejs latest\nrust [2026-12-19\nrust latest\nrusty 1\n' \
        > "$TOOL_VERSIONS"
    run install_nodejs
    [ "$status" -eq 0 ]
    run install_rust
    [ "$status" -eq 0 ]
    [ "$(cat "$TOOL_VERSIONS")" = \
        "$(printf '# mine\npython 3.12.8\nnodejs 24.1.0\nrust 1.91.0\nrusty 1')" ]
    run grep -c "asdf install" "$CALLS"
    [ "$output" = "0" ]
}

@test "a valid older version or system stays the global default" {
    installed nodejs 20.14.0 24.1.0
    local value
    for value in 20.14.0 system; do
        echo "nodejs $value" > "$TOOL_VERSIONS"
        run install_nodejs
        [ "$status" -eq 0 ]
        [ "$(cat "$TOOL_VERSIONS")" = "nodejs $value" ]
    done
}

@test "asdf_set_global refuses a version that is not installed" {
    installed rust 1.91.0
    run asdf_set_global rust latest
    [ "$status" -eq 1 ]
    [ ! -e "$TOOL_VERSIONS" ]
}

@test "a dry run installs nothing and writes nothing" {
    DRY_RUN=1 run install_rust
    [ "$status" -eq 0 ]
    [[ "$output" == *"[dry-run] asdf install rust latest"* ]]
    run grep -cE "asdf (install|plugin add|reshim)" "$CALLS"
    [ "$output" = "0" ]
    [ ! -e "$TOOL_VERSIONS" ]
}

@test "npm-based steps use the active node without touching asdf" {
    stub_bin node
    stub_bin npm
    stub_bin npx
    local step
    for step in install_typescript install_nestjs install_npx; do
        run "$step"
        [ "$status" -eq 0 ]
        [[ "$output" != *"Node.js is not installed"* ]]
    done
    run grep -c "^asdf" "$CALLS"
    [ "$output" = "0" ]
}

@test "a node only nvm provides is loaded instead of installing one through asdf" {
    mkdir -p "$HOME/.nvm" "$TMP/nvm-bin"
    stub_bin node
    mv "$TMP/bin/node" "$TMP/nvm-bin/node"
    echo "PATH=\"$TMP/nvm-bin:\$PATH\"" > "$HOME/.nvm/nvm.sh"
    run ensure_node_for "TypeScript"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "an npm-based step fails when node is missing and asdf cannot install it" {
    INSTALL_FAILS=1 run install_typescript
    [ "$status" -eq 1 ]
    [[ "$output" == *"Node.js is not installed"* ]]
}

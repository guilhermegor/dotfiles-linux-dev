#!/usr/bin/env bats
#
# #1300: the Vitals schema ships inside the extension, not in the global
# schema dir, so plain `gsettings set org.gnome.shell.extensions.vitals ...`
# fails with "No such schema" while the script printed success anyway.
#
# Strategy: a PATH-stubbed `gsettings` that knows the schema only when called
# with --schemadir, stores writes in a file and answers `get` from it. The
# extension dirs are temp dirs, so no live dconf or home dir is touched.
#
# Run locally: bats tests/

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    STUBS="$(mktemp -d)"
    export GS_STORE="$STUBS/store"
    export GS_LOG="$STUBS/gsettings.log"
    : > "$GS_STORE"
    : > "$GS_LOG"
    cat > "$STUBS/gsettings" <<'S'
#!/bin/bash
if [ "$1" != "--schemadir" ]; then
    echo "No such schema \"$2\"" >&2
    exit 1
fi
dir="$2"; shift 2
echo "$dir $*" >> "$GS_LOG"
case "$1" in
    set)
        [ -n "${GS_SET_FAILS:-}" ] && exit 1
        { grep -v "^$3 " "$GS_STORE"; echo "$3 $4"; } > "$GS_STORE.tmp"
        mv "$GS_STORE.tmp" "$GS_STORE" ;;
    get) sed -n "s/^$3 //p" "$GS_STORE" ;;
esac
exit 0
S
    chmod +x "$STUBS/gsettings"
    export PATH="$STUBS:$PATH"
    export GNOME_EXTENSIONS_USER_DIR="$STUBS/user"
    export GNOME_EXTENSIONS_SYSTEM_DIR="$STUBS/system"
    unset DRY_RUN GS_SET_FAILS

    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"
    gnome_extension_enable() { return 0; }
}

teardown() { rm -rf "$STUBS"; }

make_ext_dir() {
    mkdir -p "$1/Vitals@CoreCoding.com/schemas" && : > "$1/Vitals@CoreCoding.com/schemas/gschemas.compiled"
}

@test "user-dir install: settings are written with that --schemadir" {
    make_ext_dir "$GNOME_EXTENSIONS_USER_DIR"
    run configure_vitals
    [ "$status" -eq 0 ]
    [[ "$output" == *"Vitals configuration complete"* ]]
    grep -qF "$GNOME_EXTENSIONS_USER_DIR/Vitals@CoreCoding.com/schemas set org.gnome.shell.extensions.vitals update-time 60" "$GS_LOG"
}

@test "system-dir install: falls back to the /usr/share schema dir" {
    make_ext_dir "$GNOME_EXTENSIONS_SYSTEM_DIR"
    run configure_vitals
    [ "$status" -eq 0 ]
    grep -qF "$GNOME_EXTENSIONS_SYSTEM_DIR/Vitals@CoreCoding.com/schemas set" "$GS_LOG"
}

@test "values are readable after configure_vitals" {
    make_ext_dir "$GNOME_EXTENSIONS_USER_DIR"
    configure_vitals
    grep -qx "update-time 60" "$GS_STORE"
    grep -qx "show-gpu true" "$GS_STORE"
}

@test "a failing write is not reported as success and returns non-zero" {
    make_ext_dir "$GNOME_EXTENSIONS_USER_DIR"
    export GS_SET_FAILS=1
    run configure_vitals
    [ "$status" -ne 0 ]
    [[ "$output" != *"Vitals configuration complete"* ]]
}

@test "a value that does not read back fails the run" {
    make_ext_dir "$GNOME_EXTENSIONS_USER_DIR"
    _vitals_set() { return 1; }
    run configure_vitals
    [ "$status" -ne 0 ]
    [[ "$output" != *"Vitals configuration complete"* ]]
}

@test "extension absent: returns non-zero without touching gsettings" {
    run configure_vitals
    [ "$status" -ne 0 ]
    [ ! -s "$GS_LOG" ]
}

@test "an incomplete user dir (no gschemas.compiled) falls back to the system schema" {
    mkdir -p "$GNOME_EXTENSIONS_USER_DIR/Vitals@CoreCoding.com/schemas"
    make_ext_dir "$GNOME_EXTENSIONS_SYSTEM_DIR"
    run configure_vitals
    [ "$status" -eq 0 ]
    grep -qF "$GNOME_EXTENSIONS_SYSTEM_DIR/Vitals@CoreCoding.com/schemas set" "$GS_LOG"
}

#!/usr/bin/env bats
#
# #1223: configure_terminal must configure the terminal that is actually
# installed. Ubuntu 25.10 ships Ptyxis and no gnome-terminal, and the old
# step wrote org.gnome.Terminal.* keys unconditionally, printing "No such
# schema" errors followed by a false "[✓] Terminal configured".
#
# Strategy: a PATH-stubbed `gsettings` answers schema listings and reads from
# env vars and logs every write to $GS_LOG, so no test reads or writes live
# dconf. DRY_RUN is unset, so run_or_echo really calls the stub.
#
# Run locally: bats tests/

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    STUBS="$(mktemp -d)"
    export GS_LOG="$STUBS/gsettings.log"
    : > "$GS_LOG"
    cat > "$STUBS/gsettings" <<'S'
#!/bin/bash
case "$1" in
    list-schemas) printf '%s\n' ${FIXED_SCHEMAS:-} ;;
    list-relocatable-schemas) printf '%s\n' ${RELOC_SCHEMAS:-} ;;
    get)
        case "$2 $3" in
            "org.gnome.Ptyxis default-profile-uuid") echo "'${PTYXIS_DEFAULT:-}'" ;;
            "org.gnome.Ptyxis profile-uuids") echo "${PTYXIS_UUIDS:-@as []}" ;;
            "org.gnome.Terminal.ProfilesList default") echo "'${GT_DEFAULT:-}'" ;;
            *) echo "''" ;;
        esac ;;
    set)
        echo "$*" >> "$GS_LOG"
        [ -n "${GS_SET_FAILS:-}" ] && exit 1
        ;;
esac
exit 0
S
    chmod +x "$STUBS/gsettings"
    export PATH="$STUBS:$PATH"
    unset DRY_RUN FIXED_SCHEMAS RELOC_SCHEMAS PTYXIS_DEFAULT PTYXIS_UUIDS GT_DEFAULT GS_SET_FAILS

    # shellcheck source=../distro_config/ubuntu_workspace.sh
    source "$REPO_ROOT/distro_config/ubuntu_workspace.sh"
}

teardown() { rm -rf "$STUBS"; }

ptyxis_installed() {
    export FIXED_SCHEMAS="org.gnome.Ptyxis org.gnome.Ptyxis.Shortcuts"
    export RELOC_SCHEMAS="org.gnome.Ptyxis.Profile"
}

gnome_terminal_installed() {
    export FIXED_SCHEMAS="${FIXED_SCHEMAS:-} org.gnome.Terminal.ProfilesList"
    export RELOC_SCHEMAS="${RELOC_SCHEMAS:-} org.gnome.Terminal.Legacy.Profile"
}

# --- Ptyxis -------------------------------------------------------------------

@test "Ptyxis only: the default profile gets the tango palette" {
    ptyxis_installed
    export PTYXIS_DEFAULT="0123456789abcdef0123456789abcdef"
    run configure_terminal
    [ "$status" -eq 0 ]
    grep -qxF "set org.gnome.Ptyxis.Profile:/org/gnome/Ptyxis/Profiles/0123456789abcdef0123456789abcdef/ palette tango" "$GS_LOG"
    grep -qxF "set org.gnome.Ptyxis interface-style dark" "$GS_LOG"
    [[ "$output" == *"[✓]"*"Ptyxis configured"* ]]
}

@test "Ptyxis only: no gnome-terminal key is ever written" {
    ptyxis_installed
    export PTYXIS_DEFAULT="0123456789abcdef0123456789abcdef"
    run configure_terminal
    [ "$status" -eq 0 ]
    run grep -q "org.gnome.Terminal" "$GS_LOG"
    [ "$status" -ne 0 ]
}

@test "Ptyxis with no default but a listed profile reuses that profile" {
    ptyxis_installed
    export PTYXIS_UUIDS="['aaaabbbbccccddddeeeeffff00001111', 'ffff']"
    run configure_terminal
    [ "$status" -eq 0 ]
    grep -qxF "set org.gnome.Ptyxis default-profile-uuid aaaabbbbccccddddeeeeffff00001111" "$GS_LOG"
    grep -qxF "set org.gnome.Ptyxis.Profile:/org/gnome/Ptyxis/Profiles/aaaabbbbccccddddeeeeffff00001111/ palette tango" "$GS_LOG"
    run grep -q "profile-uuids" "$GS_LOG"
    [ "$status" -ne 0 ]
}

@test "Ptyxis before first launch: a profile is created and made default" {
    ptyxis_installed
    run configure_terminal
    [ "$status" -eq 0 ]
    local uuid
    uuid=$(sed -n "s/^set org.gnome.Ptyxis profile-uuids \['\([0-9a-f]*\)'\]$/\1/p" "$GS_LOG")
    [ "${#uuid}" -eq 32 ]
    grep -qxF "set org.gnome.Ptyxis default-profile-uuid $uuid" "$GS_LOG"
    grep -qxF "set org.gnome.Ptyxis.Profile:/org/gnome/Ptyxis/Profiles/$uuid/ palette tango" "$GS_LOG"
}

@test "Ptyxis: an unexpected profile id is refused, not used as a dconf path" {
    ptyxis_installed
    export PTYXIS_DEFAULT="../../evil"
    run configure_terminal
    [ "$status" -eq 0 ]
    [[ "$output" == *"[!]"*"Unexpected Ptyxis profile id"* ]]
    [[ "$output" != *"[✓]"* ]]
    run grep -q "Profiles/" "$GS_LOG"
    [ "$status" -ne 0 ]
}

@test "Ptyxis: a failed write never reports success" {
    ptyxis_installed
    export PTYXIS_DEFAULT="0123456789abcdef0123456789abcdef" GS_SET_FAILS=1
    run configure_terminal
    [ "$status" -eq 0 ]
    [[ "$output" != *"[✓]"* ]]
    [[ "$output" == *"[!]"*"No configurable terminal"* ]]
}

# --- gnome-terminal ------------------------------------------------------------

@test "gnome-terminal only: its default profile gets the Tango Dark palette" {
    gnome_terminal_installed
    export GT_DEFAULT="b1dcc9dd-5262-4d8d-a863-c897e6d979b9"
    run configure_terminal
    [ "$status" -eq 0 ]
    grep -qF "set org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:b1dcc9dd-5262-4d8d-a863-c897e6d979b9/ palette" "$GS_LOG"
    [[ "$output" == *"[✓]"*"gnome-terminal configured"* ]]
    run grep -q "Ptyxis" "$GS_LOG"
    [ "$status" -ne 0 ]
}

@test "gnome-terminal with no default profile warns instead of succeeding" {
    gnome_terminal_installed
    run configure_terminal
    [ "$status" -eq 0 ]
    [ ! -s "$GS_LOG" ]
    [[ "$output" != *"[✓]"* ]]
    [[ "$output" == *"[!]"* ]]
}

@test "both installed: both terminals are configured" {
    ptyxis_installed
    gnome_terminal_installed
    export PTYXIS_DEFAULT="0123456789abcdef0123456789abcdef"
    export GT_DEFAULT="b1dcc9dd-5262-4d8d-a863-c897e6d979b9"
    run configure_terminal
    [ "$status" -eq 0 ]
    grep -qF "Ptyxis/Profiles/0123456789abcdef0123456789abcdef/ palette tango" "$GS_LOG"
    grep -qF "legacy/profiles:/:b1dcc9dd-5262-4d8d-a863-c897e6d979b9/ palette" "$GS_LOG"
}

# --- neither --------------------------------------------------------------------

@test "no terminal schema: warns, writes nothing, never prints [✓]" {
    run configure_terminal
    [ "$status" -eq 0 ]
    [ ! -s "$GS_LOG" ]
    [[ "$output" != *"[✓]"* ]]
    [[ "$output" == *"[!]"*"No configurable terminal"* ]]
}

@test "_uw_schema_exists finds a relocatable-only schema" {
    export RELOC_SCHEMAS="org.gnome.Terminal.Legacy.Profile"
    run _uw_schema_exists org.gnome.Terminal.Legacy.Profile
    [ "$status" -eq 0 ]
}

@test "_uw_schema_exists matches whole ids, not prefixes" {
    export FIXED_SCHEMAS="org.gnome.Ptyxis.Shortcuts"
    run _uw_schema_exists org.gnome.Ptyxis
    [ "$status" -ne 0 ]
}

#!/usr/bin/env bats
#
# setup_ladder_identity (dotfiles-linux-dev#1305), always against a temp HOME.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    mkdir -p "$TMP/home/Downloads"
    export TMP REPO_ROOT
}

teardown() {
    rm -rf "$TMP"
}

run_step() {
    run env HOME="$TMP/home" bash -c '
        source "$REPO_ROOT/ai_clients/lib/utils.sh"
        source "$REPO_ROOT/ai_clients/claude/lib/ladder_identity.sh"
        setup_ladder_identity'
}

@test "no key anywhere: writes app.json, prints steps, fails" {
    run_step
    [ "$status" -ne 0 ]
    [[ "$output" == *"OWNER ACTION NEEDED"* ]]
    [[ "$output" == *"Generate a private key"* ]]
    [ "$(stat -c %a "$TMP/home/.config/ladder")" = 700 ]
    grep -q '"app_id": 5187697' "$TMP/home/.config/ladder/app.json"
    [ ! -e "$TMP/home/.config/ladder/app.pem" ]
}

@test "downloaded key is moved into place with mode 600" {
    echo secret > "$TMP/home/Downloads/guilhermegor-review-ladder.2026-12-19.private-key.pem"
    run_step
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$TMP/home/.config/ladder/app.pem")" = 600 ]
    [ -z "$(ls "$TMP/home/Downloads")" ]
    [[ "$output" != *secret* ]]
}

@test "existing files are left untouched" {
    mkdir -p "$TMP/home/.config/ladder"
    echo '{"keep": 1}' > "$TMP/home/.config/ladder/app.json"
    echo keepme > "$TMP/home/.config/ladder/app.pem"; chmod 644 "$TMP/home/.config/ladder/app.pem"
    echo other > "$TMP/home/Downloads/guilhermegor-review-ladder.x.pem"
    run_step
    [ "$status" -eq 0 ]
    [ "$(cat "$TMP/home/.config/ladder/app.json")" = '{"keep": 1}' ]
    [ "$(cat "$TMP/home/.config/ladder/app.pem")" = keepme ]
    [ "$(stat -c %a "$TMP/home/.config/ladder/app.pem")" = 600 ]
    [ -e "$TMP/home/Downloads/guilhermegor-review-ladder.x.pem" ]
}

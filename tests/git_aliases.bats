#!/usr/bin/env bats
#
# code_editors/setup_git_aliases.sh sets the global `log-history` alias and is
# idempotent. Runs against a temp global config; the real ~/.gitconfig is
# never touched.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORK_DIR="$(mktemp -d)"
    export GIT_CONFIG_GLOBAL="$WORK_DIR/gitconfig"
    export LOG_FILE="$WORK_DIR/run.log"
    : > "$GIT_CONFIG_GLOBAL"
}

teardown() {
    rm -rf "$WORK_DIR"
}

@test "sets alias.log-history in the global config" {
    run bash "$REPO_ROOT/code_editors/setup_git_aliases.sh"
    [ "$status" -eq 0 ]
    run git config --global --get alias.log-history
    [ "$status" -eq 0 ]
    [[ "$output" == "log --graph --stat "* ]]
}

@test "second run changes nothing" {
    bash "$REPO_ROOT/code_editors/setup_git_aliases.sh"
    before="$(cat "$GIT_CONFIG_GLOBAL")"
    run bash "$REPO_ROOT/code_editors/setup_git_aliases.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already set"* ]]
    [ "$before" = "$(cat "$GIT_CONFIG_GLOBAL")" ]
}

@test "the git_aliases target is documented with a help line" {
    run grep -q "^git_aliases:  ## " "$REPO_ROOT/Makefile"
    [ "$status" -eq 0 ]
}

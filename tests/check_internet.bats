#!/usr/bin/env bats
#
# Unit tests for check_internet (lib/common.sh), issue #296.
#
# Strategy: source lib/common.sh and exercise check_internet with `curl` and
# `wget` stubbed, so no test ever touches the real network. A test that reached
# the network would assert about the developer's connection rather than about
# the function — the exact confusion this fix exists to remove.
#
# Run locally: bats tests/

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"

    # shellcheck source=../lib/common.sh
    source "$REPO_ROOT/lib/common.sh"

    # Default: both downloaders exist. Individual tests narrow this.
    command_exists() { [ "$1" = "curl" ] || [ "$1" = "wget" ]; }
}

@test "returns 0 when the HTTPS probe succeeds" {
    curl() { return 0; }
    run check_internet
    [ "$status" -eq 0 ]
    [[ "$output" == *"Internet connection verified"* ]]
}

@test "returns 1 when the HTTPS probe fails" {
    curl() { return 7; }   # 7 = couldn't connect, the realistic failure
    run check_internet
    [ "$status" -eq 1 ]
    [[ "$output" == *"No internet connection detected"* ]]
}

# --- the regression guard for #296 --------------------------------------------
# ICMP being blocked must NOT be read as "no internet". A stubbed-away ping with
# a working HTTPS probe is exactly the machine this bug was measured on.

@test "a blocked ping does not affect the verdict (the #296 regression)" {
    ping() { return 1; }
    curl() { return 0; }
    run check_internet
    [ "$status" -eq 0 ]
    [[ "$output" == *"Internet connection verified"* ]]
}

@test "falls back to wget when curl is absent" {
    command_exists() { [ "$1" = "wget" ]; }
    wget() { return 0; }
    run check_internet
    [ "$status" -eq 0 ]
    [[ "$output" == *"Internet connection verified"* ]]
}

@test "wget fallback reports failure when its probe fails" {
    command_exists() { [ "$1" = "wget" ]; }
    wget() { return 4; }
    run check_internet
    [ "$status" -eq 1 ]
    [[ "$output" == *"No internet connection detected"* ]]
}

@test "names the real problem when neither curl nor wget exists" {
    command_exists() { return 1; }
    run check_internet
    [ "$status" -eq 1 ]
    [[ "$output" == *"Neither curl nor wget"* ]]
    # Must NOT blame connectivity for a missing dependency.
    [[ "$output" != *"No internet connection detected"* ]]
}

@test "the probe URL is overridable without editing the function" {
    CONNECTIVITY_PROBE_URL="http://example.invalid"
    # The probe runs inside $(...), so the stub records to a file, not a var.
    curl() { printf '%s' "$*" > "$BATS_TEST_TMPDIR/curl_args"; printf '200'; }
    check_internet >/dev/null
    [[ "$(cat "$BATS_TEST_TMPDIR/curl_args")" == *"http://example.invalid"* ]]
}

# --- #1219: any HTTP status means online --------------------------------------
# The mirror answered 403 to an online machine; `curl -f` read that as offline.

@test "an HTTP 403 from the probe counts as online (the #1219 regression)" {
    curl() { printf '403'; return 0; }
    run check_internet
    [ "$status" -eq 0 ]
    [[ "$output" == *"Internet connection verified"* ]]
}

@test "the curl probe no longer passes -f" {
    curl() { printf '%s' "$*" > "$BATS_TEST_TMPDIR/curl_args"; printf '200'; }
    check_internet >/dev/null
    seen="$(cat "$BATS_TEST_TMPDIR/curl_args")"
    [[ "$seen" == *"%{http_code}"* ]]
    [[ " $seen " != *" -f"* ]]
}

@test "a curl transport error with code 000 counts as offline" {
    curl() { printf '000'; return 6; }   # 6 = could not resolve host
    run check_internet
    [ "$status" -eq 1 ]
    [[ "$output" == *"No internet connection detected"* ]]
}

@test "a status line before a later curl error still counts as online" {
    curl() { printf '200'; return 28; }   # 28 = timeout while reading the body
    run check_internet
    [ "$status" -eq 0 ]
    [[ "$output" == *"Internet connection verified"* ]]
}

@test "wget exit 8 (server error response) counts as online" {
    command_exists() { [ "$1" = "wget" ]; }
    wget() { return 8; }
    run check_internet
    [ "$status" -eq 0 ]
    [[ "$output" == *"Internet connection verified"* ]]
}

@test "wget exit 4 (network failure) counts as offline" {
    command_exists() { [ "$1" = "wget" ]; }
    wget() { return 4; }
    run check_internet
    [ "$status" -eq 1 ]
    [[ "$output" == *"No internet connection detected"* ]]
}

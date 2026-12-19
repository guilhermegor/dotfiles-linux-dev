#!/usr/bin/env bats
#
# Unit tests for issue #1237: resumable 4K Video Downloader download, one 4K attempt
# per run, the Google Tasks icon, and install_miro judging by what landed.
# wget/curl/sudo/apt-get/dpkg/snap/flatpak are stubbed on PATH: no network, no root.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    TMP="$(mktemp -d)"
    export TMPDIR="$TMP"
    export HOME="$TMP/home"
    mkdir -p "$HOME"
    export LOG_FILE="$TMP/log"
    export CALLS="$TMP/calls.log"
    : > "$CALLS"
    mkdir -p "$TMP/bin"
    export PATH="$TMP/bin:$PATH"
    export DOWNLOAD_RETRY_WAIT=0

    # wget: append "x" to the -O file and fail, so -c resume is observable.
    _stub wget 'echo "wget $*" >> "$CALLS"
for a; do [ "$prev" = -O ] && echo x >> "$a"; prev="$a"; done
exit "${WGET_RC:-0}"'
    _stub curl 'echo "curl $*" >> "$CALLS"; exit "${CURL_RC:-0}"'
    _stub sudo '"$@"'
    _stub apt-get 'echo "apt-get $*" >> "$CALLS"'
    _stub dpkg 'exit 1'
    _stub sleep 'exit 0'

    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    PACKAGE_MANAGER="apt"
    # shellcheck source=../distro_config/install_lib/media.sh
    source "$REPO_ROOT/distro_config/install_lib/media.sh"
    # shellcheck source=../distro_config/install_lib/productivity.sh
    source "$REPO_ROOT/distro_config/install_lib/productivity.sh"
}

teardown() {
    rm -rf "$TMP"
}

_stub() {
    printf '#!/bin/bash\n%s\n' "$2" > "$TMP/bin/$1"
    chmod +x "$TMP/bin/$1"
}

@test "4K download uses wget -c with retry flags and installs the .deb" {
    run install_4k_video_downloader
    [ "$status" -eq 0 ]
    grep -q "wget -c --tries=5 --retry-connrefused --waitretry=0 .*-O .*4kvideodownloaderplus.deb https://dl.4kdownload.com/" "$CALLS"
    grep -q "apt-get install -y .*4kvideodownloaderplus.deb" "$CALLS"
}

@test "a failed wget falls back to curl -C - on the same partial file" {
    export WGET_RC=4
    run _download_resumable "https://example.invalid/big.deb" "$TMP/big.deb"
    [ "$status" -eq 0 ]
    grep -q "curl -fL -C - --retry 5 .*-o $TMP/big.deb https://example.invalid/big.deb" "$CALLS"
    [ "$(cat "$TMP/big.deb")" = "x" ]
}

@test "the partial file is kept and resumed across attempts" {
    export WGET_RC=4 CURL_RC=56 DOWNLOAD_ATTEMPTS=3
    run _download_resumable "https://example.invalid/big.deb" "$TMP/big.deb"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^wget -c' "$CALLS")" -eq 3 ]
    [ "$(grep -c '^curl -fL -C -' "$CALLS")" -eq 3 ]
    [ "$(wc -l < "$TMP/big.deb")" -eq 3 ]
}

@test "a final download failure fails the install and removes the temp dir" {
    export WGET_RC=4 CURL_RC=56 DOWNLOAD_ATTEMPTS=2
    run install_4k_video_downloader
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to download 4K Video Downloader Plus"* ]]
    run grep -q "apt-get install" "$CALLS"
    [ "$status" -ne 0 ]
    [ -z "$(find "$TMP" -mindepth 1 -maxdepth 1 -name 'tmp.*' -type d)" ]
}

@test "4K is attempted at most once per run and replays the first exit code" {
    export WGET_RC=4 CURL_RC=56 DOWNLOAD_ATTEMPTS=1
    run install_4k_video_downloader
    [ "$status" -eq 1 ]
    : > "$CALLS"
    run install_4k_video_downloader
    [ "$status" -eq 1 ]
    [[ "$output" == *"already attempted in this run"* ]]
    [ ! -s "$CALLS" ]
}

@test "a 4K marker from another run (different LOG_FILE) does not suppress the attempt" {
    printf '%s\n%s\n' "$TMP/older.log" 1 > "$(_fourk_run_marker)"
    run install_4k_video_downloader
    [ "$status" -eq 0 ]
    grep -q "apt-get install -y .*4kvideodownloaderplus.deb" "$CALLS"
}

@test "assets/google_tasks_app.png ships as a 512px PNG like the Keep icon" {
    local png="$REPO_ROOT/assets/google_tasks_app.png"
    [ -f "$png" ]
    [ "$(head -c 8 "$png" | od -An -tx1 | tr -d ' \n')" = "89504e470d0a1a0a" ]
    [ "$(od -An -tu1 -j16 -N8 "$png" | tr -s ' ' | sed 's/^ //')" = "0 0 2 0 0 0 2 0" ]
}

@test "Google Tasks PWA installs its icon into the 512px bucket" {
    _stub google-chrome 'exit 0'
    run install_google_tasks
    [ "$status" -eq 0 ]
    [ -f "$HOME/.local/share/icons/hicolor/512x512/apps/google-tasks.png" ]
    grep -q '^Icon=google-tasks$' "$HOME/.local/share/applications/google-tasks.desktop"
}

@test "install_miro fails when snap install leaves no miro snap" {
    _stub snap 'echo "snap $*" >> "$CALLS"; [ "$1" = list ] && exit 1; exit 0'
    _stub flatpak 'exit 0'
    run install_miro
    [ "$status" -eq 1 ]
    grep -q "snap install miro" "$CALLS"
    [[ "$output" != *"Miro installed via Snap"* ]]
    [[ "$output" == *"did not produce a Miro package"* ]]
}

@test "install_miro reports success only once the snap is listed" {
    _stub snap 'echo "snap $*" >> "$CALLS"
if [ "$1" = list ]; then [ -f "${CALLS%/*}/installed" ]; exit; fi
touch "${CALLS%/*}/installed"'
    _stub flatpak 'exit 0'
    run install_miro
    [ "$status" -eq 0 ]
    [[ "$output" == *"Miro installed via Snap"* ]]
}

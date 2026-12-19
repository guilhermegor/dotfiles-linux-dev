#!/usr/bin/env bats
#
# Registry .desktop ids must match the file the install method really ships
# (issue #1221). A stale id places nothing in the GNOME folder and only shows
# up in ubuntu_workspace's "Registry apps not placed" list.
#
# Each expected id below was checked against upstream packaging:
#   localsend   deb + flatpak ship org.localsend.localsend_app.desktop
#   4k video    4kvideodownloaderplus_26.1.0-1_amd64.deb ships
#               usr/share/applications/4kvideodownloaderplus.desktop
#   cursor      Cursor 2.2 .deb ships usr/share/applications/cursor.desktop
#   docker      docker-desktop-amd64.deb ships docker-desktop.desktop
#   pgadmin4    pgadmin4 pkg/linux/build-functions.sh installs pgadmin4.desktop
#   dbeaver-ce  snap app `dbeaver-ce` in snap `dbeaver-ce` -> <snap>_<app>
#   f3-qt       upstream f3-qt.desktop, installed by install_f3_qt

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    # shellcheck source=../distro_config/install_lib/_common.sh
    source "$REPO_ROOT/distro_config/install_lib/_common.sh"
    local f
    for f in install_lib/sharing.sh install_lib/media.sh install_lib/vm.sh \
             install_lib/productivity.sh install_coding_lib/editors.sh \
             install_coding_lib/databases.sh install_coding_lib/containers.sh; do
        # shellcheck disable=SC1090
        source "$REPO_ROOT/distro_config/$f"
    done
}

desktop_id_of() {
    local entry fn _label _folder desktop
    for entry in "${INSTALL_REGISTRY[@]}"; do
        IFS=':' read -r fn _label _folder desktop <<< "$entry"
        if [ "$fn" = "$1" ]; then
            echo "${desktop:-${fn#install_}.desktop}"
            return 0
        fi
    done
    return 1
}

@test "localsend uses the reverse-DNS id the deb and flatpak ship" {
    run desktop_id_of install_localsend
    [ "$status" -eq 0 ]
    [ "$output" = "org.localsend.localsend_app.desktop" ]
}

@test "4k video downloader uses the id its deb ships" {
    run desktop_id_of install_4k_video_downloader
    [ "$status" -eq 0 ]
    [ "$output" = "4kvideodownloaderplus.desktop" ]
}

@test "cursor uses the id its deb ships" {
    run desktop_id_of install_cursor
    [ "$output" = "cursor.desktop" ]
}

@test "docker desktop uses the id its deb ships" {
    run desktop_id_of install_docker_desktop
    [ "$output" = "docker-desktop.desktop" ]
}

@test "pgadmin4 uses the id its package ships" {
    run desktop_id_of install_pgadmin
    [ "$output" = "pgadmin4.desktop" ]
}

@test "dbeaver-ce uses snap's <snap>_<app>.desktop id" {
    run desktop_id_of install_dbeaver
    [ "$output" = "dbeaver-ce_dbeaver-ce.desktop" ]
}

@test "f3-qt uses the id install_f3_qt writes" {
    run desktop_id_of install_f3_qt
    [ "$output" = "f3-qt.desktop" ]
}

@test "every audited registry desktop id ends in .desktop" {
    local entry fn _label _folder desktop
    for entry in "${INSTALL_REGISTRY[@]}"; do
        IFS=':' read -r fn _label _folder desktop <<< "$entry"
        [ -z "$desktop" ] || [[ "$desktop" == *.desktop ]] || {
            echo "bad desktop id for $fn: $desktop"
            return 1
        }
    done
}

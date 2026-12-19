#!/bin/bash
#
# Download and install the Brazilian IRPF program for the current year and the
# two before it. The IRPF .bin files are install4j installers: install4j's
# unattended flag is `-q`, with `-dir` to pin the target directory
# (https://www.ej-technologies.com/resources/install4j/help/doc/installers/options.html).
# Each year installs to ~/ProgramasRFB/IRPF<year> (no space in "ProgramasRFB").

# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/common.sh"

IRPF_BASE_URL="${IRPF_BASE_URL:-https://downloadirpf.receita.fazenda.gov.br/irpf}"

# Home of the invoking user, also under sudo (where $HOME may be /root).
get_user_home() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "$HOME"
    elif [ -n "${SUDO_USER:-}" ]; then
        getent passwd "$SUDO_USER" | cut -d: -f6
    else
        echo "/root"
    fi
}

irpf_install_dir() {
    echo "$1/ProgramasRFB/IRPF$2"
}

# Download and unattended-install one year; skip a year already installed.
download_and_install_irpf() {
    local year="$1" user_home="$2"
    local install_dir installer download_url
    install_dir=$(irpf_install_dir "$user_home" "$year")
    installer="IRPF${year}.bin"

    print_status "config" "Processing IRPF for year ${year}..."
    if [ -d "$install_dir" ]; then
        print_status "info" "IRPF ${year} already installed at ${install_dir}, skipping"
        return 0
    fi

    download_url="${IRPF_BASE_URL}/${year}/irpf/arquivos/IRPF${year}Linux-x86_64v1.3.sh.bin"
    print_status "debug" "Download URL: ${download_url}"
    if ! wget -q --show-progress "$download_url" -O "$installer"; then
        print_status "error" "Failed to download IRPF for ${year}"
        print_status "debug" "The program might not be available yet or the URL has changed"
        return 1
    fi
    print_status "success" "Downloaded IRPF ${year}"

    if ! chmod +x "$installer"; then
        print_status "error" "Failed to make ${installer} executable"
        return 1
    fi

    print_status "info" "Starting unattended installation for IRPF ${year}..."
    if ! "./$installer" -q -dir "$install_dir" || [ ! -d "$install_dir" ]; then
        print_status "error" "Installation failed for IRPF ${year}"
        return 1
    fi
    if [ -n "${SUDO_USER:-}" ]; then
        chown -R "$SUDO_USER:" "$user_home/ProgramasRFB"
    fi
    print_status "success" "Successfully installed IRPF ${year} at ${install_dir}"
}

main() {
    local current_year user_home downloads_dir year failures=0
    current_year=$(date +%Y)
    user_home=$(get_user_home)
    downloads_dir="$user_home/Downloads"

    print_status "info" "Preparing IRPF programs for ${current_year}, $((current_year - 1)), and $((current_year - 2))"

    if [ ! -d "$downloads_dir" ]; then
        print_status "warning" "Downloads directory doesn't exist, creating it..."
        if ! mkdir -p "$downloads_dir"; then
            print_status "error" "Failed to create Downloads directory"
            exit 1
        fi
        if [ -n "${SUDO_USER:-}" ]; then
            chown "$SUDO_USER:" "$downloads_dir"
        fi
    fi

    if ! cd "$downloads_dir" 2>/dev/null; then
        print_status "error" "Could not change to Downloads directory ($downloads_dir)"
        exit 1
    fi
    print_status "success" "Changed to Downloads directory ($(pwd))"

    for year in "$current_year" "$((current_year - 1))" "$((current_year - 2))"; do
        download_and_install_irpf "$year" "$user_home" || failures=$((failures + 1))
    done

    if [ "$failures" -gt 0 ]; then
        print_status "warning" "Process completed with ${failures} failed year(s)"
    else
        print_status "success" "Process completed"
    fi
    echo -e "${YELLOW}Note:${NC} IRPF programs are installed in $user_home/ProgramasRFB/"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi

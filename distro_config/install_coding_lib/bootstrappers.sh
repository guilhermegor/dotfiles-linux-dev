#!/bin/bash
#
# distro_config/install_coding_lib/bootstrappers.sh
#
# Foundational installers: core dependencies, package managers, version managers.
# Most other coding installs depend on at least one of these being run first.

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "bootstrappers.sh is meant to be sourced, not executed." >&2
    exit 1
fi

install_core_dependencies() {
    print_status "section" "CORE DEPENDENCIES"

    print_status "info" "Installing curl and SSL libraries..."
    case "$PACKAGE_MANAGER" in
        apt)        $INSTALL_CMD curl wget libcurl4-openssl-dev libssl-dev libnotify-bin ;;
        dnf|yum)    $INSTALL_CMD curl wget libcurl-devel openssl-devel ;;
        pacman)     $INSTALL_CMD curl wget openssl ;;
        zypper)     $INSTALL_CMD curl wget libcurl-devel libopenssl-devel ;;
    esac

    print_status "info" "Installing media codecs..."
    case "$PACKAGE_MANAGER" in
        apt)
            $INSTALL_CMD ubuntu-restricted-extras || print_status "warning" "Restricted extras not available"
            ;;
        dnf|yum)
            print_status "info" "Installing RPM Fusion repositories..."
            sudo $PACKAGE_MANAGER install -y \
                https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-"$(rpm -E %fedora)".noarch.rpm \
                https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-"$(rpm -E %fedora)".noarch.rpm || true
            $INSTALL_CMD ffmpeg gstreamer1-plugins-{bad-\*,good-\*,base} gstreamer1-plugin-openh264 \
                gstreamer1-libav --exclude=gstreamer1-plugins-bad-free-devel || print_status "warning" "Some codecs failed"
            ;;
        pacman)
            $INSTALL_CMD ffmpeg gst-plugins-{base,good,bad,ugly} gst-libav
            ;;
    esac

    print_status "info" "Installing DKMS and Git..."
    install_package "dkms" "dkms" "dkms" "dkms"
    install_package "git" "git" "git" "git"

    if command_exists dkms; then
        dkms --version >> "$LOG_FILE"
    fi
    if command_exists git; then
        git --version >> "$LOG_FILE"
    fi

    print_status "success" "Core dependencies installed"
}

# Append the brew shellenv line for $1 (the brew binary) to rc file $2.
_homebrew_write_rc() {
    local brew_bin="$1" rc_file="$2"

    grep -q "brew shellenv" "$rc_file" 2>/dev/null && return 0
    {
        echo ""
        echo "# Homebrew configuration"
        echo "eval \"\$($brew_bin shellenv)\""
    } >> "$rc_file"
    print_status "success" "Homebrew added to $rc_file"
}

# `brew update`, retried once: its first run downloads portable Ruby from
# ghcr.io, and a dropped connection there must not leave brew unusable (#1244).
_homebrew_update_with_retry() {
    local attempt
    for attempt in 1 2; do
        if run_or_echo brew update --force --quiet &>> "$LOG_FILE"; then
            return 0
        fi
        print_status "warning" "brew update failed (attempt $attempt of 2)"
    done
    return 1
}

# brew can run Ruby-backed commands, not only its bash front end.
_homebrew_healthy() {
    brew --version &>> "$LOG_FILE" && brew config &>> "$LOG_FILE"
}

# Prove a fresh install works end to end by installing `hello`.
_homebrew_verify() {
    print_status "info" "Testing Homebrew installation..."
    if ! brew --version &>> "$LOG_FILE" || ! run_or_echo brew install hello &>> "$LOG_FILE"; then
        print_status "error" "Homebrew installed but test failed (see $LOG_FILE)"
        return 1
    fi
    brew uninstall hello &>> "$LOG_FILE" || true
    print_status "success" "Homebrew installed and tested successfully"
}

_homebrew_dependencies() {
    print_status "info" "Installing Homebrew dependencies..."
    case "$PACKAGE_MANAGER" in
        apt)
            $INSTALL_CMD build-essential procps curl file git
            ;;
        dnf|yum)
            sudo $PACKAGE_MANAGER groupinstall -y 'Development Tools' || \
            sudo $PACKAGE_MANAGER group install -y 'Development Tools'
            $INSTALL_CMD procps-ng curl file git
            ;;
        pacman)
            $INSTALL_CMD base-devel procps-ng curl file git
            ;;
        zypper)
            sudo zypper install -y -t pattern devel_basis
            $INSTALL_CMD procps curl file git
            ;;
    esac
}

install_homebrew() {
    print_status "section" "HOMEBREW PACKAGE MANAGER"

    if command_exists brew; then
        print_status "info" "Homebrew already installed"
        _homebrew_healthy && return 0
        print_status "warning" "brew is on PATH but cannot run; retrying brew update"
        _homebrew_update_with_retry
        _homebrew_healthy && return 0
        print_status "error" "Homebrew is installed but broken (see $LOG_FILE)"
        return 1
    fi

    _homebrew_dependencies

    print_status "info" "Downloading and installing Homebrew..."
    print_status "warning" "This may take several minutes..."

    NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" \
        || print_status "warning" "Homebrew installer exited non-zero; checking what landed"

    print_status "config" "Configuring Homebrew environment..."

    local brew_bin
    if ! brew_bin="$(toolchain_brew_bin)"; then
        print_status "error" "Homebrew installation path not found"
        return 1
    fi

    eval "$("$brew_bin" shellenv)"
    _homebrew_write_rc "$brew_bin" "$HOME/.bashrc"
    _homebrew_write_rc "$brew_bin" "$HOME/.profile"

    _homebrew_update_with_retry || print_status "warning" "brew update failed twice; testing brew anyway"
    _homebrew_verify || return 1

    print_status "success" "Homebrew configured successfully"
    print_status "info" "Homebrew version: $(brew --version | head -n1)"
}

ASDF_SHIMS_LINE='export PATH="$PATH:${ASDF_DATA_DIR:-$HOME/.asdf}/shims"'
ASDF_LEGACY_LINE='. $(brew --prefix asdf)/libexec/asdf.sh'

# Print the asdf.sh an installed asdf still ships (before 0.16), or fail: the Go rewrite has none.
_asdf_legacy_script() {
    local script
    for script in "$HOME/.asdf/asdf.sh" "$(brew --prefix asdf 2>/dev/null)/libexec/asdf.sh"; do
        if [ -f "$script" ]; then
            echo "$script"
            return 0
        fi
    done
    return 1
}

# Rewrite rc file $1 without the dead asdf.sh line this toolkit used to write, putting the shims
# line in its place unless one is already there. Every other line is kept, in order. `cat >`
# keeps a symlinked rc file a symlink.
_asdf_replace_dead_line() {
    local rc="$1" line has_shims=0 tmp
    tmp="$(mktemp)"
    grep -Eq 'asdf.*/shims' "$rc" && has_shims=1
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$line" != "$ASDF_LEGACY_LINE" ]; then
            printf '%s\n' "$line" >> "$tmp"
        elif [ "$has_shims" -eq 0 ]; then
            printf '%s\n' "$ASDF_SHIMS_LINE" >> "$tmp"
            has_shims=1
        fi
    done < "$rc"
    cat "$tmp" > "$rc"
    rm -f "$tmp"
}

# Make rc file $1 put asdf's tools on PATH, idempotently. The shims go at the END of PATH so an
# nvm-managed Node (prepended by nvm.sh) is never shadowed by an asdf `node` shim. A legacy asdf
# that still ships asdf.sh keeps being sourced; otherwise the dead line is repaired away.
_asdf_configure_rc() {
    local rc="$1"
    [ -f "$rc" ] || touch "$rc"

    if _asdf_legacy_script > /dev/null; then
        grep -q "asdf.sh" "$rc" && return 0
        printf '\n# asdf version manager\n%s\n' "$ASDF_LEGACY_LINE" >> "$rc"
        print_status "success" "asdf added to $rc"
        return 0
    fi

    if grep -Fxq "$ASDF_LEGACY_LINE" "$rc"; then
        _asdf_replace_dead_line "$rc"
        print_status "success" "asdf.sh line in $rc replaced by the shims PATH line"
    elif ! grep -Eq 'asdf.*/shims' "$rc"; then
        printf '\n# asdf version manager\n%s\n' "$ASDF_SHIMS_LINE" >> "$rc"
        print_status "success" "asdf added to $rc"
    fi
}

install_asdf() {
    print_status "section" "ASDF VERSION MANAGER"

    if command_exists asdf; then
        print_status "info" "asdf already installed"
        asdf --version >> "$LOG_FILE"
        _asdf_configure_rc "$HOME/.bashrc"
        _asdf_configure_rc "$HOME/.profile"
        return 0
    fi

    if ! command_exists brew; then
        print_status "warning" "Homebrew not found. Installing Homebrew first..."
        install_homebrew || return 1
    fi

    print_status "info" "Installing asdf via Homebrew..."
    run_or_echo brew install asdf

    print_status "config" "Configuring asdf environment..."
    _asdf_configure_rc "$HOME/.bashrc"
    _asdf_configure_rc "$HOME/.profile"

    local legacy_script
    if legacy_script="$(_asdf_legacy_script)"; then
        # shellcheck source=/dev/null
        . "$legacy_script"
    fi
    load_toolchain_env

    if command_exists asdf; then
        print_status "success" "asdf installed successfully"
        print_status "info" "asdf version: $(asdf --version)"
        print_status "info" "Available commands: asdf plugin list all, asdf plugin add <name>, asdf install <name> <version>"
    else
        print_status "warning" "asdf installed but not available in current session"
        print_status "info" "Please run: source ~/.bashrc"
    fi

    print_status "success" "asdf configured successfully"
}

PYENV_PYTHON_VERSION="3.12.8"

# Append the pyenv init block to rc file $1 unless it is already there.
_pyenv_write_rc() {
    local rc_file="$1"

    grep -q "PYENV_ROOT" "$rc_file" 2>/dev/null && return 0
    {
        echo 'export PYENV_ROOT="$HOME/.pyenv"'
        echo '[[ -d $PYENV_ROOT/bin ]] && export PATH="$PYENV_ROOT/bin:$PATH"'
        echo 'eval "$(pyenv init - bash)"'
    } >> "$rc_file"
    print_status "success" "pyenv configuration added to $rc_file"
}

# CPython build dependencies, per pyenv's "Suggested build environment" wiki.
_pyenv_build_dependencies() {
    print_status "info" "Installing pyenv build dependencies..."
    case "$PACKAGE_MANAGER" in
        apt)
            install_packages_verified make build-essential libssl-dev zlib1g-dev \
                libbz2-dev libreadline-dev libsqlite3-dev curl git libncurses-dev \
                xz-utils tk-dev libxml2-dev libxmlsec1-dev libffi-dev liblzma-dev
            ;;
        dnf|yum)
            install_packages_verified make gcc patch zlib-devel bzip2 bzip2-devel \
                readline-devel sqlite sqlite-devel openssl-devel tk-devel libffi-devel \
                xz-devel libuuid-devel gdbm-libs libnsl2
            ;;
        pacman)
            install_packages_verified base-devel openssl zlib xz tk
            ;;
        zypper)
            install_packages_verified gcc automake bzip2 libbz2-devel xz xz-devel \
                openssl-devel ncurses-devel readline-devel zlib-devel tk-devel \
                libffi-devel sqlite3-devel gdbm-devel make findutils patch
            ;;
    esac
}

# Fetch pyenv itself (pyenv.run) and wire it into the shell rc files.
_pyenv_fetch() {
    local pyenv_root="$1"

    if [ -d "$pyenv_root" ]; then
        print_status "info" "Setting up existing pyenv installation in $pyenv_root..."
    else
        print_status "info" "Installing pyenv..."
        curl -fsSL https://pyenv.run | bash &>> "$LOG_FILE"
    fi
    if [ ! -x "$pyenv_root/bin/pyenv" ]; then
        print_status "error" "pyenv not found at $pyenv_root/bin/pyenv (see $LOG_FILE)"
        return 1
    fi

    print_status "config" "Adding pyenv to shell configuration..."
    _pyenv_write_rc "$HOME/.bashrc"
    _pyenv_write_rc "$HOME/.profile"
}

# Build Python $1 with pyenv and prove the interpreter landed (#1244).
_pyenv_install_python() {
    local version="$1"
    local python_bin
    python_bin="$(pyenv root)/versions/$version/bin/python"

    if [ -x "$python_bin" ]; then
        print_status "info" "Python $version already installed under pyenv"
        return 0
    fi

    _pyenv_build_dependencies || {
        print_status "error" "pyenv build dependencies failed to install"
        return 1
    }

    print_status "info" "Installing Python $version (output in $LOG_FILE)..."
    if ! run_or_echo pyenv install --skip-existing "$version" &>> "$LOG_FILE"; then
        print_status "error" "pyenv install $version failed (see $LOG_FILE)"
        return 1
    fi
    [ "${DRY_RUN:-0}" = "1" ] && return 0
    if [ ! -x "$python_bin" ]; then
        print_status "error" "pyenv install $version left no interpreter at $python_bin"
        return 1
    fi
}

install_pyenv() {
    print_status "section" "PYENV (PYTHON VERSION MANAGER)"

    local pyenv_root="${PYENV_ROOT:-$HOME/.pyenv}"

    if command_exists pyenv; then
        print_status "info" "pyenv already installed"
    else
        _pyenv_fetch "$pyenv_root" || return 1
        export PYENV_ROOT="$pyenv_root"
        export PATH="$PYENV_ROOT/bin:$PATH"
        eval "$(pyenv init - bash)"
    fi

    _pyenv_install_python "$PYENV_PYTHON_VERSION" || return 1
    print_status "success" "pyenv installed with Python $PYENV_PYTHON_VERSION"
}

install_pipx() {
    print_status "section" "PYTHON CLI TOOLING (pip + pipx)"

    # Ubuntu 24.04 ships python3 WITHOUT the pip module and without pipx, and
    # PEP 668 blocks `pip install --user`. pipx installs Python CLIs (gitlint,
    # etc.) in isolated venvs — the correct path on modern Debian/Ubuntu. Install
    # both python3-pip (library installs) and pipx (CLI installs) here so later
    # steps that need a Python CLI don't fail with "No module named pip".
    if command_exists pipx; then
        print_status "info" "pipx already installed"
    elif command_exists apt; then
        print_status "info" "Installing python3-pip + pipx via apt..."
        run_or_echo sudo apt install -y python3-pip pipx
    elif command_exists brew; then
        print_status "info" "Installing pipx via Homebrew..."
        run_or_echo brew install pipx &>> "$LOG_FILE"
    else
        print_status "warning" "No apt/brew found — install pipx manually (https://pipx.pypa.io)"
        return 1
    fi

    if command_exists pipx; then
        run_or_echo pipx ensurepath &>> "$LOG_FILE"
        print_status "success" "pipx ready: $(pipx --version 2>/dev/null)"
    else
        print_status "warning" "pipx installed but not on PATH yet — run: pipx ensurepath && source ~/.bashrc"
    fi
}

# Bootstrappers are not registered in INSTALL_REGISTRY here — install_coding.sh
# splices them in as framework-prepended entries (similar to how
# install_programs.sh handles create_dev_folder / update_system / setup_firewall).

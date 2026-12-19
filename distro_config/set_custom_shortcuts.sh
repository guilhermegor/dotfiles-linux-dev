#!/bin/bash

# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/common.sh"

# Slots custom0..custom<N-1> are owned by this script; keep in sync with the
# set_individual_keybinding calls (tests/custom_shortcuts_slots.bats enforces it).
# shellcheck disable=SC2034  # read by tests/custom_shortcuts_slots.bats
MANAGED_SLOT_COUNT=9
# Highest slot count this script ever managed. Slots MANAGED_SLOT_COUNT..CLEARED_SLOT_COUNT-1
# are retired (Super+{Shift,Alt}+{E,M}, #669; copy-path, #1262) but still blanked
# on every run so a stale binding cannot survive in dconf on a machine set up before the
# retirement.
CLEARED_SLOT_COUNT=16

# Copy Path is bound inside Nautilus (scripts-accels), not as a GNOME custom
# keybinding: only Nautilus passes the selected files to the script (#1262).
COPY_PATH_SCRIPT_NAME="Copy Path"
COPY_PATH_ACCEL="<Super><Shift>c"

# Terminal shortcut schemas also checked for conflicts. A global custom binding
# is grabbed by the shell before any app sees it, so a terminal key it shadows
# silently stops working (Ptyxis copy/paste on <Ctrl><Shift>c/v, #1220).
# A schema that is not installed makes gsettings fail and is skipped.
TERMINAL_SHORTCUT_SCHEMAS=(
    "org.gnome.Ptyxis.Shortcuts"
    "org.gnome.Terminal.Legacy.Keybindings:/org/gnome/terminal/legacy/keybindings/"
)

# function to reduce an accelerator to a canonical form so '<ctrl><shift>c',
# '<Shift><Control>C' and '<Primary><Shift>c' all compare equal
normalize_accel() {
    local accel="${1,,}"
    local key mods
    accel="${accel//<control>/<ctrl>}"
    accel="${accel//<primary>/<ctrl>}"
    key="${accel##*>}"
    mods=$(grep -oE '<[a-z0-9_]+>' <<< "$accel" | sort | tr -d '\n')
    printf '%s%s' "$mods" "$key"
}

# function to print the first `gsettings list-recursively` line whose value
# holds the binding; reads the listing on stdin, returns 1 when none does
find_binding_in_listing() {
    local wanted
    wanted=$(normalize_accel "$1")
    local line value
    while IFS= read -r line; do
        while IFS= read -r value; do
            value="${value//\'/}"
            if [[ -n "$value" && "$(normalize_accel "$value")" == "$wanted" ]]; then
                printf '%s\n' "$line"
                return 0
            fi
        done < <(grep -oE "'[^']*'" <<< "$line")
    done
    return 1
}

# function to check if a keybinding conflicts with a GNOME default binding or
# an installed terminal shortcut. Custom bindings are skipped — this script
# fully owns and overwrites that array, so existing custom slots are never
# real conflicts.
keybinding_exists() {
    local binding="$1"
    local hit schema

    if hit=$(gsettings list-recursively org.gnome.settings-daemon.plugins.media-keys \
        2>/dev/null | grep -v "custom-keybindings" | find_binding_in_listing "$binding"); then
        echo "Conflict found in default keybinding: $hit"
        return 0
    fi

    for schema in "${TERMINAL_SHORTCUT_SCHEMAS[@]}"; do
        if hit=$(gsettings list-recursively "$schema" 2>/dev/null \
            | find_binding_in_listing "$binding"); then
            echo "Conflict found in terminal shortcut: $hit"
            return 0
        fi
    done

    return 1
}

# function to verify keybindings
verify_keybindings() {
    local bindings=("$@")
    local conflict_found=0
    
    print_status info "Verifying keybindings for conflicts..."
    
    for binding in "${bindings[@]}"; do
        if keybinding_exists "$binding"; then
            print_status error "Conflict detected! The keybinding '$binding' is already in use."
            conflict_found=1
        else
            print_status success "Keybinding '$binding' is available."
        fi
    done
    
    if [ $conflict_found -eq 1 ]; then
        print_status error "\nWarning: One or more keybinding conflicts detected!"
        read -p "Do you want to continue anyway? [y/N] " -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            print_status error "Aborting due to keybinding conflicts."
            exit 1
        fi
    else
        print_status success "\nAll keybindings are available. No conflicts detected."
    fi
}

# function to set the custom keybindings array
set_keybindings_array() {
    print_status info "Setting up custom keybindings array..."
    gsettings set org.gnome.settings-daemon.plugins.media-keys custom-keybindings \
    "['/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom0/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom1/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom2/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom3/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom4/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom5/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom6/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom7/', \
    '/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom8/']"
}

# function to set individual keybindings
set_individual_keybinding() {
    local index="$1"
    local name="$2"
    local command="$3"
    local binding="$4"
    
    print_status warning "Setting up keybinding $index: $name..."
    gsettings set org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom${index}/ name "$name"
    gsettings set org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom${index}/ command "$command"
    gsettings set org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom${index}/ binding "$binding"
}

# function to blank the binding of every managed slot before reassigning.
# gsd-media-keys refuses a grab while another slot still holds the accelerator
# and never retries (dotfiles-linux-dev#653), so no binding may be held twice
# mid-run; writing an identical value also emits no change, so blank first to
# force a real change event (and a fresh grab) on every slot.
clear_managed_bindings() {
    local i
    print_status info "Clearing bindings of managed slots so gsd re-grabs them..."
    for ((i = 0; i < CLEARED_SLOT_COUNT; i++)); do
        gsettings set "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom${i}/" binding ""
    done
}

# function to create the copy-path script
create_copy_path_script() {
    local script_path="$HOME/.local/bin/copy-path.sh"
    local nautilus_scripts_dir="$HOME/.local/share/nautilus/scripts"
    local symlink_path="$nautilus_scripts_dir/$COPY_PATH_SCRIPT_NAME"

    print_status info "Creating enhanced copy-path script at $script_path..."
    
    mkdir -p "$HOME/.local/bin"
    mkdir -p "$nautilus_scripts_dir"
    
    cat > "$script_path" << 'EOF'
#!/bin/bash

# Copies the paths of the files selected in Nautilus, one per line.
# Nautilus runs it (Scripts menu or scripts-accels key) and passes the
# selection in NAUTILUS_SCRIPT_SELECTED_FILE_PATHS; nothing else sets it.

# function to report a failure to the user and stop
fail() {
    echo "$1: $2" >&2
    notify-send "$1" "$2"
    exit 1
}

# function to put stdin on the clipboard of the running session
copy_to_clipboard() {
    if [ -n "$WAYLAND_DISPLAY" ] && command -v wl-copy &>/dev/null; then
        wl-copy --type text/plain
    elif command -v xclip &>/dev/null; then
        xclip -selection clipboard
    else
        return 127
    fi
}

main() {
    # command substitution drops the trailing newline Nautilus adds
    local paths
    paths=$(printf '%s' "$NAUTILUS_SCRIPT_SELECTED_FILE_PATHS")

    [ -n "$paths" ] || fail "No path copied" \
        "Select one or more local files in Files first."

    printf '%s' "$paths" | copy_to_clipboard || fail "No path copied" \
        "The clipboard tool failed or is missing (wl-clipboard on Wayland, xclip on X11)."

    notify-send "Path(s) copied to clipboard:" "$paths"
}

main
EOF

    chmod +x "$script_path"
    
    # Create symlink in Nautilus scripts directory
    ln -sf "$script_path" "$symlink_path"
    
    print_status success "Enhanced copy-path script created successfully!"
    print_status success "Nautilus integration set up automatically!"
}

# function to bind the Copy Path script to its key inside Nautilus. Each line of
# scripts-accels is "<accel> <script name>"; lines of other scripts are kept.
install_copy_path_accel() {
    local accels_file="$HOME/.config/nautilus/scripts-accels"
    local other_lines=""

    mkdir -p "${accels_file%/*}"
    if [[ -f "$accels_file" ]]; then
        other_lines=$(awk -v name="$COPY_PATH_SCRIPT_NAME" \
            '{ i = index($0, " ") } !(i && substr($0, i + 1) == name)' "$accels_file")
    fi

    if ! {
        [[ -z "$other_lines" ]] || printf '%s\n' "$other_lines"
        printf '%s %s\n' "$COPY_PATH_ACCEL" "$COPY_PATH_SCRIPT_NAME"
    } > "$accels_file"; then
        print_status error "Could not write $accels_file; Copy Path has no shortcut."
        return 1
    fi
    print_status success "Copy Path bound to $COPY_PATH_ACCEL inside Nautilus."
}

# function to create the show-shortcuts rofi popup script
create_show_shortcuts_script() {
    local script_path="$HOME/.local/bin/show-shortcuts.sh"

    print_status info "Creating show-shortcuts.sh at $script_path..."
    mkdir -p "$HOME/.local/bin"

    cat > "$script_path" << 'EOF'
#!/bin/bash

# Rofi shortcut cheat-sheet
# Shows curated GNOME system shortcuts and all custom dconf bindings.
# Selecting an entry shows its description via notify-send.

build_system_entries() {
    local -a entries=(
        "HEADER:── Window Management ──────────────────────────"
        "Super+Up|Maximise Window|Expands the focused window to fill the screen"
        "Super+Down|Restore Window|Restores a maximised window to its previous size"
        "Super+Left|Tile Left|Snaps the focused window to the left half of the screen"
        "Super+Right|Tile Right|Snaps the focused window to the right half of the screen"
        "Alt+F4|Close Window|Closes the focused window"
        "Super+H|Hide Window|Minimises the focused window"
        "Alt+F7|Move Window|Move the window using the keyboard arrow keys"
        "Alt+F8|Resize Window|Resize the window using the keyboard arrow keys"
        "HEADER:── Workspaces ────────────────────────────────"
        "Super+1|Workspace 1|Switch to workspace 1"
        "Super+2|Workspace 2|Switch to workspace 2"
        "Super+3|Workspace 3|Switch to workspace 3"
        "Super+4|Workspace 4|Switch to workspace 4"
        "Super+Shift+1|Move to Workspace 1|Move the current window to workspace 1"
        "Super+Shift+2|Move to Workspace 2|Move the current window to workspace 2"
        "Super+Shift+3|Move to Workspace 3|Move the current window to workspace 3"
        "Super+Shift+4|Move to Workspace 4|Move the current window to workspace 4"
        "Ctrl+Alt+Left|Previous Workspace|Switch to the previous workspace"
        "Ctrl+Alt+Right|Next Workspace|Switch to the next workspace"
        "HEADER:── Screenshots ───────────────────────────────"
        "Print|Screenshot Desktop|Capture the entire desktop"
        "Shift+Print|Screenshot Area|Select a screen region to capture"
        "Alt+Print|Screenshot Window|Capture only the active window"
        "HEADER:── Files (Nautilus) ──────────────────────────"
        "Super+Shift+C|Copy File Path|Copy the paths of the files selected in Files"
        "HEADER:── System & Navigation ───────────────────────"
        "Super|Activities Overview|Open the Activities overview"
        "Super+A|App Grid|Open the application grid"
        "Super+L|Lock Screen|Lock the screen immediately"
        "Alt+F2|Run Dialog|Open the run command dialog"
        "Super+Tab|Switch Apps|Cycle through running applications"
        "Alt+Tab|Switch Windows|Cycle through open windows"
        "Ctrl+Alt+T|Terminal|Open a terminal window"
    )

    for entry in "${entries[@]}"; do
        if [[ "$entry" == HEADER:* ]]; then
            printf '%s\0nonselectable\x1ftrue\n' "${entry#HEADER:}"
        else
            IFS='|' read -r binding name desc <<< "$entry"
            printf '  %-24s │  %s\0info\x1f%s\n' "$binding" "$name" "$desc"
        fi
    done
}

build_custom_entries() {
    local raw_paths
    raw_paths=$(gsettings get org.gnome.settings-daemon.plugins.media-keys custom-keybindings \
        2>/dev/null | tr -d "[]' " | tr ',' '\n' | grep -v '^$')

    [ -z "$raw_paths" ] && return

    while IFS= read -r path; do
        local name binding command
        name=$(gsettings get \
            "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:${path}" \
            name 2>/dev/null | tr -d "'")
        binding=$(gsettings get \
            "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:${path}" \
            binding 2>/dev/null | tr -d "'")
        command=$(gsettings get \
            "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:${path}" \
            command 2>/dev/null | tr -d "'")

        [ -z "$name" ] && continue

        local readable_binding
        readable_binding=$(echo "$binding" \
            | sed 's/<Super>/Super+/g; s/<Ctrl>/Ctrl+/g; s/<Shift>/Shift+/g; s/<Alt>/Alt+/g' \
            | sed 's/+$//')

        printf '  %-24s │  %s\0info\x1f%s\n' "$readable_binding" "$name" "$command"
    done <<< "$raw_paths"
}

main() {
    if ! command -v rofi &>/dev/null; then
        notify-send "Missing dependency" "Please install rofi: sudo apt install rofi"
        exit 1
    fi

    local description
    description=$(
        {
            printf '── System Shortcuts ─────────────────────────────\0nonselectable\x1ftrue\n'
            build_system_entries
            printf ' \0nonselectable\x1ftrue\n'
            printf '── Custom Shortcuts ─────────────────────────────\0nonselectable\x1ftrue\n'
            build_custom_entries
        } | rofi -dmenu -i \
                 -p " Shortcuts" \
                 -format 'i' \
                 -theme-str 'window {width: 780px;} listview {lines: 22;}' \
                 -no-custom
    )

    [ -n "$description" ] && [ "$description" != " " ] && \
        notify-send --expire-time=6000 "Shortcut Info" "$description"
}

main
EOF

    chmod +x "$script_path"
    print_status success "show-shortcuts.sh created successfully!"
}

# function to add claudestatus shell aliases to ~/.bashrc
create_claudestatus_aliases() {
    local marker="# claudestatus shortcuts"
    if grep -q "$marker" ~/.bashrc 2>/dev/null; then
        print_status success "claudestatus aliases already present in ~/.bashrc"
        return 0
    fi

    print_status info "Adding claudestatus aliases to ~/.bashrc..."
    {
        printf '\n'
        printf '# claudestatus shortcuts\n'
        printf 'alias cs='"'"'claudestatus'"'"'           # usage dashboard\n'
        printf 'alias cs-quick='"'"'claudestatus --quick'"'"'  # quick recommendation\n'
        printf 'alias cs-add='"'"'claudestatus add'"'"'   # add account: cs-add <alias>\n'
    } >> ~/.bashrc
    print_status success "claudestatus aliases added to ~/.bashrc"
    print_status warning "  cs            → show usage dashboard"
    print_status warning "  cs-quick      → quick account recommendation"
    print_status warning "  cs-add <name> → add account (e.g. work, personal_1, personal_2)"
}

# Modified main function to set up all keybindings 
set_all_keybindings() {
    print_status success "Configuring GNOME custom keybindings..."
    
    # Define the keybindings we'll be using
    local bindings=("<Super>e" "<Super>r" "<Super>t" "<Super><Ctrl>s" "<Ctrl><Shift>Escape" "<Super>c" "<Super><Shift>b" "<Super>j" "<Super><Alt>b")
    
    # Ask user if they want to verify conflicts
    read -p "Do you want to verify for shortcut conflicts before proceeding? [Y/n] " -r
    echo
    if [[ $REPLY =~ ^[Yy]$ ]] || [[ -z $REPLY ]]; then
        # A global grab on the Copy Path key would hide it from Nautilus
        verify_keybindings "${bindings[@]}" "$COPY_PATH_ACCEL"
    fi
    
    # Set up claudestatus shell aliases
    create_claudestatus_aliases

    # Create the enhanced copy-path script and set up Nautilus integration
    create_copy_path_script
    install_copy_path_accel

    # Install helper scripts to ~/.local/bin
    create_show_shortcuts_script

    clear_managed_bindings
    # Retired slots (Super+Shift+U dashboard, #734; copy-path pair, #1262): shrinking the
    # array only orphans the path, so drop it from dconf on machines that ran an older version.
    dconf reset -f /org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom9/
    dconf reset -f /org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom10/
    dconf reset -f /org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom11/
    set_keybindings_array

    # Set individual keybindings
    set_individual_keybinding 0 "Open File Manager" "nautilus --new-window" "<Super>e"
    set_individual_keybinding 1 "Restart PC" "systemctl reboot" "<Super>r"
    set_individual_keybinding 2 "Shutdown PC" "systemctl poweroff" "<Super>t"
    set_individual_keybinding 3 "Open Settings" "gnome-control-center" "<Super><Ctrl>s"
    set_individual_keybinding 4 "Gerenciador de Tarefas" "flatpak run io.missioncenter.MissionCenter" "<Ctrl><Shift>Escape"
    set_individual_keybinding 5 "Open Characters" "gnome-characters" "<Super>c"
    set_individual_keybinding 6 "Back Up AI State" "$HOME/.local/bin/ai-state-sync push" "<Super><Shift>b"
    set_individual_keybinding 7 "Show All Shortcuts" "$HOME/.local/bin/show-shortcuts.sh" "<Super>j"
    set_individual_keybinding 8 "Restore AI State" "$HOME/.local/bin/ai-state-sync pull" "<Super><Alt>b"

    print_status success "All keybindings have been configured successfully!"
    print_status warning "You can now use:"
    print_status warning "  - Super+Shift+C in Files (Nautilus) to copy the selected file paths"
    print_status warning "    (run 'nautilus -q' once so Files loads the key), then paste as usual"
    print_status warning "  - Ctrl+Shift+Esc to open Task Manager"
    print_status warning "  - Super+C to open GNOME Characters"
    print_status warning "  - Super+Shift+B to back up AI state (ai-state-sync push)"
    print_status warning "  - Super+J to open the shortcut cheat-sheet (rofi popup)"
    print_status warning "  - Super+Alt+B to restore AI state (ai-state-sync pull; a conflict is reported, never resolved)"
    print_status warning "Shell aliases added to ~/.bashrc (reload with: source ~/.bashrc):"
    print_status warning "  - cs            → claudestatus (usage dashboard)"
    print_status warning "  - cs-quick      → claudestatus --quick"
    print_status warning "  - cs-add <name> → claudestatus add <name>"
    print_status warning "    e.g.: cs-add work | cs-add personal_1 | cs-add personal_2"
}

# execute the main function
set_all_keybindings
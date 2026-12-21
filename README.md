<!-- readme-archetype: toolkit -->
# dotfiles-linux-dev

<p align="center"><img src="https://raw.githubusercontent.com/guilhermegor/dotfiles-linux-dev/master/assets/logo.png" width="200" alt="Tux, the Linux penguin"></p>

[![Project Status: Active – The project has reached a stable, usable state and is being actively developed.](https://www.repostatus.org/badges/latest/active.svg)](https://www.repostatus.org/#active)
![Shell Version](https://img.shields.io/badge/shell-Bash%20%7C%20Zsh-blue.svg)
[![Docs](https://img.shields.io/badge/docs-latest-blue.svg)](https://guilhermegor.github.io/dotfiles-linux-dev/)
[![Linting](https://img.shields.io/badge/linting-shellcheck-blue)](https://www.shellcheck.net)
![License](https://img.shields.io/badge/license-MIT-green.svg)
![Open Issues](https://img.shields.io/github/issues/guilhermegor/dotfiles-linux-dev)
![Contributions Welcome](https://img.shields.io/badge/contributions-welcome-darkgreen.svg)

<!-- slug: overview -->
## Overview

**dotfiles-linux-dev** is a comprehensive initialization and configuration toolkit for Linux distributions. It provides automated setup scripts for system configuration, driver installation, storage management, and development environment setup, and it deploys the configuration of the AI coding clients it installs (Claude Code above all; see [AI Clients](#ai-clients)).

**Features a powerful Makefile** for easy command execution and workflow automation - no need to remember complex script paths!

<!-- slug: features -->
## Key Features

### System Configuration

#### **Distribution Setup**
- [Install Programs](distro_config/install_programs.sh) - Automated installation of essential programs (`make install_programs`)
- [Ubuntu Workspace Setup](distro_config/ubuntu_workspace.sh) - Ubuntu-specific workspace configuration (`make ubuntu_workspace`): themes the terminal that is actually installed (Ptyxis on Ubuntu 25.10, GNOME Terminal otherwise; neither prints a warning, never a false success), sorts the app grid into alphabetical folders, and pins the dock without Ubuntu's stock installer, App Center and Help entries
- [glow Markdown Reader](distro_config/install_lib/system_utils.sh) - Installs `glow` from the official `.deb` (checksum-verified; apt distros only, skipped if already installed) so Markdown, tables included, renders in the terminal; the snap is avoided because its confinement cannot read `/tmp` or hidden folders
- [Coding Environment](distro_config/install_coding.sh) - Languages, editors, databases and AI CLIs from a registry-driven menu (`make install_coding`)
- [Machine Environment](distro_config/setup_env.sh) - Creates the project `.env` from `.env.example` and derives `~/.claude/.env` from it (`make setup_env`; see [Machine Secrets](#machine-secrets-never-in-this-public-repo))
- [Custom Shortcuts](distro_config/set_custom_shortcuts.sh) - Custom keyboard and application shortcuts (`make set_shortcuts`)
- [IRPF Download Utility](distro_config/irpf_download.sh) - Brazilian tax software downloader (`make irpf_download`)
- [Bash Profile Loader](code_editors/bash_profile_snippet.sh) - Ensure login shells load `~/.bashrc` (`make bash_profile`)
- [Git Aliases](code_editors/setup_git_aliases.sh) - Sets the global `git log-history` alias (graph, stats, dd/mm/yyyy dates) once in `~/.gitconfig`, idempotently (`make git_aliases`)
- [Starship + Bash Setup](code_editors/setup_starship_bash.sh) - Installs Starship with plain-text symbols, Bash integration, autocomplete, and rollback targets (`make starship_setup`; `make starship_menu` for the interactive menu, `make starship_undo_previous` / `make starship_undo_original` to roll back)
- [Free Download Manager](distro_config/install_lib/sharing.sh) - Installs the IDM-like download manager from the vendor's official amd64 `.deb` (apt distros only; skipped if already installed), placed in the Sharing GNOME folder
- [rclone On-Demand Cloud Mount](distro_config/install_lib/sharing.sh) - Installs `rclone`, writes the `rclone.conf` skeleton and a systemd user mount unit (creating the mount point, default `~/OneDrive`, never running the interactive `rclone config` wizard; `make rclone_mount` enables and verifies the mount, and the installer runs it unattended — re-runs on an already-mounted machine are a no-op), replacing Insync (no longer installed; `uninstall_insync` remains the migration path) and its full local mirror — remote name, region, account kind, and mount point are asked in Custom Installation only, defaulted silently otherwise — see [docs/rclone-mount-migration-360.md](docs/rclone-mount-migration-360.md) for the operator runbook
- [OpenWhispr Voice Dictation](distro_config/install_lib/media.sh) - Installs the open-source dictation app from the latest upstream amd64 `.deb` (apt distros only; `uninstall_openwhispr` reverses it), listed in the Media app folder. The `.deb` depends on `ydotool`, which apt pulls in and which provides auto-paste on Wayland; log out and in once after install so the `input` group applies

### Hardware Drivers

#### **Peripheral Configuration**
- [Bluetooth Adapter](drivers/bluetooth_adapter.sh) - Bluetooth driver setup and configuration (`make setup_bluetooth`)
- [Keyboard Configuration](drivers/setup_keyboard.sh) - English (US) + Portuguese (Brazil, ABNT2) layouts switchable with Super+Space, plus cedilla fix (`make setup_keyboard`). A plain `us` source (the installer default, no dead keys) becomes `us+alt-intl` so accents and `' + c` = ç work; any other `us+<variant>` you chose is kept
- [Mouse Configuration](drivers/mouse.sh) - Mouse driver and sensitivity settings (`make setup_mouse`)
- [Battery Charge Threshold](drivers/battery_threshold.sh) - Caps laptop charging via the kernel's `charge_control_*_threshold` files (IdeaPad: `conservation_mode`), re-applied on boot by a systemd unit; a no-op on desktops (`make setup_battery`). Thresholds come from `.env` (`BATTERY_START_THRESHOLD`/`BATTERY_END_THRESHOLD`, default 75/80) — edit and re-run to change them; `make battery_full_charge` lifts the cap to 100%
- [Lid Switch](drivers/lid_switch.sh) - Pins what closing the lid does through a `/etc/systemd/logind.conf.d/50-lid-switch.conf` drop-in (`make setup_lid`, part of `make run`): a laptop alone (battery or charger) locks the session and never suspends; docked or with an external monitor it keeps running with the monitors on. `logind.conf` itself is never edited, and logind reloads without a reboot. To change the behavior, edit the `HandleLidSwitch*` values in `drivers/lid_switch.sh` and re-run it. "Docked" only counts once the external display is recognized, so DisplayLink monitors need their driver working first
- [YubiKey](drivers/yubikey.sh) - YubiKey software: `ykman`, `pcscd`, Yubico Authenticator, GPG/SSH and PAM (`make setup_yubikey`); part of `make run`, not of `setup_all_drivers`
- [WiFi Adapter](drivers/tplink_wifi_adapter.sh) - TP-Link WiFi adapter driver installation (`make setup_wifi`) — machine-specific: changes nothing unless one of the supported TP-Link models is plugged in (exact USB id) and the running kernel has no driver for it
- [DisplayLink Dock](drivers/displaylink.sh) - DisplayLink driver (`displaylink-driver` + `evdi` via DKMS) from the Synaptics APT repository, so monitors on a USB dock light up (`make setup_displaylink`) — machine-specific: skips when no DisplayLink USB device (`17e9:`) is plugged in; warns when Secure Boot requires signing `evdi`

**Quick setup:** Run `make setup_all_drivers` to configure every driver that is safe on any PC (Bluetooth, keyboard, mouse, battery). `make setup_wifi` and `make setup_displaylink` are not part of it — run them only on the machine that has the hardware.

### Storage Management

#### **Drive Operations**
- [Legitimacy Check](storage/check_legitimity.sh) - Drive authenticity and integrity verification (`make check_drive_legitimacy`)
- [Data Recovery](storage/data_recovery.sh) - Data recovery tools and procedures (`make data_recovery`)
- [Hard Format](storage/format_hard.sh) - Complete drive formatting (`make format_hard`)
- [Neat Format](storage/format_neat.sh) - Quick and clean formatting (`make format_neat`)
- [Vault Management](storage/vault.sh) - Secure storage vault setup (`make vault_setup`)
- [Auto-mount](storage/mount_disks.sh) - Mounts unmounted non-NTFS partitions under `/mnt/auto/` (`make mount_disks`)

**Quick setup:** Run `make storage_setup` for complete storage configuration.

### Operating System Management

#### **Virtualization & OS Tools**
- [ISO OS Manager](os/isos_os_manager.sh) - ISO file and operating system management (`make manage_isos`)
- [VM Creator](os/vm_creator.sh) - Virtual machine creation utility (`make create_vm`)
- [VM Launcher](os/vm_launcher.sh) - Virtual machine management and launch (`make launch_vm`)

**Quick setup:** Run `make vm_setup` to configure the complete VM environment.

#### **Storage Analysis**
- [Storage Hiato](storage/storage_hiato.sh) - Storage gap analysis and monitoring (`make storage_analysis`)

### AI Clients

`make ai_clients` (also part of `make run`) deploys the AI-client configuration kept in
[`ai_clients/`](ai_clients/). It refuses to deploy from a checkout that is behind
`origin/master`, so a stale clone cannot overwrite a newer `~/.claude/`.

- **Claude Code** ([`ai_clients/claude/`](ai_clients/claude/)) is the largest subsystem.
  Its menu runs each step alone or all of them in order: `settings.json` (permissions,
  hooks, plugins), 37 hook scripts (guards for protected branches, PR and issue
  templates, commit secrets and titles, review threads, kanban lifecycle, the AI-state
  sync), 7 slash commands (including `/issue`), 63 skills (such as `dev-loop`,
  `intake`, the `py-*` and `design-*` families), 9 subagents, language rules, the
  global `CLAUDE.md`, plugin marketplaces and plugins, the claude-hud status line
  (5-hour and weekly quota bars, configured after the plugins step so a fresh machine
  gets it on the first run), MCP servers, the `claude-profile` session launcher,
  LSP servers for the enabled `*-lsp` plugins, and a prune step for orphaned files.
- **Codex, GitHub Copilot CLI, Qwen Code and Kimi** ([`ai_clients/codex/`](ai_clients/codex/),
  `copilot/`, `qwen/`, `kimi/`) receive the shared, agent-agnostic
  [`ai_clients/shared/AGENTS.md`](ai_clients/shared/AGENTS.md); Codex also gets its own config.
- **State sync**: authored Claude Code state travels between machines through a
  private repo; see [AI State Across Machines](#ai-state-across-machines-private-repo).

How each step, guard and artifact type works is documented in
[`ai_clients/CLAUDE.md`](ai_clients/CLAUDE.md), published as the
[AI clients](docs/ai-clients.md) docs page. After a fresh clone,
`make lessons_mirror` regenerates this repo's git-ignored `.specs/_lessons/` mirrors
from the global lesson stores.

### GNOME Top Bar

`make install_programs` offers these top-bar extensions:

- **claudestatus monitor**: `make install_coding` installs the
  [`@howells/claudestatus`](https://www.npmjs.com/package/@howells/claudestatus) CLI
  (`make set_shortcuts` adds the aliases `cs`, `cs-quick`, `cs-add`), and the `claudestatus-bar` extension
  ([`ai_clients/claude/claudestatus_bar/`](ai_clients/claude/claudestatus_bar/README.md))
  shows the active account's 5-hour session and weekly plan usage, with a popover per
  account. It finds an nvm-installed `node` even though GNOME Shell's PATH lacks nvm.
  `make patch_claudestatus` re-applies the billing-table patch after an npm update.
  A planned move replaces the vendored patches with `timeglass` from npm
  ([#762](https://github.com/guilhermegor/dotfiles-linux-dev/issues/762)).
- **Vitals**: CPU, memory, temperature and network readings, configured by
  `make ubuntu_workspace`.
- **GSConnect**: phone integration (KDE Connect protocol); apt distros only.
- **Dim Completed Calendar Events**: greys out past events in the calendar menu.

<!-- slug: getting-started -->
## Getting Started

### Prerequisites

- **Linux Distribution** (Ubuntu, Debian, or compatible)
- **Bash Shell** 4.0+
- **Sudo Privileges** for system-wide installations

<!-- slug: install -->
### Install

#### Quick Start (Recommended)

Get your Linux system configured in seconds:
```bash
sudo apt update && sudo apt upgrade -y && sudo apt-get update
sudo apt install dkms git -y

mkdir ~/github
cd ~/github
git clone https://github.com/guilhermegor/dotfiles-linux-dev.git
cd dotfiles-linux-dev

make run
```

#### Important Notes

**⚠️ Administrator Privileges Required**

During the setup process, you will be prompted to enter your system password multiple times. This is necessary to execute commands with administrator privileges (sudo) for system-wide configurations and installations.

**⌨️ Navigation Tips**

- Use **Tab** key to navigate between options in interactive menus
- Use **Arrow keys** (↑/↓) to move through selection lists
- Press **Enter** to confirm your selection
- Press **Spacebar** to toggle checkboxes (when applicable)

**💡 Setup Tips**

- Ensure you have a **stable internet connection** before starting. Installers probe it
  first: any HTTP answer from `CONNECTIVITY_PROBE_URL` (default `http://archive.ubuntu.com`)
  counts as online, and only no response at all counts as offline
- The initial setup may take **10-20 minutes** depending on your system
- It's recommended to **close unnecessary applications** during installation
- If prompted to restart any services, choose **Yes** to ensure proper configuration

**🔄 What to Expect**

The `make run` command runs these targets in order; a failing step is recorded and the
chain continues, with a summary at the end. The source of truth is `RUN_CHAIN_TARGETS` in
[`lib/run_chain.sh`](lib/run_chain.sh) (`make help` lists the same targets with their
descriptions, and a bats test keeps this list in sync):

1. `banner`
2. `permissions`
3. `setup_env`
4. `bash_profile`
5. `set_shortcuts`
6. `git_aliases`
7. `setup_battery`
8. `setup_lid`
9. `install_programs`
10. `install_espanso_packages`
11. `install_coding`
12. `git_hooks`
13. `ai_clients`
14. `starship_setup`
15. `vscode_setup`
16. `irpf_download`
17. `setup_yubikey`
18. `ubuntu_workspace`


After `make run` completes, you can optionally run:
```bash
make setup_all_drivers    # Configure hardware safe on any PC (not setup_wifi)
make storage_setup        # Setup storage management
make vm_setup            # Configure virtual machines
```

#### Alternative Installation Methods

**Option 1: Step-by-Step with Makefile**
```bash
git clone https://github.com/guilhermegor/dotfiles-linux-dev.git
cd dotfiles-linux-dev

# Make all scripts executable
make permissions

# Run complete system setup
make full_setup

# Or view all available commands
make help
```

**Option 2: Direct Script Execution**
```bash
# Install specific components
chmod +x distro_config/install_programs.sh
bash distro_config/install_programs.sh

# Configure hardware
chmod +x drivers/*.sh
bash drivers/tplink_wifi_adapter.sh
```

<!-- slug: usage -->
### Usage

#### Running Configuration

##### Using Makefile (Recommended)

View all available commands:
```bash
make help
```

Run complete initial setup:
```bash
make run
```

Run full system setup:
```bash
make full_setup
```

Run individual components:
```bash
# Hardware setup
make setup_wifi
make setup_bluetooth
make setup_keyboard

# Storage setup
make format_neat
make storage_analysis

# System setup
make ubuntu_workspace
make install_programs
make install_coding
make starship_setup
make vscode_setup
make install_espanso_packages
make bash_profile
```

##### Direct Script Execution

Alternatively, execute scripts directly:
```bash
# Hardware setup
bash drivers/bluetooth_adapter.sh
bash drivers/setup_keyboard.sh

# Storage setup
bash storage/format_neat.sh
bash storage/storage_hiato.sh
```

##### Voice-note Transcription

After installing `faster-whisper` from the AI clients menu (it needs the system
`ffmpeg` too), transcribe a local audio file; the text goes to stdout:

```bash
bin/transcribe.sh note.ogg                       # Portuguese, `small` model, CPU
bin/transcribe.sh --lang en --model tiny note.m4a
```

The wrapper decodes through `ffmpeg` because `faster-whisper`'s own decoder
fails with the `av` version pip resolves today.

#### Configuration Workflow

##### Recommended Workflow (Using `make run`)

1. **Clone and Initialize (One Command)**
```bash
   git clone https://github.com/guilhermegor/dotfiles-linux-dev.git
   cd dotfiles-linux-dev
   make run
```

2. **Optional: Additional Configuration**
   
   After `make run` completes, optionally configure:

   **Hardware Configuration**
```bash
   make setup_all_drivers
   # Or individually:
   make setup_wifi    # only on the PC with the TP-Link adapter
   make setup_displaylink    # only on the PC with a DisplayLink dock
   make setup_bluetooth
   make setup_keyboard
   make setup_mouse
```

   **Storage Setup**
```bash
   make storage_setup
   # Or individually:
   make format_neat
   make vault_setup
   make storage_analysis
```

   **Virtualization Environment**
```bash
   make vm_setup
   # Or individually:
   make manage_isos
   make create_vm
   make launch_vm
```

3. **Optional: Two-Factor Login (TOTP)**

   `make run` installs the TOTP PAM profile, but it is **not enforced until you enroll**
   (the end of `make run` says so). To turn it on for your user:
```bash
   make totp_enroll
```
   Scan the QR code with an authenticator app and put the scratch codes in your password manager. From then on,
   `sudo`, the login and lock screens, TTY login, `su` and polkit prompts ask for a code.
   Keep a root shell open (`sudo -i` in another terminal) while you test the first login,
   `sudo` and `ssh`, so a mistake cannot lock you out. Details, SSH behaviour and how to
   undo it: [docs/totp-2fa.md](docs/totp-2fa.md).

##### Alternative: Step-by-Step Configuration

1. **Setup Permissions**
```bash
   make permissions
```

2. **Complete System Setup (All-in-One)**
```bash
   make full_setup
```

3. **Or Individual Configuration:**

   **Software Installation**
```bash
   make install_programs
   make ubuntu_workspace
   make set_shortcuts
   make irpf_download
```

   **Hardware Configuration**
```bash
   make setup_all_drivers
```

   **Storage Setup**
```bash
   make storage_setup
```

   **Virtualization Environment**
```bash
   make vm_setup
```

### Machine Secrets (never in this public repo)

This repo is **public**, so no credential value ever lives in it — only the
*mechanism* to reproduce one on a fresh machine. The project-root `.env`
(git-ignored, documented by `.env.example`) is the **single authored source
of truth**. `make run` / `make setup_env` (via `distro_config/setup_env.sh`)
**generates** `~/.claude/.env` from it — a derived copy, never hand-edited —
then appends a guarded block to `~/.bashrc` that sources `~/.claude/.env` and
exports every key it finds, so a value set once in the project `.env` is
visible to `gh`, to scaffolded projects, and to any tool that reads the
environment. `~/.claude/.env` keeps its own path (outside every repo's
working tree) so the shell still works if this repo moves or is deleted; it
is regenerated on every `setup_env.sh` run, so it cannot drift from the
project `.env`. Both files are written mode `600`.

| Key | Purpose | Scopes | Consumers |
|---|---|---|---|
| `GH_REVIEW_TRIGGER_PAT` | User PAT so CodeRabbit answers a review request — it silently ignores bot-authored (`GITHUB_TOKEN`) comments | Fine-grained PAT, **All repositories**, `Pull requests: Read and write` | `.github/workflows/coderabbit_trigger.yml` in `blueprintx` and every project it scaffolds |

**Where secrets live.** Variable *names* live in `.env.example` (committed).
Values live in a password manager of your choosing — this repo does not depend
on any particular one. The real `.env` is machine-local and is **not backed
up**: it dies with the OS install, by design, and you re-create it from
`.env.example` plus your password manager.

**Re-minting `GH_REVIEW_TRIGGER_PAT` on a new/lost machine** (a PAT is re-minted,
not restored):
1. github.com/settings/tokens → generate a new fine-grained token with the
   scopes above.
2. In the project root, lock `.env` down before the secret reaches it:
   `[ -e .env ] || cp .env.example .env; chmod 600 .env`, then
   `echo 'GH_REVIEW_TRIGGER_PAT=<value>' >> .env`.
3. `make setup_env` to regenerate `~/.claude/.env` from it, then
   `source ~/.bashrc` (or open a new shell).
4. Verify: `[ -n "$GH_REVIEW_TRIGGER_PAT" ] && echo "set"` — and that
   `gh secret set GH_REVIEW_TRIGGER_PAT --body "$GH_REVIEW_TRIGGER_PAT"` on
   the target repo succeeds.

### AI State Across Machines (private repo)

Authored Claude Code state (`~/.claude/memory`, `projects/*/memory`, `tasks`, `specs`,
`plans`, `issue-trackers.conf`) syncs through a **private** GitHub repo
(`AI_STATE_REPO`, default `guilhermegor/ai-clients-state`). Credentials, `.env`,
plugins, caches and session transcripts are never included (whitelist, not blacklist).

```bash
gh repo create guilhermegor/ai-clients-state --private   # once, ever
./ai_clients/claude/main.sh hooks settings state_sync     # on each machine
```

Sessions then pull on start and commit + push on exit, automatically. Outside a
session (or from a keyboard shortcut) run `ai-state-sync pull` / `ai-state-sync push`.
Conflicts are reported, never auto-resolved. Details: `ai_clients/CLAUDE.md`.
The first download in `state_sync` may take a while: it waits up to 300 s (hooks use 20 s;
`AI_STATE_TIMEOUT` overrides both). A failed download is reported and retried on the next
run, never read as an empty remote.

Codex's memory (`~/.codex/memories_1.sqlite`, `goals_1.sqlite`) rides the same repo on
its own `codex` branch, as **text dumps** (`state-dump/*.sql`) taken from a sqlite
online-backup snapshot, never as binary files. The `state_sync` step restores them only
into an absent or empty DB and refuses otherwise. This is a backup plus a one-time seed,
not a merge: use Codex's memory on one machine at a time (see `ai_clients/CLAUDE.md`). `auth.json` and everything else in
`~/.codex` is never synced; `~/.qwen`, `~/.copilot` and `~/.kimi-code` hold no authored
state beyond the `AGENTS.md` that `make ai_clients` deploys.

### Review-Ladder Key (per machine, never copied)

The reviewer ladder posts as the GitHub App `guilhermegor-review-ladder` and reads
`~/.config/ladder/app.json` and `~/.config/ladder/app.pem` (mode 600). The
`ladder_identity` step of `make ai_clients` creates the directory (700), writes
`app.json` (no secret) and moves a `~/Downloads/guilhermegor-review-ladder.*.pem`
into place. With no key it prints the steps and **fails**: open
github.com/settings/apps/guilhermegor-review-ladder, click "Generate a private key",
re-run. The key is regenerated on each new machine, never copied from the old one
and never stored in this repo or in ai-clients-state.

<!-- slug: project-structure -->
## Project Structure
```text
dotfiles-linux-dev/
│
├── 📋 Makefile                   # Automation recipes for all scripts
│
├── 📁 distro_config/             # Distribution configuration
│   ├── 📦 install_programs.sh    # Program installation script
│   ├── 🧰 install_coding.sh      # Coding environment (languages, editors, AI CLIs)
│   ├── 🔑 setup_env.sh           # .env bootstrap and ~/.claude/.env derivation
│   ├── 📥 irpf_download.sh       # Tax software downloader
│   ├── ⌨️ set_custom_shortcuts.sh # Custom shortcuts configuration
│   └── 🖥️ ubuntu_workspace.sh    # Ubuntu workspace setup
│
├── 📁 code_editors/              # Code editors setup
│   ├── 🧩 vscode.sh               # VS Code setup
│   ├── ♻️ vscode_restore.sh       # VS Code restore
│   ├── 🐚 bash_profile_snippet.sh # Ensure ~/.bash_profile loads ~/.bashrc
│   ├── 🌿 setup_git_aliases.sh    # Global git aliases (git log-history)
│   └── ⭐ setup_starship_bash.sh  # Starship prompt + Bash integration
│
├── 📁 drivers/                   # Hardware driver configurations
│   ├── 🔋 battery_threshold.sh   # Laptop battery charge cap
│   ├── 📡 bluetooth_adapter.sh   # Bluetooth setup
│   ├── ⌨️ setup_keyboard.sh      # Keyboard configuration
│   ├── 🖱️ mouse.sh               # Mouse settings
│   ├── 📶 tplink_wifi_adapter.sh # WiFi adapter setup
│   └── 🔐 yubikey.sh             # YubiKey software
│
├── 📁 ai_clients/                # AI-client configuration (make ai_clients)
│   ├── 🤖 claude/                # Claude Code: settings, hooks, skills, commands, agents
│   ├── 🧠 codex/                 # Codex config
│   ├── 📄 shared/                # Agent-agnostic AGENTS.md for every client
│   └── 📖 CLAUDE.md              # How the AI-client layer works
│
├── 📁 espanso/                   # Espanso packages
│   ├── 📦 datetime/              # Date/time shortcuts
│   ├── 📦 git_reset/             # Git reset shortcut
│   ├── 📦 hostname_catcher/      # Hostname shortcuts
│   ├── 📦 ipv4_catcher/          # IPv4 shortcuts
│   ├── 📦 shortcuts/             # List shortcuts
│   └── 📦 ssh_generate/          # SSH key generator
│
├── 📁 os/                        # OS management tools
│   ├── 💿 isos_os_manager.sh     # ISO file management
│   ├── 🖥️ vm_creator.sh          # VM creation utility
│   └── 🚀 vm_launcher.sh         # VM management
│
├── 📁 storage/                   # Storage management & analytics
│   ├── 🔍 check_legitimity.sh    # Drive legitimacy verification
│   ├── 💾 data_recovery.sh       # Data recovery tools
│   ├── 🗑️ format_hard.sh         # Complete formatting
│   ├── 🧹 format_neat.sh         # Quick formatting
│   ├── 💿 mount_disks.sh         # Auto-mount partitions
│   ├── 🔒 vault.sh               # Secure vault management
│   └── 📊 storage_hiato.sh       # Storage capacity analysis
│
├── 📁 lib/                       # Shared shell helpers
│   ├── 🧰 common.sh              # print_status, check_internet, ...
│   └── ⛓️ run_chain.sh           # The make run target chain
│
├── 📁 bin/                       # Repo tools
│   ├── ✅ check_readme_structure.sh # README structure gate (vendored from BlueprintX)
│   ├── 🎙️ transcribe.sh          # Local voice-note transcription (ffmpeg + faster-whisper)
│   ├── 🔀 rename_checkout.sh     # Rename this checkout and fix references to its path
│   └── 📚 lib/md_structure.sh    # Markdown heading parser the gate sources
│
├── 📁 docs/                      # MkDocs site sources
├── 📁 tests/                     # bats unit suite
│
├── 📁 assets/                    # Committed images
│   └── 🐧 logo.png               # README logo
│
└── 📖 README.md                  # Project documentation
```

<!-- slug: development -->
## Development

Run the bats unit suite locally (CI runs the same suite plus shellcheck, actionlint,
yamllint, and gitlint):

```bash
make install_coding   # installs gitlint, bats (among other dev tools)
make test             # bats unit tests under tests/
```

Enable the local git hooks once so violations are caught *before* you push (the same
checks run in CI):

```bash
make git_hooks        # points core.hooksPath at .githooks
```

- `commit-msg` runs gitlint, so it catches title/body length violations.
- `pre-commit` runs the `.specs/` structure gate and the README structure gate.

The README must keep the BlueprintX `toolkit` layout (archetype marker, slug-marked
sections, no emoji in headings, footer). Check it with:

```bash
bash bin/check_readme_structure.sh README.md
```

`bin/check_readme_structure.sh` and `bin/lib/md_structure.sh` are vendored from
[BlueprintX](https://github.com/guilhermegor/BlueprintX) (`templates/common/bin/`).
Never edit them in place: fix the gate in BlueprintX and re-sync.
### Documentation Site

The docs are a MkDocs Material site versioned with mike (`dev`, alias `latest`),
single-sourced from this README and the area `CLAUDE.md` files. The site lives at
https://guilhermegor.github.io/dotfiles-linux-dev/.

```bash
make docs_serve    # live preview on :8000
make docs_build    # strict build, same as CI
make enable_pages  # once, AFTER the first deploy created gh-pages (no-op before)
```

First-deploy order: merge to `master` → the `docs` workflow creates `gh-pages` →
run `make enable_pages` to serve Pages from that branch.

<!-- slug: commands -->
## Commands

Run `make help` to see all available commands, or check these common recipes:

### Quick Start
- `make run` - **Complete initial setup (RECOMMENDED)** - Sets permissions and configures all system essentials

### System Setup
- `make install_programs` - Install essential programs
- `make setup_env` - Create `.env` from `.env.example` and derive `~/.claude/.env`
- `make install_coding` - Install the coding environment (languages, editors, databases, AI CLIs)
- `make rclone_mount` - Enable and start the rclone mount unit written by `install_programs`
- `make totp_enroll` - Enroll the current user in TOTP 2FA (refuses if already enrolled)
- `make ubuntu_workspace` - Configure Ubuntu workspace
- `make set_shortcuts` - Set custom keyboard shortcuts
- `make irpf_download` - Download Brazilian tax software
- `make vscode_setup` - Configure VS Code (also pins the editor/terminal divider at 113 px when VS Code is closed; override with `PANEL_DIVIDER_PX`)
- `make vscode_restore` - Restore VS Code configuration
- `make install_espanso_packages` - Install Espanso packages

### Shell and Prompt
- `make bash_profile` - Make login shells load `~/.bashrc`
- `make git_aliases` - Set the global `git log-history` alias (idempotent; written to `~/.gitconfig`, not `~/.bashrc`)
- `make starship_setup` - Install Starship with plain-text symbols and Bash integration
- `make starship_menu` - Interactive Starship / Bash setup menu
- `make starship_undo_previous` - Roll back the Starship/Bash setup to the previous backup
- `make starship_undo_original` - Roll back the Starship/Bash setup to the original config

### AI Clients
- `make ai_clients` - Configure every AI client (interactive menu; see [AI Clients](#ai-clients))
- `make patch_claudestatus` - Re-apply the claudestatus billing-table patch after an npm update
- `make lessons_mirror` - Regenerate this repo's `.specs/_lessons/` mirrors from the global stores

### Hardware Drivers
- `make setup_all_drivers` - Setup every driver safe on any PC (excludes `setup_wifi`)
- `make setup_battery` - Cap laptop battery charging at `.env`'s thresholds, default 75/80 (no-op on desktops)
- `make battery_full_charge` - Lift the cap and charge to 100% until `setup_battery` runs again
- `make setup_lid` - Pin lid close behavior: lock when alone (never suspend), keep running when docked (no-op on desktops)
- `make setup_bluetooth` - Setup Bluetooth adapter
- `make setup_keyboard` - Configure keyboard
- `make setup_mouse` - Configure mouse
- `make setup_wifi` - Setup TP-Link WiFi adapter
- `make setup_displaylink` - Install the DisplayLink driver for USB docks (not part of `setup_all_drivers`)
- `make setup_yubikey` - Install YubiKey software (ykman, pcscd, Authenticator, GPG/SSH, PAM)

### Storage Management
- `make storage_setup` - Complete storage setup
- `make check_drive_legitimacy` - Check drive authenticity
- `make data_recovery` - Run data recovery tools
- `make format_hard` - Complete drive formatting
- `make format_neat` - Quick formatting
- `make vault_setup` - Setup secure vault
- `make mount_disks` - Auto-mount external drives under `/mnt/auto/`
- `make storage_analysis` - Storage monitoring

### OS Management
- `make vm_setup` - Complete VM setup
- `make manage_isos` - Manage ISO files
- `make create_vm` - Create virtual machine
- `make launch_vm` - Launch virtual machine

### Batch Operations
- `make full_setup` - Complete system setup (programs + coding + VS Code + drivers)
- `make hardware_setup` - Setup all hardware drivers
- `make storage_setup` - Complete storage configuration
- `make vm_setup` - Setup virtual machine environment
- `make editors_setup` - Setup code editors and AI clients

### Utilities
- `make permissions` - Make all scripts executable
- `make check_status` - Check system and scripts status
- `make list_scripts` - List all available bash scripts
- `make clean` - Clean temporary files
- `make test` - Run the bats unit test suite
- `make git_hooks` - Enable the local git hooks (gitlint, structure gates)
- `make docs_serve` / `make docs_build` - Serve the docs site locally / strict build as in CI
- `make enable_pages` - Serve GitHub Pages from `gh-pages` (once, after the first deploy)
- `make banner` - Print the DOTFILES-DEV ASCII banner
- `make help` - Show all available commands

<!-- slug: contributing -->
## Contributing

Contributions are welcome. `master` is protected: branch, commit with
[Conventional Commits](https://www.conventionalcommits.org/), and open a pull
request. Enable the local hooks first (see [Development](#development)) so gitlint
and the structure gates catch problems before CI does.

<!-- slug: license -->
## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

<!-- slug: authors -->
## Authors

- Guilherme Rodrigues — [GitHub](https://github.com/guilhermegor) | [LinkedIn](https://www.linkedin.com/in/guilhermegor/)

<!-- slug: useful-links -->
## Useful Links

- [GitHub Repository](https://github.com/guilhermegor/dotfiles-linux-dev)
- [Issue Tracker](https://github.com/guilhermegor/dotfiles-linux-dev/issues)
- [Documentation](https://guilhermegor.github.io/dotfiles-linux-dev/)

---

<sub>Inspired by various Linux distribution setup scripts and automation tools; thanks to the Linux community for best practices and configuration examples. Logo: Tux by Larry Ewing (created with The GIMP), via Wikimedia Commons.</sub>

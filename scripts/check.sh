#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"

PARALLEL=0
QUICK=0
REQUIRE_TOOLS=0

while (($#)); do
    case $1 in
        --parallel)
            PARALLEL=1
            shift
            ;;
        --quick)
            QUICK=1
            shift
            ;;
        --require-tools)
            REQUIRE_TOOLS=1
            shift
            ;;
        -h|--help)
            printf 'Usage: scripts/check.sh [--parallel] [--quick] [--require-tools]\n'
            exit 0
            ;;
        *) die "Unknown option: $1" ;;
    esac
done

cd -- "$REPO_ROOT"
failures=0
skips=0

pass() {
    success "$1"
}

skip() {
    warn "SKIP: $1"
    skips=$((skips + 1))
    [[ $REQUIRE_TOOLS -eq 0 ]] || failures=$((failures + 1))
}

run_check() {
    local label=$1
    shift
    if "$@"; then
        pass "$label"
    else
        warn "FAIL: $label"
        failures=$((failures + 1))
    fi
}

dotfiles_checks() {
    run_check 'Transactional dotfiles maintenance behavior' \
        "$REPO_ROOT/tests/test-maintenance-dotfiles.sh"
}

pipeline_checks() {
    run_check 'Wallpaper selection pipeline' python3 "$REPO_ROOT/tests/test-wallpaper-pipeline.py"
}

# Pair the longest maintenance test with the non-graphical wallpaper suite.
# Sequential runs keep both tests in their original groups.
dotfiles_and_pipeline_checks() {
    dotfiles_checks
    pipeline_checks
}

maintenance_checks() {
    run_check 'Atomic maintenance transaction behavior' \
        "$REPO_ROOT/tests/test-maintenance-transaction.sh"
    run_check 'Universal maintenance recovery behavior' \
        "$REPO_ROOT/tests/test-maintenance-recovery.sh"
    run_check 'Snapshot recovery provider behavior' \
        "$REPO_ROOT/tests/test-maintenance-snapshot.sh"
    run_check 'Incoming Git candidate behavior' \
        "$REPO_ROOT/tests/test-maintenance-git.sh"
    run_check 'Postflight health evidence behavior' \
        "$REPO_ROOT/tests/test-maintenance-postflight.sh"
    run_check 'Maintenance preflight behavior' \
        "$REPO_ROOT/tests/test-maintenance-preflight.sh"
    if (( ! PARALLEL )); then
        dotfiles_checks
    fi
    run_check 'Transactional system maintenance behavior' \
        "$REPO_ROOT/tests/test-maintenance-system.sh"
    run_check 'Maintenance status and recovery CLI behavior' \
        "$REPO_ROOT/tests/test-maintenance-cli.sh"
}

wallpaper_checks() {
    if (( ! PARALLEL )); then
        pipeline_checks
    fi
    if ! python3 -c '
import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, GObject, Gtk
' >/dev/null 2>&1; then
        skip 'Visual wallpaper picker requires PyGObject, GTK 4, and GdkPixbuf'
    elif ! command -v xvfb-run >/dev/null 2>&1 || ! command -v Xvfb >/dev/null 2>&1 || \
        ! command -v xauth >/dev/null 2>&1; then
        skip 'Visual wallpaper picker requires xvfb-run, Xvfb, and xauth'
    else
        run_check 'Visual wallpaper picker' python3 "$REPO_ROOT/tests/test-visual-wallpaper-picker.py"
    fi
    run_check 'Wallpaper setting reader behavior' "$REPO_ROOT/tests/test-wallpaper-settings.sh"
}

# Each background shell has its own counters. Keep its diagnostics together
# and only accept a completed result after a successful wait.
run_worker() {
    local failures=0 skips=0
    "$1"
    printf '%d %d\n' "$failures" "$skips" > "$worker_dir/$1.counts"
}

if (( PARALLEL )); then
    worker_dir=$(mktemp -d "${TMPDIR:-/tmp}/myhypr-check.XXXXXXXX")
    trap 'rm -rf -- "$worker_dir"' EXIT
    declare -A workers
    for group in maintenance_checks wallpaper_checks dotfiles_and_pipeline_checks; do
        run_worker "$group" > "$worker_dir/$group.log" 2>&1 &
        workers[$group]=$!
    done
fi

mapfile -d '' bash_files < <(
    rg -l -0 --hidden --glob '!.git/**' '^#!.*/(env[[:space:]]+)?bash$' \
        dotfiles scripts tests .githooks bootstrap.sh stow.sh
)
bash_files+=(dotfiles/.bashrc dotfiles/.profile)
while IFS= read -r -d '' file; do
    bash_files+=("$file")
done < <(find dotfiles/.config/bashrc -maxdepth 1 -type f -print0)
run_check 'Bash syntax' "$SCRIPT_DIR/check-syntax-files.sh" bash "${bash_files[@]}"

if command -v zsh >/dev/null 2>&1; then
    mapfile -d '' zsh_files < <(find dotfiles/.config/zshrc -maxdepth 1 -type f -print0)
    zsh_files+=(dotfiles/.zshrc dotfiles/.zshenv)
    run_check 'Zsh syntax' "$SCRIPT_DIR/check-syntax-files.sh" zsh "${zsh_files[@]}"
else
    skip 'zsh is unavailable'
fi

if command -v fish >/dev/null 2>&1; then
    mapfile -d '' fish_files < <(find dotfiles/.config/fish -type f -name '*.fish' -print0)
    run_check 'Fish syntax' "$SCRIPT_DIR/check-syntax-files.sh" fish "${fish_files[@]}"
else
    skip 'fish is unavailable'
fi

if command -v luac >/dev/null 2>&1; then
    lua_failed=0
    while IFS= read -r -d '' file; do
        luac -p "$file" || lua_failed=1
    done < <(find dotfiles -type f -name '*.lua' ! -path '*/matugen/templates/*' -print0)
    if [[ $lua_failed -eq 0 ]]; then
        pass 'Lua syntax'
    else
        warn 'FAIL: Lua syntax'
        failures=$((failures + 1))
    fi
else
    skip 'luac is unavailable'
fi

if command -v python >/dev/null 2>&1; then
    mapfile -d '' json_files < <(find dotfiles defaults -type f \( -name '*.json' -o -name '*.jsonc' \) -print0)
    run_check 'JSON/JSONC syntax' python "$SCRIPT_DIR/validate-jsonc.py" "${json_files[@]}"

    mapfile -d '' python_files < <(find scripts tests dotfiles -type f -name '*.py' -print0)
    python_files+=(dotfiles/.config/myhypr/bin/settingsctl)
    run_check 'Python syntax' python -c '
import pathlib
import sys
for name in sys.argv[1:]:
    compile(pathlib.Path(name).read_bytes(), name, "exec")
' "${python_files[@]}"

    mapfile -d '' toml_files < <(find dotfiles defaults -type f -name '*.toml' -print0)
    run_check 'TOML syntax' python -c '
import pathlib, sys, tomllib
for name in sys.argv[1:]:
    with pathlib.Path(name).open("rb") as stream:
        tomllib.load(stream)
' "${toml_files[@]}"
else
    skip 'python is unavailable'
fi

if qml_linter=$(resolve_qt6_qmllint /usr/lib/qt6/bin/qmllint qmllint6 qmllint-qt6 qmllint); then
    mapfile -d '' qml_files < <(find dotfiles/.config/quickshell -type f -name '*.qml' -print0)
    # CI does not install the Quickshell modules needed for type analysis.
    run_check 'Quickshell component syntax (Qt 6)' "$qml_linter" \
        --ignore-settings --only-explicit-categories --syntax error \
        --syntax.duplicate-ids error "${qml_files[@]}"
else
    skip 'Qt 6 qmllint is unavailable'
fi

if command -v shellcheck >/dev/null 2>&1; then
    run_check 'ShellCheck style (all Bash configuration)' \
        shellcheck -x -S style "${bash_files[@]}"
else
    skip 'shellcheck is unavailable'
fi

run_check 'Git whitespace checks' git diff --check
run_check 'Simple package updates' "$REPO_ROOT/tests/test-simple-updates.sh"
run_check 'Flatpak compatibility repair' "$REPO_ROOT/tests/test-flatpak-repair.sh"
run_check 'Idle controls and logout geometry' "$REPO_ROOT/tests/test-idle-and-logout.sh"
run_check 'Locking, clipboard retention, and history privacy' python3 "$REPO_ROOT/tests/test-security-fixes.py"
run_check 'Desktop security boundaries' python3 "$REPO_ROOT/tests/test-security-boundaries.py"
run_check 'Private OCR, screenshots, and archives' python3 "$REPO_ROOT/tests/test-artifact-permissions.py"
run_check 'Hyprshade filter compatibility' "$REPO_ROOT/tests/test-hyprshade.sh"
run_check 'Asset provenance manifest' "$REPO_ROOT/tests/test-assets.sh"
run_check 'Staged snapshot and history audit behavior' \
    "$REPO_ROOT/tests/test-audit.sh"
run_check 'Validation tool and runtime isolation' \
    "$REPO_ROOT/tests/test-validation-environment.sh"
run_check 'Private baseline evidence behavior' \
    "$REPO_ROOT/tests/test-baseline-evidence.sh"
if (( ! PARALLEL )); then
    maintenance_checks
fi
run_check 'Stateful all-float runtime action' lua "$REPO_ROOT/tests/test-runtime-actions.lua"
run_check 'Zsh module loader behavior' "$REPO_ROOT/tests/test-zsh-loader.sh"
if command -v fish >/dev/null 2>&1; then
    run_check 'Shell aliases and editor defaults' "$REPO_ROOT/tests/test-shell-easy-wins.sh"
fi
run_check 'Dynamic monitor behavior' "$REPO_ROOT/tests/test-toggle-refresh.sh"
run_check 'Cursor zoom behavior' "$REPO_ROOT/tests/test-cursor-zoom.sh"
run_check 'Animation toggle behavior' "$REPO_ROOT/tests/test-toggle-animations.sh"
run_check 'Gamemode runtime configuration' "$REPO_ROOT/tests/test-gamemode.sh"
run_check 'Window focus behavior' "$REPO_ROOT/tests/test-window-focus.sh"
run_check 'Workspace movement behavior' "$REPO_ROOT/tests/test-workspace-move.sh"
run_check 'Sidepad typed geometry behavior' "$REPO_ROOT/tests/test-sidepad-runtime.sh"
run_check 'Hyprland typed runtime API guard' "$REPO_ROOT/tests/test-hyprland-runtime-api.sh"
run_check 'Graceful power and logout behavior' "$REPO_ROOT/tests/test-power-actions.sh"
run_check 'Keybinding inventory and command resolution' lua "$REPO_ROOT/tests/test-keybindings.lua"
if command -v nvim >/dev/null 2>&1; then
    run_check 'LazyVim bootstrap and update policy' nvim --headless -u NONE -i NONE \
        -l "$REPO_ROOT/tests/test-nvim-lazyvim.lua" "$REPO_ROOT"
    run_check 'LuaLS trusted startup policy' nvim --headless -u NONE -i NONE \
        -l "$REPO_ROOT/tests/test-nvim-luals.lua" "$REPO_ROOT"
    run_check 'Private Neovim editing and state' nvim --headless -u NONE -i NONE \
        -l "$REPO_ROOT/tests/test-nvim-privacy.lua" "$REPO_ROOT"
else
    skip 'nvim is unavailable for LazyVim and LuaLS verification'
fi
run_check 'Lua-native keybinding profile selector' "$REPO_ROOT/tests/test-keybinding-selector.sh"
run_check 'Legacy local keybinding migration' "$REPO_ROOT/tests/test-migrate-local.sh"
run_check 'Namespace migration behavior' "$REPO_ROOT/tests/test-migrate-namespace.sh"
run_check 'Package bootstrap behavior' "$REPO_ROOT/tests/test-install-packages.sh"
run_check 'Fresh installation previews' "$REPO_ROOT/tests/test-bootstrap-preview.sh"
run_check 'Arch maintenance helper safety' "$REPO_ROOT/tests/test-arch-helpers.sh"
run_check 'Stow and bootstrap behavior' "$REPO_ROOT/tests/test-link-dotfiles.sh"
run_check 'Doctor diagnostics and command profiles' "$REPO_ROOT/tests/test-doctor.sh"
run_check 'Fork signing setup' python3 "$REPO_ROOT/tests/test-fork-setup.py"
run_check 'System integration behavior' "$REPO_ROOT/tests/test-configure-system.sh"
run_check 'Graphical session service isolation' "$REPO_ROOT/tests/test-session-services.sh"
run_check 'Managed desktop autostart behavior' "$REPO_ROOT/tests/test-autostart.sh"
run_check 'Dock replacement behavior' "$REPO_ROOT/tests/test-dock-launch.sh"
run_check 'Application launcher behavior' "$REPO_ROOT/tests/test-launcher.sh"
run_check 'Interactive finder behavior' "$REPO_ROOT/tests/test-finder.sh"
run_check 'Clipboard launcher behavior' "$REPO_ROOT/tests/test-cliphist-launcher.sh"
run_check 'OCR clipboard behavior' "$REPO_ROOT/tests/test-text-extractor.sh"
run_check 'Wallpaper automation lifecycle' \
    "$REPO_ROOT/tests/test-wallpaper-automation.sh"
run_check 'Quickshell application lifecycle' \
    "$REPO_ROOT/tests/test-quickshell-launchers.sh"
run_check 'Keybinding viewer behavior' "$REPO_ROOT/tests/test-keybinding-viewer.sh"
run_check 'Welcome startup setting behavior' "$REPO_ROOT/tests/test-welcome-setting.sh"
run_check 'Local settings editor behavior' python "$REPO_ROOT/tests/test-settingsctl.py"
run_check 'Standalone dependency guards' "$REPO_ROOT/tests/test-standalone.sh"
run_check 'Desktop control behavior' "$REPO_ROOT/tests/test-desktopctl.sh"
run_check 'Screenshot optional-mode behavior' "$REPO_ROOT/tests/test-screenshot.sh"
run_check 'Desktop theme application' "$REPO_ROOT/tests/test-desktop-themes.sh"
run_check 'Desktop application launchers' \
    "$REPO_ROOT/tests/test-application-launchers.sh"
run_check 'GTK theme listener resilience' "$REPO_ROOT/tests/test-theme-listener.sh"
run_check 'Waybar theme behavior' "$REPO_ROOT/tests/test-waybar-themes.sh"
run_check 'Waybar desktop actions' "$REPO_ROOT/tests/test-waybar-actions.sh"
run_check 'Walker service behavior' "$REPO_ROOT/tests/test-walker-launch.sh"
run_check 'Wallpaper effect behavior' "$REPO_ROOT/tests/test-wallpaper-effect.sh"
if (( ! PARALLEL )); then
    wallpaper_checks
fi

if [[ $QUICK -eq 0 ]]; then
    if command -v Hyprland >/dev/null 2>&1; then
        if ! "$SCRIPT_DIR/check-hyprland.sh"; then
            failures=$((failures + 1))
        fi
    else
        skip 'Hyprland is unavailable'
    fi
fi

if (( PARALLEL )); then
    for group in "${!workers[@]}"; do
        if wait "${workers[$group]}" && read -r failed skipped < "$worker_dir/$group.counts"; then
            failures=$((failures + failed))
            skips=$((skips + skipped))
        else
            warn "FAIL: $group did not complete"
            failures=$((failures + 1))
        fi
        cat -- "$worker_dir/$group.log"
    done
fi

if [[ $failures -gt 0 ]]; then
    die "$failures validation group(s) failed; $skips skipped."
fi
success "All validation groups passed ($skips skipped)."

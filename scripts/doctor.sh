#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=scripts/lib/maintenance-transaction.sh
source "$SCRIPT_DIR/lib/maintenance-transaction.sh"
# shellcheck source=scripts/lib/maintenance-status.sh
source "$SCRIPT_DIR/lib/maintenance-status.sh"

PROFILE=desktop
RUN_VALIDATION=1

while (($#)); do
    case $1 in
        --profile)
            (($# >= 2)) || die '--profile requires a value'
            PROFILE=$2
            shift 2
            ;;
        --quick)
            RUN_VALIDATION=0
            shift
            ;;
        -h|--help)
            printf 'Usage: scripts/doctor.sh [--profile core|desktop|full] [--quick]\n'
            exit 0
            ;;
        *) die "Unknown option: $1" ;;
    esac
done

case $PROFILE in
    core|desktop|full) ;;
    *) die "Unknown profile '$PROFILE'" ;;
esac

errors=0
warnings=0
checks=0

ok() {
    checks=$((checks + 1))
    printf '%sOK%s    %s\n' "$_C_GREEN" "$_C_RESET" "$1"
}

problem() {
    checks=$((checks + 1))
    errors=$((errors + 1))
    printf '%sFAIL%s  %s\n' "$_C_RED" "$_C_RESET" "$1" >&2
}

notice() {
    warnings=$((warnings + 1))
    printf '%sWARN%s  %s\n' "$_C_YELLOW" "$_C_RESET" "$1" >&2
}

check_maintenance_state() {
    local latest status_json state id result known_good

    if ! maintenance_paths_init; then
        problem 'Maintenance transaction evidence is corrupt or unsafe (state root)'
        return
    fi
    if ! maintenance_status_store_valid; then
        problem 'Maintenance transaction evidence is corrupt or unsafe (transaction store)'
        return
    fi
    if latest=$(maintenance_tx_latest); then
        :
    else
        if [[ -e $MAINTENANCE_STATE_ROOT/known-good.json || \
            -L $MAINTENANCE_STATE_ROOT/known-good.json ]]; then
            problem 'Maintenance transaction evidence is corrupt or unsafe (orphan known-good)'
        else
            ok 'No maintenance transaction history exists yet'
        fi
        return
    fi
    if status_json=$(maintenance_status_transaction_json "$latest"); then
        :
    else
        problem 'Maintenance transaction evidence is corrupt or unsafe (latest summary)'
        return
    fi
    id=$(jq -er '.id' <<< "$status_json") || {
        problem 'Maintenance transaction evidence is corrupt or unsafe (transaction ID)'
        return
    }
    state=$(jq -er '.state' <<< "$status_json") || {
        problem 'Maintenance transaction evidence is corrupt or unsafe (transaction state)'
        return
    }
    result=$(jq -er '.result' <<< "$status_json") || {
        problem 'Maintenance transaction evidence is corrupt or unsafe (transaction result)'
        return
    }
    if ! jq -e '(.known_good | type) == "boolean"' \
        <<< "$status_json" >/dev/null 2>&1; then
        problem 'Maintenance transaction evidence is corrupt or unsafe (known-good state)'
        return
    fi
    known_good=$(jq -r '.known_good' <<< "$status_json") || return 1
    if [[ $state == committed && $known_good == true ]]; then
        ok "Latest maintenance transaction $id is committed known-good"
    elif [[ $result == planned ]]; then
        ok "Latest maintenance transaction $id is a completed read-only plan"
    elif [[ $state == recovered ]]; then
        ok "Latest maintenance transaction $id is recovered"
    elif [[ $state == committed ]]; then
        problem "Latest maintenance transaction $id is committed without known-good evidence"
    else
        notice "Latest maintenance transaction $id is $state"
    fi
}

check_commands() {
    local group=$1
    shift
    local missing=()
    local spec alternative found
    local -a alternatives

    for spec in "$@"; do
        found=0
        IFS='|' read -r -a alternatives <<< "$spec"
        for alternative in "${alternatives[@]}"; do
            if command -v "$alternative" >/dev/null 2>&1; then
                found=1
                break
            fi
        done
        [[ $found -eq 1 ]] || missing+=("$spec")
    done

    if ((${#missing[@]})); then
        problem "$group commands missing: ${missing[*]}"
    else
        ok "$group commands are available"
    fi
}

core_commands=(
    git ssh-keygen stow rsync jq bash zsh fish nvim kitty rg fd fzf eza bat fastfetch btop
    tree-sitter oh-my-posh lua luac shellcheck shfmt gitleaks python
)
desktop_commands=(
    Hyprland hyprctl hypridle hyprlock hyprpicker hyprshutdown waybar 'qs|quickshell' rofi
    walker swaync-client nwg-dock-hyprland awww matugen grim slurp grimblast
    hyprshot satty wl-copy tesseract brightnessctl playerctl nm-applet
    blueman-manager pavucontrol wpctl pactl notify-send nautilus yazi
    gnome-calculator gnome-text-editor gnome-software qalculate-gtk rofimoji pinta evolution
    hyprshade gtk-launch elephant gum checkupdates
)
full_commands=(firefox thunderbird vlc loupe tty-clock)

check_commands Core "${core_commands[@]}"
if [[ $PROFILE == desktop || $PROFILE == full ]]; then
    check_commands Desktop "${desktop_commands[@]}"
    if command -v pacman >/dev/null 2>&1; then
        elephant_dependencies=(
            elephant elephant-desktopapplications elephant-calc elephant-runner
            elephant-menus elephant-websearch elephant-providerlist elephant-files
            elephant-symbols elephant-todo elephant-clipboard
        )
        mapfile -t missing_elephant < <(
            pacman -T -- "${elephant_dependencies[@]}" 2>/dev/null || true
        )
        if ((${#missing_elephant[@]})); then
            problem "Walker providers missing: ${missing_elephant[*]}"
        else
            ok 'Walker and all configured Elephant providers are installed'
        fi
        if pacman -Qq elephant-all >/dev/null 2>&1; then
            ok 'Elephant core and providers use one ABI-compatible build'
        else
            problem 'Elephant split packages can be ABI-incompatible; install elephant-all'
        fi
        if providers=$(elephant listproviders 2>/dev/null) && \
            [[ $providers == *desktopapplications* ]]; then
            ok 'Elephant providers load successfully'
        else
            problem 'Elephant providers do not load; rebuild the atomic package set'
        fi
    fi
fi
if [[ $PROFILE == full ]]; then
    check_commands Full "${full_commands[@]}"
fi

managed=0
unmanaged=0
unmanaged_details=()
detail_limit=10
while IFS= read -r -d '' tracked_path; do
    relative=${tracked_path#dotfiles/}
    [[ $relative == .stow-local-ignore ]] && continue
    source_path="$REPO_ROOT/$tracked_path"
    target_path="$HOME/$relative"
    if [[ -e $target_path || -L $target_path ]]; then
        if [[ $target_path -ef $source_path ]]; then
            managed=$((managed + 1))
            continue
        fi
        reason=mismatched
    else
        reason=missing
    fi
    unmanaged=$((unmanaged + 1))
    # Count even accidentally tracked overrides, but keep their names private.
    case $relative in
        .bashrc_custom|.zshrc_custom|.config/fish/config.local.fish|\
        .config/bashrc/custom/*|.config/zshrc/custom/*|.config/hypr/local.lua|\
        .config/hypr/monitors.conf|.config/hypr/monitors.lua|\
        .config/hypr/workspaces.conf|.config/hypr/workspaces.lua) continue ;;
    esac
    if (( ${#unmanaged_details[@]} < detail_limit )); then
        LC_ALL=C printf -v detail '  %s: %q' "$reason" "$tracked_path"
        unmanaged_details+=("$detail")
    fi
done < <(git -C "$REPO_ROOT" ls-files -z -- dotfiles)

if [[ $unmanaged -eq 0 ]]; then
    ok "$managed tracked dotfiles resolve to this checkout"
else
    problem "$unmanaged tracked dotfiles are not linked (managed: $managed)"
    for detail in "${unmanaged_details[@]}"; do
        printf '%s\n' "$detail" >&2
    done
    omitted=$((unmanaged - ${#unmanaged_details[@]}))
    if (( omitted )); then
        printf '  ... %d more omitted\n' "$omitted" >&2
    fi
fi

folded=()
for directory in hypr waybar fish nvim kitty; do
    [[ -L $HOME/.config/$directory ]] && folded+=("$directory")
done
if ((${#folded[@]})); then
    problem "Folded config-directory links remain (${folded[*]}); run scripts/link-dotfiles.sh"
else
    ok 'Stow uses individual links; runtime state is isolated from Git'
fi

runtime_links=()
[[ -L $HOME/.config/hypr/local.lua ]] && runtime_links+=('local Hyprland override')
runtime_paths=(
    .config/fish/fish_variables
    .config/waypaper/config.ini
    .config/gtk-3.0/colors.css
    .config/gtk-4.0/colors.css
    .config/hypr/colors.conf
    .config/hypr/colors.lua
    .config/kitty/colors-matugen.conf
    .config/myhypr/colors/onsurface
    .config/myhypr/colors/primary
    .config/myhypr/colors/secondary
    .config/nwg-dock-hyprland/colors.css
    .config/rofi/colors.rasi
    .config/swaync/colors.css
    .config/walker/colors.css
    .config/waybar/colors.css
    .config/wlogout/colors.css
)
for relative in "${runtime_paths[@]}"; do
    [[ -L $HOME/$relative ]] && runtime_links+=("$relative")
done
while IFS= read -r -d '' default_path; do
    relative=${default_path#"$REPO_ROOT/defaults/"}
    [[ -L $HOME/$relative ]] && runtime_links+=("$relative")
done < <(find "$REPO_ROOT/defaults" -type f -print0)
if ((${#runtime_links[@]})); then
    problem "Runtime files are symlinked into Git: ${runtime_links[*]}"
else
    ok 'Runtime and machine-local files are not symlinked into Git'
fi

missing_runtime=()
while IFS= read -r -d '' default_path; do
    relative=${default_path#"$REPO_ROOT/defaults/"}
    [[ $relative != .config/waypaper/config.ini ]] || continue
    [[ -e $HOME/$relative ]] || missing_runtime+=("$relative")
done < <(find "$REPO_ROOT/defaults" -type f -print0)
if ((${#missing_runtime[@]})); then
    problem "Runtime defaults are missing: ${missing_runtime[*]}"
else
    ok 'All required generated/runtime defaults are present'
fi

shadowed=()
for command_name in matugen oh-my-posh; do
    command_path=$(command -v "$command_name" 2>/dev/null || true)
    [[ $command_path == "$HOME/.local/bin/"* && -x /usr/bin/$command_name ]] && \
        shadowed+=("$command_name")
done
if ((${#shadowed[@]})); then
    problem "User-local binaries shadow packaged tools: ${shadowed[*]}"
else
    ok 'No known stale user-local binary shadows'
fi

hooks_path=$(git -C "$REPO_ROOT" config --get core.hooksPath || true)
if [[ $hooks_path == .githooks ]]; then
    ok 'Repository privacy/security pre-commit hook is enabled'
else
    problem 'Git hooks are not enabled (run: git config core.hooksPath .githooks)'
fi

if [[ -f $HOME/.config/hypr/hyprland.lua ]]; then
    ok 'Hyprland uses the current Lua configuration entrypoint'
else
    problem 'Hyprland Lua entrypoint is missing'
fi

if [[ -n ${HYPRLAND_INSTANCE_SIGNATURE:-} ]]; then
    if hyprctl dispatch 'hl.dsp.no_op()' >/dev/null 2>&1 && \
        hyprctl eval 'assert(type(hl.config) == "function" and type(hl.monitor) == "function" and type(hl.dsp.window.move) == "function")' >/dev/null 2>&1; then
        ok 'Hyprland typed Lua runtime API is available'
    else
        problem 'Hyprland typed Lua runtime API is unavailable'
    fi
fi

legacy_runtime_paths=(
    "$HOME/.config/ml4w"
    "$HOME/.config/ml4w-dotfiles-settings"
    "$HOME/.config/ml4w-dotfiles-installer"
    "$HOME/.local/share/ml4w-dotfiles-settings"
    "$HOME/.local/share/ml4w-dotfiles-installer"
    "$HOME/.local/bin/ml4w-dotfiles-settings"
    "$HOME/.local/bin/ml4w-dotfiles-installer"
)
active_legacy=()
for path in "${legacy_runtime_paths[@]}"; do
    [[ -e $path || -L $path ]] && active_legacy+=("${path#"$HOME/"}")
done
if ((${#active_legacy[@]})); then
    problem "Legacy ML4W runtime paths remain; run scripts/migrate-namespace.sh: ${active_legacy[*]}"
else
    ok 'No legacy ML4W runtime paths remain active'
fi

quicklinks="$HOME/.config/myhypr/settings/waybar-quicklinks.json"
if [[ -r $quicklinks ]] && rg -q '\.config/ml4w/' "$quicklinks"; then
    problem 'Legacy ML4W commands remain in Waybar quicklinks; run scripts/migrate-namespace.sh'
else
    ok 'Waybar quicklinks contain no legacy ML4W commands'
fi

if command -v flatpak >/dev/null 2>&1 && \
    flatpak remotes --columns=name 2>/dev/null | grep -Fx ml4w-repo >/dev/null; then
    problem "Obsolete Flatpak remote 'ml4w-repo' remains (run scripts/repair-flatpak.sh)"
else
    ok 'No obsolete ML4W Flatpak remote is configured'
fi

if command -v systemctl >/dev/null 2>&1; then
    for service in NetworkManager.service bluetooth.service; do
        systemctl is-enabled "$service" >/dev/null 2>&1 || \
            notice "$service is not enabled"
        systemctl is-active "$service" >/dev/null 2>&1 || \
            notice "$service is not active"
    done
    if [[ $PROFILE == desktop || $PROFILE == full ]]; then
        if [[ -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]]; then
            if systemctl --user is-active myhypr-session.target >/dev/null 2>&1; then
                ok 'MyHypr graphical-session target is active'
            else
                problem 'MyHypr graphical-session target is not active'
            fi
        fi
        for service in elephant.service walker.service; do
            service_unit="$HOME/.config/systemd/user/$service"
            if [[ -f $service_unit ]]; then
                ok "$service is installed for the MyHypr session"
            else
                problem "$service is not installed for the MyHypr session"
            fi
            if [[ -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]]; then
                if systemctl --user is-active "$service" >/dev/null 2>&1; then
                    ok "$service is active"
                else
                    problem "$service is not active in this graphical session"
                fi
            fi
        done
        waybar_unit="$HOME/.config/systemd/user/myhypr-waybar.service"
        waybar_disabled="$HOME/.config/myhypr/settings/waybar-disabled"
        if [[ -f $waybar_unit ]]; then
            ok 'myhypr-waybar.service is installed for the MyHypr session'
        else
            problem 'myhypr-waybar.service is not installed for the MyHypr session'
        fi
        if [[ -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]]; then
            if [[ -f $waybar_disabled ]]; then
                if systemctl --user is-active myhypr-waybar.service >/dev/null 2>&1; then
                    problem 'Waybar is active despite its disabled setting'
                else
                    ok 'Waybar is intentionally disabled'
                fi
            elif systemctl --user is-active myhypr-waybar.service >/dev/null 2>&1; then
                ok 'myhypr-waybar.service is active'
            else
                problem 'myhypr-waybar.service is not active in this graphical session'
            fi
        fi
    fi
fi

check_maintenance_state

if [[ -n $(git -C "$REPO_ROOT" status --porcelain) ]]; then
    notice 'Repository has uncommitted changes'
else
    ok 'Repository working tree is clean'
fi

if [[ $RUN_VALIDATION -eq 1 ]]; then
    if "$SCRIPT_DIR/check.sh"; then
        ok 'Configuration validation suite passes'
    else
        problem 'Configuration validation suite failed'
    fi
fi

printf '\nDoctor summary: %d checks, %d error(s), %d warning(s)\n' "$checks" "$errors" "$warnings"
[[ $errors -eq 0 ]]

#!/usr/bin/env bash
set -Eeuo pipefail

# Import only display/session identifiers needed by graphical user services.
# Never copy the complete shell environment into the long-lived user manager.
allowed_environment=(
    DISPLAY
    WAYLAND_DISPLAY
    HYPRLAND_INSTANCE_SIGNATURE
    XDG_CURRENT_DESKTOP
    XDG_SESSION_TYPE
)
available_environment=()

for name in "${allowed_environment[@]}"; do
    value=${!name-}
    [[ -n $value ]] && available_environment+=("$name")
done

import_environment() {
    if ((${#available_environment[@]})); then
        systemctl --user import-environment "${available_environment[@]}" || return 1
        if command -v dbus-update-activation-environment >/dev/null 2>&1; then
            dbus-update-activation-environment --systemd "${available_environment[@]}"
        fi
    fi
}

# Setup can request the target without replaying graphical login.
if [[ ${1:-} != --login ]]; then
    import_environment
    exec systemctl --user start myhypr-session.target
fi

config="${XDG_CONFIG_HOME:-$HOME/.config}"
runtime="${XDG_RUNTIME_DIR:-$HOME/.cache}"
mkdir -p -- "$runtime"
exec {login_lock}>>"$runtime/myhypr-panel-login.lock"
flock -n "$login_lock" || exit 0

# Import and restore can finish in either order. Both panels read generated
# colors at launch, and a failed restore must still leave the desktop usable.
import_environment &
import_pid=$!
status=0
"$config/hypr/scripts/wallpaper-restore.sh" --login || status=$?
"$config/nwg-dock-hyprland/launch.sh" {login_lock}>&- &

if wait "$import_pid" && systemctl --user start myhypr-session.target; then
    # Wants= allows the target to succeed even when the unit is absent.
    if systemctl --user cat myhypr-waybar.service >/dev/null 2>&1; then
        exit "$status"
    fi
else
    status=1
    # Another dependency can fail after the target has started Waybar.
    if systemctl --user is-active --quiet myhypr-waybar.service; then
        exit "$status"
    fi
fi

if [[ ! -f $config/myhypr/settings/waybar-disabled ]]; then
    "$config/waybar/launch.sh" --direct {login_lock}>&-
fi
exit "$status"

#!/usr/bin/env bash
set -Eeuo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/myhypr-doctor.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
home="$fixture/home"
bin="$fixture/bin"
output="$fixture/output"
mkdir -p "$home/.config/hypr" "$bin" "$fixture/scripts/lib" "$fixture/defaults" \
    "$fixture/dotfiles/.config/hypr"
cp "$repo"/scripts/{doctor,lib}.sh "$fixture/scripts/"
cp "$repo"/scripts/lib/maintenance-{status,transaction}.sh "$fixture/scripts/lib/"
cd "$fixture"
export HOME="$home" XDG_CONFIG_HOME="$home/.config"
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
git init -q
git config core.hooksPath .githooks
touch dotfiles/.stow-local-ignore dotfiles/.config/hypr/hyprland.lua
git add -- dotfiles/.stow-local-ignore dotfiles/.config/hypr/hyprland.lua
ln -s "$fixture/dotfiles/.config/hypr/hyprland.lua" "$home/.config/hypr/hyprland.lua"
touch dotfiles/.config/hypr/local.lua "$home/.bashrc_custom"

# Give the doctor only its filesystem tools and the selected profile's commands.
for tool in bash chmod dirname find git id mkdir realpath stat; do
    ln -s "/usr/bin/$tool" "$bin/$tool"
done
provide() {
    local tool
    for tool in "$@"; do
        ln -s /usr/bin/false "$bin/$tool"
    done
}

doctor() {
    local profile=$1 expected=$2 status=0
    env -i HOME="$home" PATH="$bin" XDG_RUNTIME_DIR="$fixture/run" \
        ./scripts/doctor.sh --quick --profile "$profile" >"$output" 2>&1 || status=$?
    if [[ $status != "$expected" ]]; then
        printf 'Unexpected %s doctor exit: %s\n' "$profile" "$status" >&2
        exit 1
    fi
    if grep -Fq -e "$fixture" -e '.stow-local-ignore' -e 'local.lua' -e '.bashrc_custom' \
        -e 'other-destination' -e 'fixture contents' -e $'\033' "$output"; then
        printf 'Doctor exposed private or unescaped data.\n' >&2
        exit 1
    fi
}

expect() {
    grep -Fq -- "$1" "$output" || { printf 'Missing doctor diagnostic: %s\n' "$1" >&2; exit 1; }
}

provide stow rsync jq zsh fish nvim kitty rg fd fzf eza bat fastfetch btop \
    tree-sitter oh-my-posh lua luac shellcheck shfmt gitleaks python
doctor core 1
expect 'Core commands missing: ssh-keygen'
provide ssh-keygen
doctor core 0
expect '1 tracked dotfiles resolve to this checkout'

provide Hyprland hyprctl hypridle hyprlock hyprpicker waybar quickshell rofi \
    walker swaync-client nwg-dock-hyprland awww matugen grim slurp hyprshot satty \
    wl-copy tesseract brightnessctl playerctl nm-applet blueman-manager pavucontrol \
    wpctl pactl notify-send nautilus yazi gnome-calculator gnome-text-editor \
    gnome-software qalculate-gtk rofimoji pinta evolution hyprshade gtk-launch \
    elephant gum checkupdates firefox thunderbird vlc loupe tty-clock
provide hyprshutdown grimblast
rm "$bin/ssh-keygen"
for profile in desktop full; do
    doctor "$profile" 1
    expect 'Core commands missing: ssh-keygen'
done
provide ssh-keygen
for tool in hyprshutdown grimblast; do
    rm "$bin/$tool"
    for profile in desktop full; do
        doctor "$profile" 1
        expect "Desktop commands missing: $tool"
    done
    provide "$tool"
done
doctor desktop 0
mv "$bin/quickshell" "$bin/qs"
doctor full 0
rm "$bin/qs"
doctor desktop 1
expect 'Desktop commands missing: qs|quickshell'

odd=$'space \tline\n\033[31m'
touch dotfiles/{absent,broken,different,wrong} "dotfiles/$odd"
git add -- dotfiles/{absent,broken,different,wrong} "dotfiles/$odd"
printf 'fixture contents\n' > "$home/different"
ln -s other-destination "$home/broken"
ln -s different "$home/wrong"
doctor core 1
expect '5 tracked dotfiles are not linked (managed: 1)'
expect 'missing: dotfiles/absent'
expect 'mismatched: dotfiles/broken'
expect 'mismatched: dotfiles/different'
expect 'mismatched: dotfiles/wrong'
expect "missing: $(LC_ALL=C printf '%q' "dotfiles/$odd")"
expect ', 1 error(s)'
[[ $(grep -Ec '^  (missing|mismatched): ' "$output") == 5 ]]
[[ ! -e $home/absent && -L $home/broken && -L $home/wrong && ! -L $home/different ]]

# Even a mistakenly tracked override must stay out of the path samples.
git add -- dotfiles/.config/hypr/local.lua
ln -s other-destination "$home/.config/hypr/local.lua"
mkdir "$home/.config/ml4w"
doctor core 1
expect '6 tracked dotfiles are not linked (managed: 1)'
expect '1 more omitted'
expect ', 3 error(s)'

touch dotfiles/extra-{01..20}
git add -- dotfiles/extra-{01..20}
doctor core 1
expect '26 tracked dotfiles are not linked (managed: 1)'
[[ $(grep -Ec '^  (missing|mismatched): ' "$output") == 10 ]]
expect '16 more omitted'
expect ', 3 error(s)'
printf 'Doctor checks profile commands and reports bounded managed paths.\n'

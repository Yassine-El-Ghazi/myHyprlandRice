#!/usr/bin/env bash
set -Eeuo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
fixture=$(mktemp -d "${TMPDIR:-/tmp}/myhypr-preview.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
bin="$fixture/bin"
home="$fixture/home"
output="$fixture/output"
units=dotfiles/.config/systemd/user
mkdir -p "$bin" "$home" "$fixture/runtime" "$fixture/scripts/lib" "$fixture/$units" \
    "$fixture/defaults" "$fixture/packages/arch"
cp "$repo/scripts/lib/packages.sh" "$fixture/scripts/lib/"
cp "$repo/bootstrap.sh" "$fixture/"
cp "$repo"/scripts/{lib,setup-fork,install-packages,migrate-namespace,migrate-local,repair-flatpak,link-dotfiles,seed-runtime,configure-system}.sh "$fixture/scripts/"
cp "$repo/packages/arch/"{core,desktop,full}.txt "$fixture/packages/arch/"
cp "$repo/$units"/*.{service,target} "$fixture/$units/"
touch "$fixture/dotfiles/.bashrc" "$fixture/defaults/setting"

# No fallback to the host's installed desktop, package tools or credentials.
for tool in bash date dirname find readlink realpath; do
    ln -s "/usr/bin/$tool" "$bin/$tool"
done
cat > "$bin/probe" <<'EOF'
#!/usr/bin/env bash
case "${0##*/} $*" in
    "git -C $FIXTURE ls-files -z -- dotfiles")
        printf 'dotfiles/.bashrc\0'
        exit "$GIT_STATUS" ;;
    "pacman -T -- "*) [[ $INSTALLED == 1 ]] && exit 0; echo "$3"; exit 127 ;;
    "pacman -Si -- "*)
        [[ $3 == elephant-all || $3 == oh-my-zsh-git ]] || exit 0
        printf "error: package '%s' was not found\n" "$3" >&2
        exit 1 ;;
    "systemctl is-enabled "*|"systemctl is-active "*) [[ $INSTALLED == 1 ]]; exit ;;
esac
printf '%s %s\n' "${0##*/}" "$*" >> "$FIXTURE/unexpected"
exit 99
EOF
chmod +x "$bin/probe"
for tool in git pacman systemctl sudo pkexec mkdir mv cp rm ln unlink; do
    ln -s probe "$bin/$tool"
done

runner=()
if (( EUID == 0 )); then
    chown -R nobody "$fixture"
    runner=(runuser -u nobody --)
fi

run_fixture() {
    local expected=$1 script=$2 status=0
    shift 2
    "${runner[@]}" /usr/bin/env -i PATH="$bin" HOME="$home" FIXTURE="$fixture" \
        XDG_RUNTIME_DIR="$fixture/runtime" WAYLAND_DISPLAY="${display:-}" \
        INSTALLED="${installed:-0}" GIT_STATUS="${git_status:-0}" \
        "$fixture/$script" "$@" </dev/null >"$output" 2>&1 || status=$?
    [[ $status == "$expected" && ! -e $fixture/unexpected ]]
    diff -qr --no-dereference "$fixture/before" "$home" >/dev/null
    [[ -z $(find "$fixture/runtime" -mindepth 1 -print -quit) ]]
}

expect() {
    grep -Fq -- "$1" "$output" || { printf 'Missing preview text: %s\n' "$1" >&2; exit 1; }
}

reject() {
    if grep -Eq -- "$1" "$output"; then
        printf 'Unexpected preview text matching %s\n' "$1" >&2
        exit 1
    fi
}

cp -a "$home" "$fixture/before"
run_fixture 1 bootstrap.sh --dry-run --fork-key fixture.pub
expect 'Required command not found: ssh-keygen'
reject 'pacman'
for profile in core desktop full; do
    run_fixture 0 bootstrap.sh --profile "$profile" --dry-run
    expect 'No AUR helper found'
    expect 'Apply with --allow-aur'
    expect 'sudo pacman -S --needed --'
    expect ' openssh '
    expect 'Missing command required on apply: stow'
    expect 'stow --restow --no-folding'
    expect 'Runtime defaults: would copy 1'
    expect 'config core.hooksPath .githooks'
    expect "doctor.sh --profile $profile"
    if [[ $profile == core ]]; then
        reject 'Flatpak|systemctl|elephant|walker'
    else
        expect 'Flatpak is currently unavailable'
        expect 'Missing command required on apply: walker'
        expect 'Missing command required on apply: elephant'
        expect 'sudo systemctl enable --now NetworkManager.service bluetooth.service'
        expect 'systemctl --user daemon-reload'
        expect 'next graphical session'
        expect 'xdg-user-dirs-update'
    fi
    if [[ $profile == full ]]; then
        expect 'firefox'
    else
        reject 'firefox'
    fi
done

# Even version and Flatpak queries can create files. Trap every invocation.
mkdir -p "$home/.local/bin" "$home/.config/ml4w" "$home/.config/hypr/conf"
touch "$home/.bashrc" "$home/.config/hypr/conf/keybinding.conf"
ln -s "$bin/probe" "$home/.local/bin/matugen"
ln -s probe "$bin/flatpak"
ln -s probe "$bin/paru"
cp -a "$home/." "$fixture/before/"
display=wayland-test run_fixture 0 bootstrap.sh --dry-run --yes --allow-aur
expect 'paru --sudoloop --useask'
expect 'compare local matugen'
expect 'check user and system remotes'
expect 'legacy-ml4w'
expect 'Would create Lua keybinding profile'
expect 'mv -- '
expect 'backups/'
expect 'start-session-services.sh'
reject 'managed and running|is configured|files archived|defaults seeded'

run_fixture 0 bootstrap.sh --dry-run --no-packages --no-link --no-hooks
expect 'Apply requires a linked user unit'
reject 'pacman|paru|stow|Runtime defaults|hooksPath'
run_fixture 0 bootstrap.sh --dry-run --no-system
expect 'check user and system remotes'
reject 'systemctl|xdg-user-dirs-update'

run_fixture 1 scripts/link-dotfiles.sh --yes --backup-conflicts
expect 'Required command not found: stow'
installed=1 run_fixture 1 scripts/configure-system.sh --yes
expect 'Required command not found: elephant'
ln -s probe "$bin/elephant"
installed=1 run_fixture 1 scripts/configure-system.sh --yes
expect 'Required command not found: walker'
for tool in walker stow xdg-user-dirs-update; do
    ln -s probe "$bin/$tool"
done
installed=1 run_fixture 0 bootstrap.sh --dry-run
expect 'No AUR packages are missing.'
expect '  + xdg-user-dirs-update'
reject 'Missing command|sudo|paru'

rm "$bin/sudo"
run_fixture 0 scripts/install-packages.sh --dry-run --profile core
expect 'Missing command required on apply: sudo'
run_fixture 1 scripts/install-packages.sh --allow-aur --profile core
expect 'Required command not found: sudo'

git_status=1 run_fixture 1 scripts/link-dotfiles.sh --dry-run --backup-conflicts
expect 'Could not enumerate tracked dotfiles'
rm "$bin/find"
run_fixture 1 scripts/seed-runtime.sh --dry-run
expect 'Could not enumerate runtime defaults'
rm "$fixture/$units/walker.service"
run_fixture 1 scripts/configure-system.sh --dry-run
expect 'Tracked user unit is missing'
printf 'invalid|\n' >> "$fixture/packages/arch/full.txt"
run_fixture 1 bootstrap.sh --profile full --dry-run
expect 'Invalid package specification'
reject 'stow|systemctl|hooksPath'

printf 'Bootstrap previews report prerequisites and leave the fixture unchanged.\n'

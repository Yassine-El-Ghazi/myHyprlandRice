#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"
# shellcheck source=scripts/lib/packages.sh
source "$SCRIPT_DIR/lib/packages.sh"

PROFILE=desktop
DRY_RUN=0
ASSUME_YES=0
ALLOW_AUR=0

usage() {
    cat <<'EOF'
Usage: scripts/install-packages.sh [options]

Options:
  --profile core|desktop|full  Package profile (default: desktop)
  --dry-run                    Show package decisions without installing
  --yes                        Pass non-interactive confirmation flags
  --allow-aur                  Explicitly allow review/build of missing AUR packages
  -h, --help                   Show this help

Manifest entries may contain alternatives separated by `|`. An already
installed alternative wins; otherwise a repository package is preferred over
an AUR package.
EOF
}

while (($#)); do
    case $1 in
        --profile)
            (($# >= 2)) || die '--profile requires a value'
            PROFILE=$2
            shift 2
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --yes)
            ASSUME_YES=1
            shift
            ;;
        --allow-aur)
            ALLOW_AUR=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *) die "Unknown option: $1" ;;
    esac
done

case $PROFILE in
    core|desktop|full) ;;
    *) die "Unknown profile '$PROFILE'; expected core, desktop, or full" ;;
esac

[[ $EUID -ne 0 ]] || die 'Run this installer as your regular user, not root.'
require_command pacman

if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    distro_family="${ID:-} ${ID_LIKE:-}"
    [[ $distro_family == *arch* || $distro_family == *cachyos* ]] || \
        die 'Package automation currently supports Arch-based distributions only.'
fi

declare -a repo_packages=() aur_packages=()
resolve_package_manifests "$REPO_ROOT" "$PROFILE" repo_packages aur_packages

aur_helper=''
if ((${#aur_packages[@]})); then
    if [[ $DRY_RUN -eq 1 || $ALLOW_AUR -ne 1 ]]; then
        warn 'The following packages require untrusted AUR build recipes:'
        printf '  %s\n' "${aur_packages[@]}" >&2
    fi
    if [[ $ALLOW_AUR -ne 1 ]]; then
        [[ $DRY_RUN -eq 1 ]] || die 'Re-run with --allow-aur only after reviewing those PKGBUILDs.'
        warn 'Apply with --allow-aur only after reviewing those PKGBUILDs.'
    fi

    for candidate in paru yay; do
        if helper_path=$(type -P "$candidate") && [[ -f $helper_path && -x $helper_path ]]; then
            aur_helper=$candidate
            break
        fi
    done
    if [[ -z $aur_helper ]]; then
        guidance='No AUR helper found. Install and review paru or yay before applying the AUR packages.'
        [[ $DRY_RUN -eq 1 ]] || die "$guidance"
        warn "$guidance"
    fi
fi

if ((${#repo_packages[@]} || ${#aur_packages[@]})); then
    ensure_sudo_session
fi

install_repository_packages "${repo_packages[@]}"

if [[ -n $aur_helper ]]; then
    info "Installing ${#aur_packages[@]} AUR package(s) with $aur_helper"
    # AUR packages must be built as the regular user. The helper's sudo loop
    # keeps the single credential acquired above valid for package installs.
    aur_args=("$aur_helper" --sudoloop --useask -S --needed)
    run "${aur_args[@]}" -- "${aur_packages[@]}"
elif ((${#aur_packages[@]} == 0)); then
    success 'No AUR packages are missing.'
fi

if [[ $DRY_RUN -eq 1 ]]; then
    success "Package preview for '$PROFILE' complete."
else
    success "Package profile '$PROFILE' is satisfied."
fi

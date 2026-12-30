#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=scripts/lib.sh
source "$SCRIPT_DIR/scripts/lib.sh"

PROFILE=desktop
DRY_RUN=0
ASSUME_YES=0
INSTALL_PACKAGES=1
CONFIGURE_SYSTEM=1
LINK_DOTFILES=1
INSTALL_HOOKS=1
ALLOW_AUR=0
FORK_KEY=''
FORK_PRINCIPAL=''

usage() {
    cat <<'EOF'
Usage: ./bootstrap.sh [options]

Reproduce this dotfiles setup on an Arch-based system.

Options:
  --profile core|desktop|full  Package profile (default: desktop)
  --dry-run                    Preview setup and report deferred checks
  --yes                        Accept package and conflict-backup prompts
  --allow-aur                  Explicitly allow reviewed AUR package builds
  --fork-key FILE              Register your public SSH signing key for a fork
  --fork-principal EMAIL       Fork signer identity (default: Git user.email)
  --no-packages                Skip package installation
  --no-system                  Skip service and user-directory configuration
  --no-link                    Skip Stow linking
  --no-hooks                   Do not enable repository Git hooks
  -h, --help                   Show this help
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
        --fork-key)
            (($# >= 2)) || die '--fork-key requires a public key file'
            FORK_KEY=$2
            shift 2
            ;;
        --fork-principal)
            (($# >= 2)) || die '--fork-principal requires an identity'
            FORK_PRINCIPAL=$2
            shift 2
            ;;
        --no-packages)
            INSTALL_PACKAGES=0
            shift
            ;;
        --no-system)
            CONFIGURE_SYSTEM=0
            shift
            ;;
        --no-link)
            LINK_DOTFILES=0
            shift
            ;;
        --no-hooks)
            INSTALL_HOOKS=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
done

case $PROFILE in
    core|desktop|full) ;;
    *) die "Unknown profile '$PROFILE'; expected core, desktop, or full" ;;
esac
[[ -z $FORK_PRINCIPAL || -n $FORK_KEY ]] || die '--fork-principal requires --fork-key.'

common_args=()
[[ $DRY_RUN -eq 1 ]] && common_args+=(--dry-run)
[[ $ASSUME_YES -eq 1 ]] && common_args+=(--yes)
package_args=("${common_args[@]}")
[[ $ALLOW_AUR -eq 1 ]] && package_args+=(--allow-aur)

info "Bootstrap profile: $PROFILE"
[[ $DRY_RUN -eq 1 ]] && warn 'Dry-run mode: no changes will be made.'

if [[ -n $FORK_KEY ]]; then
    fork_args=(--public-key "$FORK_KEY")
    [[ -z $FORK_PRINCIPAL ]] || fork_args+=(--principal "$FORK_PRINCIPAL")
    [[ $DRY_RUN -eq 0 ]] || fork_args+=(--dry-run)
    "$REPO_ROOT/scripts/setup-fork.sh" "${fork_args[@]}"
fi

if [[ $INSTALL_PACKAGES -eq 1 ]]; then
    "$REPO_ROOT/scripts/install-packages.sh" --profile "$PROFILE" "${package_args[@]}"
fi

"$REPO_ROOT/scripts/migrate-namespace.sh" "${common_args[@]}"
"$REPO_ROOT/scripts/migrate-local.sh" "${common_args[@]}"

if [[ $PROFILE == desktop || $PROFILE == full ]]; then
    "$REPO_ROOT/scripts/repair-flatpak.sh" "${common_args[@]}"
fi

if [[ $LINK_DOTFILES -eq 1 ]]; then
    "$REPO_ROOT/scripts/link-dotfiles.sh" --backup-conflicts "${common_args[@]}"
    seed_args=()
    [[ $DRY_RUN -eq 1 ]] && seed_args+=(--dry-run)
    "$REPO_ROOT/scripts/seed-runtime.sh" "${seed_args[@]}"
fi

if [[ $CONFIGURE_SYSTEM -eq 1 && ( $PROFILE == desktop || $PROFILE == full ) ]]; then
    MYHYPR_LINK_PLANNED=$LINK_DOTFILES "$REPO_ROOT/scripts/configure-system.sh" "${common_args[@]}"
fi

if [[ $INSTALL_HOOKS -eq 1 ]]; then
    info 'Repository-local Git hook setup'
    if [[ $DRY_RUN -eq 1 ]]; then
        require_apply_command git
        print_command git -C "$REPO_ROOT" config core.hooksPath .githooks
        print_command git -C "$REPO_ROOT" config gpg.format ssh
        print_command git -C "$REPO_ROOT" config gpg.ssh.allowedSignersFile \
            "$REPO_ROOT/.config/git/allowed_signers"
        print_command git -C "$REPO_ROOT" config merge.verifySignatures true
        print_command git -C "$REPO_ROOT" config pull.ff only
    else
        git -C "$REPO_ROOT" config core.hooksPath .githooks
        git -C "$REPO_ROOT" config gpg.format ssh
        git -C "$REPO_ROOT" config gpg.ssh.allowedSignersFile \
            "$REPO_ROOT/.config/git/allowed_signers"
        git -C "$REPO_ROOT" config merge.verifySignatures true
        git -C "$REPO_ROOT" config pull.ff only
    fi
fi

if [[ $DRY_RUN -eq 0 ]]; then
    "$REPO_ROOT/scripts/doctor.sh" --profile "$PROFILE"
    success 'Bootstrap complete. Log out and back in before starting Hyprland.'
else
    print_command "$REPO_ROOT/scripts/doctor.sh" --profile "$PROFILE"
    info 'Preview only. Final checks run on apply.'
fi

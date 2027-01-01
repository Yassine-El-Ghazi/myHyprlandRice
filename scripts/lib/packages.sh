#!/usr/bin/env bash

# Only the manifests come from the supplied tree. Resolve the entire profile
# before offering any privileged install or AUR build.
resolve_package_manifests() {
    local root=$1 profile=$2 manifest line spec package result
    local -n resolved_repo=$3 resolved_aur=$4
    local -a manifests=(core) specs=() alternatives=()
    local -A seen=()
    local package_name='[a-zA-Z0-9@_+][a-zA-Z0-9@._+-]*'

    resolved_repo=()
    resolved_aur=()
    if [[ $profile == desktop || $profile == full ]]; then
        manifests+=(desktop)
    fi
    [[ $profile != full ]] || manifests+=(full)

    for manifest in "${manifests[@]}"; do
        manifest="$root/packages/arch/$manifest.txt"
        if [[ -L $root || -L $root/packages || -L $root/packages/arch || -L $manifest ||
            ! -f $manifest || ! -r $manifest ]]; then
            warn "Missing or unsafe package manifest: $manifest"
            return 1
        fi
        while IFS= read -r line || [[ -n $line ]]; do
            line=${line%%#*}
            line=${line//[[:space:]]/}
            [[ -n $line ]] || continue
            if [[ ! $line =~ ^${package_name}(\|${package_name})*$ ]]; then
                warn "Invalid package specification in $manifest"
                return 1
            fi
            [[ -z ${seen[$line]+x} ]] || continue
            seen[$line]=1
            specs+=("$line")
        done < "$manifest" || return 1
    done

    for spec in "${specs[@]}"; do
        IFS='|' read -r -a alternatives <<< "$spec"
        for package in "${alternatives[@]}"; do
            # -T honors virtual provisions and prints unmet dependencies on 127.
            if result=$(pacman -T -- "$package" 2>/dev/null); then
                continue 2
            elif [[ $? != 127 || $result != "$package" ]]; then
                warn "Could not check installed dependency: $package"
                return 1
            fi
        done
        for package in "${alternatives[@]}"; do
            # -Si also returns 1 for database errors. Only a confirmed miss
            # permits falling back to another provider or the AUR.
            if result=$(LC_ALL=C pacman -Si -- "$package" 2>&1 >/dev/null); then
                resolved_repo+=("$package")
                continue 2
            elif [[ $? != 1 || $result != "error: package '$package' was not found" ]]; then
                warn "Could not check repository package: $package"
                return 1
            fi
        done
        resolved_aur+=("${alternatives[0]}")
    done
}

install_repository_packages() {
    local -a pacman_args=(sudo pacman -S --needed)

    if (($# == 0)); then
        success 'All repository packages are already installed.'
        return
    fi
    info "Installing $# repository package(s)"
    [[ $ASSUME_YES -eq 1 ]] && pacman_args+=(--noconfirm)
    run "${pacman_args[@]}" -- "$@"
}

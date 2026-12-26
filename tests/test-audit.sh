#!/usr/bin/env bash
# shellcheck disable=SC2016
set -Eeuo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
while IFS= read -r git_variable; do
    unset "$git_variable"
done < <(git rev-parse --local-env-vars)
REAL_GIT=$(command -v git)
REAL_MKTEMP=$(command -v mktemp)
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/myhypr-audit-test.XXXXXXXX")
cleanup() {
    case $TEST_ROOT in
        "${TMPDIR:-/tmp}"/myhypr-audit-test.*) rm -rf -- "$TEST_ROOT" ;;
    esac
}
trap cleanup EXIT
fail() {
    printf 'Audit behavior test failed: %s\n' "$*" >&2
    exit 1
}

setup_repo() {
    local target=$1
    mkdir -p -- "$target/scripts" "$target/bin"
    cp -- "$REPO_ROOT/scripts/audit.sh" "$REPO_ROOT/scripts/lib.sh" "$target/scripts/"
    if [[ -f $REPO_ROOT/scripts/audit-large-files.sh ]]; then
        cp -- "$REPO_ROOT/scripts/audit-large-files.sh" "$target/scripts/"
        chmod +x -- "$target/scripts/audit-large-files.sh"
    fi
    # Explicit working-scanner mock; scanner failures are tested separately.
    printf '%s\n' '#!/usr/bin/env bash' \
        'if [[ $1 == stdin ]]; then cat >/dev/null; exit 1; fi' \
        'exit 0' > "$target/bin/gitleaks"
    chmod +x -- "$target/bin/gitleaks"
    printf '%s\n' \
        '#!/usr/bin/env bash' \
        'set -Eeuo pipefail' \
        'if rg -q '\''^BROKEN$'\'' fixture.txt; then' \
        '    printf '\''fixture is broken\n'\'' >&2' \
        '    exit 9' \
        'fi' > "$target/scripts/check.sh"
    chmod +x -- "$target/scripts/check.sh"
    printf 'SAFE\n' > "$target/fixture.txt"
    git -C "$target" init -q
    git -C "$target" add -A
    git -C "$target" -c user.name='Audit Fixture' \
        -c user.email='audit@example.invalid' commit -qm baseline
}

case_name=${1:-all}
case $case_name in
    all|staged-invalid|staged-valid|private-overrides|private-reports|history|scan-only|large-files|hook-environment|setup-mktemp|\
        setup-checkout|setup-cd|setup-init|setup-add|scanner-errors) ;;
    *) fail "unknown case: $case_name" ;;
esac

if [[ $case_name == all || $case_name == scan-only ]]; then
    repo_scan="$TEST_ROOT/scan-only"
    setup_repo "$repo_scan"
    printf 'BROKEN\n' > "$repo_scan/fixture.txt"
    if PATH="$repo_scan/bin:/usr/bin:/bin" "$repo_scan/scripts/audit.sh" \
        > "$TEST_ROOT/quick-validation.log" 2>&1; then
        fail 'default audit skipped quick validation'
    fi
    rg -Fq 'fixture is broken' "$TEST_ROOT/quick-validation.log" || fail 'quick validation did not run'
    PATH="$repo_scan/bin:/usr/bin:/bin" "$repo_scan/scripts/audit.sh" --history --scan-only \
        > "$TEST_ROOT/scan-only.log" 2>&1 || fail 'scan-only audit ran quick validation'
    rg -Fq 'Scanning unique reachable Git blobs' "$TEST_ROOT/scan-only.log" || fail 'scan-only audit skipped history'

    # The parallel history scan must leave uncommitted files to the final scan.
    touch "$repo_scan/.env"
    PATH="$repo_scan/bin:/usr/bin:/bin" "$repo_scan/scripts/audit.sh" --history-only \
        > "$TEST_ROOT/history-only.log" 2>&1 || fail 'history-only scan inspected the worktree'
    if PATH="$repo_scan/bin:/usr/bin:/bin" "$repo_scan/scripts/audit.sh" --scan-only \
        > "$TEST_ROOT/final.log" 2>&1; then
        fail 'final scan missed a worktree finding'
    fi
    rg -Fq 'Sensitive filename must not be tracked: .env' "$TEST_ROOT/final.log" || \
        fail 'final scan missed the uncommitted filename'
fi

if [[ $case_name == all || $case_name == scanner-errors ]]; then
    repo_missing="$TEST_ROOT/missing-scanner"
    setup_repo "$repo_missing"
    mkdir -- "$repo_missing/limited-bin"
    for tool in bash dirname rg; do
        ln -s -- "/usr/bin/$tool" "$repo_missing/limited-bin/$tool"
    done
    if PATH="$repo_missing/limited-bin" /usr/bin/bash \
        "$repo_missing/scripts/audit.sh" > "$TEST_ROOT/missing.log" 2>&1; then
        fail 'missing Gitleaks was accepted'
    fi
    rg -Fq 'Required command not found: gitleaks' "$TEST_ROOT/missing.log" || \
        fail 'missing Gitleaks diagnostic was missing'

    for fault in gitleaks rg generic-filter read staged-read inventory history-inventory history-commits history-tree history-type history-read; do
        repo_fault="$TEST_ROOT/fault-$fault"
        setup_repo "$repo_fault"
        printf 'changed\n' > "$repo_fault/fixture.txt"
        git -C "$repo_fault" add fixture.txt
        fault_args=()
        case $fault in
            gitleaks)
                printf '%s\n' '#!/usr/bin/env bash' 'cat >/dev/null' 'exit 2' \
                    > "$repo_fault/bin/gitleaks"
                expected_error='Gitleaks failed its synthetic-secret self-test'
                ;;
            rg|generic-filter)
                printf '%s\n' '#!/usr/bin/env bash' \
                    'if [[ $AUDIT_TEST_FAULT == rg || " $* " == *" -v "* ]]; then exit 2; fi' \
                    'exec /usr/bin/rg "$@"' > "$repo_fault/bin/rg"
                expected_error='Built-in content scanner failed'
                ;;
            read)
                printf '%s\n' '#!/usr/bin/env bash' \
                    '[[ $* != "-- fixture.txt" ]] || exit 2' \
                    'exec /usr/bin/cat "$@"' > "$repo_fault/bin/cat"
                expected_error='Unable to read audit input'
                ;;
            *)
                printf '%s\n' '#!/usr/bin/env bash' \
                    'case "$AUDIT_TEST_FAULT:$1:${2:-}" in' \
                    '  staged-read:show:*|inventory:ls-files:*|history-inventory:rev-list:*|history-commits:rev-list:--all|history-tree:ls-tree:*|history-type:cat-file:-t|history-read:cat-file:blob) exit 2 ;;' \
                    'esac' \
                    'exec "$AUDIT_TEST_REAL_GIT" "$@"' > "$repo_fault/bin/git"
                case $fault in
                    staged-read) fault_args=(--staged); expected_error='Unable to read audit input' ;;
                    inventory) expected_error='Unable to inventory worktree files' ;;
                    history-inventory) fault_args=(--history); expected_error='Unable to inventory Git history' ;;
                    history-commits) fault_args=(--history); expected_error='Unable to inventory Git history commits' ;;
                    history-tree) fault_args=(--history); expected_error='Unable to inventory Git history filenames' ;;
                    history-type) fault_args=(--history); expected_error='Unable to inspect Git history object' ;;
                    history-read) fault_args=(--history); expected_error='Unable to read Git history blob' ;;
                esac
                ;;
        esac
        chmod +x -- "$repo_fault/bin/"*
        if AUDIT_TEST_FAULT="$fault" AUDIT_TEST_REAL_GIT="$REAL_GIT" \
            PATH="$repo_fault/bin:/usr/bin:/bin" \
            "$repo_fault/scripts/audit.sh" "${fault_args[@]}" > "$TEST_ROOT/fault.log" 2>&1; then
            fail "$fault was accepted as a clean scan"
        fi
        rg -Fq "$expected_error" "$TEST_ROOT/fault.log" || fail "$fault diagnostic was missing"
        if rg -Fq 'Privacy and security audit passed' "$TEST_ROOT/fault.log"; then
            fail "$fault printed a successful audit"
        fi
    done
fi

if [[ $case_name == all || $case_name == staged-invalid ]]; then
    repo_a="$TEST_ROOT/staged-invalid"
    setup_repo "$repo_a"

    # Staged BROKEN, worktree SAFE => staged audit must fail.
    printf 'BROKEN\n' > "$repo_a/fixture.txt"
    git -C "$repo_a" add fixture.txt
    printf 'SAFE\n' > "$repo_a/fixture.txt"
    if PATH="$repo_a/bin:/usr/bin:/bin" "$repo_a/scripts/audit.sh" --staged; then
        fail 'invalid staged content was hidden by a valid worktree repair'
    fi
fi

if [[ $case_name == all || $case_name == private-overrides ]]; then
    repo_private="$TEST_ROOT/private-overrides"
    private_log="$TEST_ROOT/private-overrides.log"
    setup_repo "$repo_private"
    mkdir -p -- "$repo_private/dotfiles/.config/fish" \
        "$repo_private/dotfiles/.config/bashrc/custom" \
        "$repo_private/dotfiles/.config/zshrc/custom"
    printf 'set -gx LOCAL_ONLY yes\n' \
        > "$repo_private/dotfiles/.config/fish/config.local.fish"
    printf 'export LOCAL_ONLY=yes\n' \
        > "$repo_private/dotfiles/.config/bashrc/custom/00-init"
    printf 'export LOCAL_ONLY=yes\n' \
        > "$repo_private/dotfiles/.config/zshrc/custom/00-init"
    git -C "$repo_private" add dotfiles
    if PATH="$repo_private/bin:/usr/bin:/bin" \
        "$repo_private/scripts/audit.sh" --staged >"$private_log" 2>&1; then
        fail 'tracked private shell overrides were accepted'
    fi
    rg -Fq 'Sensitive filename must not be tracked: dotfiles/.config/fish/config.local.fish' \
        "$private_log" || fail 'Fish private override warning was missing'
    rg -Fq 'Sensitive filename must not be tracked: dotfiles/.config/bashrc/custom/00-init' \
        "$private_log" || fail 'Bash private override warning was missing'
    rg -Fq 'Sensitive filename must not be tracked: dotfiles/.config/zshrc/custom/00-init' \
        "$private_log" || fail 'Zsh private override warning was missing'
fi

if [[ $case_name == all || $case_name == private-reports ]]; then
    repo_reports="$TEST_ROOT/private-reports"
    setup_repo "$repo_reports"
    cp -- "$REPO_ROOT/.gitignore" "$repo_reports/.gitignore"
    mkdir -p -- "$repo_reports/docs" "$repo_reports/.private-security-audits"
    report_paths=('SECURITY-AUDIT.md' 'SECURITY-REAUDIT.md'
        'docs/security-audit-2030-01-01.txt' 'docs/SeCuRiTy-ReAuDiT.json'
        '.private-security-audits/findings.txt')
    for report_path in "${report_paths[@]}"; do
        printf 'Private fixture report\n' > "$repo_reports/$report_path"
        git -C "$repo_reports" check-ignore -q -- "$report_path" || \
            fail "private report was not ignored: $report_path"
    done
    git -C "$repo_reports" add .gitignore
    git -C "$repo_reports" add -f -- "${report_paths[@]}"
    for mode in --staged ''; do
        report_args=()
        [[ -z $mode ]] || report_args+=("$mode")
        if PATH="$repo_reports/bin:/usr/bin:/bin" \
            "$repo_reports/scripts/audit.sh" "${report_args[@]}" \
            >"$TEST_ROOT/private-reports.log" 2>&1; then
            fail 'forced tracked private reports were accepted'
        fi
        for report_path in "${report_paths[@]}"; do
            rg -Fq "Private security report must not be tracked: $report_path" \
                "$TEST_ROOT/private-reports.log" || fail 'private report warning was missing'
        done
    done
    # Deleting already-published reports must pass without rewriting old history.
    git -C "$repo_reports" -c core.hooksPath=/dev/null -c user.name='Audit Fixture' \
        -c user.email='audit@example.invalid' commit -qm 'historical reports'
    git -C "$repo_reports" rm -q -- "${report_paths[@]}"
    PATH="$repo_reports/bin:/usr/bin:/bin" "$repo_reports/scripts/audit.sh" \
        --staged --history >"$TEST_ROOT/private-reports-history.log" 2>&1 || \
        fail 'historical reports prevented their staged removal'
    for public_path in SECURITY.md scripts/audit.sh; do
        if git -C "$repo_reports" check-ignore -q --no-index -- "$public_path"; then
            fail "public security documentation or scanner was ignored: $public_path"
        fi
    done
fi

if [[ $case_name == all || $case_name == staged-valid ]]; then
    repo_b="$TEST_ROOT/staged-valid"
    setup_repo "$repo_b"

    # Staged SAFE, worktree BROKEN => staged audit must pass.
    printf 'SAFE\n' > "$repo_b/fixture.txt"
    printf 'staged audit trigger\n' > "$repo_b/staged-marker.txt"
    git -C "$repo_b" add fixture.txt
    git -C "$repo_b" add staged-marker.txt
    printf 'BROKEN\n' > "$repo_b/fixture.txt"
    PATH="$repo_b/bin:/usr/bin:/bin" "$repo_b/scripts/audit.sh" --staged || \
        fail 'valid staged content was rejected because of an unstaged edit'
fi

if [[ $case_name == all || $case_name == history ]]; then
    repo_history="$TEST_ROOT/history"
    setup_repo "$repo_history"
    private_value='/home/'
    private_value+='history-fixture-user'
    unsafe_value='chmod 77'
    unsafe_value+='7 historical-file'
    printf '%s\n' "$private_value" > "$repo_history/history-private.txt"
    printf '%s\n' "$unsafe_value" > "$repo_history/history-unsafe.sh"
    git -C "$repo_history" add history-private.txt history-unsafe.sh
    git -C "$repo_history" -c user.name='Audit Fixture' \
        -c user.email='audit@example.invalid' commit -qm 'add historical findings'
    printf 'removed\n' > "$repo_history/history-private.txt"
    printf 'removed\n' > "$repo_history/history-unsafe.sh"
    git -C "$repo_history" add history-private.txt history-unsafe.sh
    git -C "$repo_history" -c user.name='Audit Fixture' \
        -c user.email='audit@example.invalid' commit -qm 'remove historical findings'
    for mode in --history --history-only; do
        if PATH="$repo_history/bin:/usr/bin:/bin" \
            "$repo_history/scripts/audit.sh" "$mode" >"$TEST_ROOT/history.log" 2>&1; then
            fail 'history-only privacy findings were missed'
        fi
        rg -Fq 'Machine-specific absolute home path exists in Git history: history-private.txt' \
            "$TEST_ROOT/history.log" || fail 'history home-path category warning was missing'
        rg -Fq 'Unsafe dotfiles pattern exists in Git history: history-unsafe.sh' \
            "$TEST_ROOT/history.log" || fail 'history unsafe-pattern category warning was missing'
        if rg -Fq "$private_value" "$TEST_ROOT/history.log"; then
            fail 'history audit disclosed matched private content'
        fi
        if rg -Fq "$unsafe_value" "$TEST_ROOT/history.log"; then
            fail 'history audit disclosed matched unsafe content'
        fi
    done

    # The same harmless blob must be checked under every historical name.
    repo_alias="$TEST_ROOT/history-alias"
    setup_repo "$repo_alias"
    cp -- "$repo_alias/fixture.txt" "$repo_alias/.env"
    git -C "$repo_alias" add -f .env
    git -C "$repo_alias" -c user.name='Audit Fixture' \
        -c user.email='audit@example.invalid' commit -qm 'add historical filename'
    git -C "$repo_alias" rm -q .env
    git -C "$repo_alias" -c user.name='Audit Fixture' \
        -c user.email='audit@example.invalid' commit -qm 'remove historical filename'
    if PATH="$repo_alias/bin:/usr/bin:/bin" \
        "$repo_alias/scripts/audit.sh" --history > "$TEST_ROOT/alias.log" 2>&1; then
        fail 'a sensitive historical filename sharing a harmless blob was missed'
    fi
    rg -Fq 'Sensitive filename exists in Git history: .env' "$TEST_ROOT/alias.log" || \
        fail 'the reused-blob filename finding was missing'
fi

if [[ $case_name == all || $case_name == hook-environment ]]; then
    repo_hook="$TEST_ROOT/hook-environment"
    setup_repo "$repo_hook"
    printf 'index snapshot\n' > "$repo_hook/staged-only.txt"
    git -C "$repo_hook" add staged-only.txt
    printf 'worktree edit\n' > "$repo_hook/staged-only.txt"

    outer_head=$(git -C "$repo_hook" rev-parse HEAD)
    outer_index=$(git -C "$repo_hook" write-tree)
    outer_blob=$(git -C "$repo_hook" rev-parse :staged-only.txt)
    PATH="$repo_hook/bin:/usr/bin:/bin" \
        GIT_DIR="$repo_hook/.git" GIT_WORK_TREE="$repo_hook" \
        GIT_INDEX_FILE="$repo_hook/.git/index" \
        "$repo_hook/scripts/audit.sh" --staged || \
        fail 'staged audit failed under hook-local Git variables'
    [[ $(git -C "$repo_hook" rev-parse HEAD) == "$outer_head" ]] || \
        fail 'staged audit changed the outer repository HEAD'
    [[ $(git -C "$repo_hook" write-tree) == "$outer_index" ]] || \
        fail 'staged audit changed the outer repository index'
    [[ $(git -C "$repo_hook" rev-parse :staged-only.txt) == "$outer_blob" ]] || \
        fail 'staged audit changed the outer repository staged blob'
fi

run_setup_failure_case() {
    local step=$1
    local repo="$TEST_ROOT/setup-$step"
    local setup_log="$TEST_ROOT/setup-$step.commands"
    local missing_snapshot="${TMPDIR:-/tmp}/myhypr-audit-index.missing-$step-$$"
    local injected_step=$step
    local status

    [[ $step != checkout ]] || injected_step=checkout-index

    setup_repo "$repo"
    printf 'staged audit trigger\n' > "$repo/staged-marker.txt"
    git -C "$repo" add staged-marker.txt
    printf '%s\n' \
        '#!/usr/bin/env bash' \
        'set -Eeuo pipefail' \
        'step=' \
        'case " $* " in' \
        '    *" checkout-index "*) step=checkout-index ;;' \
        '    *" init "*) step=init ;;' \
        '    *" add "*) step=add ;;' \
        'esac' \
        'if [[ -n $step ]]; then' \
        '    printf '\''%s\n'\'' "$step" >> "$AUDIT_SETUP_LOG"' \
        'fi' \
        'if [[ $AUDIT_FAIL_STEP == "$step" ]]; then' \
        '    exit 42' \
        'fi' \
        'if [[ $AUDIT_FAIL_STEP == mktemp && $step == checkout-index ]]; then' \
        '    exit 43' \
        'fi' \
        'if [[ $AUDIT_FAIL_STEP == cd && $step == checkout-index ]]; then' \
        '    exit 0' \
        'fi' \
        'exec "$AUDIT_REAL_GIT" "$@"' > "$repo/bin/git"
    printf '%s\n' \
        '#!/usr/bin/env bash' \
        'set -Eeuo pipefail' \
        'case " $* " in' \
        '    *myhypr-audit-index*)' \
        '        case $AUDIT_FAIL_STEP in' \
        '            mktemp) exit 42 ;;' \
        '            cd) printf '\''%s\n'\'' "$AUDIT_MISSING_SNAPSHOT"; exit 0 ;;' \
        '        esac' \
        '        ;;' \
        'esac' \
        'exec "$AUDIT_REAL_MKTEMP" "$@"' > "$repo/bin/mktemp"
    chmod +x -- "$repo/bin/git" "$repo/bin/mktemp"

    set +e
    PATH="$repo/bin:/usr/bin:/bin" \
        AUDIT_FAIL_STEP="$injected_step" AUDIT_SETUP_LOG="$setup_log" \
        AUDIT_MISSING_SNAPSHOT="$missing_snapshot" \
        AUDIT_REAL_GIT="$REAL_GIT" AUDIT_REAL_MKTEMP="$REAL_MKTEMP" \
        "$repo/scripts/audit.sh" --staged >/dev/null 2>&1
    status=$?
    set -e
    [[ $status -ne 0 ]] || fail "$step setup failure was accepted"

    case $step in
        mktemp)
            [[ ! -s $setup_log ]] || fail 'snapshot export ran after mktemp failed'
            ;;
        checkout|cd)
            if rg -q '^(init|add)$' "$setup_log"; then
                fail "snapshot repository setup continued after $step failed"
            fi
            ;;
        init)
            if rg -q '^add$' "$setup_log"; then
                fail 'snapshot index setup continued after init failed'
            fi
            ;;
    esac
}

for setup_step in mktemp checkout cd init add; do
    if [[ $case_name == all || $case_name == setup-$setup_step ]]; then
        run_setup_failure_case "$setup_step"
    fi
done

if [[ $case_name == all || $case_name == large-files ]]; then
    repo_large="$TEST_ROOT/large-files"
    large_log="$TEST_ROOT/large-files.log"
    setup_repo "$repo_large"
    truncate -s $((10 * 1024 * 1024 + 1)) "$repo_large/large.bin"
    git -C "$repo_large" add large.bin
    git -C "$repo_large" -c user.name='Audit Fixture' \
        -c user.email='audit@example.invalid' commit -qm 'add existing large file'
    printf 'changed\n' > "$repo_large/fixture.txt"
    git -C "$repo_large" add fixture.txt
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit.sh" --staged >/dev/null 2>&1; then
        fail 'complete-index policy missed an existing oversized file'
    fi

    git -C "$repo_large" mv large.bin 'large file.bin'
    large_path='large file.bin'
    large_sha=$(sha256sum "$repo_large/$large_path" | cut -d' ' -f1)
    large_size=$(stat -c %s "$repo_large/$large_path")
    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" "$large_path" \
        'Deterministic audit fixture' > "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit.sh" --staged >/dev/null || \
        fail 'exact large-file exception for a spaced path was rejected'

    if [[ ${large_sha:0:1} == 0 ]]; then
        bad_sha="1${large_sha:1}"
    else
        bad_sha="0${large_sha:1}"
    fi
    private_reason='private-rationale-marker-must-not-leak'
    printf '%s\t%s\t%s\t%s\n' "$bad_sha" "$large_size" "$large_path" \
        "$private_reason" > "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >"$large_log" 2>&1; then
        fail 'digest-mismatched large-file exception was accepted'
    fi
    if rg -Fq "$private_reason" "$large_log"; then
        fail 'large-file audit disclosed exception rationale content'
    fi

    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$((large_size + 1))" "$large_path" \
        'Wrong-size audit fixture' > "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
        fail 'size-mismatched large-file exception was accepted'
    fi

    printf '%s\t%s\t%s\n' "$large_sha" "$large_size" "$large_path" \
        > "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
        fail 'three-field large-file exception was accepted'
    fi

    printf '%s\t%s\t%s\t%s\n' 'not-a-sha256-digest' "$large_size" "$large_path" \
        'Malformed audit fixture' > "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
        fail 'malformed large-file exception was accepted'
    fi

    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" "$large_path" \
        'Deterministic audit fixture' > "$repo_large/.audit-large-files"
    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" "$large_path" \
        'Duplicate audit fixture' >> "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
        fail 'duplicate large-file exception was accepted'
    fi

    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" "$large_path" \
        'Deterministic audit fixture' > "$repo_large/.audit-large-files"
    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" 'stale.bin' \
        'Stale audit fixture' >> "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
        fail 'stale large-file exception was accepted'
    fi

    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" 'large.bin' \
        'Renamed audit fixture' > "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
        fail 'renamed large-file exception was accepted'
    fi

    printf 'small\n' > "$repo_large/small.bin"
    small_sha=$(sha256sum "$repo_large/small.bin" | cut -d' ' -f1)
    small_size=$(stat -c %s "$repo_large/small.bin")
    printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" "$large_path" \
        'Deterministic audit fixture' > "$repo_large/.audit-large-files"
    printf '%s\t%s\t%s\t%s\n' "$small_sha" "$small_size" 'small.bin' \
        'Unnecessary audit fixture exception' >> "$repo_large/.audit-large-files"
    git -C "$repo_large" add .audit-large-files small.bin
    if PATH="$repo_large/bin:/usr/bin:/bin" \
        "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
        fail 'unnecessary below-threshold exception was accepted'
    fi

    for unsafe_path in '../outside.bin' '/tmp/outside.bin' \
        'nested/../outside.bin' './large file.bin' 'nested//outside.bin'; do
        printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" "$large_path" \
            'Deterministic audit fixture' > "$repo_large/.audit-large-files"
        printf '%s\t%s\t%s\t%s\n' "$large_sha" "$large_size" "$unsafe_path" \
            'Unsafe-path audit fixture' >> "$repo_large/.audit-large-files"
        git -C "$repo_large" add .audit-large-files
        if PATH="$repo_large/bin:/usr/bin:/bin" \
            "$repo_large/scripts/audit-large-files.sh" --staged >/dev/null 2>&1; then
            fail "path-unsafe large-file exception was accepted: $unsafe_path"
        fi
    done
fi

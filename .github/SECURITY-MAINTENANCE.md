# Automated security maintenance

Validate runs on pull requests, pushes to `main` or `myhypr-update/**` tags,
manual dispatch, and Tuesdays at 06:23 UTC. Open a draft pull request for
validation before a branch is ready for review.

Scheduled workflows use the default branch. GitHub can delay schedules and
disables them on public repositories after 60 days of inactivity; check Actions
if expected runs stop.

The existing Arch validation job retains the required-tools suite, configuration
variants, unprivileged execution, and full privacy/history audit. Checkout fetches
full history without persisting credentials. The audit is attempted even after
an earlier failure, unless cancelled; infrastructure or checkout failure can
still prevent a usable audit.

An independent Zizmor job scans workflows on every trigger. Its action is pinned
to a commit and scanner to 1.30.1. Pedantic annotation mode fails on findings
without security-events write access or Advanced Security. Online audits use
only the ephemeral read-only GitHub token. No findings are suppressed.
Dependabot's existing GitHub Actions updates maintain action pins; review the
scanner version input when updating the action.
The Arch amd64 image is digest-pinned. Its job still performs a full package
upgrade to test current Arch releases. Review its digest periodically against
the official archlinux:base-devel registry manifest; do not assume GitHub
Actions Dependabot updates container-image digests. Verify the new image and run
validation before accepting a digest change.

CI splits validation across four groups on one runner. The Git history audit
runs alongside them. Both must pass. A final scan checks the worktree after
validation and includes history again if the parallel step failed or was
skipped. Omit `--parallel` for sequential local validation.

Local verification from the repository root:

```sh
./scripts/check.sh --require-tools --parallel
./scripts/audit.sh --history --scan-only
uvx zizmor==1.30.1 --offline --persona pedantic .github/workflows
```

Offline scanning covers local rules; CI also checks online metadata. Review the
complete output, not just GitHub's limited annotations. All jobs have only
contents: read. No privileged PR triggers, stored credentials, caches, artifact
transfers, issue writers, or automatic merges are introduced. Existing Gitleaks,
ShellCheck, custom checks, and regression tests remain the primary dotfiles
checks. Additional general-purpose scanners are not required for this change.

Audits require a working Gitleaks installation, including its synthetic-secret
self-test. Missing/broken scanners, unreadable inputs, and failed Git inventories
fail the audit rather than silently reducing coverage. Temporary scan data is
private and removed on exit; diagnostics do not print input contents.

## Publish a dotfiles update

The updater trusts an SSH signature on the exact incoming revision or an
SSH-signed update tag pointing at that revision. Both use the SSH allow-list
from the user's installed revision. GitHub signs web merges with its own key,
so merge reviewed PRs using the normal GitHub workflow, then sign the merged
tip using an already trusted SSH key.

```sh
git fetch origin
candidate=$(git rev-parse origin/main)
previous=$(git rev-parse "$candidate^")
git -c gpg.format=ssh tag -s "myhypr-update/$candidate" "$candidate" -m "Authorize MyHypr update"
./scripts/verify-update-tip.sh "$previous" "$candidate"
git push origin "refs/tags/myhypr-update/$candidate"
```

After a key rotation, verify the tag against the oldest installed revision
that still needs the update. The publication command and validation job
require an authorized SSH signature on the annotated tag with the exact
`myhypr-update/<commit>` name and target. Older updater releases require a
one-time verified fast-forward to a revision that supports update tags.
Verify the exact commit through GitHub and the trusted SSH update tag before
that manual sync.

## Responding to a failed check

Review the failed job in Actions, make a reviewed fix, and rerun validation and
the history audit before pushing. When reporting a failure, include the run URL,
check name, and sanitized evidence. Never copy suspected secret values into a
public issue.

References:

- [Zizmor integration and annotation behavior](https://docs.zizmor.sh/integrations/)

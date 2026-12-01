#!/usr/bin/env bash
# The release stage gate in CI: scripts/release-stage.py, with the one way past a REFUSE, a maintainer's override on
# the release PR. Used by .github/workflows/release-stage.yml (the release PR) and release.yml (the tag).
#   scripts/release-stage-gate.sh vX.Y.Z[-stage.N] [--at <ref>]
# Environment: OVERRIDE_LABEL is "true" when the release PR carries the `release-stage-override` label, PR_BODY is its
# description. A REFUSE passes only with both the label and a line `Stage override: <reason>` in the description.
# Only a maintainer adds them; agents never do (AGENTS.md → Releases). The check failing to run (exit 2) never passes.
set -uo pipefail

out=$(python3 -I "$(dirname "$0")/release-stage.py" "$@" 2>&1)
code=$?
printf '%s\n' "$out"
summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$@" >> "$GITHUB_STEP_SUMMARY"; fi; }
summary "### Release stage" "" '```' "$out" '```'

[ "$code" -eq 0 ] && exit 0
if [ "$code" -ne 1 ]; then echo "::error title=Release stage::the stage check couldn't run (exit $code)"; exit "$code"; fi

# The reason: the first `Stage override:` line of the description, not a placeholder such as `<reason>`.
reason=$(printf '%s\n' "${PR_BODY:-}" | tr -d '\r' | sed -n 's/^[[:space:]]*Stage override:[[:space:]]*//p' | head -n 1)
case "$reason" in "<"*) reason="" ;; esac
label=${OVERRIDE_LABEL:-false}

if [ "$label" = true ] && [ -n "$reason" ]; then
  echo "::warning title=Release stage overridden::a maintainer overrode the stage check on the release PR: $reason"
  summary "" "**Overridden by a maintainer** (label \`release-stage-override\`): $reason"
  exit 0
fi
if [ "$label" = true ]; then
  echo "::error title=Release stage::the release-stage-override label needs a 'Stage override: <reason>' line in the release PR's description"
elif [ -n "$reason" ]; then
  echo "::error title=Release stage::'Stage override:' in the description counts only with the release-stage-override label, which a maintainer adds"
else
  echo "::error title=Release stage::the version doesn't fit the changes since the last release: use the version it proposes (only a maintainer can override)"
fi
exit 1

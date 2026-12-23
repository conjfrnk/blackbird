#!/usr/bin/env bash
set -euo pipefail

# Rerun a workflow run whose only failures are jobs GitHub never gave a runner.
#
# Such a job ends with no steps and no runner id. A job that ran and failed
# always has both, and one of those anywhere in the run means no rerun: a
# second attempt must never paper over a real failure.
#
# Usage: GH_REPO=owner/name scripts/rerun-unacquired-jobs.sh [--dry-run] <run-id>

MAX_ATTEMPTS=3

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
    DRY_RUN=1
    shift
fi
if [[ $# -ne 1 || ! "${1:-}" =~ ^[0-9]+$ || -z "${GH_REPO:-}" ]]; then
    echo "Usage: GH_REPO=owner/name $0 [--dry-run] <run-id>" >&2
    exit 2
fi
RUN_ID="$1"
API="repos/$GH_REPO/actions/runs/$RUN_ID"

RUN="$(gh api "$API")"
STATE="$(jq -er '"\(.status) \(.conclusion) \(.run_attempt)"' <<<"$RUN")"
read -r STATUS CONCLUSION ATTEMPT <<<"$STATE"
if [[ ! "$ATTEMPT" =~ ^[0-9]+$ ]]; then
    echo "!! unexpected run JSON for $RUN_ID: $STATE" >&2
    exit 1
fi

# A missing runner concludes the run as "failure". "cancelled" means someone stopped it.
if [[ "$STATUS" != "completed" || "$CONCLUSION" != "failure" ]]; then
    echo "run $RUN_ID is $STATUS/$CONCLUSION: nothing to rerun"
    exit 0
fi

JOBS="$(gh api --paginate "$API/jobs?per_page=100")"
# --paginate prints one JSON document per page, hence -s.
COUNTS="$(jq -ers '
    if length == 0 then error("empty reply") else [.[].jobs[]] end
    | map(select(.conclusion | IN("success", "skipped", "neutral") | not))
    | (map(select((.runner_id // 0) == 0 and (.steps | length) == 0)) | length) as $unacquired
    | "\($unacquired) \(length - $unacquired)"' <<<"$JOBS")"
read -r UNACQUIRED FAILED <<<"$COUNTS"
echo "run $RUN_ID attempt $ATTEMPT: $UNACQUIRED job(s) never got a runner, $FAILED failed for another reason"

if (( FAILED > 0 )); then
    echo "a job really failed: not rerunning"
elif (( UNACQUIRED == 0 )); then
    echo "nothing to rerun"
elif (( ATTEMPT >= MAX_ATTEMPTS )); then
    echo "already at attempt $ATTEMPT of $MAX_ATTEMPTS: not rerunning"
elif (( DRY_RUN )); then
    echo "dry run: would rerun the failed jobs"
else
    gh run rerun "$RUN_ID" --failed --repo "$GH_REPO"
    echo "rerun requested"
fi

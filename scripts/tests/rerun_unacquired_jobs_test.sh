#!/usr/bin/env bash
#
# Contract tests for scripts/rerun-unacquired-jobs.sh.
#
# GitHub sometimes never assigns a macOS runner to a nightly job. Those runs
# are rerun; a run with a real failure, or one someone stopped, never is. `gh` is a stub that serves
# JSON fixtures and logs every call, so nothing reaches GitHub.

set -euo pipefail

# shellcheck disable=SC1091
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

test_start "rerun_unacquired_jobs_test.sh"

SCRIPT="$(script_path rerun-unacquired-jobs.sh)"
if [[ ! -x "$SCRIPT" ]]; then
    fail "scripts/rerun-unacquired-jobs.sh is missing or not executable"
    test_end
fi
if ! command -v jq >/dev/null 2>&1; then
    fail "jq is not on PATH; the gh stub needs it"
    test_end
fi

ROOT="$(mk_tmp bb-rerun)"
trap 'rm -rf "$ROOT"' EXIT

REPO="octo/blackbird"
RUN_ID="20436987123"
RUN_PATH="repos/$REPO/actions/runs/$RUN_ID"

# ---------------------------------------------------------------------------
# gh stub
#
# Serves run.json, jobs.1.json and jobs.2.json from $GH_STUB_DIR. Anything
# outside the contract goes to unexpected.log and fails.
# $GH_STUB_BREAK is "<run|jobs>:<error|empty|garbage|partial>"; partial
# serves good data and then fails, like a pagination that dies midway.
# ---------------------------------------------------------------------------

mkdir -p "$ROOT/stub-bin"
cat >"$ROOT/stub-bin/gh" <<'STUB'
#!/usr/bin/env bash
cd "$GH_STUB_DIR" || exit 70
printf '%s ' "$@" | tr '\n' ' ' >>calls.log
echo >>calls.log

unexpected() {
    echo "$*" >>unexpected.log
    echo "gh stub: unexpected call: $*" >&2
    exit 64
}

if [[ "${1:-} ${2:-}" == "run rerun" ]]; then
    shift 2
    # Sorted, because argument order does not matter.
    printf '%s\n' "$@" | LC_ALL=C sort | tr '\n' ' ' >>rerun.log
    echo >>rerun.log
    exit "${GH_STUB_RERUN_RC:-0}"
fi

[[ "${1:-}" == "api" ]] || unexpected "$*"
shift
path="" filter="" filtered=0 paginate=0 slurp=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --paginate) paginate=1 ;;
        --slurp) slurp=1 ;;
        --jq|-q) filtered=1; filter="${2:-}"; shift ;;
        --jq=*) filtered=1; filter="${1#--jq=}" ;;
        -H|--header) shift ;;
        -X|--method) [[ "${2:-}" == "GET" ]] || unexpected "api $1 ${2:-}"; shift ;;
        -*) unexpected "api $1" ;;
        *) [[ -z "$path" ]] || unexpected "api $path $1"; path="${1#/}" ;;
    esac
    shift
done

case "$path" in
    "$GH_STUB_RUN_PATH")
        endpoint=run
        pages=(run.json)
        ;;
    "$GH_STUB_RUN_PATH/jobs?per_page=100")
        endpoint=jobs
        pages=(jobs.1.json)
        [[ "$paginate" == 1 && -f jobs.2.json ]] && pages+=(jobs.2.json)
        ;;
    *) unexpected "api $path" ;;
esac

broken=""
[[ "${GH_STUB_BREAK:-}" == "$endpoint:"* ]] && broken="${GH_STUB_BREAK#*:}"
if [[ "$broken" == "error" ]]; then
    echo '{"message":"Server Error","status":"500"}'
    echo "gh: Server Error (HTTP 500)" >&2
    exit 1
fi

# Like the real gh, pages come out as one JSON document after another.
body() {
    case "$broken" in
        empty) ;;
        garbage) echo '<html>502 Bad Gateway</html>' ;;
        *) cat "${pages[@]}" ;;
    esac
}
rc=0
if [[ "$filtered" == 1 ]]; then
    [[ "$slurp" == 0 ]] || unexpected "api --slurp with --jq"
    body | jq -rc "$filter" || rc=$?
elif [[ "$slurp" == 1 ]]; then
    body | jq -sc . || rc=$?
else
    body
fi
if [[ "$broken" == "partial" ]]; then
    echo "gh: Server Error (HTTP 500)" >&2
    rc=1
fi
exit "$rc"
STUB
chmod +x "$ROOT/stub-bin/gh"

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# job <name> <conclusion> <runner_id> <step-count>
job() {
    local steps="" i
    for ((i = 1; i <= $4; i++)); do
        steps+="${steps:+,}{\"number\":$i,\"name\":\"step $i\",\"status\":\"completed\"}"
    done
    printf '{"name":"%s","status":"completed","conclusion":"%s","runner_id":%s,"steps":[%s]}' \
        "$1" "$2" "$3" "$steps"
}

UNACQUIRED="$(job "Miri (macos-26)" cancelled 0 0)"
PASSED="$(job "TSAN" success 1041 14)"
FAILED="$(job "Soak (macos-26)" failure 1042 11)"

# set_run <attempt> <status> <conclusion|null>
set_run() {
    local conclusion="\"$3\""
    [[ "$3" == "null" ]] && conclusion=null
    printf '{"id":%s,"name":"Nightly","run_attempt":%s,"status":"%s","conclusion":%s}\n' \
        "$RUN_ID" "$1" "$2" "$conclusion" >"$DIR/run.json"
}

# set_jobs <page> <job-json>...
set_jobs() {
    local page="$1" IFS=,
    shift
    printf '{"total_count":%d,"jobs":[%s]}\n' "$#" "$*" >"$DIR/jobs.$page.json"
}

# Every case starts from a run that should be rerun and changes one thing.
new_case() {
    DIR="$ROOT/cases/$1"
    mkdir -p "$DIR"
    set_run 1 completed failure
    set_jobs 1 "$UNACQUIRED" "$PASSED" "$PASSED"
}

# Sets RC and OUT (stdout and stderr together). GH_REPO comes from
# REPO_VALUE; "unset" removes it.
REPO_VALUE="$REPO"
run_script() {
    RC=0
    (
        export PATH="$ROOT/stub-bin:$PATH"
        export GH_STUB_DIR="$DIR" GH_STUB_RUN_PATH="$RUN_PATH"
        # No usable login, should the stub ever be bypassed.
        export GH_TOKEN="stub" GH_CONFIG_DIR="$ROOT/gh-config"
        # Always set on Actions; it must not stand in for GH_REPO.
        export GITHUB_REPOSITORY="$REPO"
        export GH_REPO="$REPO_VALUE"
        [[ "$REPO_VALUE" != "unset" ]] || unset GH_REPO
        bash "$SCRIPT" "$@"
    ) >"$ROOT/out" 2>&1 || RC=$?
    OUT="$(cat "$ROOT/out")"
}

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------

rerun_count() {
    if [[ -f "$DIR/rerun.log" ]]; then
        wc -l <"$DIR/rerun.log" | tr -d ' '
    else
        echo 0
    fi
}

assert_only_contract_calls() {
    if [[ -f "$DIR/unexpected.log" ]]; then
        fail "$1: gh call outside the contract: $(cat "$DIR/unexpected.log")"
    fi
}

assert_reran() {
    assert_exit_code "$RC" 0 "$1: succeeds"
    assert_eq "$(rerun_count)" 1 "$1: reruns exactly once"
    assert_eq "$(cat "$DIR/rerun.log" 2>/dev/null || true)" "--failed --repo $RUN_ID $REPO " \
        "$1: reruns the failed jobs of this run"
    assert_only_contract_calls "$1"
}

# The run must have been read, or a script that does nothing would pass.
assert_left_alone() {
    local calls
    calls="$(cat "$DIR/calls.log" 2>/dev/null || true)"
    assert_exit_code "$RC" 0 "$1: succeeds"
    assert_eq "$(rerun_count)" 0 "$1: no rerun"
    assert_contains "$calls" "$RUN_PATH" "$1: decided after reading the run"
    assert_only_contract_calls "$1"
}

assert_job_list_read() {
    local calls
    calls="$(cat "$DIR/calls.log" 2>/dev/null || true)"
    assert_contains "$calls" "$RUN_PATH/jobs?per_page=100" "$1: decided after reading the jobs"
}

lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# ---------------------------------------------------------------------------
# Reruns
# ---------------------------------------------------------------------------

case_rerun() {
    # Modelled on a real nightly.
    new_case one-unacquired
    run_script "$RUN_ID"
    assert_reran "cancelled without a runner, two passed"

    new_case null-runner
    set_jobs 1 "$PASSED" "$(job "Miri" failure null 0)"
    run_script "$RUN_ID"
    assert_reran "failure with a null runner_id"

    new_case several-unacquired
    set_jobs 1 "$UNACQUIRED" "$(job "Fuzz" failure 0 0)" "$PASSED" \
        "$(job "Notify" skipped 0 0)" "$(job "Lint" neutral 1043 3)"
    run_script "$RUN_ID"
    assert_reran "two without a runner, others passed, skipped or neutral"

    new_case second-attempt
    set_run 2 completed failure
    run_script "$RUN_ID"
    assert_reran "attempt 2"

    new_case unacquired-on-page-two
    set_jobs 1 "$PASSED" "$PASSED"
    set_jobs 2 "$UNACQUIRED"
    run_script "$RUN_ID"
    assert_reran "job without a runner on page 2"
}

# ---------------------------------------------------------------------------
# Leaves the run alone
# ---------------------------------------------------------------------------

case_real_failure() {
    # Modelled on a real nightly.
    new_case three-real-failures
    set_jobs 1 "$FAILED" "$(job "TSAN" failure 1044 16)" "$(job "Miri" failure 1045 16)"
    run_script "$RUN_ID"
    assert_left_alone "three real failures"
    assert_job_list_read "three real failures"

    new_case failure-beside-unacquired
    set_jobs 1 "$UNACQUIRED" "$PASSED" "$FAILED"
    run_script "$RUN_ID"
    assert_left_alone "real failure beside a job without a runner"
    assert_job_list_read "real failure beside a job without a runner"
    assert_contains "$(lowercase "$OUT")" "fail" "real failure beside a job without a runner: says so"

    new_case failure-on-page-two
    set_jobs 2 "$FAILED"
    run_script "$RUN_ID"
    assert_left_alone "real failure on page 2"
    assert_job_list_read "real failure on page 2"
}

# Anything unsuccessful that is not exactly "no runner, no steps" blocks.
case_other_unsuccessful_jobs() {
    local spec conclusion runner steps label
    for spec in "timed_out 1046 9" "cancelled 1047 5" "failure 1048 0" "failure 0 4"; do
        read -r conclusion runner steps <<<"$spec"
        label="$conclusion, runner_id $runner, $steps steps"
        new_case "beside-$conclusion-$runner-$steps"
        set_jobs 1 "$UNACQUIRED" "$(job "Bench" "$conclusion" "$runner" "$steps")"
        run_script "$RUN_ID"
        assert_left_alone "$label"
        assert_job_list_read "$label"
    done
}

case_nothing_unacquired() {
    # A skipped job has no runner and no steps either.
    new_case skipped-only
    set_jobs 1 "$PASSED" "$(job "Notify" skipped 0 0)"
    run_script "$RUN_ID"
    assert_left_alone "passed and skipped jobs only"

    new_case no-jobs
    set_jobs 1
    run_script "$RUN_ID"
    assert_left_alone "no jobs at all"
}

case_run_state() {
    local spec attempt status conclusion
    # A cancelled run was stopped by someone, so it stays stopped.
    for spec in "3 completed failure" "10 completed failure" \
        "1 in_progress null" "1 queued null" \
        "1 completed success" "1 completed cancelled"; do
        read -r attempt status conclusion <<<"$spec"
        new_case "state-$attempt-$status-$conclusion"
        set_run "$attempt" "$status" "$conclusion"
        run_script "$RUN_ID"
        assert_left_alone "attempt $attempt, $status, conclusion $conclusion"
    done
}

case_dry_run() {
    new_case dry-run
    run_script --dry-run "$RUN_ID"
    assert_left_alone "--dry-run"
    assert_contains "$(lowercase "$OUT")" "rerun" "--dry-run: says what it would do"
    local would="$OUT"

    new_case dry-run-real-failure
    set_jobs 1 "$UNACQUIRED" "$FAILED"
    run_script --dry-run "$RUN_ID"
    assert_left_alone "--dry-run with a real failure"
    assert_ne "$OUT" "$would" "--dry-run: output depends on the decision"
}

# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------

case_api_failures() {
    local endpoint how
    for endpoint in run jobs; do
        for how in error empty garbage partial; do
            new_case "api-$endpoint-$how"
            export GH_STUB_BREAK="$endpoint:$how"
            run_script "$RUN_ID"
            unset GH_STUB_BREAK
            assert_ne "$RC" 0 "gh api $endpoint, $how: exits non-zero"
            assert_eq "$(rerun_count)" 0 "gh api $endpoint, $how: no rerun"
            assert_only_contract_calls "gh api $endpoint, $how"
        done
    done
}

case_rerun_fails() {
    new_case rerun-fails
    export GH_STUB_RERUN_RC=1
    run_script "$RUN_ID"
    unset GH_STUB_RERUN_RC
    assert_ne "$RC" 0 "gh run rerun fails: exits non-zero"
    assert_ne "$(rerun_count)" 0 "gh run rerun fails: it was tried"
}

assert_usage_error() {
    assert_exit_code "$RC" 2 "$1"
    assert_file_missing "$DIR/calls.log" "$1: no gh calls"
}

case_usage_errors() {
    local bad
    new_case usage
    run_script
    assert_usage_error "no run id"
    run_script --dry-run
    assert_usage_error "--dry-run without a run id"
    for bad in "" abc 12a "12 34"; do
        run_script "$bad"
        assert_usage_error "run id '$bad'"
    done

    for REPO_VALUE in unset ""; do
        run_script "$RUN_ID"
        assert_usage_error "GH_REPO '$REPO_VALUE'"
    done
    REPO_VALUE="$REPO"
}

case_rerun
case_real_failure
case_other_unsuccessful_jobs
case_nothing_unacquired
case_run_state
case_dry_run
case_api_failures
case_rerun_fails
case_usage_errors

test_end

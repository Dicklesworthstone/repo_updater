#!/usr/bin/env bash
#
# Integration tests: Review orchestration (bd-i99q)
#
# Exercises ru review end-to-end with mocked dependencies and injected
# session completion so the orchestration loop can terminate deterministically.
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC2317  # Functions called indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source the E2E framework (test isolation + assertions)
source "$SCRIPT_DIR/test_e2e_framework.sh"
source_ru_function "local_driver_publish_turn"
source_ru_function "local_driver_publish_exit"

#------------------------------------------------------------------------------
# Helpers
#------------------------------------------------------------------------------

REVIEW_REPO_NAMES=()
REVIEW_REPO_SPECS=()

require_tools() {
    if ! command -v git &>/dev/null; then
        skip_test "git not available"
        return 1
    fi
    if ! command -v jq &>/dev/null; then
        skip_test "jq not available"
        return 1
    fi
    return 0
}

build_repo_specs() {
    local count="$1"
    REVIEW_REPO_NAMES=()
    REVIEW_REPO_SPECS=()

    local i
    for ((i=0; i<count; i++)); do
        local repo="repo${i}"
        REVIEW_REPO_NAMES+=("$repo")
        REVIEW_REPO_SPECS+=("owner/$repo")
    done
}

create_repo() {
    local repo_name="$1"
    local repo_path="$RU_PROJECTS_DIR/$repo_name"

    mkdir -p "$repo_path"
    git -C "$repo_path" init >/dev/null 2>&1
    git -C "$repo_path" config user.email "test@test.com"
    git -C "$repo_path" config user.name "Test User"

    printf 'hello %s\n' "$repo_name" > "$repo_path/README.md"
    git -C "$repo_path" add README.md >/dev/null 2>&1
    git -C "$repo_path" commit -m "init" >/dev/null 2>&1
    git -C "$repo_path" branch -M main >/dev/null 2>&1 || true
}

create_review_repos() {
    local name
    for name in "${REVIEW_REPO_NAMES[@]}"; do
        create_repo "$name"
    done
}

write_repo_list() {
    local list_file="$RU_CONFIG_DIR/repos.d/public.txt"
    mkdir -p "$(dirname "$list_file")"
    printf '%s\n' "${REVIEW_REPO_SPECS[@]}" > "$list_file"
}

setup_integration_env() {
    local repo_count="$1"

    e2e_setup
    export RU_STATE_DIR="$E2E_TEMP_DIR/state/ru"
    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"

    e2e_init_ru
    build_repo_specs "$repo_count"
    create_review_repos
    write_repo_list

    e2e_create_mock_gh 0 "$(e2e_graphql_response_with_items "$repo_count")"
    e2e_create_mock_ntm "ok"
}

wait_for_file() {
    local file="$1"
    local timeout="${2:-10}"
    local start
    start=$(date +%s)

    while [[ ! -f "$file" ]]; do
        if (( $(date +%s) - start >= timeout )); then
            return 1
        fi
        sleep 0.2
    done
    return 0
}

wait_for_pid_exit() {
    local pid="$1"
    local timeout="${2:-20}"
    local start
    start=$(date +%s)

    while kill -0 "$pid" 2>/dev/null; do
        if (( $(date +%s) - start >= timeout )); then
            log_warn "Timeout waiting for PID $pid"
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
    done

    wait "$pid"
    return $?
}

wait_for_mapping() {
    local file="$1" count="${2:-1}" timeout="${3:-10}" start
    start=$(date +%s)
    while ! jq -e --argjson count "$count" 'type == "object" and length >= $count and all(.[]; (.worktree_path | type == "string" and length > 0))' "$file" >/dev/null 2>&1; do
        if (( $(date +%s) - start >= timeout )); then
            return 1
        fi
        sleep 0.2
    done
}

get_run_id() {
    local info_file="$1"
    if command -v jq &>/dev/null; then
        jq -r '.run_id // empty' "$info_file" 2>/dev/null
    else
        sed -n 's/.*"run_id":"\([^"]*\)".*/\1/p' "$info_file" | head -n 1
    fi
}

inject_plan_files() {
    local run_id="$1"
    local result_mode="${2:-complete}"
    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    local repo_id wt_path attempt

    case "$result_mode" in
        complete|empty|incomplete) ;;
        *) return 1 ;;
    esac

    for repo_id in "${REVIEW_REPO_SPECS[@]}"; do
        wt_path=$(jq -r --arg repo "$repo_id" '.[$repo].worktree_path // empty' "$mapping_file" 2>/dev/null)
        if [[ -n "$wt_path" ]]; then
            # Model the provider only after this repository is admitted. A
            # queued repository has no live attempt to receive a plan yet.
            wait_for_file "$wt_path/.ru/session.state" 15 || continue
            mkdir -p "$wt_path/.ru"
            # Return an explicit decision for each issue and PR supplied by
            # the discovery fixture, bound to the host's saved Git identity.
            jq -n --arg result_mode "$result_mode" \
                --argjson discovered "$(e2e_graphql_repo_with_items "$repo_id")" \
                --argjson mapping "$(jq --arg repo "$repo_id" '.[$repo]' "$mapping_file")" '
                [($discovered.issues.nodes[] | {type:"issue",number,title}),
                 ($discovered.pullRequests.nodes[] | {type:"pr",number,title})] |
                map(. + {priority:"normal",decision:"skip",notes:"Controlled review found no changes required."}) as $items |
                {schema_version:1,run_id:$mapping.run_id,repo:$mapping.repo,worktree_path:$mapping.worktree_path,
                 items:(if $result_mode == "empty" then [] elif $result_mode == "incomplete" then $items[:1] else $items end),
                 git:{branch:$mapping.branch,base_ref:$mapping.base_ref,base_sha:$mapping.base_sha,commits:[]},
                 metadata:{started_at:"2026-10-13T10:00:00Z",completed_at:"2026-10-13T10:01:00Z",model:"controlled",driver:"local"}}
            ' > "$wt_path/.ru/review-plan.json" || return 1
            printf '{"type":"result","status":"success"}\n' > "$wt_path/.ru/session.log"
            # Match the real runner's attempt-bound completion before
            # atomically publishing the shared diagnostic exit marker.
            attempt=$(jq -r .attempt_dir "$wt_path/.ru/session.state") || return 1
            local_driver_publish_turn "$attempt" 1 complete "" &&
                local_driver_publish_exit "$attempt" 0 || return 1
            printf '0\n' > "$wt_path/.ru/session.exit.tmp" &&
                mv -- "$wt_path/.ru/session.exit.tmp" "$wt_path/.ru/session.exit" || return 1
        fi
    done
}

start_review_background() {
    local stdout_file="$E2E_LOG_DIR/ru_stdout.txt"
    local stderr_file="$E2E_LOG_DIR/ru_stderr.txt"

    "$E2E_RU_SCRIPT" review "$@" >"$stdout_file" 2>"$stderr_file" &
    REVIEW_PID=$!
}

#------------------------------------------------------------------------------
# Tests
#------------------------------------------------------------------------------

test_integration_review_plan_completes() {
    local test_name="integration: review plan completes"
    log_test_start "$test_name"

    if ! require_tools; then
        log_test_pass "$test_name"
        return 0
    fi

    setup_integration_env 2

    start_review_background --mode=local --parallel=1

    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_file "$info_file" 10 || true
    assert_file_exists "$info_file" "lock info created"

    local run_id
    run_id=$(get_run_id "$info_file")
    assert_not_empty "$run_id" "captured run id"

    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping "$mapping_file" 2 10 || true
    assert_file_exists "$mapping_file" "worktree mapping created"

    inject_plan_files "$run_id"

    local exit_code=0
    wait_for_pid_exit "$REVIEW_PID" 25 || exit_code=$?
    assert_equals "0" "$exit_code" "review exits cleanly"

    local state_file="$RU_STATE_DIR/review/review-state.json"
    local completed
    completed=$(jq -r '[.repos | to_entries[] | select(.value.status == "completed")] | length' "$state_file" 2>/dev/null || echo "0")
    assert_equals "2" "$completed" "all repos completed"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_integration_review_max_repos_budget() {
    local test_name="integration: max-repos budget"
    log_test_start "$test_name"

    if ! require_tools; then
        log_test_pass "$test_name"
        return 0
    fi

    setup_integration_env 3

    start_review_background --mode=local --parallel=1 --max-repos=1

    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_file "$info_file" 10 || true
    assert_file_exists "$info_file" "lock info created"

    local run_id
    run_id=$(get_run_id "$info_file")
    assert_not_empty "$run_id" "captured run id"

    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping "$mapping_file" 1 10 || true
    assert_file_exists "$mapping_file" "worktree mapping created"

    inject_plan_files "$run_id"

    local exit_code=0
    wait_for_pid_exit "$REVIEW_PID" 25 || exit_code=$?
    assert_equals "0" "$exit_code" "review exits cleanly"

    local state_file="$RU_STATE_DIR/review/review-state.json"
    local completed
    completed=$(jq -r '[.repos | to_entries[] | select(.value.status == "completed")] | length' "$state_file" 2>/dev/null || echo "0")
    assert_equals "1" "$completed" "max-repos enforced"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_integration_review_checkpoint_created_and_cleared() {
    local test_name="integration: checkpoint lifecycle"
    log_test_start "$test_name"

    if ! require_tools; then
        log_test_pass "$test_name"
        return 0
    fi

    setup_integration_env 1

    start_review_background --mode=local --parallel=1

    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_file "$info_file" 10 || true
    assert_file_exists "$info_file" "review acquired its lock before checkpoint observation"
    local run_id
    run_id=$(get_run_id "$info_file")
    assert_not_empty "$run_id" "checkpoint belongs to the observed run"

    # Checkpoint lifecycle begins after startup acquired the run lock. Keep
    # each existing bounded wait; this is not a ten-second startup benchmark.
    local checkpoint_file="$RU_STATE_DIR/review/review-checkpoint.json"
    wait_for_file "$checkpoint_file" 10 || true
    assert_file_exists "$checkpoint_file" "checkpoint created"
    assert_equals "$run_id" "$(jq -r '.run_id' "$checkpoint_file")" "checkpoint records the actual run"

    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping "$mapping_file" 1 10 || true

    inject_plan_files "$run_id"

    local exit_code=0
    wait_for_pid_exit "$REVIEW_PID" 25 || exit_code=$?
    assert_equals "0" "$exit_code" "review exits cleanly"

    assert_file_not_exists "$checkpoint_file" "checkpoint cleared on success"

    e2e_preserve_on_failure
    e2e_cleanup
    log_test_pass "$test_name"
}

test_integration_review_lock_released() {
    local test_name="integration: lock released after completion"
    log_test_start "$test_name"

    if ! require_tools; then
        log_test_pass "$test_name"
        return 0
    fi

    setup_integration_env 1

    start_review_background --mode=local --parallel=1

    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_file "$info_file" 10 || true
    assert_file_exists "$info_file" "lock info created"

    local run_id
    run_id=$(get_run_id "$info_file")

    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping "$mapping_file" 1 10 || true

    inject_plan_files "$run_id"

    local exit_code=0
    wait_for_pid_exit "$REVIEW_PID" 25 || exit_code=$?
    assert_equals "0" "$exit_code" "review exits cleanly"

    assert_file_not_exists "$info_file" "lock info removed"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_integration_review_session_ids_recorded() {
    local test_name="integration: session ids recorded"
    log_test_start "$test_name"

    if ! require_tools; then
        log_test_pass "$test_name"
        return 0
    fi

    setup_integration_env 1

    start_review_background --mode=local --parallel=1

    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_file "$info_file" 10 || true
    local run_id
    run_id=$(get_run_id "$info_file")
    assert_not_empty "$run_id" "captured run id"

    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping "$mapping_file" 1 10 || true

    inject_plan_files "$run_id"

    local exit_code=0
    wait_for_pid_exit "$REVIEW_PID" 25 || exit_code=$?
    assert_equals "0" "$exit_code" "review exits cleanly"

    local state_file="$RU_STATE_DIR/review/review-state.json"
    local expected_sid="ru-review-${run_id}-${REVIEW_REPO_SPECS[0]//\//-}"
    local actual_sid
    actual_sid=$(jq -r --arg repo "${REVIEW_REPO_SPECS[0]}" '.repos[$repo].session_id // empty' "$state_file" 2>/dev/null)
    assert_equals "$expected_sid" "$actual_sid" "session id recorded in state"

    e2e_cleanup
    log_test_pass "$test_name"
}

#------------------------------------------------------------------------------
# Test Runner
#------------------------------------------------------------------------------

review_completion_matches_process_exit() {
    local file="$1" expected="$2"
    jq -e -s --argjson expected "$expected" '
        length == 1 and (.[0] | .command == "review" and .output_format == "json" and
            .data.command == "review" and .data.exit_code == $expected and ._meta.exit_code == $expected)
    ' "$file" >/dev/null
}

test_integration_review_preparation_failure_is_not_success() {
    require_tools || return 0
    setup_integration_env 1
    printf 'owner/repo0@missing-review-pin\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    local rc=0 before
    before=$(git -C "$RU_PROJECTS_DIR/repo0" rev-parse HEAD)
    "$E2E_RU_SCRIPT" review --mode=local --plan --json --non-interactive > "$E2E_LOG_DIR/prepare-failed.stdout" 2> "$E2E_LOG_DIR/prepare-failed.stderr" || rc=$?
    assert_equals 1 "$rc" "Failed preparation propagates the actual orchestration exit"
    assert_equals 1 "$(jq -r '.data.exit_code' "$E2E_LOG_DIR/prepare-failed.stdout")" "Structured completion payload reports the same failure"
    assert_equals 1 "$(jq -r '._meta.exit_code' "$E2E_LOG_DIR/prepare-failed.stdout")" "Envelope metadata reports the same actual failure"
    assert_success "One normalized review result agrees with the actual process exit" \
        review_completion_matches_process_exit "$E2E_LOG_DIR/prepare-failed.stdout" "$rc"
    local mutation mutant_rc
    for mutation in payload metadata both command; do
        case "$mutation" in
            payload) jq '.data.exit_code = 0' "$E2E_LOG_DIR/prepare-failed.stdout" ;;
            metadata) jq '._meta.exit_code = 0' "$E2E_LOG_DIR/prepare-failed.stdout" ;;
            both) jq '.data.exit_code = 0 | ._meta.exit_code = 0' "$E2E_LOG_DIR/prepare-failed.stdout" ;;
            command) jq '.command = "sync"' "$E2E_LOG_DIR/prepare-failed.stdout" ;;
        esac > "$E2E_LOG_DIR/prepare-failed-$mutation.json" || return 1
        mutant_rc=0
        review_completion_matches_process_exit "$E2E_LOG_DIR/prepare-failed-$mutation.json" "$rc" \
            > "$E2E_LOG_DIR/prepare-failed-$mutation.check.stdout" \
            2> "$E2E_LOG_DIR/prepare-failed-$mutation.check.stderr" || mutant_rc=$?
        assert_equals 1 "$mutant_rc" "$mutation false-success or wrong-command control must be rejected"
    done
    assert_contains "$(cat "$E2E_LOG_DIR/prepare-failed.stderr")" 'Cannot resolve requested review pin' "Missing pin diagnostics remain visible"
    assert_equals "$before" "$(git -C "$RU_PROJECTS_DIR/repo0" rev-parse HEAD)" "Preparation failure preserves repository HEAD"
    assert_file_exists "$RU_STATE_DIR/review/review-checkpoint.json" "Failed orchestration retains resumable state"
    e2e_preserve_on_failure
    e2e_cleanup
}

test_integration_review_incomplete_results_are_rejected() {
    require_tools || return 0
    local result_mode run_id before exit_code expected_count wt_path

    for result_mode in empty incomplete; do
        setup_integration_env 1
        before=$(git -C "$RU_PROJECTS_DIR/repo0" rev-parse HEAD)
        start_review_background --mode=local --parallel=1

        local info_file="$RU_STATE_DIR/review.lock.info"
        wait_for_file "$info_file" 10 || true
        assert_file_exists "$info_file" "$result_mode result test observes an active review"
        run_id=$(get_run_id "$info_file")
        assert_not_empty "$run_id" "$result_mode result belongs to the observed run"

        local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
        wait_for_mapping "$mapping_file" 1 10 || true
        assert_file_exists "$mapping_file" "$result_mode result uses a prepared worktree"
        inject_plan_files "$run_id" "$result_mode"

        exit_code=0
        wait_for_pid_exit "$REVIEW_PID" 25 || exit_code=$?
        assert_equals 1 "$exit_code" "$result_mode review result fails the actual command"
        assert_contains "$(cat "$E2E_LOG_DIR/ru_stderr.txt")" \
            'Final plan does not cover the assigned review items' \
            "$result_mode result fails assigned-item validation"

        wt_path=$(jq -r '."owner/repo0".worktree_path' "$mapping_file")
        expected_count=0
        [[ "$result_mode" == incomplete ]] && expected_count=1
        assert_equals "$expected_count" "$(jq '.items | length' "$wt_path/.ru/review-plan.json")" \
            "$result_mode fixture omitted the intended assignments"
        assert_equals error "$(jq -r '.repos["owner/repo0"].status' "$RU_STATE_DIR/review/review-state.json")" \
            "$result_mode result is not recorded as completed"
        assert_success "$result_mode result remains pending for a later retry" \
            jq -e '.completed_repos == [] and (.pending_repos | index("owner/repo0") != null)' \
                "$RU_STATE_DIR/review/review-checkpoint.json"
        assert_equals "$before" "$(git -C "$RU_PROJECTS_DIR/repo0" rev-parse HEAD)" \
            "$result_mode result preserves repository HEAD"

        e2e_preserve_on_failure
        e2e_cleanup
    done
}

run_test test_integration_review_plan_completes
run_test test_integration_review_max_repos_budget
run_test test_integration_review_checkpoint_created_and_cleared
run_test test_integration_review_lock_released
run_test test_integration_review_session_ids_recorded
run_test test_integration_review_preparation_failure_is_not_success
run_test test_integration_review_incomplete_results_are_rejected

print_results

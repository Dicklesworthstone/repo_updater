#!/usr/bin/env bash
#------------------------------------------------------------------------------
# test_state_management.sh
# Unit tests for agent-sweep state management and resume functions
#------------------------------------------------------------------------------
# Tests: setup_agent_sweep_results, save_agent_sweep_state, load_agent_sweep_state
#        cleanup_agent_sweep_state, mark_repo_completed, filter_sweep_completed_repos
#        is_sweep_repo_completed, get_results_summary
#        Artifact capture integration tests
#
# shellcheck disable=SC2034  # Variables used by sourced functions

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
RU_SCRIPT="$PROJECT_ROOT/ru"

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Colors (disabled if stdout is not a terminal)
if [[ -t 1 ]]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    YELLOW='\033[1;33m'
    NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' NC=''
fi

# Stubs for logging functions (suppress output during tests)
log_warn() { :; }
log_error() { :; }
log_info() { :; }
log_verbose() { :; }
log_debug() { :; }

# Stub for ensure_dir
ensure_dir() { mkdir -p "$1" 2>/dev/null; }

# Stub for dir_lock_acquire (for backoff tests)
dir_lock_acquire() { mkdir "$1" 2>/dev/null; }
dir_lock_release() { rmdir "$1" 2>/dev/null; }

# Stub for format_duration
format_duration() { echo "${1}s"; }

# Globals needed by extracted functions
VERBOSE=false
LOG_LEVEL=0

# Portable alternative to head -n -N (BSD/macOS doesn't support negative counts)
drop_last_lines() {
    local n="${1:-1}"
    local input total keep
    input=$(cat)
    total=$(printf '%s\n' "$input" | wc -l | tr -d ' ')
    keep=$((total - n))
    [[ "$keep" -lt 1 ]] && return 0
    printf '%s\n' "$input" | head -n "$keep"
}

#------------------------------------------------------------------------------
# Extract required functions from ru
# Note: Use sed line ranges for functions with heredocs to avoid parse issues
#------------------------------------------------------------------------------
EXTRACT_FILE=$(mktemp)

# Extract array_contains
awk '/^array_contains\(\) \{/,/^}/' "$RU_SCRIPT" > "$EXTRACT_FILE"

# Extract run_with_input (ru's stdin helper, used by the functions below)
awk '/^_ru_input_bytes\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^run_with_input\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"

# Extract json functions
awk '/^json_get_field\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^json_escape\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"

# Extract result tracking globals
sed -n '/^# Global result tracking state/,/^# Initialize agent-sweep/p' "$RU_SCRIPT" | drop_last_lines 2 >> "$EXTRACT_FILE"

# Extract setup_agent_sweep_results function
awk '/^setup_agent_sweep_results\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"

# Extract get_results_summary function
awk '/^get_results_summary\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"

# Extract mark_repo_completed, is_sweep_repo_completed, filter_sweep_completed_repos
awk '/^mark_repo_completed\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^is_sweep_repo_completed\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^filter_sweep_completed_repos\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^record_repo_result\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^refresh_agent_sweep_progress\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^agent_sweep_all_repos_completed\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^write_result\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^stop_agent_sweep_workers\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"
awk '/^agent_sweep_handle_exit\(\) \{/,/^}/' "$RU_SCRIPT" >> "$EXTRACT_FILE"

# Extract artifact capture section
sed -n '/^# AGENT-SWEEP ARTIFACT CAPTURE/,/^# AGENT-SWEEP STATE PERSISTENCE/p' "$RU_SCRIPT" | drop_last_lines 3 >> "$EXTRACT_FILE"

# Extract state persistence functions using line numbers (heredocs break awk /^}/ pattern)
# save_agent_sweep_state: 1296-1361, load_agent_sweep_state: 1366-1430, cleanup_agent_sweep_state: 1433-1440
# Use grep to find line numbers dynamically
SAVE_START=$(grep -n '^save_agent_sweep_state() {' "$RU_SCRIPT" | cut -d: -f1)
LOAD_START=$(grep -n '^load_agent_sweep_state() {' "$RU_SCRIPT" | cut -d: -f1)
CLEANUP_START=$(grep -n '^cleanup_agent_sweep_state() {' "$RU_SCRIPT" | cut -d: -f1)
BACKOFF_START=$(grep -n '^# AGENT-SWEEP RATE LIMIT BACKOFF' "$RU_SCRIPT" | head -1 | cut -d: -f1)

if [[ -n "$SAVE_START" && -n "$LOAD_START" ]]; then
    sed -n "${SAVE_START},$((LOAD_START - 1))p" "$RU_SCRIPT" >> "$EXTRACT_FILE"
fi
if [[ -n "$LOAD_START" && -n "$CLEANUP_START" ]]; then
    sed -n "${LOAD_START},$((CLEANUP_START - 1))p" "$RU_SCRIPT" >> "$EXTRACT_FILE"
fi
if [[ -n "$CLEANUP_START" && -n "$BACKOFF_START" ]]; then
    sed -n "${CLEANUP_START},$((BACKOFF_START - 1))p" "$RU_SCRIPT" >> "$EXTRACT_FILE"
fi

# shellcheck disable=SC1090
source "$EXTRACT_FILE"
rm -f "$EXTRACT_FILE"

#------------------------------------------------------------------------------
# Test utilities
#------------------------------------------------------------------------------

setup_test_env() {
    TEST_TMP=$(mktemp -d)
    export XDG_STATE_HOME="$TEST_TMP/state"
    mkdir -p "$XDG_STATE_HOME"

    # Create test repo
    TEST_REPO="$TEST_TMP/test_repo"
    mkdir -p "$TEST_REPO"
    git -C "$TEST_REPO" init --quiet
    git -C "$TEST_REPO" config user.email "test@test.com"
    git -C "$TEST_REPO" config user.name "Test"
    echo "test" > "$TEST_REPO/file.txt"
    git -C "$TEST_REPO" add file.txt
    git -C "$TEST_REPO" commit -m "Initial commit" --quiet

    # Reset globals before each test
    RUN_ID=""
    RUN_ARTIFACTS_DIR=""
    AGENT_SWEEP_STATE_DIR=""
    COMPLETED_REPOS=()
    SWEEP_REPOS=()
    SWEEP_OPTIONS='{}'
    SWEEP_STATE_ACTIVE=false
    SWEEP_WORKER_PIDS=()
    SWEEP_SPAWNING_WORKERS=false
    SWEEP_CANCEL_FILE=""
    SWEEP_SUCCESS_COUNT=0
    SWEEP_FAIL_COUNT=0
    SWEEP_SKIP_COUNT=0
    SWEEP_WITH_RELEASE=false
    SWEEP_CURRENT_REPO=""
    SWEEP_CURRENT_PHASE=0
}

cleanup_test_env() {
    [[ -n "${TEST_TMP:-}" && -d "$TEST_TMP" ]] && rm -rf "$TEST_TMP"
}

assert_equals() {
    local expected="$1"
    local actual="$2"
    local msg="${3:-}"

    if [[ "$expected" == "$actual" ]]; then
        return 0
    else
        echo "  Expected: '$expected'"
        echo "  Actual:   '$actual'"
        [[ -n "$msg" ]] && echo "  Message:  $msg"
        return 1
    fi
}

assert_not_empty() {
    local value="$1"
    local msg="${2:-}"

    if [[ -n "$value" ]]; then
        return 0
    else
        echo "  Value was empty"
        [[ -n "$msg" ]] && echo "  Message:  $msg"
        return 1
    fi
}

assert_file_exists() {
    local file="$1"
    [[ -f "$file" ]] || {
        echo "  File not found: $file"
        return 1
    }
}

assert_file_contains() {
    local file="$1"
    local pattern="$2"

    grep -q "$pattern" "$file" 2>/dev/null || {
        echo "  Pattern not found: '$pattern'"
        echo "  In file: $file"
        return 1
    }
}

assert_dir_exists() {
    local dir="$1"
    [[ -d "$dir" ]] || {
        echo "  Directory not found: $dir"
        return 1
    }
}

run_test() {
    local test_name="$1"
    local test_func="$2"

    ((TESTS_RUN++))
    printf "  %-55s " "$test_name"

    setup_test_env

    # Run test directly (not in subshell) to preserve globals
    # Redirect output to a temp file to capture errors
    local output_file
    output_file=$(mktemp)

    local test_passed=true
    if ! $test_func > "$output_file" 2>&1; then
        test_passed=false
    fi

    if $test_passed; then
        echo -e "${GREEN}PASS${NC}"
        ((TESTS_PASSED++))
    else
        echo -e "${RED}FAIL${NC}"
        if [[ -s "$output_file" ]]; then
            sed 's/^/    /' "$output_file"
        fi
        ((TESTS_FAILED++))
    fi

    rm -f "$output_file"
    cleanup_test_env
}

#------------------------------------------------------------------------------
# Tests for setup_agent_sweep_results
#------------------------------------------------------------------------------

test_setup_creates_state_dir() {
    setup_agent_sweep_results 2>/dev/null

    assert_dir_exists "$AGENT_SWEEP_STATE_DIR"
}

test_setup_creates_run_id() {
    setup_agent_sweep_results 2>/dev/null

    assert_not_empty "$RUN_ID"
}

test_setup_run_id_format() {
    setup_agent_sweep_results 2>/dev/null

    # Format: YYYYMMDD-HHMMSS-PID
    [[ "$RUN_ID" =~ ^[0-9]{8}-[0-9]{6}-[0-9]+$ ]] || {
        echo "  RUN_ID format invalid: $RUN_ID"
        return 1
    }
}

test_setup_creates_artifacts_dir() {
    setup_agent_sweep_results 2>/dev/null

    assert_dir_exists "$RUN_ARTIFACTS_DIR"
}

test_setup_creates_locks_dir() {
    setup_agent_sweep_results 2>/dev/null

    assert_dir_exists "${AGENT_SWEEP_STATE_DIR}/locks"
}

test_setup_creates_results_file() {
    setup_agent_sweep_results 2>/dev/null

    assert_file_exists "$RESULTS_FILE"
}

test_setup_results_file_has_header() {
    setup_agent_sweep_results 2>/dev/null

    assert_file_contains "$RESULTS_FILE" '"type":"header"'
}

test_setup_resets_counters() {
    # Pre-set counters to verify reset
    SWEEP_SUCCESS_COUNT=5
    SWEEP_FAIL_COUNT=3
    SWEEP_SKIP_COUNT=2

    setup_agent_sweep_results 2>/dev/null

    assert_equals "0" "$SWEEP_SUCCESS_COUNT" && \
    assert_equals "0" "$SWEEP_FAIL_COUNT" && \
    assert_equals "0" "$SWEEP_SKIP_COUNT"
}

test_setup_resets_completed_repos() {
    COMPLETED_REPOS=("repo1" "repo2")

    setup_agent_sweep_results 2>/dev/null

    assert_equals "0" "${#COMPLETED_REPOS[@]}"
}

#------------------------------------------------------------------------------
# Tests for save_agent_sweep_state
#------------------------------------------------------------------------------

test_save_state_creates_file() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "in_progress"

    assert_file_exists "${AGENT_SWEEP_STATE_DIR}/state.json"
}

test_save_state_valid_json() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "in_progress"

    local state_file="${AGENT_SWEEP_STATE_DIR}/state.json"
    if command -v jq &>/dev/null; then
        jq . "$state_file" >/dev/null 2>&1 || {
            echo "  Invalid JSON in state file"
            return 1
        }
    fi
}

test_save_state_contains_run_id() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "in_progress"

    assert_file_contains "${AGENT_SWEEP_STATE_DIR}/state.json" "\"run_id\":"
}

test_save_state_contains_status() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "in_progress"

    assert_file_contains "${AGENT_SWEEP_STATE_DIR}/state.json" "\"status\": \"in_progress\""
}

test_save_state_contains_started_at() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "in_progress"

    assert_file_contains "${AGENT_SWEEP_STATE_DIR}/state.json" "\"started_at\":"
}

test_save_state_contains_completed_repos() {
    setup_agent_sweep_results 2>/dev/null
    record_repo_result "org/repo1" success
    record_repo_result "org/repo2" success

    save_agent_sweep_state "in_progress"

    assert_file_contains "${AGENT_SWEEP_STATE_DIR}/state.json" "repos_completed"
}

test_save_state_contains_counts() {
    setup_agent_sweep_results 2>/dev/null
    record_repo_result "org/success1" success
    record_repo_result "org/success2" success
    record_repo_result "org/success3" success
    record_repo_result "org/failed" failed
    record_repo_result "org/skipped1" skipped
    record_repo_result "org/skipped2" skipped

    save_agent_sweep_state "in_progress"

    assert_file_contains "${AGENT_SWEEP_STATE_DIR}/state.json" '"success_count": 3' && \
    assert_file_contains "${AGENT_SWEEP_STATE_DIR}/state.json" '"fail_count": 1' && \
    assert_file_contains "${AGENT_SWEEP_STATE_DIR}/state.json" '"skip_count": 2'
}

test_save_state_fails_without_init() {
    AGENT_SWEEP_STATE_DIR=""

    ! save_agent_sweep_state "in_progress" 2>/dev/null
}

test_save_state_atomic_write() {
    setup_agent_sweep_results 2>/dev/null

    # Verify no temp file left behind
    save_agent_sweep_state "in_progress"

    local tmp_files
    tmp_files=$(find "${AGENT_SWEEP_STATE_DIR}" -name "*.tmp.*" 2>/dev/null | wc -l | tr -d ' ')
    assert_equals "0" "$tmp_files" "No temp files should remain"
}

#------------------------------------------------------------------------------
# Tests for load_agent_sweep_state
#------------------------------------------------------------------------------

test_load_state_returns_false_no_file() {
    setup_agent_sweep_results 2>/dev/null

    ! load_agent_sweep_state 2>/dev/null
}

test_load_state_returns_false_no_init() {
    AGENT_SWEEP_STATE_DIR=""

    ! load_agent_sweep_state 2>/dev/null
}

test_load_state_restores_run_id() {
    setup_agent_sweep_results 2>/dev/null
    local original_run_id="$RUN_ID"

    save_agent_sweep_state "in_progress"

    # Reset and reload
    RUN_ID=""
    load_agent_sweep_state

    assert_equals "$original_run_id" "$RUN_ID"
}

test_load_state_restores_completed_repos() {
    setup_agent_sweep_results 2>/dev/null
    record_repo_result "org/repo1" success
    record_repo_result "org/repo2" success

    save_agent_sweep_state "in_progress"

    # Reset and reload
    COMPLETED_REPOS=()
    load_agent_sweep_state

    assert_equals "2" "${#COMPLETED_REPOS[@]}"
}

test_load_state_restores_counts() {
    setup_agent_sweep_results 2>/dev/null
    local i
    for i in 1 2 3 4 5; do record_repo_result "org/success$i" success; done
    record_repo_result "org/failed1" failed
    record_repo_result "org/failed2" failed
    record_repo_result "org/skipped" skipped

    save_agent_sweep_state "in_progress"

    # Reset and reload
    SWEEP_SUCCESS_COUNT=0
    SWEEP_FAIL_COUNT=0
    SWEEP_SKIP_COUNT=0
    load_agent_sweep_state

    assert_equals "5" "$SWEEP_SUCCESS_COUNT" && \
    assert_equals "2" "$SWEEP_FAIL_COUNT" && \
    assert_equals "1" "$SWEEP_SKIP_COUNT"
}

test_load_state_rejects_completed() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "completed"

    ! load_agent_sweep_state 2>/dev/null
}

test_load_state_accepts_interrupted() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "interrupted"

    load_agent_sweep_state
}

test_load_state_accepts_in_progress() {
    setup_agent_sweep_results 2>/dev/null

    save_agent_sweep_state "in_progress"

    load_agent_sweep_state
}

#------------------------------------------------------------------------------
# Tests for cleanup_agent_sweep_state
#------------------------------------------------------------------------------

test_cleanup_removes_state_file() {
    setup_agent_sweep_results 2>/dev/null
    save_agent_sweep_state "in_progress"

    cleanup_agent_sweep_state

    [[ ! -f "${AGENT_SWEEP_STATE_DIR}/state.json" ]]
}

test_cleanup_idempotent() {
    setup_agent_sweep_results 2>/dev/null

    # Should not fail even if no state file
    cleanup_agent_sweep_state
    cleanup_agent_sweep_state
}

test_cleanup_without_init() {
    AGENT_SWEEP_STATE_DIR=""

    # Should not fail
    cleanup_agent_sweep_state
}

#------------------------------------------------------------------------------
# Tests for mark_repo_completed
#------------------------------------------------------------------------------

test_mark_completed_adds_to_array() {
    COMPLETED_REPOS=()

    mark_repo_completed "org/repo1"

    assert_equals "1" "${#COMPLETED_REPOS[@]}"
}

test_mark_completed_multiple() {
    COMPLETED_REPOS=()

    mark_repo_completed "org/repo1"
    mark_repo_completed "org/repo2"
    mark_repo_completed "org/repo3"

    assert_equals "3" "${#COMPLETED_REPOS[@]}"
}

test_mark_completed_increments_success() {
    COMPLETED_REPOS=()
    SWEEP_SUCCESS_COUNT=0

    mark_repo_completed "org/repo1" "success"

    assert_equals "1" "$SWEEP_SUCCESS_COUNT"
}

test_mark_completed_increments_failed() {
    COMPLETED_REPOS=()
    SWEEP_FAIL_COUNT=0

    mark_repo_completed "org/repo1" "failed"

    assert_equals "1" "$SWEEP_FAIL_COUNT" &&
    assert_equals "0" "${#COMPLETED_REPOS[@]}" "Failed work remains eligible for retry"
}

test_mark_completed_increments_skipped() {
    COMPLETED_REPOS=()
    SWEEP_SKIP_COUNT=0

    mark_repo_completed "org/repo1" "skipped"

    assert_equals "1" "$SWEEP_SKIP_COUNT" &&
    assert_equals "0" "${#COMPLETED_REPOS[@]}" "Skipped work is not a successful completion"
}

test_mark_completed_defaults_success() {
    COMPLETED_REPOS=()
    SWEEP_SUCCESS_COUNT=0

    mark_repo_completed "org/repo1"

    assert_equals "1" "$SWEEP_SUCCESS_COUNT"
}

test_mark_completed_fails_empty() {
    ! mark_repo_completed ""
}

#------------------------------------------------------------------------------
# Tests for is_sweep_repo_completed
#------------------------------------------------------------------------------

test_is_completed_true() {
    COMPLETED_REPOS=("org/repo1" "org/repo2")

    is_sweep_repo_completed "org/repo1"
}

test_is_completed_false() {
    COMPLETED_REPOS=("org/repo1")

    ! is_sweep_repo_completed "org/repo2"
}

test_is_completed_empty_array() {
    COMPLETED_REPOS=()

    ! is_sweep_repo_completed "org/repo1"
}

#------------------------------------------------------------------------------
# Tests for filter_sweep_completed_repos
#------------------------------------------------------------------------------

test_filter_removes_completed() {
    COMPLETED_REPOS=("org/repo1" "org/repo3")
    local repos=("org/repo1" "org/repo2" "org/repo3" "org/repo4")

    filter_sweep_completed_repos repos

    assert_equals "2" "${#repos[@]}"
}

test_filter_preserves_uncompleted() {
    COMPLETED_REPOS=("org/repo1")
    local repos=("org/repo1" "org/repo2")

    filter_sweep_completed_repos repos

    [[ "${repos[0]}" == "org/repo2" ]]
}

test_filter_empty_completed() {
    COMPLETED_REPOS=()
    local repos=("org/repo1" "org/repo2")

    filter_sweep_completed_repos repos

    assert_equals "2" "${#repos[@]}"
}

test_filter_all_completed() {
    COMPLETED_REPOS=("org/repo1" "org/repo2")
    local repos=("org/repo1" "org/repo2")

    filter_sweep_completed_repos repos

    assert_equals "0" "${#repos[@]}"
}

#------------------------------------------------------------------------------
# Tests for artifact capture integration
#------------------------------------------------------------------------------

test_artifacts_dir_per_repo() {
    setup_agent_sweep_results 2>/dev/null

    local artifact_dir
    artifact_dir=$(setup_repo_artifact_dir "$TEST_REPO")

    assert_dir_exists "$artifact_dir"
}

test_artifacts_git_before_captured() {
    setup_agent_sweep_results 2>/dev/null
    local artifact_dir
    artifact_dir=$(setup_repo_artifact_dir "$TEST_REPO")

    capture_git_state "$TEST_REPO" "${artifact_dir}/git_before.txt"

    assert_file_exists "${artifact_dir}/git_before.txt"
    assert_file_contains "${artifact_dir}/git_before.txt" "git status"
}

test_artifacts_git_after_captured() {
    setup_agent_sweep_results 2>/dev/null
    local artifact_dir
    artifact_dir=$(setup_repo_artifact_dir "$TEST_REPO")

    # Make a change
    echo "modified" >> "$TEST_REPO/file.txt"

    capture_git_state "$TEST_REPO" "${artifact_dir}/git_after.txt"

    assert_file_exists "${artifact_dir}/git_after.txt"
}

test_artifacts_activity_log() {
    setup_agent_sweep_results 2>/dev/null

    log_activity_snapshot "$TEST_REPO" "phase1" "started"
    log_activity_snapshot "$TEST_REPO" "phase1" "completed"

    local artifact_dir
    artifact_dir=$(setup_repo_artifact_dir "$TEST_REPO")

    assert_file_exists "${artifact_dir}/activity.ndjson"

    local lines
    lines=$(wc -l < "${artifact_dir}/activity.ndjson" | tr -d ' ')
    assert_equals "2" "$lines"
}

test_artifacts_plan_json_captured() {
    setup_agent_sweep_results 2>/dev/null

    capture_plan_json "$TEST_REPO" "commit" '{"commits":[{"message":"test"}]}'

    local artifact_dir
    artifact_dir=$(setup_repo_artifact_dir "$TEST_REPO")

    assert_file_exists "${artifact_dir}/commit_plan.json"
    assert_file_contains "${artifact_dir}/commit_plan.json" "commits"
}

#------------------------------------------------------------------------------
# Tests for resume workflow
#------------------------------------------------------------------------------

# Real refs, index, hooks and remote URLs exercise persisted recovery evidence.
test_workflow_receipt_identity() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    RUN_ID=test-run
    RUN_ARTIFACTS_DIR="$TEST_TMP/run"
    mkdir -p "$RUN_ARTIFACTS_DIR" || return 1
    local key head ref dir workflow_receipt workflow_state original
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    load_repo_agent_config "$TEST_REPO" || return 1
    key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    dir=$(setup_repo_artifact_dir "$TEST_REPO") || return 1
    head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1
    ref=$(git -C "$TEST_REPO" symbolic-ref HEAD) || return 1
    git -C "$TEST_REPO" update-ref "refs/agent-sweep/pre-run-$RUN_ID-$key" "$head" || return 1
    git -C "$TEST_REPO" remote add origin "$TEST_TMP/receiver A" || return 1
    local direct_hook="$TEST_REPO/.git/local-post-hook"
    printf '#!/bin/sh\nexit 0\n' > "$direct_hook" && chmod +x "$direct_hook" || return 1
    AGENT_SWEEP_POST_HOOK="./.git/local-post-hook --release"
    workflow_receipt="$dir/workflow.json"
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_update '.phase = "commit_applying" | .commit_plan = $p' --arg p '{"commits":[]}' || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    jq -e '.phase == "commit_applying" and .commit_plan == "{\"commits\":[]}"' "$workflow_receipt" >/dev/null || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1

    echo staged >> "$TEST_REPO/file.txt" || return 1
    git -C "$TEST_REPO" add file.txt || return 1
    if sweep_receipt_require_clean "$TEST_REPO" "$head"; then return 1; fi
    git -C "$TEST_REPO" diff --cached --quiet && return 1
    git -C "$TEST_REPO" checkout -q HEAD -- file.txt || return 1
    git -C "$TEST_REPO" update-index --assume-unchanged file.txt || return 1
    echo hidden >> "$TEST_REPO/file.txt" || return 1
    if sweep_receipt_require_clean "$TEST_REPO" "$head"; then return 1; fi
    git -C "$TEST_REPO" update-index --no-assume-unchanged file.txt || return 1
    git -C "$TEST_REPO" checkout -q HEAD -- file.txt || return 1
    git -C "$TEST_REPO" checkout -qb other-branch || return 1
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    git -C "$TEST_REPO" checkout -q "${ref#refs/heads/}" || return 1

    git -C "$TEST_REPO" remote set-url --push origin "$TEST_TMP/receiver B" || return 1
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    git -C "$TEST_REPO" config --unset-all remote.origin.pushurl || return 1
    printf '#!/bin/sh\nexit 2\n' > "$direct_hook" || return 1
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    printf '#!/bin/sh\nexit 0\n' > "$direct_hook" || return 1
    AGENT_SWEEP_SECRET_SCAN=block
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    AGENT_SWEEP_SECRET_SCAN=warn
    local hook="$TEST_REPO/.git/hooks/pre-commit"
    printf '#!/bin/sh\nexit 0\n' > "$hook" && chmod +x "$hook" || return 1
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    chmod -x "$hook" || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1

    original=$(cat "$workflow_receipt") || return 1
    (write_json_atomic() { return 1; }; sweep_receipt_update '.phase = "complete"') && return 1
    [[ "$(cat "$workflow_receipt")" == "$original" ]] || return 1
    printf '%s' "$original" | jq '.phase = "complete"' > "$workflow_receipt" || return 1
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    if sweep_receipt_check_target demo/example different-key; then return 1; fi
    mv "$workflow_receipt" "$dir/retained.json" || return 1
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    return 0
)

test_workflow_receipt_shell_hook_identity() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    local AGENT_SWEEP_PRE_HOOK='' AGENT_SWEEP_POST_HOOK=''
    load_repo_agent_config "$TEST_REPO" || return 1
    local key head dir hook_command hook_setting case_number=0 recorded
    local workflow_receipt workflow_state
    local script="$TEST_REPO/.git/recovery-hook.sh" bash_path
    local -a hook_args=()
    bash_path=$(command -v bash) || return 1
    key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1

    # These scripts are intentionally outside the worktree and not executable.
    # The real interpreter still runs them; Git cleanliness cannot bind them.
    for hook_setting in AGENT_SWEEP_PRE_HOOK AGENT_SWEEP_POST_HOOK; do
        for hook_command in 'bash .git/recovery-hook.sh' \
            'sh -eu -- .git/recovery-hook.sh' \
            'bash --noprofile --norc -o errexit -- .git/recovery-hook.sh' \
            "$bash_path -euo pipefail .git/recovery-hook.sh"; do
            case_number=$((case_number + 1))
            RUN_ID="shell-hook-$case_number"
            RUN_ARTIFACTS_DIR="$TEST_TMP/$RUN_ID"
            mkdir -p "$RUN_ARTIFACTS_DIR" || return 1
            AGENT_SWEEP_PRE_HOOK=''
            AGENT_SWEEP_POST_HOOK=''
            printf -v "$hook_setting" '%s' "$hook_command"
            printf '#!/usr/bin/env bash\nexit 0\n' > "$script" || return 1
            [[ ! -x "$script" ]] || return 1
            IFS=$' \t' read -r -a hook_args < <(printf '%s\n' "$hook_command")
            (cd "$TEST_REPO" && "${hook_args[@]}") || return 1
            git -C "$TEST_REPO" update-ref "refs/agent-sweep/pre-run-$RUN_ID-$key" "$head" || return 1
            dir=$(setup_repo_artifact_dir "$TEST_REPO") || return 1
            workflow_receipt="$dir/workflow.json"
            sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
            sweep_receipt_update '.phase = "commit_done" | .commit_head = $head' --arg head "$head" || return 1
            sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1
            recorded=$(cat "$workflow_receipt") || return 1

            printf '#!/usr/bin/env bash\nexit 7\n' > "$script" || return 1
            [[ -z "$(git -C "$TEST_REPO" status --porcelain --untracked-files=all)" ]] || return 1
            if sweep_receipt_require_clean "$TEST_REPO" "$head"; then
                printf 'Changed script still authorized mutation: %s\n' "$hook_command"
                return 1
            fi
            if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then
                printf 'Changed script still reopened the receipt: %s\n' "$hook_command"
                return 1
            fi
            [[ "$(cat "$workflow_receipt")" == "$recorded" ]] || return 1
            [[ "$(git -C "$TEST_REPO" rev-parse HEAD)" == "$head" ]] || return 1
            printf '#!/usr/bin/env bash\nexit 0\n' > "$script" || return 1
            sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
            sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1
        done
    done

    # Unsupported shell grammar remains unevaluated during identity inspection.
    AGENT_SWEEP_PRE_HOOK=''
    printf -v AGENT_SWEEP_POST_HOOK 'bash $(touch %s)' "$TEST_TMP/unexpected-hook-evaluation"
    sweep_policy_identity "$TEST_REPO" >/dev/null || return 1
    [[ ! -e "$TEST_TMP/unexpected-hook-evaluation" ]]
)

test_workflow_receipt_quoted_hook_identity() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    load_repo_agent_config "$TEST_REPO" || return 1
    # Use an ignored script with a space, a dollar sign and a semicolon.
    # Its bytes can change without disturbing HEAD or showing up in git status.
    local script="$TEST_REPO/.git/check \$file; now"
    local hook key head dir recorded workflow_receipt workflow_state
    local version1='#!/bin/sh
exit 0' version2='#!/bin/sh
exit 9'
    printf '%s\n' "$version1" > "$script" && chmod +x "$script" || return 1
    key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1
    RUN_ID=quoted-hook
    RUN_ARTIFACTS_DIR="$TEST_TMP/$RUN_ID"
    mkdir -p "$RUN_ARTIFACTS_DIR" || return 1
    git -C "$TEST_REPO" update-ref "refs/agent-sweep/pre-run-$RUN_ID-$key" "$head" || return 1
    dir=$(setup_repo_artifact_dir "$TEST_REPO") || return 1
    workflow_receipt="$dir/workflow.json"
    AGENT_SWEEP_POST_HOOK="env bash -eu -- '.git/check \$file; now' >/dev/null"
    (cd "$TEST_REPO" && eval "$AGENT_SWEEP_POST_HOOK") || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_update '.phase="commit_done" | .commit_head=$head' --arg head "$head" || return 1
    recorded=$(cat "$workflow_receipt") || return 1
    printf '%s\n' "$version2" > "$script" || return 1
    if sweep_receipt_require_clean "$TEST_REPO" "$head" ||
       sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then
        echo 'Wrapped, quoted hook changed without invalidating the workflow'
        return 1
    fi
    [[ "$(cat "$workflow_receipt")" == "$recorded" ]] || return 1
    printf '%s\n' "$version1" > "$script" || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1

    # Every spelling denotes the same file in an actual shell invocation.
    local expected
    expected=$(sweep_hook_identity "$TEST_REPO" "$AGENT_SWEEP_POST_HOOK" | git hash-object --stdin) || return 1
    for hook in "\"./.git/check \\\$file; now\" \"\$TEST_TMP\"" \
        'command sh .git/check\ \$file\;\ now && true' \
        ". '.git/check \$file; now'" \
        "bash '.git/check '\\\$file'; now'"; do
        (cd "$TEST_REPO" && eval "$hook") || return 1
        # A relative command may include an extra './' in its receipt path.
        sweep_hook_identity "$TEST_REPO" "$hook" | tr '\0' '\n' | grep -Fx "$(git hash-object --no-filters "$script")" >/dev/null || return 1
    done
    for hook in "python3 '.git/check \$file; now'" "node -- '.git/check \$file; now'"; do
        [[ "$(sweep_hook_identity "$TEST_REPO" "$hook" | git hash-object --stdin)" == "$expected" ]] || return 1
    done
    local marker="$TEST_TMP/unexpected-evaluation"
    hook="sh \"\$(touch '$marker')\""
    [[ -z "$(sweep_hook_identity "$TEST_REPO" "$hook" | tr '\0' ':')" && ! -e "$marker" ]] || return 1
    hook="sh -c 'echo ok' '.git/check \$file; now'"
    [[ -z "$(sweep_hook_identity "$TEST_REPO" "$hook" | tr '\0' ':')" ]]
)

# Create a real committed-phase receipt. The caller owns workflow_receipt and
# workflow_state, just as the production worker does.
create_declared_hook_receipt() {
    local label="$1" fixture_key fixture_head fixture_tree fixture_dir
    fixture_key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    fixture_head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1
    fixture_tree=$(git -C "$TEST_REPO" rev-parse 'HEAD^{tree}') || return 1
    RUN_ID="declared-hook-$label"
    RUN_ARTIFACTS_DIR="$TEST_TMP/$RUN_ID"
    mkdir -p "$RUN_ARTIFACTS_DIR" || return 1
    git -C "$TEST_REPO" update-ref "refs/agent-sweep/pre-run-$RUN_ID-$fixture_key" "$fixture_head" || return 1
    fixture_dir=$(setup_repo_artifact_dir "$TEST_REPO") || return 1
    workflow_receipt="$fixture_dir/workflow.json"
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$fixture_key" || return 1
    sweep_receipt_update '.phase="commit_done" | .commit_head=$head | .commit_tree=$tree' \
        --arg head "$fixture_head" --arg tree "$fixture_tree" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$fixture_head"
}

assert_declared_hook_receipt_refuses() {
    local label="$1" expected_head="$2" expected_receipt="$3" receiver="$4" expected_refs="$5" fixture_key
    fixture_key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    # Check the in-memory guard first: a failed open intentionally clears it.
    if sweep_receipt_require_clean "$TEST_REPO" "$expected_head"; then
        printf '%s still authorized another workflow mutation\n' "$label"
        return 1
    fi
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$fixture_key"; then
        printf '%s still reopened the saved workflow\n' "$label"
        return 1
    fi
    assert_equals "$expected_receipt" "$(git hash-object --no-filters "$workflow_receipt")" "$label preserves receipt bytes" || return 1
    assert_equals "$expected_head" "$(git -C "$TEST_REPO" rev-parse HEAD)" "$label creates no commit" || return 1
    assert_equals '' "$(GIT_OPTIONAL_LOCKS=0 git -C "$TEST_REPO" status --porcelain=v1 --untracked-files=all)" "$label preserves the clean candidate" || return 1
    assert_equals "$expected_refs" "$(git --git-dir="$receiver" for-each-ref --format='%(refname) %(objectname)')" "$label publishes nothing"
}

test_workflow_receipt_declared_hook_inputs() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    local relative='.git/recovery dependency;$input.sh' script wrapper hook setting quoted
    local key head receiver="$TEST_TMP/receiver.git" receiver_refs recorded marker_bytes
    local workflow_receipt workflow_state case_number=0
    local RU_HOOK_DEPENDENCY="$relative" RU_HOOK_TEST_MARKER="$TEST_TMP/hook-runs"
    export RU_HOOK_DEPENDENCY RU_HOOK_TEST_MARKER
    script="$TEST_REPO/$relative"
    wrapper="$TEST_REPO/.git/recovery-wrapper.sh"
    printf '%s\n' '.ru-agent.json' >> "$TEST_REPO/.git/info/exclude" || return 1
    printf '%s\n' '#!/usr/bin/env bash' '. "$RU_HOOK_DEPENDENCY"' > "$wrapper" || return 1
    printf -v quoted '%q' "$relative"
    git init --bare --quiet "$receiver" || return 1
    git -C "$TEST_REPO" remote add origin "$receiver" || return 1
    git -C "$TEST_REPO" push --quiet origin HEAD:refs/heads/recovery || return 1
    receiver_refs=$(git --git-dir="$receiver" for-each-ref --format='%(refname) %(objectname)') || return 1
    key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1

    # All four commands run the dependency in a real shell, but a parser of the
    # first literal command cannot discover every file they execute or source.
    for setting in pre_hook post_hook; do
        for hook in 'bash "$RU_HOOK_DEPENDENCY"' "printf '' && bash $quoted" \
            "printf '' | bash $quoted" 'bash .git/recovery-wrapper.sh'; do
            case_number=$((case_number + 1))
            jq -n --arg setting "$setting" --arg hook "$hook" --arg input "$relative" \
                '{agent_sweep:{hook_inputs:[$input],($setting):$hook}}' > "$TEST_REPO/.ru-agent.json" || return 1
            printf '%s\n' '#!/usr/bin/env bash' 'printf "hook-v1\n"' \
                'printf "hook-run\n" >> "$RU_HOOK_TEST_MARKER"' > "$script" || return 1
            [[ ! -x "$script" ]] || return 1
            load_repo_agent_config "$TEST_REPO" || return 1
            assert_equals hook-v1 "$(cd "$TEST_REPO" && eval "$hook")" "The original hook really runs" || return 1
            marker_bytes=$(git hash-object "$RU_HOOK_TEST_MARKER") || return 1
            create_declared_hook_receipt "inputs-$case_number" || return 1
            assert_equals "$marker_bytes" "$(git hash-object "$RU_HOOK_TEST_MARKER")" "Receipt inspection does not run hooks" || return 1
            recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1

            printf '%s\n' '#!/usr/bin/env bash' 'printf "hook-v2\n"' \
                'printf "hook-run\n" >> "$RU_HOOK_TEST_MARKER"' > "$script" || return 1
            assert_equals hook-v2 "$(cd "$TEST_REPO" && eval "$hook")" "Only the declared dependency changes behavior" || return 1
            marker_bytes=$(git hash-object "$RU_HOOK_TEST_MARKER") || return 1
            assert_declared_hook_receipt_refuses "$setting: $hook" "$head" "$recorded" "$receiver" "$receiver_refs" || return 1
            assert_equals "$marker_bytes" "$(git hash-object "$RU_HOOK_TEST_MARKER")" "Refusal never executes changed code" || return 1
            grep -Fq 'hook-v2' "$script" || return 1

            printf '%s\n' '#!/usr/bin/env bash' 'printf "hook-v1\n"' \
                'printf "hook-run\n" >> "$RU_HOOK_TEST_MARKER"' > "$script" || return 1
            sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
            sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1
            assert_equals "$recorded" "$(git hash-object --no-filters "$workflow_receipt")" "Restoring input bytes reuses the receipt" || return 1
        done
    done
)

test_workflow_receipt_hook_input_resolution() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    local key head receiver="$TEST_TMP/receiver.git" receiver_refs recorded kind marker rc
    local input="$TEST_REPO/.git/declared-input" target="$TEST_TMP/external input" alternate="$TEST_TMP/alternate input"
    local workflow_receipt workflow_state
    printf '%s\n' '.ru-agent.json' >> "$TEST_REPO/.git/info/exclude" || return 1
    printf 'original dependency\n' > "$target" || return 1
    cp "$target" "$alternate" || return 1
    ln -s "$target" "$input" || return 1
    printf '%s\n' '{"agent_sweep":{"hook_inputs":[".git/declared-input"]}}' > "$TEST_REPO/.ru-agent.json" || return 1
    load_repo_agent_config "$TEST_REPO" || return 1
    git init --bare --quiet "$receiver" || return 1
    git -C "$TEST_REPO" remote add origin "$receiver" || return 1
    git -C "$TEST_REPO" push --quiet origin HEAD:refs/heads/recovery || return 1
    receiver_refs=$(git --git-dir="$receiver" for-each-ref --format='%(refname) %(objectname)') || return 1
    key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1
    create_declared_hook_receipt resolution || return 1
    recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1

    # A different external target is a new dependency even with equal bytes.
    mv "$input" "$input.original" || return 1
    ln -s "$alternate" "$input" || return 1
    assert_declared_hook_receipt_refuses 'same-byte symlink retarget' "$head" "$recorded" "$receiver" "$receiver_refs" || return 1
    mv "$input" "$input.retargeted" || return 1
    mv "$input.original" "$input" || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1

    for kind in missing directory executable; do
        case "$kind" in
            missing) mv "$target" "$target.saved" || return 1 ;;
            directory) mv "$target" "$target.saved" && mkdir "$target" || return 1 ;;
            executable) chmod +x "$target" || return 1 ;;
        esac
        assert_declared_hook_receipt_refuses "$kind input" "$head" "$recorded" "$receiver" "$receiver_refs" || return 1
        case "$kind" in
            missing) mv "$target.saved" "$target" || return 1 ;;
            directory) mv "$target" "$target.directory" && mv "$target.saved" "$target" || return 1 ;;
            executable) chmod -x "$target" || return 1 ;;
        esac
        sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
        sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1
    done

    # Initial invalid inputs must not mint a receipt or a checkout marker.
    RUN_ID=invalid-declared-input
    RUN_ARTIFACTS_DIR="$TEST_TMP/$RUN_ID"
    mkdir -p "$RUN_ARTIFACTS_DIR" || return 1
    git -C "$TEST_REPO" update-ref "refs/agent-sweep/pre-run-$RUN_ID-$key" "$head" || return 1
    workflow_receipt="$RUN_ARTIFACTS_DIR/workflow.json"
    marker=$(sweep_receipt_spec_file demo/example) || return 1
    mv "$target" "$target.missing" || return 1
    if sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key"; then return 1; fi
    [[ ! -e "$workflow_receipt" && ! -e "$marker" ]] || return 1
    mv "$target.missing" "$target" || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1

    # A FIFO must be rejected without opening it and waiting for a writer.
    mv "$target" "$target.before-fifo" || return 1
    mkfifo "$target" || return 1
    rc=0
    timeout 10 bash -c 'source "$1"; trap - EXIT; load_repo_agent_config "$2" && sweep_policy_identity "$2" >/dev/null' \
        hook-input-fifo "$RU_SCRIPT" "$TEST_REPO" || rc=$?
    assert_equals 1 "$rc" "A nonregular input is refused promptly, not read or ignored" || return 1
    mv "$target" "$target.fifo" || return 1
    mv "$target.before-fifo" "$target" || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1

    jq -n --arg input "$target" '{agent_sweep:{hook_inputs:[$input]}}' > "$TEST_REPO/.ru-agent.json" || return 1
    load_repo_agent_config "$TEST_REPO" || return 1
    create_declared_hook_receipt absolute-input || return 1
    recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1
    printf 'changed external dependency\n' > "$target" || return 1
    assert_declared_hook_receipt_refuses 'absolute external input bytes' "$head" "$recorded" "$receiver" "$receiver_refs" || return 1
    printf 'original dependency\n' > "$target" || return 1
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head"
)

test_workflow_receipt_declared_hook_environment() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    local key head receiver="$TEST_TMP/receiver.git" receiver_refs recorded baseline
    local workflow_receipt workflow_state RU_HOOK_CHOICE='.git/one.sh' RU_HOOK_CONTEXT
    local marker="$TEST_TMP/unexpected-env-evaluation" diagnostics="$TEST_TMP/env-refusal.log"
    export RU_HOOK_CHOICE RU_HOOK_CONTEXT
    printf '%s\n' '.ru-agent.json' >> "$TEST_REPO/.git/info/exclude" || return 1
    printf 'printf "one\\n"\n' > "$TEST_REPO/.git/one.sh" || return 1
    printf 'printf "two\\n"\n' > "$TEST_REPO/.git/two.sh" || return 1
    printf '%s\n' '{"agent_sweep":{"pre_hook":"bash \"$RU_HOOK_CHOICE\"","hook_inputs":[".git/one.sh",".git/two.sh"],"hook_env":["RU_HOOK_CHOICE","RU_HOOK_CONTEXT"]}}' > "$TEST_REPO/.ru-agent.json" || return 1
    load_repo_agent_config "$TEST_REPO" || return 1
    git init --bare --quiet "$receiver" || return 1
    git -C "$TEST_REPO" remote add origin "$receiver" || return 1
    git -C "$TEST_REPO" push --quiet origin HEAD:refs/heads/recovery || return 1
    receiver_refs=$(git --git-dir="$receiver" for-each-ref --format='%(refname) %(objectname)') || return 1
    key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1

    RU_HOOK_CONTEXT=$'first line\nsecond line\n\n'
    baseline="$RU_HOOK_CONTEXT"
    create_declared_hook_receipt environment-selector || return 1
    recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1
    assert_equals one "$(cd "$TEST_REPO" && eval "$AGENT_SWEEP_PRE_HOOK")" || return 1
    RU_HOOK_CHOICE='.git/two.sh'
    assert_equals two "$(cd "$TEST_REPO" && eval "$AGENT_SWEEP_PRE_HOOK")" || return 1
    assert_declared_hook_receipt_refuses 'changed environment selector' "$head" "$recorded" "$receiver" "$receiver_refs" || return 1
    RU_HOOK_CHOICE='.git/one.sh'
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1

    RU_HOOK_CONTEXT=$'first line\nsecond line\n'
    assert_declared_hook_receipt_refuses 'one removed trailing newline' "$head" "$recorded" "$receiver" "$receiver_refs" || return 1
    RU_HOOK_CONTEXT="$baseline"
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1

    unset RU_HOOK_CONTEXT
    create_declared_hook_receipt environment-unset || return 1
    recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1
    RU_HOOK_CONTEXT=''
    export RU_HOOK_CONTEXT
    assert_declared_hook_receipt_refuses 'unset environment becoming empty' "$head" "$recorded" "$receiver" "$receiver_refs" || return 1
    unset RU_HOOK_CONTEXT
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1

    RU_HOOK_CONTEXT=''
    export RU_HOOK_CONTEXT
    create_declared_hook_receipt environment-empty || return 1
    recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1
    printf -v RU_HOOK_CONTEXT 'secret_probe_74bca99 $(touch "%s")\n\n' "$marker"
    assert_declared_hook_receipt_refuses 'empty environment becoming a literal value' "$head" "$recorded" "$receiver" "$receiver_refs" > "$diagnostics" 2>&1 || {
        cat "$diagnostics"
        return 1
    }
    [[ ! -e "$marker" ]] || return 1
    if grep -Fq secret_probe_74bca99 "$workflow_receipt" "$diagnostics"; then
        echo 'Environment values leaked into a receipt or refusal diagnostics'
        return 1
    fi
    RU_HOOK_CONTEXT=''
    sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$head" || return 1
    printf -v RU_HOOK_CONTEXT 'secret_probe_74bca99 $(touch "%s")\n\n' "$marker"
    create_declared_hook_receipt environment-private-value || return 1
    [[ ! -e "$marker" ]] || return 1
    if grep -Fq secret_probe_74bca99 "$workflow_receipt"; then
        echo 'A newly created receipt exposed its declared environment value'
        return 1
    fi
    sweep_receipt_require_clean "$TEST_REPO" "$head"
)

test_workflow_receipt_lowercase_hook_environment() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    local key expected_head receiver="$TEST_TMP/receiver.git" receiver_refs recorded selector marker
    local workflow_receipt workflow_state path='path original' head='head original' policy='policy original'
    local -a RU_HOOK_ARRAY=(one two)
    local -n RU_HOOK_REFERENCE=path
    export path head policy
    printf '%s\n' '.ru-agent.json' >> "$TEST_REPO/.git/info/exclude" || return 1
    printf '%s\n' '{"agent_sweep":{"hook_env":["path","head","policy"]}}' > "$TEST_REPO/.ru-agent.json" || return 1
    load_repo_agent_config "$TEST_REPO" || return 1
    git init --bare --quiet "$receiver" || return 1
    git -C "$TEST_REPO" remote add origin "$receiver" || return 1
    git -C "$TEST_REPO" push --quiet origin HEAD:refs/heads/recovery || return 1
    receiver_refs=$(git --git-dir="$receiver" for-each-ref --format='%(refname) %(objectname)') || return 1
    key=$(agent_sweep_repo_key "$TEST_REPO") || return 1
    expected_head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1
    create_declared_hook_receipt lowercase-environment || return 1
    recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1

    # These valid user names also occur as ru's local implementation variables.
    # Capturing inside a nested helper must not silently bind those locals.
    for selector in path head policy; do
        printf -v "$selector" '%s changed' "$selector"
        assert_declared_hook_receipt_refuses "lowercase $selector environment" "$expected_head" "$recorded" "$receiver" "$receiver_refs" || return 1
        printf -v "$selector" '%s original' "$selector"
        sweep_receipt_open "$workflow_receipt" demo/example "$TEST_REPO" "$key" || return 1
        sweep_receipt_require_clean "$TEST_REPO" "$expected_head" || return 1
    done

    # Array and nameref variables cannot provide an unambiguous scalar value.
    for selector in RU_HOOK_ARRAY RU_HOOK_REFERENCE; do
        jq -n --arg name "$selector" '{agent_sweep:{hook_env:[$name]}}' > "$TEST_REPO/.ru-agent.json" || return 1
        load_repo_agent_config "$TEST_REPO" || return 1
        if create_declared_hook_receipt "invalid-$selector"; then
            printf 'Non-scalar %s produced a workflow receipt\n' "$selector"
            return 1
        fi
        marker=$(sweep_receipt_spec_file demo/example) || return 1
        [[ ! -e "$workflow_receipt" && ! -e "$marker" ]] || return 1
    done
)

test_workflow_hook_restores_captured_environment() (
    # shellcheck disable=SC1090
    source "$RU_SCRIPT"
    local AGENT_SWEEP_PUSH_STRATEGY=none AGENT_SWEEP_SECRET_SCAN=warn
    local workflow_receipt workflow_state expected_head recorded hook
    local path='path original' head='head original' policy='policy original'
    local RU_HOOK_EMPTY='' RU_HOOK_LINES=$'first line\nsecond line\n\n' RU_HOOK_LOCAL='shell only'
    local RU_HOOK_CAPTURE="$TEST_TMP/hook-environment.bin"
    local sweep_bound_hook_env_root='' sweep_bound_hook_env_identity='' sweep_bound_hook_env_field
    local -a sweep_bound_hook_env_snapshot=()
    unset RU_HOOK_UNSET
    export path head policy RU_HOOK_EMPTY RU_HOOK_LINES RU_HOOK_CAPTURE
    export -n RU_HOOK_LOCAL
    hook='printf "%s\0" "$path" "$head" "$policy" "${RU_HOOK_UNSET+x}" "${RU_HOOK_EMPTY+x}" "$RU_HOOK_EMPTY" "$RU_HOOK_LINES" "$RU_HOOK_LOCAL" > "$RU_HOOK_CAPTURE"; bash -c '\''printf "%s\0" "${RU_HOOK_LOCAL+x}" "$RU_HOOK_LINES"'\'' >> "$RU_HOOK_CAPTURE"'
    printf '%s\n' '.ru-agent.json' >> "$TEST_REPO/.git/info/exclude" || return 1
    jq -n --arg hook "$hook" '{agent_sweep:{post_hook:$hook,
        hook_env:["path","head","policy","RU_HOOK_UNSET","RU_HOOK_EMPTY","RU_HOOK_LINES","RU_HOOK_LOCAL"]}}' > "$TEST_REPO/.ru-agent.json" || return 1
    load_repo_agent_config "$TEST_REPO" || return 1
    sweep_capture_hook_environment "$TEST_REPO" || return 1
    create_declared_hook_receipt captured-environment || return 1
    expected_head=$(git -C "$TEST_REPO" rev-parse HEAD) || return 1
    recorded=$(git hash-object --no-filters "$workflow_receipt") || return 1
    printf '%s\0' "$path" "$head" "$policy" '' x '' "$RU_HOOK_LINES" "$RU_HOOK_LOCAL" '' "$RU_HOOK_LINES" > "$TEST_TMP/expected-environment.bin" || return 1

    run_hook_with_nested_locals() {
        local path=shadowed head=shadowed policy=shadowed
        local RU_HOOK_UNSET=shadowed RU_HOOK_EMPTY=shadowed RU_HOOK_LINES=shadowed RU_HOOK_LOCAL=shadowed
        export RU_HOOK_UNSET RU_HOOK_EMPTY RU_HOOK_LOCAL
        export -n path head policy RU_HOOK_LINES
        sweep_receipt_require_clean "$TEST_REPO" "$expected_head" || return 1
        sweep_run_hook "$TEST_REPO" "$AGENT_SWEEP_POST_HOOK"
    }
    run_hook_with_nested_locals || return 1
    assert_equals "$(git hash-object "$TEST_TMP/expected-environment.bin")" "$(git hash-object "$RU_HOOK_CAPTURE")" \
        "The real hook and its child receive captured values and export status" || return 1
    assert_equals "$recorded" "$(git hash-object --no-filters "$workflow_receipt")" "Nested hook execution preserves receipt bytes" || return 1
    assert_equals "$expected_head" "$(git -C "$TEST_REPO" rev-parse HEAD)" "Hook execution creates no commit" || return 1
    sweep_receipt_require_clean "$TEST_REPO" "$expected_head"
)

test_resume_workflow_full_cycle() {
    setup_agent_sweep_results 2>/dev/null
    local original_run_id="$RUN_ID"

    # Process some repos
    record_repo_result "org/repo1" "success"
    record_repo_result "org/repo2" "success"
    record_repo_result "org/repo3" "failed"

    # Simulate interruption - save state
    save_agent_sweep_state "interrupted"

    # "New session" - reset everything
    local saved_state_dir="$AGENT_SWEEP_STATE_DIR"
    RUN_ID=""
    COMPLETED_REPOS=()
    SWEEP_SUCCESS_COUNT=0
    SWEEP_FAIL_COUNT=0

    # Keep state dir for loading
    AGENT_SWEEP_STATE_DIR="$saved_state_dir"

    # Resume
    load_agent_sweep_state

    # Verify state restored
    assert_equals "$original_run_id" "$RUN_ID" "RUN_ID should be restored" && \
    assert_equals "2" "${#COMPLETED_REPOS[@]}" "Only the 2 successful repos are complete" && \
    ! is_sweep_repo_completed "org/repo3" && \
    assert_equals "2" "$SWEEP_SUCCESS_COUNT" "Should have 2 successes" && \
    assert_equals "1" "$SWEEP_FAIL_COUNT" "Should have 1 failure"
}

test_resume_filters_pending_repos() {
    setup_agent_sweep_results 2>/dev/null

    # Mark some as completed
    record_repo_result "org/repo1" success
    record_repo_result "org/repo3" success
    save_agent_sweep_state "in_progress"

    # Simulate starting fresh with pending repos
    local pending_repos=("org/repo1" "org/repo2" "org/repo3" "org/repo4")

    # Load and filter
    COMPLETED_REPOS=()
    load_agent_sweep_state
    filter_sweep_completed_repos pending_repos

    # Should only have repo2 and repo4 left
    assert_equals "2" "${#pending_repos[@]}"
}

test_restart_clears_state() {
    setup_agent_sweep_results 2>/dev/null
    COMPLETED_REPOS=("org/repo1")
    save_agent_sweep_state "in_progress"

    # Restart clears state
    cleanup_agent_sweep_state

    # Load should fail now
    ! load_agent_sweep_state 2>/dev/null
}

test_resume_setup_preserves_journal_and_artifacts() {
    setup_agent_sweep_results
    SWEEP_REPOS=("org/done" "org/retry")
    record_repo_result "org/done" success
    record_repo_result "org/retry" failed
    save_agent_sweep_state interrupted
    local original_id="$RUN_ID" original_dir="$RUN_ARTIFACTS_DIR" original_journal
    original_journal=$(cat "$RESULTS_FILE")
    RUN_ID=""
    RUN_ARTIFACTS_DIR=""
    setup_agent_sweep_results true || return 1
    assert_equals "$original_id" "$RUN_ID" "Resume retains the run identity" &&
    assert_equals "$original_dir" "$RUN_ARTIFACTS_DIR" "Resume reuses its original artifact directory" &&
    assert_equals "$original_journal" "$(cat "$RESULTS_FILE")" "Resume retains every result record" &&
    assert_equals "org/done" "${COMPLETED_REPOS[*]}" "Only successful work is skipped" &&
    assert_equals "1" "$SWEEP_FAIL_COUNT" "The failed attempt remains reported"
}

test_fresh_setup_archives_and_clears_completion_markers() {
    setup_agent_sweep_results
    record_repo_result "org/previous" success
    save_agent_sweep_state interrupted
    local previous_dir="$RUN_ARTIFACTS_DIR" original_journal
    original_journal=$(cat "$RESULTS_FILE")
    setup_agent_sweep_results || return 1
    save_agent_sweep_state interrupted || return 1
    assert_equals "$original_journal" "$(cat "$previous_dir/results.ndjson")" "Fresh run preserves the previous journal" &&
    assert_equals "" "$(cat "$AGENT_SWEEP_STATE_DIR/completed_repos.txt")" "Fresh run clears old markers" &&
    assert_equals "[]" "$(jq -c .repos_completed "$AGENT_SWEEP_STATE_DIR/state.json")" "Old successes cannot suppress new work"
}

test_resume_rejects_mismatched_journal() {
    setup_agent_sweep_results
    save_agent_sweep_state interrupted
    printf '{"type":"header","run_id":"different-run"}\n' > "$RESULTS_FILE"
    local before
    before=$(cat "$RESULTS_FILE")
    if setup_agent_sweep_results true; then
        echo "  Resume accepted a journal from another run"
        return 1
    fi
    assert_equals "$before" "$(cat "$RESULTS_FILE")" "Rejected resume does not truncate evidence"
}

test_resume_ignores_unverified_completion_markers() {
    setup_agent_sweep_results
    SWEEP_REPOS=("org/retry")
    record_repo_result "org/retry" failed
    save_agent_sweep_state interrupted
    printf 'org/retry\n' >> "$AGENT_SWEEP_STATE_DIR/completed_repos.txt"
    jq '.repos_completed = ["org/retry"]' "$AGENT_SWEEP_STATE_DIR/state.json" > "$TEST_TMP/stale-state.json"
    cp "$TEST_TMP/stale-state.json" "$AGENT_SWEEP_STATE_DIR/state.json"
    load_agent_sweep_state || return 1
    assert_equals "0" "${#COMPLETED_REPOS[@]}" "State arrays and stale marker files cannot override a failed journal outcome"
}

test_resume_recovers_outcomes_after_last_snapshot() {
    setup_agent_sweep_results
    SWEEP_REPOS=("org/done" "org/pending")
    save_agent_sweep_state in_progress
    record_repo_result "org/done" success
    COMPLETED_REPOS=()
    load_agent_sweep_state || return 1
    assert_equals "org/done" "${COMPLETED_REPOS[*]}" "A worker success after the last snapshot is durable" &&
    assert_equals "org/done org/pending" "${SWEEP_REPOS[*]}" "The original work set is retained"
}

test_named_phase_checkpoint_is_valid_json() {
    setup_agent_sweep_results
    SWEEP_CURRENT_PHASE=preflight
    save_agent_sweep_state interrupted || return 1
    assert_equals preflight "$(jq -r .current_phase "$AGENT_SWEEP_STATE_DIR/state.json")" "Named progress phases must remain valid JSON"
}

test_completion_requires_every_latest_outcome_successful() {
    setup_agent_sweep_results
    SWEEP_REPOS=("org/first" "org/second")
    record_repo_result "org/first" success
    if agent_sweep_all_repos_completed; then
        echo "  A missing worker receipt incorrectly completed the run"
        return 1
    fi
    record_repo_result "org/second" skipped
    if agent_sweep_all_repos_completed; then
        echo "  A skipped target incorrectly completed the run"
        return 1
    fi
    record_repo_result "org/second" success
    agent_sweep_all_repos_completed || return 1
    record_repo_result "org/first" failed
    if agent_sweep_all_repos_completed; then
        echo "  A later failure incorrectly inherited an earlier success"
        return 1
    fi
    assert_equals "org/second" "${COMPLETED_REPOS[*]}" "Latest outcomes alone determine completion"
}

test_result_lock_failure_preserves_journal() {
    setup_agent_sweep_results
    local before
    before=$(cat "$RESULTS_FILE")
    mkdir "$RESULTS_LOCK_DIR"
    if record_repo_result "org/retry" success; then
        echo "  Summary persistence reported success without the results lock"
        return 1
    fi
    SWEEP_STATE_ACTIVE=true
    if write_result retry phase2 ok 0; then
        echo "  Phase persistence fell back to an unlocked append"
        return 1
    fi
    assert_equals "$before" "$(cat "$RESULTS_FILE")" "Lock failure cannot append to the run journal" &&
    assert_equals true "$SWEEP_JOURNAL_FAILED" "Lost phase evidence latches the run failure" &&
    assert_equals "0" "${#COMPLETED_REPOS[@]}" "Unrecorded work cannot be marked complete"
}

test_phase_append_failure_is_reported() {
    setup_agent_sweep_results
    SWEEP_STATE_ACTIVE=true
    RESULTS_FILE="$RUN_ARTIFACTS_DIR"
    if write_result retry phase2 ok 0 2>/dev/null; then
        echo "  Releasing the results lock masked an append failure"
        return 1
    fi
    [[ ! -d "$RESULTS_LOCK_DIR" ]] &&
    assert_equals true "$SWEEP_JOURNAL_FAILED" "Append failure latches the run failure"
}

test_journal_failure_cannot_record_success() {
    setup_agent_sweep_results
    SWEEP_REPOS=("org/retry")
    SWEEP_JOURNAL_FAILED=true
    if record_repo_result org/retry success; then
        echo "  Lost phase evidence allowed terminal success"
        return 1
    fi
    save_agent_sweep_state interrupted || return 1
    assert_equals failed "$(jq -r 'select(.type == "summary") | .status' "$RESULTS_FILE")" &&
    assert_equals "run journal append failed" "$(jq -r 'select(.type == "summary") | .detail' "$RESULTS_FILE")" &&
    assert_equals "[]" "$(jq -c .repos_completed "$AGENT_SWEEP_STATE_DIR/state.json")"
}

test_unexpected_successful_exit_keeps_checkpoint() (
    setup_agent_sweep_results
    SWEEP_REPOS=("org/pending")
    save_agent_sweep_state in_progress
    stop_agent_sweep_workers() { :; }
    cleanup_agent_sweep_sessions() { :; }
    release_agent_sweep_instance_lock() { :; }
    local exit_code=0
    (
        SWEEP_STATE_ACTIVE=true
        trap agent_sweep_handle_exit EXIT
        true
    ) || exit_code=$?
    assert_equals 3 "$exit_code" "Unfinished work cannot report a successful process exit" &&
    assert_equals interrupted "$(jq -r .status "$AGENT_SWEEP_STATE_DIR/state.json")" "Unexpected exit zero is not proof that all work completed"
)

test_stop_drains_worker_before_pid_registration() (
    setup_agent_sweep_results
    SWEEP_CANCEL_FILE="$RUN_ARTIFACTS_DIR/cancelled"
    cleanup_agent_sweep_sessions() { :; }
    SWEEP_SPAWNING_WORKERS=true
    bash -c 'sleep 0.2; printf done > "$1"' _ "$TEST_TMP/worker.done" &
    local worker_pid=$! observed=false
    # Reproduce a signal between background launch and array registration.
    stop_agent_sweep_workers
    [[ ! -f "$TEST_TMP/worker.done" ]] || observed=true
    wait "$worker_pid" 2>/dev/null || true
    assert_equals true "$observed" "Even an unregistered worker is drained before returning" &&
    assert_file_exists "$SWEEP_CANCEL_FILE"
)

#------------------------------------------------------------------------------
# Main
#------------------------------------------------------------------------------

echo ""
echo "=== State Management Unit Tests ==="
echo ""

echo "setup_agent_sweep_results:"
run_test "creates state directory" test_setup_creates_state_dir
run_test "creates RUN_ID" test_setup_creates_run_id
run_test "RUN_ID has correct format" test_setup_run_id_format
run_test "creates artifacts directory" test_setup_creates_artifacts_dir
run_test "creates locks directory" test_setup_creates_locks_dir
run_test "creates results file" test_setup_creates_results_file
run_test "results file has header" test_setup_results_file_has_header
run_test "resets counters" test_setup_resets_counters
run_test "resets completed repos array" test_setup_resets_completed_repos

echo ""
echo "save_agent_sweep_state:"
run_test "creates state file" test_save_state_creates_file
run_test "produces valid JSON" test_save_state_valid_json
run_test "contains run_id" test_save_state_contains_run_id
run_test "contains status" test_save_state_contains_status
run_test "contains started_at" test_save_state_contains_started_at
run_test "contains repos_completed" test_save_state_contains_completed_repos
run_test "contains counts" test_save_state_contains_counts
run_test "fails without initialization" test_save_state_fails_without_init
run_test "uses atomic write (no temp files left)" test_save_state_atomic_write

echo ""
echo "load_agent_sweep_state:"
run_test "returns false when no file" test_load_state_returns_false_no_file
run_test "returns false without init" test_load_state_returns_false_no_init
run_test "restores run_id" test_load_state_restores_run_id
run_test "restores completed repos" test_load_state_restores_completed_repos
run_test "restores counts" test_load_state_restores_counts
run_test "rejects 'completed' status" test_load_state_rejects_completed
run_test "accepts 'interrupted' status" test_load_state_accepts_interrupted
run_test "accepts 'in_progress' status" test_load_state_accepts_in_progress

echo ""
echo "cleanup_agent_sweep_state:"
run_test "removes state file" test_cleanup_removes_state_file
run_test "is idempotent" test_cleanup_idempotent
run_test "handles uninitialized state dir" test_cleanup_without_init

echo ""
echo "mark_repo_completed:"
run_test "adds repo to array" test_mark_completed_adds_to_array
run_test "tracks multiple repos" test_mark_completed_multiple
run_test "increments success count" test_mark_completed_increments_success
run_test "increments failed count" test_mark_completed_increments_failed
run_test "increments skipped count" test_mark_completed_increments_skipped
run_test "defaults to success" test_mark_completed_defaults_success
run_test "fails with empty arg" test_mark_completed_fails_empty

echo ""
echo "is_sweep_repo_completed:"
run_test "returns true for completed repo" test_is_completed_true
run_test "returns false for uncompleted repo" test_is_completed_false
run_test "handles empty array" test_is_completed_empty_array

echo ""
echo "filter_sweep_completed_repos:"
run_test "removes completed repos" test_filter_removes_completed
run_test "preserves uncompleted repos" test_filter_preserves_uncompleted
run_test "handles empty completed list" test_filter_empty_completed
run_test "handles all completed" test_filter_all_completed

echo ""
echo "Artifact capture integration:"
run_test "creates per-repo artifact directory" test_artifacts_dir_per_repo
run_test "captures git state before" test_artifacts_git_before_captured
run_test "captures git state after" test_artifacts_git_after_captured
run_test "logs activity snapshots" test_artifacts_activity_log
run_test "captures plan JSON" test_artifacts_plan_json_captured

echo ""
echo "Resume workflow:"
run_test "workflow receipts bind Git identity, execution policy and publication" test_workflow_receipt_identity
run_test "workflow receipts bind literal sh/bash hook script content" test_workflow_receipt_shell_hook_identity
run_test "workflow receipts bind quoted, escaped and wrapped hook scripts" test_workflow_receipt_quoted_hook_identity
run_test "declared hook inputs bind expanded, compound and sourced code" test_workflow_receipt_declared_hook_inputs
run_test "declared hook inputs bind targets, availability and file semantics" test_workflow_receipt_hook_input_resolution
run_test "declared hook environment binds selectors and exact values" test_workflow_receipt_declared_hook_environment
run_test "hook environment preserves lowercase selectors and rejects nonscalars" test_workflow_receipt_lowercase_hook_environment
run_test "real hooks restore captured values and export state under nested locals" test_workflow_hook_restores_captured_environment
run_test "full resume cycle" test_resume_workflow_full_cycle
run_test "filters pending repos after resume" test_resume_filters_pending_repos
run_test "restart clears all state" test_restart_clears_state
run_test "resume preserves journal and artifacts" test_resume_setup_preserves_journal_and_artifacts
run_test "fresh setup archives history and clears markers" test_fresh_setup_archives_and_clears_completion_markers
run_test "resume rejects a mismatched journal" test_resume_rejects_mismatched_journal
run_test "resume ignores unverified completion markers" test_resume_ignores_unverified_completion_markers
run_test "resume recovers worker outcomes after the last snapshot" test_resume_recovers_outcomes_after_last_snapshot
run_test "named progress phases produce valid checkpoints" test_named_phase_checkpoint_is_valid_json
run_test "completion requires every latest outcome to succeed" test_completion_requires_every_latest_outcome_successful
run_test "results lock failures preserve the journal" test_result_lock_failure_preserves_journal
run_test "phase append failures propagate after lock release" test_phase_append_failure_is_reported
run_test "lost phase evidence cannot produce terminal success" test_journal_failure_cannot_record_success
run_test "unexpected successful EXIT retains pending checkpoint" test_unexpected_successful_exit_keeps_checkpoint
run_test "stop drains a worker before PID registration" test_stop_drains_worker_before_pid_registration

echo ""
echo "=== Results ==="
echo -e "Total: $TESTS_RUN | ${GREEN}Passed: $TESTS_PASSED${NC} | ${RED}Failed: $TESTS_FAILED${NC}"
echo ""

[[ $TESTS_FAILED -eq 0 ]]

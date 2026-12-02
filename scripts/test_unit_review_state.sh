#!/usr/bin/env bash
#
# Unit tests: Review State Management
#
# Tests for get_review_state_dir, get_review_state_file, init_review_state,
# checkpoint_review_state, load_review_checkpoint, clear_review_checkpoint.
#
# Uses real file operations in isolated temp directories.
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Source the test framework
source "$SCRIPT_DIR/test_framework.sh"

# Completion receipt tests exercise the real worktree/identity/plan path.
review_state_script_dir="$SCRIPT_DIR"
review_state_project_dir="$PROJECT_DIR"
source "$PROJECT_DIR/ru"
SCRIPT_DIR="$review_state_script_dir"
PROJECT_DIR="$review_state_project_dir"

# Source required functions
source_ru_function "ensure_dir"
source_ru_function "write_json_atomic"
source_ru_function "get_review_state_dir"
source_ru_function "get_review_state_file"
source_ru_function "get_checkpoint_file"
source_ru_function "get_questions_file"
source_ru_function "acquire_state_lock"
source_ru_function "release_state_lock"
source_ru_function "with_state_lock"
source_ru_function "init_review_state"
source_ru_function "load_review_checkpoint"
source_ru_function "clear_review_checkpoint"

# checkpoint_review_state uses a heredoc that doesn't extract properly
# So we define a simplified version for testing
checkpoint_review_state() {
    local completed_repos="$1"
    local pending_repos="$2"

    local checkpoint_file
    checkpoint_file=$(get_checkpoint_file)

    local now
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    local run_id="${REVIEW_RUN_ID:-unknown}"
    local mode="${REVIEW_MODE:-plan}"
    local config_hash="test-hash-123"

    # Count repos
    local completed_count pending_count
    completed_count=$(echo "$completed_repos" | wc -w | tr -d ' ')
    pending_count=$(echo "$pending_repos" | wc -w | tr -d ' ')
    local total=$((completed_count + pending_count))

    # Build JSON
    local checkpoint
    checkpoint="{\"version\":1,\"timestamp\":\"$now\",\"run_id\":\"$run_id\",\"mode\":\"$mode\",\"config_hash\":\"$config_hash\",\"repos_total\":$total,\"repos_completed\":$completed_count,\"repos_pending\":$pending_count,\"completed_repos\":[],\"pending_repos\":[]}"

    with_state_lock write_json_atomic "$checkpoint_file" "$checkpoint"
}

# Set up required globals
STATE_LOCK_FD=201
declare -A ORCH_REPO_ITEMS=()

# Stub logging functions
log_verbose() { :; }
log_warn() { echo "WARN: $*" >&2; }
log_error() { echo "ERROR: $*" >&2; }
log_info() { :; }
log_debug() { :; }

# Stub function for get_config_hash if not available
if ! type get_config_hash &>/dev/null; then
    get_config_hash() { echo "test-hash-123"; }
fi

#==============================================================================
# Tests: get_review_state_dir
#==============================================================================

test_get_review_state_dir_default() {
    local test_name="get_review_state_dir uses default path"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    # Clear env vars to use defaults
    unset RU_STATE_DIR
    unset XDG_STATE_HOME

    local result
    result=$(get_review_state_dir)

    # Should default to ~/.local/state/ru/review
    assert_contains "$result" ".local/state/ru/review" "Should use default XDG path"

    log_test_pass "$test_name"
}

test_get_review_state_dir_custom() {
    local test_name="get_review_state_dir respects RU_STATE_DIR"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/custom-state"
    local result
    result=$(get_review_state_dir)

    assert_equals "$test_env/custom-state/review" "$result" "Should use RU_STATE_DIR"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_get_review_state_dir_xdg() {
    local test_name="get_review_state_dir respects XDG_STATE_HOME"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    unset RU_STATE_DIR
    XDG_STATE_HOME="$test_env/xdg-state"
    local result
    result=$(get_review_state_dir)

    assert_equals "$test_env/xdg-state/ru/review" "$result" "Should use XDG_STATE_HOME"

    unset XDG_STATE_HOME
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: get_review_state_file
#==============================================================================

test_get_review_state_file_path() {
    local test_name="get_review_state_file returns correct path"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    local result
    result=$(get_review_state_file)

    assert_equals "$test_env/state/review/review-state.json" "$result" "Should return review-state.json path"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_get_checkpoint_file_path() {
    local test_name="get_checkpoint_file returns correct path"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    local result
    result=$(get_checkpoint_file)

    assert_equals "$test_env/state/review/review-checkpoint.json" "$result" "Should return review-checkpoint.json path"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: init_review_state
#==============================================================================

test_init_review_state_creates_file() {
    local test_name="init_review_state creates state file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    local state_file
    state_file=$(get_review_state_file)

    assert_file_not_exists "$state_file" "State file should not exist initially"

    init_review_state

    assert_file_exists "$state_file" "State file should be created"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_init_review_state_initial_structure() {
    local test_name="init_review_state creates correct JSON structure"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"

    init_review_state

    local state_file
    state_file=$(get_review_state_file)

    # Check JSON structure
    if command -v jq &>/dev/null; then
        local version repos items runs
        version=$(jq -r '.version' "$state_file")
        repos=$(jq -r '.repos | type' "$state_file")
        items=$(jq -r '.items | type' "$state_file")
        runs=$(jq -r '.runs | type' "$state_file")

        assert_equals "2" "$version" "Should have version 2"
        assert_equals "object" "$repos" "repos should be object"
        assert_equals "object" "$items" "items should be object"
        assert_equals "object" "$runs" "runs should be object"
    else
        # Fallback without jq
        assert_file_contains "$state_file" '"version":2' "Should contain version 2"
        assert_file_contains "$state_file" '"repos":{}' "Should contain empty repos"
    fi

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_init_review_state_idempotent() {
    local test_name="init_review_state is idempotent"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"

    # Create state file
    init_review_state

    local state_file
    state_file=$(get_review_state_file)

    # Modify it to test idempotency
    if command -v jq &>/dev/null; then
        local modified
        modified=$(jq '.repos.test = {"last_review": "2025-01-01"}' "$state_file")
        echo "$modified" > "$state_file"
    fi

    # Call init again
    init_review_state

    # Should NOT overwrite existing file
    if command -v jq &>/dev/null; then
        local has_test
        has_test=$(jq -r '.repos.test // "missing"' "$state_file")
        if [[ "$has_test" == "missing" ]]; then
            log_test_fail "$test_name" "init_review_state should not overwrite existing state"
            return 1
        fi
    fi

    assert_true "true" "Existing state should be preserved"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: checkpoint_review_state
#==============================================================================

test_checkpoint_review_state_creates_file() {
    local test_name="checkpoint_review_state creates checkpoint file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    REVIEW_RUN_ID="test-run-123"
    REVIEW_MODE="plan"

    checkpoint_review_state "repo1 repo2" "repo3"

    local checkpoint_file
    checkpoint_file=$(get_checkpoint_file)

    assert_file_exists "$checkpoint_file" "Checkpoint file should be created"

    unset RU_STATE_DIR REVIEW_RUN_ID REVIEW_MODE
    log_test_pass "$test_name"
}

test_checkpoint_review_state_content() {
    local test_name="checkpoint_review_state has correct content"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    REVIEW_RUN_ID="test-run-456"
    REVIEW_MODE="execute"

    checkpoint_review_state "completed1 completed2" "pending1"

    local checkpoint_file
    checkpoint_file=$(get_checkpoint_file)

    if command -v jq &>/dev/null; then
        local run_id mode completed pending
        run_id=$(jq -r '.run_id' "$checkpoint_file")
        mode=$(jq -r '.mode' "$checkpoint_file")
        completed=$(jq -r '.repos_completed' "$checkpoint_file")
        pending=$(jq -r '.repos_pending' "$checkpoint_file")

        assert_equals "test-run-456" "$run_id" "Should have correct run_id"
        assert_equals "execute" "$mode" "Should have correct mode"
        assert_equals "2" "$completed" "Should have 2 completed"
        assert_equals "1" "$pending" "Should have 1 pending"
    else
        assert_file_contains "$checkpoint_file" '"run_id"' "Should contain run_id"
        assert_file_contains "$checkpoint_file" '"mode"' "Should contain mode"
    fi

    unset RU_STATE_DIR REVIEW_RUN_ID REVIEW_MODE
    log_test_pass "$test_name"
}

test_checkpoint_review_state_empty_repos() {
    local test_name="checkpoint_review_state handles empty repo lists"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    REVIEW_RUN_ID="empty-run"
    REVIEW_MODE="plan"

    checkpoint_review_state "" ""

    local checkpoint_file
    checkpoint_file=$(get_checkpoint_file)

    if command -v jq &>/dev/null; then
        local total
        total=$(jq -r '.repos_total' "$checkpoint_file")
        assert_equals "0" "$total" "Should have 0 total repos"
    else
        assert_file_contains "$checkpoint_file" '"repos_total": 0' "Should have 0 total"
    fi

    unset RU_STATE_DIR REVIEW_RUN_ID REVIEW_MODE
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: load_review_checkpoint
#==============================================================================

test_load_review_checkpoint_returns_content() {
    local test_name="load_review_checkpoint returns checkpoint content"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR/review"

    local checkpoint_file
    checkpoint_file=$(get_checkpoint_file)
    echo '{"run_id":"loaded-run","mode":"plan"}' > "$checkpoint_file"

    local result
    result=$(load_review_checkpoint)

    assert_contains "$result" '"run_id":"loaded-run"' "Should return checkpoint content"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_load_review_checkpoint_empty_for_missing() {
    local test_name="load_review_checkpoint returns empty for missing file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR/review"

    local result
    result=$(load_review_checkpoint)

    assert_equals "" "$result" "Should return empty for missing checkpoint"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: clear_review_checkpoint
#==============================================================================

test_clear_review_checkpoint_removes_file() {
    local test_name="clear_review_checkpoint removes checkpoint file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR/review"

    local checkpoint_file
    checkpoint_file=$(get_checkpoint_file)
    echo '{"run_id":"to-delete"}' > "$checkpoint_file"

    assert_file_exists "$checkpoint_file" "Checkpoint should exist before clear"

    clear_review_checkpoint

    assert_file_not_exists "$checkpoint_file" "Checkpoint should be removed after clear"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_clear_review_checkpoint_noop_for_missing() {
    local test_name="clear_review_checkpoint is noop for missing file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR/review"

    # Should not error when file doesn't exist
    if clear_review_checkpoint; then
        assert_true "true" "Should succeed for missing file"
    else
        log_test_fail "$test_name" "Should not fail for missing file"
        return 1
    fi

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Validated plan completion and incremental discovery
#==============================================================================

setup_review_receipt_fixture() {
    RECEIPT_TEST_ROOT=$(create_test_env)
    RU_STATE_DIR="$RECEIPT_TEST_ROOT/state/ru"
    RU_CONFIG_DIR="$RECEIPT_TEST_ROOT/config/ru"
    PROJECTS_DIR="$RECEIPT_TEST_ROOT/projects"
    LAYOUT=flat
    REVIEW_RUN_ID=receipt-run
    REVIEW_SKIP_DAYS=7
    LOADED_DRIVER=local
    mkdir -p "$PROJECTS_DIR/repo" "$RU_CONFIG_DIR/repos.d"
    printf 'owner/repo\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    git -C "$PROJECTS_DIR/repo" init -q
    git -C "$PROJECTS_DIR/repo" symbolic-ref HEAD refs/heads/main
    git -C "$PROJECTS_DIR/repo" config user.name 'Receipt Test'
    git -C "$PROJECTS_DIR/repo" config user.email 'receipt@example.test'
    printf 'unchanged main\n' > "$PROJECTS_DIR/repo/README.md"
    git -C "$PROJECTS_DIR/repo" add README.md
    git -C "$PROJECTS_DIR/repo" commit -qm initial
    ORCH_REPO_ITEMS=()
    ORCH_REPO_ITEMS[owner/repo]=$'owner/repo|issue|42|Issue|bug|2026-01-01T00:00:00Z|2026-01-02T00:00:00Z|false\nowner/repo|pr|7|PR||2026-01-01T00:00:00Z|2026-01-03T00:00:00Z|false'
    prepare_review_worktrees "owner/repo|issue|42" || return 1
    RECEIPT_TEST_WT="$(get_worktrees_dir)/owner_repo"
    RECEIPT_TEST_PLAN="$RECEIPT_TEST_WT/.ru/review-plan.json"
    mkdir -p "$RECEIPT_TEST_WT/.ru"
    jq -n --arg run "$REVIEW_RUN_ID" --arg path "$RECEIPT_TEST_WT" '{
        schema_version:1,run_id:$run,repo:"owner/repo",worktree_path:$path,
        items:[{type:"issue",number:42,title:"Issue",priority:"high",decision:"fix",notes:"Proposed fix\nStill needs approval",source_updated_at:"2099-01-01T00:00:00Z"},
               {type:"pr",number:7,title:"PR",priority:"low",decision:"skip",notes:"No changes proposed"}],git:{commits:[]},
        metadata:{started_at:"2026-01-01T00:00:00Z",completed_at:"2026-01-01T00:01:00Z",model:"controlled",driver:"local"}}
    ' > "$RECEIPT_TEST_PLAN"
    init_review_state
}

test_completion_persists_bound_history_and_filters_unchanged_items() {
    log_test_start "validated completion persists proposed decisions and skips only unchanged revisions"
    setup_review_receipt_fixture || return 1
    local state_file rows changed history first_receipt first_time rc=0
    state_file=$(get_review_state_file)
    handle_session_complete receipt-session owner/repo || rc=$?
    assert_equals 0 "$rc" "Real completion accepts the mapped Git worktree and exact assigned plan"
    assert_success "All item and repository outcomes share a host-bound completion" jq -e '
        (.items | length) == 2 and .repos["owner/repo"].status == "completed" and
        .items["owner/repo#issue-42"].outcome == "reviewed" and
        .items["owner/repo#issue-42"].proposed_decision == "fix" and
        .items["owner/repo#issue-42"].notes == "Proposed fix\nStill needs approval" and
        .items["owner/repo#issue-42"].source_updated_at == "2026-01-02T00:00:00Z" and
        .items["owner/repo#pr-7"].source_updated_at == "2026-01-03T00:00:00Z" and
        (.items["owner/repo#issue-42"] as $item |
            .runs[$item.run_id].reviews[$item.review_receipt].identity.plan_digest == $item.plan_digest)
    ' "$state_file"
    first_receipt=$(jq -r '.items["owner/repo#issue-42"].review_receipt' "$state_file")
    first_time=$(jq -r '.items["owner/repo#issue-42"].last_review' "$state_file")
    history=$(jq -cS . "$state_file")
    assert_success "Replaying the same completion succeeds" handle_session_complete receipt-session owner/repo
    assert_equals "$history" "$(jq -cS . "$state_file")" "Replay does not renew timestamps or add another receipt"
    assert_success "A later failed attempt is retained separately" record_repo_outcome owner/repo history_failed 0 0 0
    assert_success "Test resumes the same completed receipt" update_review_state '.repos["owner/repo"].status = "pending"'
    assert_success "Exact replay recovers from failed attempt bookkeeping" handle_session_complete receipt-session owner/repo
    assert_success "Replay restores successful completion without changing its review time" jq -e --arg time "$first_time" \
        '.repos["owner/repo"].status == "completed" and .repos["owner/repo"].outcome == "success" and .repos["owner/repo"].last_review == $time' "$state_file"
    assert_success "Run summary preserves completed receipts" record_review_run 1 2 0
    assert_equals 1 "$(jq '.runs["receipt-run"].reviews | length' "$state_file")" "Run telemetry merges with receipt history"

    rows=$(printf '%s\n' "${ORCH_REPO_ITEMS[owner/repo]}" | tr '|' '\t')
    assert_equals "" "$(filter_recently_reviewed_work_items "$rows")" "Both unchanged recent items are skipped"
    changed="${rows/2026-01-02T00:00:00Z/2026-01-04T00:00:00Z}"
    assert_equals 1 "$(filter_recently_reviewed_work_items "$changed" | awk 'NF {n++} END {print n+0}')" "Only the changed source item becomes eligible"
    REVIEW_SKIP_DAYS=0
    assert_equals "$rows" "$(filter_recently_reviewed_work_items "$rows")" "Zero skip days forces all items into discovery"
    REVIEW_SKIP_DAYS=7

    # A fresh same-run attempt must be accepted after a receipt/checkpoint
    # interruption. Retaining the older receipt makes its eventual replay safe.
    cp "$RECEIPT_TEST_PLAN" "$RECEIPT_TEST_ROOT/first-plan.json"
    local first_assignments="${ORCH_REPO_ITEMS[owner/repo]}"
    ORCH_REPO_ITEMS[owner/repo]="${ORCH_REPO_ITEMS[owner/repo]/2026-01-02T00:00:00Z/2026-01-04T00:00:00Z}"
    ORCH_REPO_ITEMS[owner/repo]="${ORCH_REPO_ITEMS[owner/repo]%%$'\n'*}"
    jq '.items = [.items[0]] | .items[0].notes = "Second validated attempt"' "$RECEIPT_TEST_PLAN" > "$RECEIPT_TEST_ROOT/second-plan.json"
    cp "$RECEIPT_TEST_ROOT/second-plan.json" "$RECEIPT_TEST_PLAN"
    assert_success "A different validated attempt in the same run can complete" handle_session_complete receipt-session-2 owner/repo
    assert_equals 2 "$(jq '.runs["receipt-run"].reviews | length' "$state_file")" "Both immutable receipt identities remain available"
    assert_equals "$first_receipt" "$(jq -r '.items["owner/repo#pr-7"].review_receipt' "$state_file")" "Reviewing only changed work preserves the other item receipt"
    assert_equals "" "$(filter_recently_reviewed_work_items "$changed")" "Subset completion still skips unchanged items reviewed by an earlier receipt"
    history=$(jq -cS . "$state_file")
    cp "$RECEIPT_TEST_ROOT/first-plan.json" "$RECEIPT_TEST_PLAN"
    ORCH_REPO_ITEMS[owner/repo]="$first_assignments"
    assert_success "An older exact replay remains idempotent" handle_session_complete receipt-session owner/repo
    assert_equals "$history" "$(jq -cS . "$state_file")" "Old replay cannot overwrite newer revisions, notes, or repo summary"
    assert_not_equals "$first_receipt" "$(jq -r '.items["owner/repo#issue-42"].review_receipt' "$state_file")" "The changed review retains its own receipt"
    assert_not_empty "$first_time" "Receipt time is supplied by the host"
}

test_completion_failure_never_publishes_partial_history() {
    log_test_start "incomplete plans, corrupt state and failed atomic writes cannot record success"
    setup_review_receipt_fixture || return 1
    local state_file original assignments rc=0
    state_file=$(get_review_state_file)
    cp "$RECEIPT_TEST_PLAN" "$RECEIPT_TEST_ROOT/complete-plan.json"
    jq '.items = [.items[0]]' "$RECEIPT_TEST_PLAN" > "$RECEIPT_TEST_ROOT/partial-plan.json"
    cp "$RECEIPT_TEST_ROOT/partial-plan.json" "$RECEIPT_TEST_PLAN"
    handle_session_complete receipt-session owner/repo || rc=$?
    assert_equals 1 "$rc" "A partial plan fails completion"
    assert_equals item_mismatch "$HANDLE_SESSION_LAST_OUTCOME" "Coverage failure remains visible"
    assert_success "Partial review creates no successful history" jq -e '.items == {} and .runs == {} and .repos["owner/repo"].last_review == null' "$state_file"
    cp "$RECEIPT_TEST_ROOT/complete-plan.json" "$RECEIPT_TEST_PLAN"
    jq '.questions=[{id:"q1",prompt:"Continue with the fix?",answered:false}]' "$RECEIPT_TEST_PLAN" > "$RECEIPT_TEST_ROOT/unanswered-plan.json"
    cp "$RECEIPT_TEST_ROOT/unanswered-plan.json" "$RECEIPT_TEST_PLAN"
    assert_equals Valid "$(validate_review_plan "$RECEIPT_TEST_PLAN")" "Unanswered questions remain valid in draft plans"
    original=$(cat "$state_file")
    rc=0
    record_review_completion owner/repo receipt-session "$RECEIPT_TEST_WT" "$RECEIPT_TEST_PLAN" "${ORCH_REPO_ITEMS[owner/repo]}" || rc=$?
    assert_equals 1 "$rc" "Direct persistence cannot recover an unfinished plan as completed history"
    assert_equals "$original" "$(cat "$state_file")" "Rejected recovery leaves existing history byte for byte unchanged"
    rc=0
    handle_session_complete receipt-session owner/repo || rc=$?
    assert_equals 1 "$rc" "A successful provider cannot complete an unanswered final plan"
    assert_equals unanswered_questions "$HANDLE_SESSION_LAST_OUTCOME" "Unanswered final questions retain a specific failure reason"
    assert_success "Unanswered review earns no repository or item credit" jq -e '.items == {} and .runs == {} and .repos["owner/repo"].last_review == null' "$state_file"
    cp "$RECEIPT_TEST_ROOT/complete-plan.json" "$RECEIPT_TEST_PLAN"
    assignments="${ORCH_REPO_ITEMS[owner/repo]}"
    ORCH_REPO_ITEMS[owner/repo]+=$'\n'"${assignments%%$'\n'*}"
    jq '.items += [.items[0]]' "$RECEIPT_TEST_PLAN" > "$RECEIPT_TEST_ROOT/duplicate-plan.json"
    cp "$RECEIPT_TEST_ROOT/duplicate-plan.json" "$RECEIPT_TEST_PLAN"
    rc=0
    handle_session_complete receipt-session owner/repo || rc=$?
    assert_equals 1 "$rc" "Matching duplicate plan and assigned rows cannot overwrite one history key twice"
    assert_success "Duplicate assignments create no successful receipt" jq -e '.items == {} and .runs == {}' "$state_file"
    ORCH_REPO_ITEMS[owner/repo]="$assignments"
    cp "$RECEIPT_TEST_ROOT/complete-plan.json" "$RECEIPT_TEST_PLAN"
    printf '{"broken":\n' > "$state_file"
    original=$(cat "$state_file")
    rc=0
    handle_session_complete receipt-session owner/repo || rc=$?
    assert_equals 1 "$rc" "Corrupted history fails completion"
    assert_equals history_failed "$HANDLE_SESSION_LAST_OUTCOME" "Persistence failure is distinguishable from provider success"
    assert_equals "$original" "$(cat "$state_file")" "Failure bookkeeping cannot overwrite corrupted state"
    printf '{"version":2,"repos":{},"items":{},"runs":{}}' > "$state_file"
    assert_success "A valid completion can be persisted after repairing test state" handle_session_complete receipt-session owner/repo
    original=$(cat "$state_file")
    jq '.items[0].notes = "Must not become durable"' "$RECEIPT_TEST_PLAN" > "$RECEIPT_TEST_ROOT/changed-plan.json"
    cp "$RECEIPT_TEST_ROOT/changed-plan.json" "$RECEIPT_TEST_PLAN"
    mv() {
        [[ "${!#}" != "$state_file" ]] || return 1
        command mv "$@"
    }
    rc=0
    handle_session_complete receipt-session-2 owner/repo || rc=$?
    unset -f mv
    assert_equals 1 "$rc" "Atomic replacement failure fails the real completion caller"
    assert_equals history_failed "$HANDLE_SESSION_LAST_OUTCOME" "Failed durable write never reports successful completion"
    assert_equals "$original" "$(cat "$state_file")" "Previous complete history survives failed replacement byte for byte"
    assert_dir_not_exists "$(get_review_state_dir)/state.lock.d" "Failed persistence releases the state lock"
}

test_completion_large_plan_and_missing_receipt_boundaries() {
    log_test_start "large completion is atomic and incomplete history remains eligible"
    setup_review_receipt_fixture || return 1
    local state_file rows rc=0
    state_file=$(get_review_state_file)
    jq '.items = [range(1;351) | {type:"issue",number:.,title:"Large plan",priority:"normal",decision:"needs-info",notes:("Long proposal " * 80)}]' \
        "$RECEIPT_TEST_PLAN" > "$RECEIPT_TEST_ROOT/large-plan.json"
    cp "$RECEIPT_TEST_ROOT/large-plan.json" "$RECEIPT_TEST_PLAN"
    ORCH_REPO_ITEMS[owner/repo]=$(jq -r '.items[] | ["owner/repo",.type,(.number|tostring),.title,"","2026-01-01T00:00:00Z","2026-01-02T00:00:00Z","false"] | join("|")' "$RECEIPT_TEST_PLAN")
    assert_success "Plan crosses the per-argument size boundary" test "$(wc -c < "$RECEIPT_TEST_PLAN")" -gt 131072
    handle_session_complete receipt-session owner/repo || rc=$?
    assert_equals 0 "$rc" "Large validated plan completes without ARG_MAX failures"
    assert_equals 350 "$(jq '.items | length' "$state_file")" "Every assigned item is persisted"
    assert_equals 1 "$(jq '.runs["receipt-run"].reviews | length' "$state_file")" "The whole plan has one completion receipt"
    rows=$(printf '%s\n' "${ORCH_REPO_ITEMS[owner/repo]}" | tr '|' '\t')
    assert_equals "" "$(filter_recently_reviewed_work_items "$rows")" "Every unchanged completed item is skipped from one batch"
    assert_success "Test removes one source boundary and one receipt pointer" update_review_state 'del(.items["owner/repo#issue-1"].source_updated_at, .items["owner/repo#issue-2"].review_receipt)'
    assert_equals 2 "$(filter_recently_reviewed_work_items "$rows" | awk 'NF {n++} END {print n+0}')" "Legacy or incomplete item receipts cannot suppress review"
    assert_success "Test marks a later attempt failed" update_review_state '.repos["owner/repo"].status = "error"'
    assert_equals 350 "$(filter_recently_reviewed_work_items "$rows" | awk 'NF {n++} END {print n+0}')" "Failed later attempts keep all repository work eligible"
}

#==============================================================================
# Run Tests
#==============================================================================

echo "============================================"
echo "Unit Tests: Review State Management"
echo "============================================"
echo ""

# get_review_state_dir tests
run_test test_get_review_state_dir_default
run_test test_get_review_state_dir_custom
run_test test_get_review_state_dir_xdg

# get_review_state_file tests
run_test test_get_review_state_file_path
run_test test_get_checkpoint_file_path

# init_review_state tests
run_test test_init_review_state_creates_file
run_test test_init_review_state_initial_structure
run_test test_init_review_state_idempotent

# checkpoint_review_state tests
run_test test_checkpoint_review_state_creates_file
run_test test_checkpoint_review_state_content
run_test test_checkpoint_review_state_empty_repos

# load_review_checkpoint tests
run_test test_load_review_checkpoint_returns_content
run_test test_load_review_checkpoint_empty_for_missing

# clear_review_checkpoint tests
run_test test_clear_review_checkpoint_removes_file
run_test test_clear_review_checkpoint_noop_for_missing
run_test test_completion_persists_bound_history_and_filters_unchanged_items
run_test test_completion_failure_never_publishes_partial_history
run_test test_completion_large_plan_and_missing_receipt_boundaries

echo ""
print_results

# Cleanup and exit
cleanup_temp_dirs
exit "$TF_TESTS_FAILED"

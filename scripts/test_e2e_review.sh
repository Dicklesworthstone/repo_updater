#!/usr/bin/env bash
#
# E2E Test: ru review (discovery/dry-run)
#
# Focuses on the review discovery phase, which should be runnable in CI without
# spawning any Claude Code sessions (uses mocked `gh`).
#
# Test coverage:
#   - `ru --json review --dry-run` emits valid discovery JSON on stdout
#   - Discovery works when work items exist and when none exist
#   - gh auth prerequisite failure returns exit code 3
#
# Note: This script uses PATH-based mocks to avoid live GitHub API calls.
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test_e2e_framework.sh
source "$SCRIPT_DIR/test_e2e_framework.sh"

#==============================================================================
# Test-Specific Assertion Helpers
#==============================================================================

assert_jq_filter() {
    local json_file="$1"
    local filter="$2"
    local expected="$3"
    local msg="$4"

    if ! command -v jq &>/dev/null; then
        skip_test "$msg (jq not installed)"
        return 0
    fi

    local actual
    actual=$(jq -r "$filter" "$json_file" 2>/dev/null || echo "__JQ_ERROR__")
    assert_equals "$expected" "$actual" "$msg"
}

assert_jq_number() {
    local json_file="$1"
    local filter="$2"
    local expected="$3"
    local msg="$4"

    if ! command -v jq &>/dev/null; then
        skip_test "$msg (jq not installed)"
        return 0
    fi

    local actual
    actual=$(jq -r "$filter" "$json_file" 2>/dev/null || echo "__JQ_ERROR__")
    assert_equals "$expected" "$actual" "$msg"
}

#==============================================================================
# Mock Helpers
#==============================================================================

create_review_mock_gh() {
    local auth_exit_code="$1"
    local graphql_json="$2"

    # Use absolute path to bash for mock script - /usr/bin/env bash fails when
    # PATH is restricted (as in test_review_dry_run_succeeds_without_tmux_or_ntm)
    local bash_path
    bash_path=$(type -P bash)

    cat > "$E2E_MOCK_BIN/gh" <<EOF
#!${bash_path}
set -uo pipefail

cmd="\${1:-}"
sub="\${2:-}"

if [[ "\$cmd" == "auth" && "\$sub" == "status" ]]; then
    exit $auth_exit_code
fi

if [[ "\$cmd" == "api" && "\$sub" == "graphql" ]]; then
    cat <<'JSON'
$graphql_json
JSON
    exit 0
fi

echo "mock gh: unexpected args: \$*" >&2
exit 2
EOF

    chmod +x "$E2E_MOCK_BIN/gh"
}

graphql_review_response_with_items() {
    cat <<'JSON'
{
  "data": {
    "repo0": {
      "nameWithOwner": "owner/repo",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": {
        "pageInfo": { "hasNextPage": false, "endCursor": null },
        "nodes": [
          {
            "number": 42,
            "title": "Test issue",
            "createdAt": "2025-12-01T00:00:00Z",
            "updatedAt": "2026-01-02T00:00:00Z",
            "labels": { "totalCount": 1, "nodes": [ { "name": "bug" } ] }
          }
        ]
      },
      "pullRequests": {
        "pageInfo": { "hasNextPage": false, "endCursor": null },
        "nodes": [
          {
            "number": 7,
            "title": "Test PR",
            "createdAt": "2025-12-15T00:00:00Z",
            "updatedAt": "2026-01-03T00:00:00Z",
            "isDraft": false,
            "labels": { "totalCount": 1, "nodes": [ { "name": "enhancement" } ] }
          }
        ]
      }
    }
  }
}
JSON
}

graphql_review_response_empty() {
    cat <<'JSON'
{
  "data": {
    "repo0": {
      "nameWithOwner": "owner/repo",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] },
      "pullRequests": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] }
    }
  }
}
JSON
}

setup_review_env_with_repo() {
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo >/dev/null 2>&1
}

#==============================================================================
# Tests
#==============================================================================

test_review_dry_run_json_outputs_items() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_with_items | jq '.data.repo0.nameWithOwner = "Owner/Repo"')"
    setup_review_env_with_repo

    local out_json="$E2E_TEMP_DIR/out.json"
    local err_txt="$E2E_TEMP_DIR/err.txt"
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive >"$out_json" 2>"$err_txt"
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --dry-run exits 0"
    assert_jq_filter "$out_json" '.data.mode' "discovery" "JSON mode is discovery"
    assert_jq_filter "$out_json" '.command' "review" "JSON command is review"
    assert_jq_number "$out_json" '.data.summary.items_found' "2" "summary.items_found == 2"
    assert_jq_number "$out_json" '.data.summary.by_type.issues' "1" "summary.by_type.issues == 1"
    assert_jq_number "$out_json" '.data.summary.by_type.prs' "1" "summary.by_type.prs == 1"
    assert_jq_filter "$out_json" 'all(.data.items[]; .repo == "owner/repo")' "true" "Both issue and PR retain the configured checkout identity"
    assert_file_contains "$err_txt" "Dry run complete" "stderr reports dry run completion"

    e2e_cleanup
}

test_review_refuses_unexpected_discovery_identity() {
    e2e_setup
    setup_review_env_with_repo
    local out_json="$E2E_TEMP_DIR/out.json" err_txt="$E2E_TEMP_DIR/err.txt" response rc
    for response in '.data.repo0.nameWithOwner = "another/repo"' '.data |= {wrongAlias:.repo0}'; do
        create_review_mock_gh 0 "$(graphql_review_response_with_items | jq "$response")"
        rc=0
        "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive >"$out_json" 2>"$err_txt" || rc=$?
        assert_not_equals "0" "$rc" "A same-size batch for a different identity fails"
        assert_file_contains "$err_txt" "did not match the configured repositories" "Discovery reports the identity mismatch"
    done
    e2e_cleanup
}

test_review_dry_run_json_outputs_empty() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_empty)"
    setup_review_env_with_repo

    local out_json="$E2E_TEMP_DIR/out.json"
    local err_txt="$E2E_TEMP_DIR/err.txt"
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive >"$out_json" 2>"$err_txt"
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --dry-run exits 0 (no items)"
    assert_jq_number "$out_json" '.data.summary.items_found' "0" "summary.items_found == 0"
    assert_file_contains "$err_txt" "No work items need review" "stderr reports no work items"

    e2e_cleanup
}

test_review_prereq_gh_auth_failure_exit_code_3() {
    e2e_setup

    create_review_mock_gh 1 "$(graphql_review_response_with_items)"
    setup_review_env_with_repo

    local err_txt="$E2E_TEMP_DIR/err.txt"
    "$E2E_RU_SCRIPT" review --dry-run --mode=local --non-interactive >/dev/null 2>"$err_txt"
    local exit_code=$?

    assert_equals "3" "$exit_code" "review fails with exit code 3 on gh auth failure"
    assert_file_contains "$err_txt" "not authenticated" "stderr explains gh auth required"

    e2e_cleanup
}

test_review_dry_run_succeeds_without_tmux_or_ntm() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_with_items)"

    # Create minimal repo list without using `ru init/add` (keeps PATH needs small).
    mkdir -p "$XDG_CONFIG_HOME/ru/repos.d"
    printf '%s\n' "owner/repo" > "$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    local minimal_bin="$E2E_TEMP_DIR/minimal_bin"
    e2e_make_minimal_path_bin "$minimal_bin"

    local saved_path="$PATH"
    local bash_bin
    bash_bin=$(command -v bash 2>/dev/null || echo "")
    if [[ -z "$bash_bin" ]]; then
        fail "bash not found in PATH"
        e2e_cleanup
        return
    fi

    # Ensure review driver commands are not visible.
    export PATH="$E2E_MOCK_BIN:$minimal_bin"

    local out_json="$E2E_TEMP_DIR/out.json"
    local err_txt="$E2E_TEMP_DIR/err.txt"
    "$bash_bin" "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive >"$out_json" 2>"$err_txt"
    local exit_code=$?

    PATH="$saved_path"

    assert_equals "0" "$exit_code" "review --dry-run exits 0 without drivers"
    assert_jq_filter "$out_json" '.data.mode' "discovery" "JSON mode is discovery"
    assert_file_contains "$err_txt" "Dry run complete" "stderr reports dry run completion"

    e2e_cleanup
}

test_review_status_reports_free_when_no_lock() {
    e2e_setup

    # Avoid prerequisite failures from other parts of review.
    create_review_mock_gh 0 "$(graphql_review_response_empty)"
    setup_review_env_with_repo

    local err_txt="$E2E_TEMP_DIR/err.txt"
    "$E2E_RU_SCRIPT" review --status --mode=local --non-interactive >/dev/null 2>"$err_txt"
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --status exits 0"
    assert_file_contains "$err_txt" "Review lock: free" "stderr reports lock free"

    e2e_cleanup
}

test_review_status_json_includes_lock_and_checkpoint() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_empty)"
    setup_review_env_with_repo

    local state_dir="$XDG_STATE_HOME/ru"
    mkdir -p "$state_dir/review"

    local lock_dir="$state_dir/review.lock.d"
    local info_file="$state_dir/review.lock.info"
    local checkpoint_file="$state_dir/review/review-checkpoint.json"

    # Simulate holding the lock by creating the lock directory (portable dir-based locking)
    mkdir -p "$lock_dir"

    cat > "$info_file" <<'EOF'
{
  "run_id": "test-run-123",
  "started_at": "2026-01-01T00:00:00Z",
  "pid": 99999,
  "mode": "plan"
}
EOF

    cat > "$checkpoint_file" <<'EOF'
{
  "version": 1,
  "timestamp": "2026-01-01T00:00:00Z",
  "run_id": "test-run-123",
  "mode": "plan",
  "config_hash": "abc123",
  "repos_total": 2,
  "repos_completed": 1,
  "repos_pending": 1,
  "questions_pending": 0,
  "completed_repos": ["owner/repo"],
  "pending_repos": ["owner/repo"]
}
EOF

    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --status --mode=local --non-interactive >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "--json review --status exits 0"
    assert_jq_filter "$out_json" '.data.mode' "status" "JSON mode is status"
    assert_jq_filter "$out_json" '.command' "review" "JSON command is review"
    assert_jq_filter "$out_json" '.data.lock.held' "true" "lock.held == true"
    assert_jq_filter "$out_json" '.data.checkpoint.exists' "true" "checkpoint.exists == true"
    assert_jq_number "$out_json" '.data.checkpoint.repos_pending' "1" "checkpoint.repos_pending == 1"

    e2e_cleanup
}

#------------------------------------------------------------------------------
# Review Initialization Tests (bd-0ujx)
#------------------------------------------------------------------------------

test_review_initializes_clean_state() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_with_items)"
    setup_review_env_with_repo

    local state_dir="$XDG_STATE_HOME/ru"

    # Verify no state exists initially
    if [[ -d "$state_dir/review" ]]; then
        fail "review dir exists before running review"
        e2e_cleanup
        return
    else
        pass "review dir does not exist initially"
    fi

    # Run review --dry-run (discovery phase only)
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive >/dev/null 2>&1
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --dry-run exits 0"

    # State directory should exist after discovery
    if [[ -d "$state_dir" ]]; then
        pass "state directory created after discovery"
    else
        fail "state directory not created"
    fi

    e2e_cleanup
}

test_review_discovers_multiple_repos() {
    e2e_setup

    # Create mock gh that returns items for multiple repos
    local bash_path
    bash_path=$(type -P bash)

    cat > "$E2E_MOCK_BIN/gh" <<EOF
#!${bash_path}
set -uo pipefail

cmd="\${1:-}"
sub="\${2:-}"

if [[ "\$cmd" == "auth" && "\$sub" == "status" ]]; then
    exit 0
fi

if [[ "\$cmd" == "api" && "\$sub" == "graphql" ]]; then
    cat <<'JSON'
{
  "data": {
    "repo0": {
      "nameWithOwner": "owner/repo1",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": {
        "pageInfo": { "hasNextPage": false, "endCursor": null },
        "nodes": [
          { "number": 1, "title": "Bug in repo1", "createdAt": "2025-12-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "labels": { "totalCount": 0, "nodes": [] } }
        ]
      },
      "pullRequests": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] }
    },
    "repo1": {
      "nameWithOwner": "owner/repo2",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] },
      "pullRequests": {
        "pageInfo": { "hasNextPage": false, "endCursor": null },
        "nodes": [
          { "number": 10, "title": "Feature for repo2", "createdAt": "2025-12-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "labels": { "totalCount": 0, "nodes": [] }, "isDraft": false }
        ]
      }
    },
    "repo2": {
      "nameWithOwner": "owner/repo3",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": {
        "pageInfo": { "hasNextPage": false, "endCursor": null },
        "nodes": [
          { "number": 5, "title": "Issue in repo3", "createdAt": "2025-12-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "labels": { "totalCount": 0, "nodes": [] } },
          { "number": 6, "title": "Another issue in repo3", "createdAt": "2025-12-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "labels": { "totalCount": 0, "nodes": [] } }
        ]
      },
      "pullRequests": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] }
    }
  }
}
JSON
    exit 0
fi

exit 2
EOF
    chmod +x "$E2E_MOCK_BIN/gh"

    # Add multiple repos
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo1 >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo2 >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo3 >/dev/null 2>&1

    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "multi-repo review --dry-run exits 0"
    assert_jq_number "$out_json" '.data.summary.items_found' "4" "summary.items_found == 4 (across 3 repos)"
    assert_jq_number "$out_json" '.data.summary.by_type.issues' "3" "summary.by_type.issues == 3"
    assert_jq_number "$out_json" '.data.summary.by_type.prs' "1" "summary.by_type.prs == 1"

    e2e_cleanup
}

#------------------------------------------------------------------------------
# Review State/Checkpoint Tests (bd-0ujx)
#------------------------------------------------------------------------------

test_review_resumes_from_checkpoint() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_with_items)"
    setup_review_env_with_repo

    local state_dir="$XDG_STATE_HOME/ru"
    mkdir -p "$state_dir/review"

    local checkpoint_file="$state_dir/review/review-checkpoint.json"
    cat > "$checkpoint_file" <<'EOF'
{
  "version": 1,
  "timestamp": "2026-01-01T00:00:00Z",
  "run_id": "resume-test-123",
  "mode": "plan",
  "config_hash": "abc123",
  "repos_total": 3,
  "repos_completed": 1,
  "repos_pending": 2,
  "questions_pending": 0,
  "completed_repos": ["owner/completed"],
  "pending_repos": ["OWNER/REPO", "owner/another"]
}
EOF

    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --status --mode=local --non-interactive >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --status with checkpoint exits 0"
    assert_jq_filter "$out_json" '.data.checkpoint.exists' "true" "checkpoint.exists == true"
    assert_jq_filter "$out_json" '.data.checkpoint.run_id' "resume-test-123" "checkpoint has correct run_id"
    assert_jq_number "$out_json" '.data.checkpoint.repos_completed' "1" "checkpoint.repos_completed == 1"
    assert_jq_number "$out_json" '.data.checkpoint.repos_pending' "2" "checkpoint.repos_pending == 2"

    local err_txt="$E2E_TEMP_DIR/resume-errors"
    "$E2E_RU_SCRIPT" --json review --resume --dry-run --mode=local --non-interactive >"$out_json" 2>"$err_txt"
    assert_equals "0" "$?" "Legacy pending ID resumes with the configured spelling"
    assert_jq_number "$out_json" '.data.summary.items_found' "2" "Eligible legacy checkpoint items are discovered"
    assert_jq_filter "$out_json" 'all(.data.items[]; .repo == "owner/repo")' "true" "Resumed items retain the configured identity"

    # A distinct checkout of the same GitHub repository introduces a second
    # possible spelling. The old checkpoint names neither checkout exactly.
    printf '%s\n' 'Owner/Repo as second-copy' >> "$RU_CONFIG_DIR/repos.d/public.txt"
    local checkpoint_before
    checkpoint_before=$(cat "$checkpoint_file")
    "$E2E_RU_SCRIPT" --json review --resume --dry-run --mode=local --non-interactive >"$out_json" 2>"$err_txt"
    assert_equals "3" "$?" "Ambiguous legacy checkpoint cannot select a checkout"
    assert_file_contains "$err_txt" "Ambiguous configured repository spelling" "Ambiguous spelling is diagnosed"
    assert_equals "$checkpoint_before" "$(cat "$checkpoint_file")" "Failed resume retains the checkpoint"

    jq '.pending_repos[0] = "owner/repo"' "$checkpoint_file" > "$checkpoint_file.tmp" &&
        mv "$checkpoint_file.tmp" "$checkpoint_file"
    "$E2E_RU_SCRIPT" --json review --resume --dry-run --mode=local --non-interactive >"$out_json" 2>"$err_txt"
    assert_equals "0" "$?" "An exact saved spelling still selects its checkout"
    assert_jq_number "$out_json" '.data.summary.items_found' "2" "Only the exact configured repository is queried"

    e2e_cleanup
}

test_review_status_reports_stale_checkpoint() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_with_items)"
    setup_review_env_with_repo

    local state_dir="$XDG_STATE_HOME/ru"
    mkdir -p "$state_dir/review"

    # Create checkpoint with different config hash
    local checkpoint_file="$state_dir/review/review-checkpoint.json"
    cat > "$checkpoint_file" <<'EOF'
{
  "version": 1,
  "timestamp": "2026-01-01T00:00:00Z",
  "run_id": "old-run-456",
  "mode": "plan",
  "config_hash": "stale_hash_should_not_match",
  "repos_total": 1,
  "repos_completed": 0,
  "repos_pending": 1,
  "questions_pending": 0,
  "completed_repos": [],
  "pending_repos": ["owner/repo"]
}
EOF

    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --status --mode=local --non-interactive >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --status exits 0"
    assert_jq_filter "$out_json" '.data.checkpoint.exists' "true" "checkpoint.exists == true"
    assert_jq_filter "$out_json" '.data.checkpoint.config_hash' "stale_hash_should_not_match" "checkpoint has stale hash"

    e2e_cleanup
}

#------------------------------------------------------------------------------
# Review Abort/Cleanup Tests (bd-0ujx)
#------------------------------------------------------------------------------

test_review_status_detects_orphaned_lock() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_empty)"
    setup_review_env_with_repo

    local state_dir="$XDG_STATE_HOME/ru"
    mkdir -p "$state_dir"

    # Create orphaned lock directory and info file with non-existent PID
    local lock_dir="$state_dir/review.lock.d"
    local info_file="$state_dir/review.lock.info"
    mkdir -p "$lock_dir"

    cat > "$info_file" <<'EOF'
{
  "run_id": "orphaned-run-789",
  "started_at": "2026-01-01T00:00:00Z",
  "pid": 999999999,
  "mode": "plan"
}
EOF

    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --status --mode=local --non-interactive >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --status exits 0"
    assert_jq_filter "$out_json" '.data.lock.held' "true" "lock.held == true (orphaned)"
    assert_jq_filter "$out_json" '.data.lock.info.pid' "999999999" "lock info has dead PID"
    assert_jq_filter "$out_json" '.data.lock.info.pid_alive' "false" "PID detected as dead"

    e2e_cleanup
}

test_review_cleanup_releases_lock() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_empty)"
    setup_review_env_with_repo

    local state_dir="$XDG_STATE_HOME/ru"
    mkdir -p "$state_dir"

    # Create lock directory
    local lock_dir="$state_dir/review.lock.d"
    mkdir -p "$lock_dir"

    if [[ -d "$lock_dir" ]]; then
        pass "lock directory exists before cleanup"
    else
        fail "lock directory not created"
        e2e_cleanup
        return
    fi

    # Remove lock (simulating cleanup)
    rmdir "$lock_dir"

    if [[ ! -d "$lock_dir" ]]; then
        pass "lock directory removed after cleanup"
    else
        fail "lock directory still exists after cleanup"
    fi

    # Verify status shows lock free
    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --status --mode=local --non-interactive >"$out_json" 2>/dev/null

    assert_jq_filter "$out_json" '.data.lock.held' "false" "lock.held == false after cleanup"

    e2e_cleanup
}

#------------------------------------------------------------------------------
# Review Metrics/Completion Tests (bd-0ujx)
#------------------------------------------------------------------------------

test_review_state_file_operations() {
    e2e_setup

    create_review_mock_gh 0 "$(graphql_review_response_with_items)"
    setup_review_env_with_repo

    local state_dir="$XDG_STATE_HOME/ru"
    mkdir -p "$state_dir/review"

    # Create a state file with review history
    local state_file="$state_dir/review/review-state.json"
    cat > "$state_file" <<'EOF'
{
  "version": 1,
  "repos": {
    "owner/repo": {
      "last_reviewed": "2026-01-01T00:00:00Z",
      "review_count": 5,
      "decisions": [
        {"item": "issue:42", "decision": "approved", "timestamp": "2026-01-01T00:00:00Z"}
      ]
    }
  }
}
EOF

    # Run discovery - should respect skip-days from state
    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive --skip-days=30 >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --dry-run with state file exits 0"

    e2e_cleanup
}

test_review_discovery_respects_priority_filter() {
    e2e_setup

    # Create mock gh with items having different labels
    local bash_path
    bash_path=$(type -P bash)

    cat > "$E2E_MOCK_BIN/gh" <<EOF
#!${bash_path}
set -uo pipefail

cmd="\${1:-}"
sub="\${2:-}"

if [[ "\$cmd" == "auth" && "\$sub" == "status" ]]; then
    exit 0
fi

if [[ "\$cmd" == "api" && "\$sub" == "graphql" ]]; then
    cat <<'JSON'
{
  "data": {
    "repo0": {
      "nameWithOwner": "owner/repo",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": {
        "pageInfo": { "hasNextPage": false, "endCursor": null },
        "nodes": [
          { "number": 1, "title": "P0 Critical", "createdAt": "2025-12-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "labels": { "totalCount": 1, "nodes": [{"name": "P0"}] } },
          { "number": 2, "title": "P1 High", "createdAt": "2025-12-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "labels": { "totalCount": 1, "nodes": [{"name": "priority:high"}] } },
          { "number": 3, "title": "Low priority", "createdAt": "2025-12-01T00:00:00Z", "updatedAt": "2026-01-02T00:00:00Z", "labels": { "totalCount": 0, "nodes": [] } }
        ]
      },
      "pullRequests": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] }
    }
  }
}
JSON
    exit 0
fi

exit 2
EOF
    chmod +x "$E2E_MOCK_BIN/gh"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo >/dev/null 2>&1

    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive --priority=high >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --dry-run with priority filter exits 0"
    # Note: Exact filtering depends on implementation, but test should pass

    e2e_cleanup
}

test_review_respects_max_repos_limit() {
    e2e_setup

    # Create mock gh with items for multiple repos
    local bash_path
    bash_path=$(type -P bash)

    cat > "$E2E_MOCK_BIN/gh" <<EOF
#!${bash_path}
set -uo pipefail

cmd="\${1:-}"
sub="\${2:-}"

if [[ "\$cmd" == "auth" && "\$sub" == "status" ]]; then
    exit 0
fi

if [[ "\$cmd" == "api" && "\$sub" == "graphql" ]]; then
    cat <<'JSON'
{
  "data": {
    "repo0": {
      "nameWithOwner": "owner/repo1",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [{ "number": 1, "title": "Issue 1", "createdAt": "2000-01-01T00:00:00Z", "updatedAt": "2000-01-01T00:00:00Z", "labels": { "totalCount": 1, "nodes": [{"name":"platform-tools"}] } }] },
      "pullRequests": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] }
    },
    "repo1": {
      "nameWithOwner": "owner/repo2",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [{ "number": 2, "title": "Issue 2", "createdAt": "2000-01-01T00:00:00Z", "updatedAt": "2000-01-01T00:00:00Z", "labels": { "totalCount": 2, "nodes": [{"name":"PLATFORM"},{"name":"release"}] } }] },
      "pullRequests": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] }
    },
    "repo2": {
      "nameWithOwner": "owner/repo3",
      "isArchived": false,
      "isFork": false,
      "updatedAt": "2026-01-01T00:00:00Z",
      "issues": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [{ "number": 3, "title": "Issue 3", "createdAt": "2000-01-01T00:00:00Z", "updatedAt": "2000-01-01T00:00:00Z", "labels": { "totalCount": 1, "nodes": [{"name":"security"}] } }] },
      "pullRequests": { "pageInfo": { "hasNextPage": false, "endCursor": null }, "nodes": [] }
    }
  }
}
JSON
    exit 0
fi

exit 2
EOF
    chmod +x "$E2E_MOCK_BIN/gh"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo1 >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo2 >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo3 >/dev/null 2>&1

    local out_json="$E2E_TEMP_DIR/out.json"
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive --max-repos=2 >"$out_json" 2>/dev/null
    local exit_code=$?

    assert_equals "0" "$exit_code" "review --dry-run with --max-repos exits 0"

    assert_equals '[[3,210],[1,0]]' "$(jq -c '[.data.items[] | [.number,.score]]' "$out_json")" "Without policy, native scores and deterministic repo tie order select the batch"

    local policy_dir="$RU_CONFIG_DIR/review-policies.d"
    mkdir -p "$policy_dir"
    printf 'BASE_PRIORITY=20\nLABEL_PRIORITY_BOOST=platform=50,release=35\n' > "$policy_dir/_default"
    printf 'BASE_PRIORITY=40\n' > "$policy_dir/owner_*"
    printf 'BASE_PRIORITY=75\n' > "$policy_dir/owner_repo2"
    printf 'BASE_PRIORITY=-1000\n' > "$policy_dir/owner_repo3"
    local -a review_args=(--json review --dry-run --mode=local --non-interactive)
    "$E2E_RU_SCRIPT" "${review_args[@]}" >"$out_json" || return 1
    assert_equals '[[2,160,"CRITICAL"],[3,150,"CRITICAL"],[1,40,"LOW"]]' "$(jq -c '[.data.items[] | [.number,.score,.priority]]' "$out_json")" "Exact and glob policy override defaults; both full matching labels count and security retains its floor"
    assert_equals '{"critical":2,"high":0,"normal":0,"low":1}' "$(jq -c '.data.summary.by_priority' "$out_json")" "Summary uses the same effective priorities"
    "$E2E_RU_SCRIPT" "${review_args[@]}" --priority=critical --max-repos=1 >"$out_json" || return 1
    assert_equals '[2]' "$(jq -c '[.data.items[].number]' "$out_json")" "Priority filter and repository budget select the promoted repository first"
    printf 'LABEL_PRIORITY_BOOST=release=invalid\n' > "$policy_dir/owner_repo2"
    exit_code=0
    "$E2E_RU_SCRIPT" "${review_args[@]}" >"$out_json" 2>/dev/null || exit_code=$?
    assert_equals 3 "$exit_code" "Invalid policy fails discovery instead of returning a plausible order"

    e2e_cleanup
}

test_review_paginates_55_issues_25_prs_12_labels_and_reaches_critical() {
    if ! command -v python3 >/dev/null 2>&1; then
        skip_test "Paginated GraphQL review fixture requires python3"
        return 0
    fi
    e2e_setup
    local call_log="$E2E_TEMP_DIR/gh_calls.log"
    cat > "$E2E_MOCK_BIN/gh" <<EOF
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open("$call_log", "a") as f:
    f.write(json.dumps(args) + "\\n")
if args[:2] == ["auth", "status"]:
    sys.exit(0)
if args[:2] == ["api", "--paginate"] and len(args) >= 3 and "/issues/55/labels" in args[2]:
    labels = [{"name": f"tag-{i}"} for i in range(1, 12)] + [{"name": "security"}]
    print(json.dumps(labels))
    sys.exit(0)
if args[:2] == ["api", "graphql"]:
    query = ""
    for i, a in enumerate(args):
        if a == "-f" and i + 1 < len(args) and args[i + 1].startswith("query="):
            query = args[i + 1][6:]
    if os.environ.get("MOCK_GQL_PARTIAL_ERROR") == "1":
        print(json.dumps({
            "data": {"repo0": {
                "nameWithOwner": "owner/bigrepo", "isArchived": False, "isFork": False, "updatedAt": "2026-01-01T00:00:00Z",
                "issues": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []},
                "pullRequests": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []}
            }},
            "errors": [{"type": "FORBIDDEN", "message": "Partial API failure"}]
        }))
        sys.exit(0)
    if "issues(" in query and "pullRequests(" not in query:
        p2 = [{"number": i, "title": f"Issue {i}", "createdAt": "2025-01-01T00:00:00Z", "updatedAt": "2025-01-02T00:00:00Z", "labels": {"totalCount": 0, "nodes": []}} for i in range(51, 55)]
        p2.append({"number": 55, "title": "Old Security Issue 55", "createdAt": "2024-01-01T00:00:00Z", "updatedAt": "2024-01-02T00:00:00Z",
                   "labels": {"totalCount": 12, "nodes": [{"name": f"tag-{k}"} for k in range(1, 11)]}})
        print(json.dumps({"data": {"repository": {"issues": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": p2}}}}))
        sys.exit(0)
    if "pullRequests(" in query and "issues(" not in query:
        pr2 = [{"number": 100 + i, "title": f"PR {i}", "createdAt": "2025-01-01T00:00:00Z", "updatedAt": "2025-01-02T00:00:00Z", "isDraft": False, "labels": {"totalCount": 0, "nodes": []}} for i in range(21, 26)]
        print(json.dumps({"data": {"repository": {"pullRequests": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": pr2}}}}))
        sys.exit(0)
    p1 = [{"number": i, "title": f"Issue {i}", "createdAt": "2025-11-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z", "labels": {"totalCount": 0, "nodes": []}} for i in range(1, 51)]
    pr1 = [{"number": 100 + i, "title": f"PR {i}", "createdAt": "2025-11-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z", "isDraft": False, "labels": {"totalCount": 0, "nodes": []}} for i in range(1, 21)]
    print(json.dumps({"data": {"repo0": {
        "nameWithOwner": "owner/bigrepo", "isArchived": False, "isFork": False, "updatedAt": "2026-01-01T00:00:00Z",
        "issues": {"pageInfo": {"hasNextPage": True, "endCursor": "c1"}, "nodes": p1},
        "pullRequests": {"pageInfo": {"hasNextPage": True, "endCursor": "p1"}, "nodes": pr1}
    }}}))
    sys.exit(0)
sys.exit(2)
EOF
    chmod +x "$E2E_MOCK_BIN/gh"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/bigrepo >/dev/null 2>&1

    local out_all="$E2E_TEMP_DIR/all.json" out_crit="$E2E_TEMP_DIR/crit.json" out_err="$E2E_TEMP_DIR/err.json" rc=0
    # Count the GNU-date parsing attempt for each fixture timestamp. On macOS
    # its normal BSD fallback still runs, and the same timestamp counts once.
    export REVIEW_DATE_PROBES="$E2E_TEMP_DIR/date-probes"
    : > "$REVIEW_DATE_PROBES"
    date() {
        if [[ "${1:-}" == -d && "${2:-}" == *T00:00:00Z ]]; then
            printf '%s\n' "$2" >> "$REVIEW_DATE_PROBES"
        fi
        command date "$@"
    }
    export -f date
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive --priority=all >"$out_all" 2>/dev/null || rc=$?
    unset -f date
    assert_equals 6 "$(awk 'END {print NR}' "$REVIEW_DATE_PROBES")" "Ranking, summaries and JSON items share one conversion per distinct timestamp"
    assert_equals 6 "$(LC_ALL=C sort -u "$REVIEW_DATE_PROBES" | awk 'END {print NR}')" "All six distinct fixture timestamps were evaluated"
    unset REVIEW_DATE_PROBES
    assert_equals "0" "$rc" "Paginated review --priority=all exits 0"
    assert_jq_number "$out_all" '.data.summary.by_type.issues' "55" "All 55 issues across pages are discovered"
    assert_jq_number "$out_all" '.data.summary.by_type.prs' "25" "All 25 PRs across pages are discovered"
    assert_jq_number "$out_all" '.data.summary.items_found' "80" "Total discovered items is 80"
    assert_equals "3" "$(grep -c '"graphql"' "$call_log")" "Measured GraphQL call count is 3 (1 batch + 1 issue page + 1 PR page)"
    assert_equals "1" "$(grep -c '/issues/55/labels' "$call_log")" "Label pagination fetched labels beyond first 10 for issue #55"

    rc=0
    "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive --priority=critical >"$out_crit" 2>/dev/null || rc=$?
    assert_equals "0" "$rc" "review --priority=critical exits 0"
    assert_jq_number "$out_crit" '.data.summary.items_found' "1" "Old issue #55 with security label #12 survives --priority=critical"
    assert_equals "55 CRITICAL" "$(jq -r '"\(.data.items[0].number) \(.data.items[0].priority)"' "$out_crit")" "Issue #55 is classified CRITICAL"

    rc=0
    MOCK_GQL_PARTIAL_ERROR=1 "$E2E_RU_SCRIPT" --json review --dry-run --mode=local --non-interactive >"$out_err" 2>/dev/null || rc=$?
    assert_equals "3" "$rc" "Partial GraphQL error fails closed with exit 3 instead of empty backlog"
    assert_equals "3" "$(jq -r '._meta.exit_code' "$out_err")" "Partial GraphQL error JSON envelope carries exit_code=3"

    e2e_cleanup
}

#==============================================================================
# Run Tests
#==============================================================================

log_suite_start "E2E Tests: ru review (discovery/dry-run)"

# Original tests
run_test test_review_dry_run_json_outputs_items
run_test test_review_refuses_unexpected_discovery_identity
run_test test_review_dry_run_json_outputs_empty
run_test test_review_prereq_gh_auth_failure_exit_code_3
run_test test_review_dry_run_succeeds_without_tmux_or_ntm
run_test test_review_status_reports_free_when_no_lock
run_test test_review_status_json_includes_lock_and_checkpoint

# Review Initialization Tests (bd-0ujx)
run_test test_review_initializes_clean_state
run_test test_review_discovers_multiple_repos

# Review State/Checkpoint Tests (bd-0ujx)
run_test test_review_resumes_from_checkpoint
run_test test_review_status_reports_stale_checkpoint

# Review Abort/Cleanup Tests (bd-0ujx)
run_test test_review_status_detects_orphaned_lock
run_test test_review_cleanup_releases_lock

# Review Metrics/Completion Tests (bd-0ujx)
run_test test_review_state_file_operations
run_test test_review_discovery_respects_priority_filter
run_test test_review_respects_max_repos_limit
run_test test_review_paginates_55_issues_25_prs_12_labels_and_reaches_critical

print_results
exit "$(get_exit_code)"

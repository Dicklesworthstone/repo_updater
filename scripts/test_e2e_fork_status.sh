#!/usr/bin/env bash
#
# test_e2e_fork_status.sh - E2E tests for ru fork-status command
#
# Tests fork sync status reporting against upstream remotes.
# Uses local bare repos as remotes (no network).
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test_e2e_framework.sh
source "$SCRIPT_DIR/test_e2e_framework.sh"

#==============================================================================
# Test Helpers
#==============================================================================

# Create a simulated fork setup: origin (bare) + upstream (bare) + local clone
# Args: $1=repo_name
# Outputs: sets UPSTREAM_DIR, ORIGIN_DIR, LOCAL_DIR in caller
setup_fork_env() {
    local repo_name="$1" repo_owner="${2:-test_owner}"

    UPSTREAM_DIR="$E2E_TEMP_DIR/remotes/${repo_name}_upstream.git"
    ORIGIN_DIR="$E2E_TEMP_DIR/remotes/${repo_name}_origin.git"
    LOCAL_DIR="$RU_PROJECTS_DIR/${repo_name}"

    # Create upstream bare repo with initial commit on 'main' branch
    git init --bare --initial-branch=main "$UPSTREAM_DIR" --quiet
    local tmp_clone="$E2E_TEMP_DIR/tmp_clone_${repo_name}"
    git clone "$UPSTREAM_DIR" "$tmp_clone" --quiet 2>/dev/null
    git -C "$tmp_clone" checkout -b main --quiet 2>/dev/null || true
    echo "initial" > "$tmp_clone/README.md"
    git -C "$tmp_clone" add README.md
    git -C "$tmp_clone" commit -m "Initial commit" --quiet
    git -C "$tmp_clone" push origin main --quiet 2>/dev/null

    # Create origin bare repo (fork) by cloning upstream
    git clone --bare "$UPSTREAM_DIR" "$ORIGIN_DIR" --quiet 2>/dev/null

    # Clone from origin and add upstream remote
    git clone "$ORIGIN_DIR" "$LOCAL_DIR" --quiet 2>/dev/null
    git -C "$LOCAL_DIR" remote set-url origin "https://github.com/$repo_owner/$repo_name.git"
    git -C "$LOCAL_DIR" config "url.$ORIGIN_DIR.insteadOf" "https://github.com/$repo_owner/$repo_name.git"
    git -C "$LOCAL_DIR" remote add upstream "$UPSTREAM_DIR"
    git -C "$LOCAL_DIR" fetch upstream --quiet 2>/dev/null

    # Set upstream HEAD ref so get_upstream_default_branch works
    git -C "$LOCAL_DIR" symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/main 2>/dev/null || true
}

# Initialize ru config with a repo
# Args: $1=repo_spec
init_fork_config() {
    local repo_spec="$1"
    rm -rf "$XDG_CONFIG_HOME/ru"
    "$E2E_RU_SCRIPT" init --non-interactive >/dev/null 2>&1
    echo "$repo_spec" >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
}

# Add commits to upstream
# Args: $1=upstream_dir $2=message
add_upstream_commit() {
    local upstream_dir="$1"
    local msg="$2"
    local tmp_clone="$E2E_TEMP_DIR/tmp_upstream_${RANDOM}"
    git clone "$upstream_dir" "$tmp_clone" --quiet 2>/dev/null
    echo "$msg" >> "$tmp_clone/README.md"
    git -C "$tmp_clone" add README.md
    git -C "$tmp_clone" commit -m "$msg" --quiet
    git -C "$tmp_clone" push origin main --quiet 2>/dev/null
}

# Add local commits to the fork
# Args: $1=local_dir $2=message
add_local_commit() {
    local local_dir="$1"
    local msg="$2"
    echo "$msg" >> "$local_dir/local_file.txt"
    git -C "$local_dir" add local_file.txt
    git -C "$local_dir" commit -m "$msg" --quiet
}

#==============================================================================
# Tests
#==============================================================================

test_no_upstream_skips() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    # Create a repo without upstream remote
    local bare="$E2E_TEMP_DIR/remotes/nofork.git"
    git init --bare --initial-branch=main "$bare" --quiet
    local clone="$RU_PROJECTS_DIR/nofork"
    git clone "$bare" "$clone" --quiet 2>/dev/null
    git -C "$clone" checkout -b main --quiet 2>/dev/null || true
    echo "data" > "$clone/file.txt"
    git -C "$clone" add file.txt
    git -C "$clone" commit -m "init" --quiet

    git -C "$clone" remote set-url origin "https://github.com/test_owner/nofork.git"
    git -C "$clone" config "url.$bare.insteadOf" "https://github.com/test_owner/nofork.git"
    init_fork_config "test_owner/nofork"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status exits 0 when no forks found"
    assert_contains "$output" "0 checked" "Reports 0 repos checked"

    e2e_cleanup
}

test_synced_state() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "syncrepo"
    init_fork_config "test_owner/syncrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status exits 0 for synced repo"
    assert_contains "$output" "synced" "Reports synced status"
    assert_contains "$output" "1 synced" "Summary shows 1 synced"

    e2e_cleanup
}

test_behind_upstream() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "behindrepo"

    # Add commits to upstream
    add_upstream_commit "$UPSTREAM_DIR" "upstream change 1"
    add_upstream_commit "$UPSTREAM_DIR" "upstream change 2"

    init_fork_config "test_owner/behindrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status exits 0"
    assert_contains "$output" "behind" "Reports behind status"
    assert_contains "$output" "1 behind" "Summary shows 1 behind"

    e2e_cleanup
}

test_ahead_of_upstream() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "aheadrepo"

    # Add local commits
    add_local_commit "$LOCAL_DIR" "local change 1"

    init_fork_config "test_owner/aheadrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status exits 0"
    assert_contains "$output" "ahead" "Reports ahead status"
    assert_contains "$output" "polluted" "Detects pollution"
    assert_contains "$output" "1 polluted" "Summary shows 1 polluted"

    e2e_cleanup
}

test_diverged_state() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "divergerepo"

    # Add upstream commits
    add_upstream_commit "$UPSTREAM_DIR" "upstream diverge"

    # Add local commits
    add_local_commit "$LOCAL_DIR" "local diverge"

    # Fetch to see both sides
    git -C "$LOCAL_DIR" fetch upstream --quiet 2>/dev/null

    init_fork_config "test_owner/divergerepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status exits 0"
    assert_contains "$output" "diverged" "Reports diverged status"
    assert_contains "$output" "1 diverged" "Summary shows 1 diverged"

    e2e_cleanup
}

test_pollution_detection() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "polluterepo"

    # Add local commits directly on main (this is "pollution")
    add_local_commit "$LOCAL_DIR" "accidental commit on main"

    init_fork_config "test_owner/polluterepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status exits 0"
    assert_contains "$output" "polluted" "Detects main branch pollution"

    e2e_cleanup
}

test_dry_run() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "dryrunrepo"

    init_fork_config "test_owner/dryrunrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --dry-run --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status --dry-run exits 0"
    # Dry-run for fork-status behaves the same since it's read-only
    assert_contains "$output" "Fork Status" "Shows fork status header"

    e2e_cleanup
}

test_repos_filter() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "matchrepo" match_owner
    local UPSTREAM_DIR2 ORIGIN_DIR2 LOCAL_DIR2
    setup_fork_env "nomatchrepo" other_owner

    init_fork_config "match_owner/matchrepo"
    echo "other_owner/nomatchrepo" >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --repos='match_owner/*' --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status with --repos filter exits 0"
    assert_contains "$output" "matchrepo" "Shows matching repo"

    e2e_cleanup
}

test_json_output() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "jsonrepo"

    add_upstream_commit "$UPSTREAM_DIR" "json test commit"

    init_fork_config "test_owner/jsonrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --json 2>/dev/null) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-status --json exits 0"
    assert_contains "$output" '"command": "fork-status"' "JSON has correct command field"
    assert_contains "$output" '"repo":"test_owner/jsonrepo"' "JSON has repo field"
    assert_contains "$output" '"behind"' "JSON has behind field"
    assert_equals "0" "$(printf '%s\n' "$output" | jq -r '._meta.exit_code' 2>/dev/null)" "JSON reports the exit code"

    e2e_cleanup
}

test_json_without_config_or_repos() {
    e2e_setup

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "fork-status --json without config exits 0"
    assert_equals "1 0 0" "$(printf '%s\n' "$output" | jq -s -r '"\(length) \(.[0].data.total) \(.[0]._meta.exit_code)"' 2>/dev/null)" \
        "without config it prints one empty JSON result"

    init_fork_config ""
    exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "fork-status --json with no repos exits 0"
    assert_equals "1 0 0" "$(printf '%s\n' "$output" | jq -s -r '"\(length) \(.[0].data.total) \(.[0]._meta.exit_code)"' 2>/dev/null)" \
        "with no repos it prints one empty JSON result"

    e2e_cleanup
}

test_fetch_failure_mixed_with_synced() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR output rc=0 rows
    setup_fork_env "unreachable" owner
    git -C "$LOCAL_DIR" remote set-url upstream "$E2E_TEMP_DIR/unavailable.git"
    setup_fork_env "reachable" owner
    init_fork_config "owner/unreachable"
    printf '%s\n' 'owner/reachable' >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    output=$("$E2E_RU_SCRIPT" fork-status --json 2>/dev/null) || rc=$?
    assert_equals 1 "$rc" "One unavailable fork makes online status exit 1"
    rows=$(jq -r '[._meta.exit_code, .data.checked, .data.failed, .data.synced, .data.fetch_requested] | @tsv' <<< "$output")
    assert_equals $'1\t2\t1\t1\ttrue' "$rows" "Mixed result counts the successful and failed check"
    rows=$(jq -c '.data.repos[] | select(.repo=="owner/unreachable") | [.status,.reason,.ahead,.behind,.dirty,.polluted]' <<< "$output")
    assert_equals '["failed","fetch_failed",null,null,null,null]' "$rows" "Failed fetch never reports cached measurements"

    rc=0
    output=$("$E2E_RU_SCRIPT" fork-status 2>&1) || rc=$?
    assert_equals 1 "$rc" "Human status has the same failure exit"
    assert_contains "$output" "fetch_failed" "Human output identifies the failed check"
    assert_contains "$output" "1 synced" "Human mode continues checking the other fork"

    rc=0
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch --json 2>/dev/null) || rc=$?
    assert_equals 0 "$rc" "Explicit cached mode works with an unreachable remote"
    rows=$(jq -r '[.data.failed,.data.synced,.data.fetch_requested] | @tsv' <<< "$output")
    assert_equals $'0\t2\tfalse' "$rows" "Cached summaries identify their mode"
    e2e_cleanup
}

test_nested_branch_and_failed_worktree_inspection() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR output rc=0 rows
    setup_fork_env "nested" owner
    git -C "$LOCAL_DIR" branch release/stable main
    git -C "$LOCAL_DIR" push --quiet upstream refs/heads/release/stable
    git --git-dir="$UPSTREAM_DIR" symbolic-ref HEAD refs/heads/release/stable
    git -C "$LOCAL_DIR" symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/release/stable
    init_fork_config "owner/nested"
    printf '%s\n' 'untracked' > "$LOCAL_DIR/dirty.txt"

    output=$("$E2E_RU_SCRIPT" fork-status --json 2>/dev/null) || rc=$?
    assert_equals 0 "$rc" "Slashed default branch compares successfully"
    rows=$(jq -c '.data.repos[0] | [.upstream_branch,.status,.dirty,.polluted]' <<< "$output")
    assert_equals '["release/stable","synced",true,false]' "$rows" "Slashed branch names and untracked work are preserved"

    mv "$LOCAL_DIR/.git/index" "$E2E_TEMP_DIR/valid-index" || return 1
    printf '%s\n' 'invalid index fixture' > "$LOCAL_DIR/.git/index"
    rc=0
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch --json 2>/dev/null) || rc=$?
    assert_equals 1 "$rc" "Unreadable Git index fails the check"
    rows=$(jq -c '.data.repos[0] | [.status,.reason,.dirty]' <<< "$output")
    assert_equals '["failed","worktree_status_failed",null]' "$rows" "Failed Git worktree inspection never claims clean or dirty"
    e2e_cleanup
}

test_status_refuses_another_origin_or_pin() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR output rc mode cached
    setup_fork_env project
    init_fork_config test_owner/project@main
    add_upstream_commit "$UPSTREAM_DIR" 'unfetched upstream work'
    local tip fetch_file
    tip=$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)
    fetch_file=$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")
    for mode in origin pin; do
        if [[ "$mode" == origin ]]; then
            git -C "$LOCAL_DIR" remote set-url origin https://github.com/other/project.git
        else
            git -C "$LOCAL_DIR" remote set-url origin https://github.com/test_owner/project.git
            git -C "$LOCAL_DIR" checkout -qb other
        fi
        for cached in true false; do
            local -a args=(--json)
            [[ "$cached" != true ]] || args+=(--no-fetch)
            rc=0
            output=$("$E2E_RU_SCRIPT" fork-status "${args[@]}" 2>"$E2E_LOG_DIR/$mode-$cached.stderr") || rc=$?
            assert_equals 1 "$rc" "Wrong $mode fails fork status (cached=$cached)"
            assert_success "Wrong $mode cannot produce counts for the configured fork" jq -e \
                '.data.failed == 1 and .data.repos[0].reason == "checkout_preflight_failed" and
                 .data.repos[0].ahead == null and .data.repos[0].behind == null' <<< "$output"
            assert_equals "$tip" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)" "Wrong $mode leaves upstream refs untouched"
            assert_equals "$fetch_file" "$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")" "Wrong $mode never fetches"
        done
    done
    # A fetch transport can finish after the configured origin has changed.
    # Observe the actual fetch, then require the comparison to refuse its row.
    git -C "$LOCAL_DIR" checkout -q main || return 1
    local upload_pack="$E2E_TEMP_DIR/change-origin"
    cat > "$upload_pack" <<'HOOK'
#!/usr/bin/env bash
git -C "$RU_STATUS_FIXTURE" remote set-url origin https://github.com/other/project.git || exit 1
exec git-upload-pack "$@"
HOOK
    chmod +x "$upload_pack"
    git -C "$LOCAL_DIR" config remote.upstream.uploadpack "$upload_pack" || return 1
    rc=0
    output=$(RU_STATUS_FIXTURE="$LOCAL_DIR" "$E2E_RU_SCRIPT" fork-status --json 2>"$E2E_LOG_DIR/drift.stderr") || rc=$?
    assert_equals "$(git -C "$UPSTREAM_DIR" rev-parse main)" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)" "Controlled transport completes the upstream fetch"
    assert_equals 1 "$rc" "A checkout that changes origin during the fetch cannot report success"
    assert_success "Changed checkout yields no cached or fresh measurements" jq -e \
        '.data.repos[0] | .reason == "checkout_preflight_failed" and .ahead == null and .behind == null' <<< "$output"
    e2e_cleanup
}

test_verbose_no_upstream() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    # Create repo without upstream
    local bare="$E2E_TEMP_DIR/remotes/plain.git"
    git init --bare --initial-branch=main "$bare" --quiet
    local clone="$RU_PROJECTS_DIR/plain"
    git clone "$bare" "$clone" --quiet 2>/dev/null
    git -C "$clone" checkout -b main --quiet 2>/dev/null || true
    echo "data" > "$clone/file.txt"
    git -C "$clone" add file.txt
    git -C "$clone" commit -m "init" --quiet

    git -C "$clone" remote set-url origin "https://github.com/test_owner/plain.git"
    git -C "$clone" config "url.$bare.insteadOf" "https://github.com/test_owner/plain.git"
    init_fork_config "test_owner/plain"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-status --verbose --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "verbose fork-status exits 0"
    assert_contains "$output" "no upstream" "Verbose shows no upstream note"

    e2e_cleanup
}

test_fetch_requires_the_configured_checkout_root() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env parentrepo
    mkdir "$LOCAL_DIR/child"
    add_upstream_commit "$UPSTREAM_DIR" 'upstream update for status'
    init_fork_config 'test_owner/child in parentrepo'
    local before fetched fetch_file upstream out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    fetched=$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)
    fetch_file=$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)

    out=$("$E2E_RU_SCRIPT" fork-status --json 2> "$E2E_LOG_DIR/nested.stderr") || rc=$?
    assert_equals 1 "$rc" "Online status refuses a configured ordinary subdirectory"
    assert_success "Failed checkout ownership never reports parent status as child status" jq -e \
        '.data.failed == 1 and .data.repos[0].status == "failed" and .data.repos[0].reason == "checkout_preflight_failed" and .data.repos[0].ahead == null and .data.repos[0].behind == null' <<< "$out"
    assert_contains "$(cat "$E2E_LOG_DIR/nested.stderr")" 'Git worktree root' "Diagnostic identifies the exact checkout problem"
    assert_equals "$fetched" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)" "Parent remote-tracking ref is not fetched"
    assert_equals "$fetch_file" "$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")" "Parent FETCH_HEAD remains untouched"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Parent checkout and HEAD remain unchanged"

    # Selecting the actual checkout still permits the requested status fetch.
    printf 'test_owner/parentrepo\n' > "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    rc=0
    out=$("$E2E_RU_SCRIPT" fork-status --json 2> "$E2E_LOG_DIR/root.stderr") || rc=$?
    assert_equals 0 "$rc" "Online status still fetches the actual configured checkout"
    assert_success "Positive status uses fresh refs and truthful behind counts" jq -e \
        '.data.failed == 0 and .data.behind == 1 and .data.fetch_requested == true and .data.repos[0].repo == "test_owner/parentrepo" and .data.repos[0].behind == 1' <<< "$out"
    assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)" "Authorized status fetch updates the actual checkout refs"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Status fetch never advances the checked-out branch"
    e2e_cleanup
}

#==============================================================================
# Run Tests
#==============================================================================

log_suite_start "E2E Tests: ru fork-status"

run_test test_no_upstream_skips
run_test test_synced_state
run_test test_behind_upstream
run_test test_ahead_of_upstream
run_test test_diverged_state
run_test test_pollution_detection
run_test test_dry_run
run_test test_repos_filter
run_test test_json_output
run_test test_json_without_config_or_repos
run_test test_status_refuses_another_origin_or_pin
run_test test_verbose_no_upstream
run_test test_fetch_failure_mixed_with_synced
run_test test_nested_branch_and_failed_worktree_inspection
run_test test_fetch_requires_the_configured_checkout_root

print_results
exit "$(get_exit_code)"

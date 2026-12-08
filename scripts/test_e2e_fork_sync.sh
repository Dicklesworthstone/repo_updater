#!/usr/bin/env bash
#
# test_e2e_fork_sync.sh - E2E tests for ru fork-sync command
#
# Tests fork synchronization with upstream remotes.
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
# Sets: UPSTREAM_DIR, ORIGIN_DIR, LOCAL_DIR in caller
setup_fork_env() {
    local repo_name="$1" repo_owner="${2:-test_owner}"

    UPSTREAM_DIR="$E2E_TEMP_DIR/remotes/${repo_name}_upstream.git"
    ORIGIN_DIR="$E2E_TEMP_DIR/remotes/${repo_name}_origin.git"
    LOCAL_DIR="$RU_PROJECTS_DIR/${repo_name}"

    git init --bare --initial-branch=main "$UPSTREAM_DIR" --quiet
    local tmp_clone="$E2E_TEMP_DIR/tmp_clone_${repo_name}"
    git clone "$UPSTREAM_DIR" "$tmp_clone" --quiet 2>/dev/null
    git -C "$tmp_clone" checkout -b main --quiet 2>/dev/null || true
    echo "initial" > "$tmp_clone/README.md"
    git -C "$tmp_clone" add README.md
    git -C "$tmp_clone" commit -m "Initial commit" --quiet
    git -C "$tmp_clone" push origin main --quiet 2>/dev/null

    git clone --bare "$UPSTREAM_DIR" "$ORIGIN_DIR" --quiet 2>/dev/null

    git clone "$ORIGIN_DIR" "$LOCAL_DIR" --quiet 2>/dev/null
    git -C "$LOCAL_DIR" remote set-url origin "https://github.com/$repo_owner/$repo_name.git"
    git -C "$LOCAL_DIR" config "url.$ORIGIN_DIR.insteadOf" "https://github.com/$repo_owner/$repo_name.git"
    git -C "$LOCAL_DIR" remote add upstream "$UPSTREAM_DIR"
    git -C "$LOCAL_DIR" fetch upstream --quiet 2>/dev/null
    git -C "$LOCAL_DIR" symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/main 2>/dev/null || true
}

init_fork_config() {
    local repo_spec="$1"
    rm -rf "$XDG_CONFIG_HOME/ru"
    "$E2E_RU_SCRIPT" init --non-interactive >/dev/null 2>&1
    echo "$repo_spec" >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
}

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

test_ff_only_sync_succeeds() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "ffrepo"

    # Add upstream commits
    add_upstream_commit "$UPSTREAM_DIR" "upstream change"

    init_fork_config "test_owner/ffrepo"

    # Verify we're behind before sync
    git -C "$LOCAL_DIR" fetch upstream --quiet 2>/dev/null
    local before_rev
    before_rev=$(git -C "$LOCAL_DIR" rev-parse HEAD)

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-sync exits 0"
    assert_contains "$output" "synced" "Reports sync success"

    # Verify HEAD advanced
    local after_rev
    after_rev=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    if [[ "$before_rev" != "$after_rev" ]]; then
        pass "HEAD advanced after sync"
    else
        fail "HEAD should have advanced after sync"
    fi

    e2e_cleanup
}

test_diverged_skipped_ff_only() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "divergerepo"

    add_upstream_commit "$UPSTREAM_DIR" "upstream diverge"
    add_local_commit "$LOCAL_DIR" "local diverge"
    git -C "$LOCAL_DIR" fetch upstream --quiet 2>/dev/null

    init_fork_config "test_owner/divergerepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync --no-fetch 2>&1) || exit_code=$?

    # Should skip diverged repos with ff-only
    assert_contains "$output" "diverged" "Notes diverged state"
    assert_contains "$output" "0 synced" "Summary shows 0 synced"

    e2e_cleanup
}

test_rebase_sync() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "rebaserepo"

    add_upstream_commit "$UPSTREAM_DIR" "upstream for rebase"
    add_local_commit "$LOCAL_DIR" "local for rebase"
    git -C "$LOCAL_DIR" fetch upstream --quiet 2>/dev/null

    init_fork_config "test_owner/rebaserepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync --rebase --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-sync --rebase exits 0"
    assert_contains "$output" "synced via rebase" "Reports rebase sync success"

    e2e_cleanup
}

test_dry_run_no_changes() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "dryrepo"

    add_upstream_commit "$UPSTREAM_DIR" "upstream dry"

    init_fork_config "test_owner/dryrepo"

    local before_rev
    before_rev=$(git -C "$LOCAL_DIR" rev-parse HEAD)

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync --dry-run 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-sync --dry-run exits 0"
    assert_contains "$output" "dry-run" "Shows dry-run indicator"
    assert_contains "$output" "Dry run" "Shows dry-run header"

    local after_rev
    after_rev=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    assert_equals "$before_rev" "$after_rev" "HEAD unchanged after dry-run"

    e2e_cleanup
}

test_repos_filter() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "targetrepo" target_owner
    add_upstream_commit "$UPSTREAM_DIR" "target upstream"

    local UPSTREAM_DIR2 ORIGIN_DIR2 LOCAL_DIR2
    setup_fork_env "skippedrep" skip_owner
    add_upstream_commit "$UPSTREAM_DIR" "skipped upstream"

    rm -rf "$XDG_CONFIG_HOME/ru"
    "$E2E_RU_SCRIPT" init --non-interactive >/dev/null 2>&1
    echo "target_owner/targetrepo" >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    echo "skip_owner/skippedrep" >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync --repos='target_owner/*' 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-sync with --repos filter exits 0"
    assert_contains "$output" "targetrepo" "Shows filtered repo"

    e2e_cleanup
}

test_already_synced_skipped() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "syncedrepo"

    init_fork_config "test_owner/syncedrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-sync exits 0 for already synced"
    assert_contains "$output" "0 synced" "Summary shows 0 synced (already up to date)"

    e2e_cleanup
}

test_dirty_working_tree_skipped() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "dirtyrepo"

    add_upstream_commit "$UPSTREAM_DIR" "upstream for dirty"

    # Make working tree dirty
    echo "uncommitted" > "$LOCAL_DIR/dirty.txt"

    init_fork_config "test_owner/dirtyrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync 2>&1) || exit_code=$?

    assert_contains "$output" "uncommitted changes" "Notes dirty working tree"
    assert_contains "$output" "0 synced" "Does not sync dirty repo"

    e2e_cleanup
}

test_merge_sync() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "mergerepo"

    add_upstream_commit "$UPSTREAM_DIR" "upstream for merge"
    add_local_commit "$LOCAL_DIR" "local for merge"
    git -C "$LOCAL_DIR" fetch upstream --quiet 2>/dev/null

    init_fork_config "test_owner/mergerepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-sync --merge --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-sync --merge exits 0"
    assert_contains "$output" "synced via merge" "Reports merge sync success"

    e2e_cleanup
}

test_json_reports_each_repo() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "jsonrepo"
    add_upstream_commit "$UPSTREAM_DIR" "upstream for json"
    git -C "$LOCAL_DIR" fetch --quiet upstream
    init_fork_config "test_owner/jsonrepo"

    local out exit_code=0
    out=$("$E2E_RU_SCRIPT" fork-sync --dry-run --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "fork-sync --dry-run --json exits 0"
    assert_equals "1" "$(printf '%s\n' "$out" | jq -s 'length' 2>/dev/null)" "dry run prints exactly one JSON document"
    assert_equals "dry-run true 0" "$(printf '%s\n' "$out" | jq -r '"\(.data.repos[0].status) \(.data.dry_run) \(._meta.exit_code)"' 2>/dev/null)" "dry run reports the repo it would sync"

    exit_code=0
    out=$("$E2E_RU_SCRIPT" fork-sync --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "fork-sync --json exits 0"
    assert_equals "fork-sync 1 0 synced 0" \
        "$(printf '%s\n' "$out" | jq -r '"\(.command) \(.data.synced) \(.data.failed) \(.data.repos[0].status) \(._meta.exit_code)"' 2>/dev/null)" \
        "the sync result names the synced repo and the exit code"

    e2e_cleanup
}

test_json_without_repos() {
    e2e_setup
    init_fork_config ""

    local out exit_code=0
    out=$("$E2E_RU_SCRIPT" fork-sync --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "fork-sync --json with no repos exits 0"
    assert_equals "0 0" "$(printf '%s\n' "$out" | jq -r '"\(.data.total) \(._meta.exit_code)"' 2>/dev/null)" "an empty run is still one JSON result"

    e2e_cleanup
}

test_push_failure_is_a_failure() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "pushrepo"
    add_upstream_commit "$UPSTREAM_DIR" "upstream to publish"
    init_fork_config "test_owner/pushrepo"
    # The fork's origin cannot accept the push.
    git -C "$LOCAL_DIR" remote set-url --push origin "$E2E_TEMP_DIR/remotes/missing_origin.git"

    local out exit_code=0 origin_before
    origin_before=$(git -C "$ORIGIN_DIR" rev-parse main)
    out=$("$E2E_RU_SCRIPT" fork-sync --push --json 2>/dev/null) || exit_code=$?
    assert_equals "1" "$exit_code" "a failed push fails fork-sync"
    assert_equals "0 1 failed" "$(printf '%s\n' "$out" | jq -r '"\(.data.synced) \(.data.failed) \(.data.repos[0].status)"' 2>/dev/null)" \
        "the repo is reported failed, not synced"
    assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse main)" "origin did not move"

    local local_tip
    local_tip=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    assert_equals "$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)" "$local_tip" "local sync completed before the failed push"

    exit_code=0
    out=$("$E2E_RU_SCRIPT" fork-sync --push --json 2>/dev/null) || exit_code=$?
    assert_equals "1" "$exit_code" "retry still fails while the receiver is unavailable"
    assert_equals "failed" "$(jq -r '.data.repos[0].status' <<< "$out")" "a current local branch does not hide publication failure"

    git -C "$LOCAL_DIR" remote set-url --push origin "$ORIGIN_DIR"
    git -C "$LOCAL_DIR" checkout -q -b feature
    add_local_commit "$LOCAL_DIR" "independent feature"
    git -C "$LOCAL_DIR" tag main HEAD
    exit_code=0
    out=$("$E2E_RU_SCRIPT" fork-sync --push --dry-run --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "retry can be previewed"
    assert_equals "dry-run" "$(jq -r '.data.repos[0].status' <<< "$out")" "preview reports the pending push"
    assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "preview does not publish"

    exit_code=0
    out=$("$E2E_RU_SCRIPT" fork-sync --push --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "retry succeeds after restoring the receiver"
    assert_equals "synced" "$(jq -r '.data.repos[0].status' <<< "$out")" "reports completion after the push"
    assert_equals "$local_tip" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "publishes the exact default branch"
    assert_equals "feature" "$(git -C "$LOCAL_DIR" symbolic-ref --short HEAD)" "push-only retry preserves the checkout"

    e2e_cleanup
}

test_nested_config_preserves_enclosing_checkout() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env parentrepo
    mkdir "$LOCAL_DIR/child"
    add_upstream_commit "$UPSTREAM_DIR" 'must not enter the parent checkout'
    init_fork_config 'test_owner/child in parentrepo'
    local before fetched fetch_file origin_before out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    fetched=$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)
    fetch_file=$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")
    origin_before=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)

    out=$("$E2E_RU_SCRIPT" fork-sync --push --json 2> "$E2E_LOG_DIR/nested.stderr") || rc=$?
    assert_equals 1 "$rc" "A configured ordinary subdirectory is refused"
    assert_success "Nested path failure identifies checkout ownership" jq -e \
        '.data.failed == 1 and .data.synced == 0 and .data.repos[0].status == "failed" and (.data.repos[0].message | contains("root of a Git checkout"))' <<< "$out"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Enclosing checkout HEAD is unchanged"
    assert_equals "$fetched" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)" "Refusal precedes fetching into the parent"
    assert_equals "$fetch_file" "$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")" "Enclosing FETCH_HEAD is untouched"
    assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Enclosing repository is not published"
    e2e_cleanup
}

test_detached_work_is_restored_and_retained() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env detachedrepo
    git -C "$LOCAL_DIR" checkout --quiet --detach
    add_local_commit "$LOCAL_DIR" 'unique detached work'
    local before upstream out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --contains="$before" --format='%(refname)')" "Fixture detached commit has no retaining ref"
    add_upstream_commit "$UPSTREAM_DIR" 'upstream update for detached checkout'
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
    init_fork_config test_owner/detachedrepo

    out=$("$E2E_RU_SCRIPT" fork-sync --push --json 2> "$E2E_LOG_DIR/detached.stderr") || rc=$?
    assert_equals 0 "$rc" "Fork synchronization succeeds from detached work"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Original detached commit is checked out again"
    assert_equals '' "$(git -C "$LOCAL_DIR" symbolic-ref --quiet HEAD)" "Checkout remains detached"
    assert_file_contains "$LOCAL_DIR/local_file.txt" 'unique detached work' "Detached file contents remain available"
    assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Default branch receives upstream commits"
    assert_equals "$upstream" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Verified default branch is published"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" for-each-ref --format='%(objectname)' 'refs/heads/rescue/fork-sync_*')" "Recovery ref retains detached work across interruptions"
    assert_success "Detached success emits one result without Git output on stdout" jq -e -s \
        'length == 1 and .[0].data.synced == 1 and .[0]._meta.exit_code == 0' <<< "$out"
    e2e_cleanup
}

test_original_branch_identity_survives_shadowing_tag() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env branchrepo
    git -C "$LOCAL_DIR" checkout --quiet -b feature
    add_local_commit "$LOCAL_DIR" 'feature work'
    git -C "$LOCAL_DIR" tag feature refs/remotes/upstream/main
    local before upstream out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    add_upstream_commit "$UPSTREAM_DIR" 'update while feature is checked out'
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
    init_fork_config test_owner/branchrepo

    out=$("$E2E_RU_SCRIPT" fork-sync --json 2> "$E2E_LOG_DIR/branch.stderr") || rc=$?
    assert_equals 0 "$rc" "Sync succeeds while preserving a same-named branch and tag"
    assert_equals refs/heads/feature "$(git -C "$LOCAL_DIR" symbolic-ref --quiet HEAD)" "The exact original branch is restored"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Original branch commit is unchanged"
    assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Default branch still advances"
    assert_success "Restored branch reports successful sync" jq -e '.data.synced == 1 and .data.failed == 0' <<< "$out"
    e2e_cleanup
}

test_active_git_operation_is_refused_before_fetch() {
    local mode
    for mode in ordinary linked; do
        e2e_setup
        mkdir -p "$E2E_TEMP_DIR/remotes"
        local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
        setup_fork_env "active-$mode"
        if [[ "$mode" == linked ]]; then
            local linked_path="$RU_PROJECTS_DIR/linked-checkout"
            git -C "$LOCAL_DIR" worktree add --quiet --detach "$linked_path" HEAD
            LOCAL_DIR="$linked_path"
        fi
        git -C "$LOCAL_DIR" bisect start >/dev/null
        add_upstream_commit "$UPSTREAM_DIR" 'must not fetch during bisect'
        init_fork_config "test_owner/${LOCAL_DIR##*/}"
        local before git_dir fetched fetch_file out rc=0
        before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
        git_dir=$(git -C "$LOCAL_DIR" rev-parse --absolute-git-dir)
        fetched=$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)
        fetch_file=absent
        [[ ! -f "$git_dir/FETCH_HEAD" ]] || fetch_file=$(git hash-object "$git_dir/FETCH_HEAD")

        out=$("$E2E_RU_SCRIPT" fork-sync --push --json 2> "$E2E_LOG_DIR/operation.stderr") || rc=$?
        assert_equals 1 "$rc" "Clean active bisect is refused: $mode"
        assert_success "Operation ownership is explicit: $mode" jq -e \
            '.data.failed == 1 and (.data.repos[0].message | contains("Git operation in progress (BISECT_START)"))' <<< "$out"
        assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Active checkout is preserved: $mode"
        assert_file_exists "$git_dir/BISECT_START" "Bisect state remains available: $mode"
        assert_equals "$fetched" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/upstream/main)" "Active operation refusal precedes fetch: $mode"
        if [[ "$fetch_file" == absent ]]; then
            assert_file_not_exists "$git_dir/FETCH_HEAD" "No fetch metadata created in linked worktree"
        else
            assert_equals "$fetch_file" "$(git hash-object "$git_dir/FETCH_HEAD")" "Fetch metadata is unchanged: $mode"
        fi
        e2e_cleanup
    done
}

test_conflicted_sync_retains_detached_recovery() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env conflictrepo
    printf 'local version\n' > "$LOCAL_DIR/README.md"
    git -C "$LOCAL_DIR" commit --quiet -am 'local conflict'
    local main_before detached origin_before out rc=0
    main_before=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    origin_before=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)
    git -C "$LOCAL_DIR" checkout --quiet --detach
    add_local_commit "$LOCAL_DIR" 'unique detached work during conflict'
    detached=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    local upstream_clone="$E2E_TEMP_DIR/tmp_clone_conflictrepo"
    printf 'upstream version\n' > "$upstream_clone/README.md"
    git -C "$upstream_clone" commit --quiet -am 'upstream conflict'
    git -C "$upstream_clone" push --quiet origin main
    init_fork_config test_owner/conflictrepo

    out=$("$E2E_RU_SCRIPT" fork-sync --merge --push --json 2> "$E2E_LOG_DIR/conflict.stderr") || rc=$?
    assert_equals 1 "$rc" "Conflicted synchronization fails visibly"
    assert_success "Result explains that original checkout could not be restored" jq -e \
        '.data.failed == 1 and .data.synced == 0 and (.data.repos[0].message | contains("original checkout could not be restored"))' <<< "$out"
    assert_equals "$detached" "$(git -C "$LOCAL_DIR" for-each-ref --format='%(objectname)' 'refs/heads/rescue/fork-sync_*')" "Detached commit stays reachable during conflict"
    assert_equals "$main_before" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Local default-branch history is preserved"
    assert_file_exists "$LOCAL_DIR/.git/MERGE_HEAD" "Conflicted merge is left for explicit resolution"
    assert_not_equals '' "$(git -C "$LOCAL_DIR" ls-files --unmerged)" "Conflict entries remain in the index"
    assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Conflicted work is not published"
    e2e_cleanup
}

test_checkout_hook_changes_are_preserved_without_sync() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env hookrepo
    git -C "$LOCAL_DIR" checkout --quiet -b feature
    add_local_commit "$LOCAL_DIR" 'independent feature'
    local before main_before origin_before out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    main_before=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    origin_before=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)
    add_upstream_commit "$UPSTREAM_DIR" 'update blocked by new work'
    printf '%s\n' '#!/usr/bin/env bash' \
        'if [[ $(git symbolic-ref --quiet HEAD) == refs/heads/main ]]; then printf "peer work\n" > peer.txt; fi' \
        > "$LOCAL_DIR/.git/hooks/post-checkout"
    chmod +x "$LOCAL_DIR/.git/hooks/post-checkout"
    init_fork_config test_owner/hookrepo

    out=$("$E2E_RU_SCRIPT" fork-sync --push --json 2> "$E2E_LOG_DIR/hook.stderr") || rc=$?
    assert_equals 1 "$rc" "Checkout hook changes block synchronization"
    assert_equals "$main_before" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "No merge runs after checkout becomes dirty"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/feature)" "Original feature branch retains its work"
    assert_file_contains "$LOCAL_DIR/peer.txt" 'peer work' "New work is not reset, stashed, or deleted"
    assert_equals refs/heads/main "$(git -C "$LOCAL_DIR" symbolic-ref --quiet HEAD)" "Dirty work is not carried into another checkout"
    assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Unverified result is not published"
    assert_success "Blocked restoration is reported as failure" jq -e \
        '.data.failed == 1 and (.data.repos[0].message | contains("original checkout could not be restored"))' <<< "$out"
    e2e_cleanup
}

test_ignored_obstructions_are_preserved() {
    local scenario
    for scenario in ff-only merge rebase replay directory parent symlink newline; do
        e2e_setup
        mkdir -p "$E2E_TEMP_DIR/remotes"
        local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
        setup_fork_env "ignored-$scenario"
        local name=valuable.env upstream_clone="$E2E_TEMP_DIR/tmp_clone_ignored-$scenario"
        [[ "$scenario" != newline ]] || name=$'valuable\nstate.env'
        printf '*.env\nlocal-data\n' >> "$LOCAL_DIR/.git/info/exclude"
        if [[ "$scenario" == replay ]]; then
            # The final tree omits this path, but an intermediate rebase commit
            # can still overwrite ignored work before removing it again.
            printf 'old tracked data\n' > "$LOCAL_DIR/$name"
            git -C "$LOCAL_DIR" add --force -- "$name"
            git -C "$LOCAL_DIR" commit --quiet -m 'Track temporary data'
            git -C "$LOCAL_DIR" update-index --force-remove -- "$name"
            git -C "$LOCAL_DIR" commit --quiet -m 'Stop tracking temporary data'
            printf 'upstream change\n' >> "$upstream_clone/README.md"
            git -C "$upstream_clone" commit --quiet -am 'Upstream update'
        else
            case "$scenario" in
                directory) name=local-data ;;
                parent) name=local-data/valuable.env; mkdir -p "$upstream_clone/local-data" ;;
            esac
            printf 'incoming tracked data\n' > "$upstream_clone/$name"
            git -C "$upstream_clone" add --force -- "$name"
            git -C "$upstream_clone" commit --quiet -m 'Track formerly ignored path'
        fi
        git -C "$upstream_clone" push --quiet origin main
        case "$scenario" in
            directory)
                mkdir -p "$LOCAL_DIR/local-data"
                name=local-data/valuable.env
                printf 'useful local work\n' > "$LOCAL_DIR/$name"
                ;;
            parent)
                name=local-data
                printf 'useful local work\n' > "$LOCAL_DIR/$name"
                ;;
            symlink)
                printf 'useful local work\n' > "$E2E_TEMP_DIR/link-target"
                ln -s "$E2E_TEMP_DIR/link-target" "$LOCAL_DIR/$name"
                ;;
            *) printf 'useful local work\n' > "$LOCAL_DIR/$name" ;;
        esac
        local before index_before origin_before out rc=0 strategy=--ff-only
        before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
        index_before=$(git hash-object "$LOCAL_DIR/.git/index")
        origin_before=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)
        case "$scenario" in merge) strategy=--merge ;; rebase|replay) strategy=--rebase ;; esac
        init_fork_config "test_owner/ignored-$scenario"

        out=$("$E2E_RU_SCRIPT" fork-sync "$strategy" --push --json 2> "$E2E_LOG_DIR/ignored.stderr") || rc=$?
        assert_equals 1 "$rc" "$scenario refuses a destructive ignored-file collision"
        assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "$scenario preserves HEAD"
        assert_equals "$index_before" "$(git hash-object "$LOCAL_DIR/.git/index")" "$scenario preserves the exact index"
        assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "$scenario never publishes a refused operation"
        assert_equals 'useful local work' "$(cat "$LOCAL_DIR/$name" 2>/dev/null)" "$scenario preserves ignored bytes"
        assert_success "$scenario reports the obstruction as failure" jq -e \
            '._meta.exit_code == 1 and .data.failed == 1 and .data.synced == 0 and (.data.repos[0].message | contains("ignored"))' <<< "$out"
        if [[ "$scenario" == symlink ]]; then
            assert_equals "$E2E_TEMP_DIR/link-target" "$(readlink "$LOCAL_DIR/$name")" "Ignored symlink is not replaced"
            assert_equals 'useful local work' "$(cat "$E2E_TEMP_DIR/link-target")" "Symlink target is untouched"
        fi
        e2e_cleanup
    done
}

test_branch_switch_preserves_ignored_work() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env switchignored
    printf 'tracked branch data\n' > "$LOCAL_DIR/valuable.env"
    git -C "$LOCAL_DIR" add valuable.env
    git -C "$LOCAL_DIR" commit --quiet -m 'Main branch data'
    git -C "$LOCAL_DIR" push --quiet upstream main
    git -C "$LOCAL_DIR" checkout --quiet -b feature
    printf '*.env\n' >> "$LOCAL_DIR/.git/info/exclude"
    git -C "$LOCAL_DIR" update-index --force-remove -- valuable.env
    git -C "$LOCAL_DIR" commit --quiet -m 'Feature no longer tracks data'
    printf 'useful feature work\n' > "$LOCAL_DIR/valuable.env"
    add_upstream_commit "$UPSTREAM_DIR" 'Later upstream change'
    init_fork_config test_owner/switchignored
    local before main_before out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    main_before=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)

    out=$("$E2E_RU_SCRIPT" fork-sync --json 2> "$E2E_LOG_DIR/switch.stderr") || rc=$?
    assert_equals 1 "$rc" "Branch selection refuses ignored work that main would overwrite"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Feature HEAD is unchanged"
    assert_equals refs/heads/feature "$(git -C "$LOCAL_DIR" symbolic-ref --quiet HEAD)" "Feature remains checked out"
    assert_equals "$main_before" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Default branch is unchanged"
    assert_equals 'useful feature work' "$(cat "$LOCAL_DIR/valuable.env")" "Ignored feature data remains intact"
    assert_success "Branch obstruction is reported" jq -e '.data.failed == 1 and .data.synced == 0' <<< "$out"
    e2e_cleanup
}

test_noncolliding_ignored_files_allow_sync() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env ignoredsafe
    printf '*.env\ncache/\n' >> "$LOCAL_DIR/.git/info/exclude"
    mkdir -p "$LOCAL_DIR/cache"
    printf 'private settings\n' > "$LOCAL_DIR/settings.env"
    printf 'local cache\n' > "$LOCAL_DIR/cache/keep"
    add_local_commit "$LOCAL_DIR" 'Local change to replay'
    add_upstream_commit "$UPSTREAM_DIR" 'Unrelated upstream update'
    init_fork_config test_owner/ignoredsafe
    local out rc=0

    out=$("$E2E_RU_SCRIPT" fork-sync --rebase --push --json 2> "$E2E_LOG_DIR/safe.stderr") || rc=$?
    assert_equals 0 "$rc" "Unrelated ignored files do not block a real rebase and push"
    assert_equals 'private settings' "$(cat "$LOCAL_DIR/settings.env")" "Unrelated settings are preserved"
    assert_equals 'local cache' "$(cat "$LOCAL_DIR/cache/keep")" "Unrelated ignored directory is preserved"
    assert_success "Verified rebase is reported as synced" jq -e '.data.synced == 1 and .data.failed == 0' <<< "$out"
    assert_equals "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Receiver contains the verified rebase"
    e2e_cleanup
}

test_fork_commands_require_configured_origin() {
    local command mode
    for command in fork-sync fork-clean; do
        for mode in wrong-origin missing-origin fetch-drift; do
            e2e_setup
            mkdir -p "$E2E_TEMP_DIR/remotes"
            local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
            local name="${command}-${mode}"
            setup_fork_env "$name"
            add_local_commit "$LOCAL_DIR" 'local work that must remain on its branch'
            add_upstream_commit "$UPSTREAM_DIR" 'upstream work before identity verification'
            init_fork_config "test_owner/$name"
            git -C "$LOCAL_DIR" remote set-url --push origin "$ORIGIN_DIR"
            local marker="$E2E_TEMP_DIR/upstream-contact" upload_pack="$E2E_TEMP_DIR/upload-pack"
            case "$mode" in
                wrong-origin) git -C "$LOCAL_DIR" remote set-url origin https://github.com/other/unrelated.git ;;
                missing-origin) git -C "$LOCAL_DIR" config --unset remote.origin.url ;;
                fetch-drift)
                    printf '%s\n' '#!/usr/bin/env bash' \
                        'printf "contacted\n" > "$RU_FORK_TEST_TRANSPORT"' \
                        'git -C "$RU_FORK_TEST_REPO" remote set-url origin https://github.com/other/unrelated.git || exit 1' \
                        'exec git-upload-pack "$@"' > "$upload_pack"
                    chmod +x "$upload_pack"
                    git -C "$LOCAL_DIR" config remote.upstream.uploadpack "$upload_pack"
                    ;;
            esac
            local head_before index_before fetch_before refs_before origin_before out rc=0
            head_before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
            index_before=$(git hash-object "$LOCAL_DIR/.git/index")
            fetch_before=$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")
            refs_before=$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)')
            origin_before=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)
            local -a options=(--push --json)
            if [[ "$command" == fork-sync ]]; then
                options+=(--merge)
            else
                options+=(--reset --force)
            fi
            out=$(RU_FORK_TEST_REPO="$LOCAL_DIR" RU_FORK_TEST_TRANSPORT="$marker" \
                "$E2E_RU_SCRIPT" "$command" "${options[@]}" 2> "$E2E_LOG_DIR/identity.stderr") || rc=$?
            assert_equals 1 "$rc" "$command refuses $mode"
            assert_success "$command reports the origin mismatch" jq -e \
                '._meta.exit_code == 1 and (if .command == "fork-sync" then .data.failed == 1 and (.data.repos[0].message | contains("origin")) else .data.summary.failed == 1 and (.data.results[0].message | contains("origin")) end)' <<< "$out"
            assert_equals "$head_before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "$command/$mode preserves the original commit"
            assert_equals "$index_before" "$(git hash-object "$LOCAL_DIR/.git/index")" "$command/$mode preserves the exact index"
            assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "$command/$mode never publishes to the unchanged push URL"
            assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue/)" "$command/$mode creates no recovery branches for unauthorized work"
            if [[ "$mode" == fetch-drift ]]; then
                assert_file_exists "$marker" "$command actually reached the controlled upstream transport"
                assert_equals https://github.com/other/unrelated.git "$(git -C "$LOCAL_DIR" config --get remote.origin.url)" "$command detects real origin drift during fetch"
                assert_equals "$ORIGIN_DIR" "$(git -C "$LOCAL_DIR" remote get-url --push origin)" "$command origin drift control keeps the push destination unchanged"
            else
                assert_equals "$fetch_before" "$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")" "$command/$mode refuses before FETCH_HEAD changes"
                assert_equals "$refs_before" "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)')" "$command/$mode refuses before any ref changes"
            fi
            e2e_cleanup
        done
    done
}

test_fork_commands_honor_the_selected_worktree_ref() {
    local command scenario
    for command in fork-sync fork-clean; do
        for scenario in wrong-branch moved-tag switch-drift matching-tag matching-branch; do
            [[ "$scenario" != switch-drift || "$command" == fork-sync ]] || continue
            e2e_setup
            mkdir -p "$E2E_TEMP_DIR/remotes"
            local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
            setup_fork_env selected
            local linked="$RU_PROJECTS_DIR/linked" pin=release
            local original upstream receiver primary fetch_file fetch_before rc=0
            if [[ "$command" == fork-clean ]]; then
                add_local_commit "$LOCAL_DIR" 'Local work before reset'
                git -C "$LOCAL_DIR" push --quiet origin main
            fi
            add_upstream_commit "$UPSTREAM_DIR" 'New upstream state'
            original=$(git -C "$LOCAL_DIR" rev-parse HEAD)
            receiver=$(git -C "$ORIGIN_DIR" rev-parse main)
            upstream=$(git -C "$UPSTREAM_DIR" rev-parse main)
            git -C "$LOCAL_DIR" checkout --quiet -b primary
            git -C "$LOCAL_DIR" commit --quiet --allow-empty -m 'Independent primary work'
            primary=$(git -C "$LOCAL_DIR" rev-parse HEAD)
            git -C "$LOCAL_DIR" worktree add --quiet --detach "$linked" "$original"
            git -C "$linked" fetch --quiet upstream
            fetch_file=$(git -C "$linked" rev-parse --absolute-git-dir)/FETCH_HEAD
            fetch_before=$(git hash-object "$fetch_file")
            if [[ "$scenario" == matching-branch ]]; then
                git -C "$linked" checkout --quiet -b "$pin"
            elif [[ "$scenario" == wrong-branch ]]; then
                git -C "$linked" branch "$pin" "$original"
                git -C "$linked" checkout --quiet -b personal
            else
                git -C "$linked" tag "$pin" "$original"
            fi
            if [[ "$scenario" == switch-drift ]]; then
                printf '%s\n' '#!/usr/bin/env bash' \
                    'if [[ "$(git symbolic-ref --quiet HEAD)" == refs/heads/main ]]; then git tag -f release primary >&2; fi' \
                    > "$LOCAL_DIR/.git/hooks/post-checkout"
                chmod +x "$LOCAL_DIR/.git/hooks/post-checkout"
            fi
            init_fork_config "test_owner/selected@$pin as linked"
            local marker="$E2E_TEMP_DIR/fetched" upload_pack="$E2E_TEMP_DIR/transport"
            printf '%s\n' '#!/usr/bin/env bash' \
                'touch "$RU_FETCH_MARKER"' \
                'if [[ "$RU_PIN_MODE" == moved-tag ]]; then git -C "$RU_PIN_CHECKOUT" tag -f release primary >&2 || exit 1; fi' \
                'exec git-upload-pack "$@"' > "$upload_pack"
            chmod +x "$upload_pack"
            git -C "$linked" config remote.upstream.uploadpack "$upload_pack"
            local -a options=(--push --json)
            [[ "$command" != fork-clean ]] || options+=(--reset --force)
            RU_FETCH_MARKER="$marker" RU_PIN_MODE="$scenario" RU_PIN_CHECKOUT="$linked" \
                "$E2E_RU_SCRIPT" "$command" "${options[@]}" > "$E2E_LOG_DIR/result.json" 2> "$E2E_LOG_DIR/pin.stderr" || rc=$?
            if [[ "$scenario" == matching-* ]]; then
                assert_equals 0 "$rc" "$command accepts $scenario in a linked worktree"
                assert_equals "$upstream" "$(git -C "$ORIGIN_DIR" rev-parse main)" "$command publishes the verified default branch"
            else
                assert_equals 1 "$rc" "$command refuses $scenario"
                assert_equals "$receiver" "$(git -C "$ORIGIN_DIR" rev-parse main)" "$command/$scenario preserves the receiver"
                assert_equals "$original" "$(git -C "$linked" rev-parse main)" "$command/$scenario leaves the default branch untouched"
                assert_equals '' "$(git -C "$linked" for-each-ref --format='%(refname)' refs/heads/rescue)" "$command/$scenario creates no rescue branch"
            fi
            if [[ "$scenario" == wrong-branch ]]; then
                assert_file_not_exists "$marker" "$command refuses the wrong pin before fetching"
                assert_equals "$fetch_before" "$(git hash-object "$fetch_file")" "$command preserves linked-worktree FETCH_HEAD"
                assert_equals refs/heads/personal "$(git -C "$linked" symbolic-ref HEAD)" "$command preserves the user's branch"
            elif [[ "$scenario" == matching-branch ]]; then
                assert_equals "refs/heads/$pin" "$(git -C "$linked" symbolic-ref HEAD)" "$command restores the selected branch"
            else
                assert_file_exists "$marker" "$command/$scenario exercised the upstream fetch"
                assert_equals '' "$(git -C "$linked" symbolic-ref --quiet HEAD)" "$command/$scenario preserves detached HEAD"
            fi
            assert_equals "$original" "$(git -C "$linked" rev-parse HEAD)" "$command/$scenario preserves the configured worktree's original commit"
            assert_equals "$primary" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "$command/$scenario preserves the independent checkout"
            e2e_cleanup
        done
    done
}

test_fork_commands_follow_changed_upstream_default() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env changed-default
    init_fork_config test_owner/changed-default

    local stable=release/stable base main_tip stable_tip output rc
    base=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    git -C "$LOCAL_DIR" branch "$stable" "$base" || return 1
    add_local_commit "$LOCAL_DIR" 'work on the former default'
    main_tip=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    local upstream_work="$E2E_TEMP_DIR/upstream-work"
    git clone --quiet "$UPSTREAM_DIR" "$upstream_work" || return 1
    git -C "$upstream_work" checkout --quiet -b "$stable" || return 1
    git -C "$upstream_work" commit --quiet --allow-empty -m 'updated release branch' || return 1
    git -C "$upstream_work" push --quiet origin "$stable" || return 1
    stable_tip=$(git -C "$upstream_work" rev-parse HEAD)
    git -C "$UPSTREAM_DIR" symbolic-ref HEAD "refs/heads/$stable" || return 1
    git -C "$LOCAL_DIR" config remote.upstream.fetch '+refs/heads/main:refs/remotes/upstream/main'
    git -C "$LOCAL_DIR" config remote.upstream.followRemoteHEAD never

    output=$("$E2E_RU_SCRIPT" fork-status --fetch --json) || return 1
    assert_equals "$stable" "$(jq -r '.data.repos[0].upstream_branch' <<< "$output")" "Fetched status follows upstream's actual default"
    assert_equals behind "$(jq -r '.data.repos[0].status' <<< "$output")" "Status compares the exact tip outside the ordinary fetch refspec"
    assert_equals "refs/remotes/upstream/$stable" "$(git -C "$LOCAL_DIR" symbolic-ref refs/remotes/upstream/HEAD)" "Cached previews remember the verified default"

    git -C "$LOCAL_DIR" symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/main
    "$E2E_RU_SCRIPT" fork-sync --push --json > "$E2E_LOG_DIR/sync.json" || return 1
    assert_equals "$stable_tip" "$(git -C "$LOCAL_DIR" rev-parse "refs/heads/$stable")" "Fork sync updates the renamed default"
    assert_equals "$stable_tip" "$(git -C "$ORIGIN_DIR" rev-parse --verify "refs/heads/$stable" 2>/dev/null)" "Publication reaches the corresponding fork branch"
    assert_equals "$base" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Sync leaves the former default on the receiver alone"
    assert_equals "$main_tip" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Sync restores the original checkout"

    git -C "$LOCAL_DIR" checkout --quiet "$stable" || return 1
    git -C "$LOCAL_DIR" commit --quiet --allow-empty -m 'pollution on new default' || return 1
    git -C "$LOCAL_DIR" checkout --quiet main || return 1
    git -C "$LOCAL_DIR" symbolic-ref refs/remotes/upstream/HEAD refs/remotes/upstream/main
    # The configured fetch can also name a retired branch which upstream no longer serves.
    git -C "$LOCAL_DIR" config remote.upstream.fetch '+refs/heads/retired:refs/remotes/upstream/retired'
    "$E2E_RU_SCRIPT" fork-clean --reset --force --json > "$E2E_LOG_DIR/clean.json" || return 1
    assert_equals "$stable_tip" "$(git -C "$LOCAL_DIR" rev-parse "refs/heads/$stable")" "Reset cleans only the actual default"
    assert_equals "$main_tip" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Reset preserves work on the former default"
    assert_equals refs/heads/main "$(git -C "$LOCAL_DIR" symbolic-ref HEAD)" "Cleanup leaves the original branch checked out"

    git -C "$UPSTREAM_DIR" symbolic-ref HEAD refs/heads/unavailable || return 1
    local command
    for command in fork-status fork-sync fork-clean; do
        local -a options=(--fetch --json)
        [[ "$command" != fork-clean ]] || options+=(--reset --force)
        rc=0
        "$E2E_RU_SCRIPT" "$command" "${options[@]}" > "$E2E_LOG_DIR/missing-$command.json" 2>/dev/null || rc=$?
        assert_equals 1 "$rc" "$command refuses a missing advertised default despite cached branches"
    done
    assert_equals "$main_tip" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Failed default discovery preserves the checkout"
    output=$("$E2E_RU_SCRIPT" fork-status --no-fetch --json) || return 1
    assert_equals "$stable" "$(jq -r '.data.repos[0].upstream_branch' <<< "$output")" "Offline status can still compare the last verified default"
    e2e_cleanup
}

test_fork_dry_runs_preserve_fetch_state() {
    local command mode
    for command in fork-sync fork-clean; do
        for mode in available unavailable; do
            e2e_setup
            mkdir -p "$E2E_TEMP_DIR/remotes"
            local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
            local name="preview-${command}-${mode}"
            setup_fork_env "$name"
            add_upstream_commit "$UPSTREAM_DIR" 'cached upstream update'
            git -C "$LOCAL_DIR" fetch --quiet upstream
            add_upstream_commit "$UPSTREAM_DIR" 'new upstream update not fetched by a preview'
            [[ "$command" != fork-clean ]] || add_local_commit "$LOCAL_DIR" 'local work retained during cleanup preview'
            init_fork_config "test_owner/$name"
            local marker="$E2E_TEMP_DIR/upstream-contact" upload_pack="$E2E_TEMP_DIR/upload-pack"
            printf '%s\n' '#!/usr/bin/env bash' \
                'printf "contacted\n" > "$RU_FORK_TEST_TRANSPORT"' \
                '[[ "$RU_FORK_TEST_TRANSPORT_MODE" != unavailable ]] || exit 81' \
                'exec git-upload-pack "$@"' > "$upload_pack"
            chmod +x "$upload_pack"
            git -C "$LOCAL_DIR" config remote.upstream.uploadpack "$upload_pack"
            local head_before index_before fetch_before refs_before origin_before out rc=0
            head_before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
            index_before=$(git hash-object "$LOCAL_DIR/.git/index")
            fetch_before=$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")
            refs_before=$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)')
            origin_before=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)
            local -a options=(--dry-run --push --json)
            [[ "$command" != fork-clean ]] || options+=(--reset --force)
            out=$(RU_FORK_TEST_TRANSPORT="$marker" RU_FORK_TEST_TRANSPORT_MODE="$mode" \
                "$E2E_RU_SCRIPT" "$command" "${options[@]}" 2> "$E2E_LOG_DIR/preview.stderr") || rc=$?
            assert_equals 0 "$rc" "$command preview does not require $mode transport"
            assert_success "$command/$mode returns a valid preview result" jq -e '._meta.exit_code == 0 and .data.dry_run == true' <<< "$out"
            assert_file_contains "$E2E_LOG_DIR/preview.stderr" 'cached upstream refs' "$command/$mode explains its cached comparison"
            assert_file_not_exists "$marker" "$command/$mode does not contact upstream"
            assert_equals "$head_before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "$command/$mode preview preserves HEAD"
            assert_equals "$index_before" "$(git hash-object "$LOCAL_DIR/.git/index")" "$command/$mode preview preserves the exact index"
            assert_equals "$fetch_before" "$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")" "$command/$mode preview preserves exact FETCH_HEAD bytes"
            assert_equals "$refs_before" "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)')" "$command/$mode preview preserves every tracking and local ref"
            assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "$command/$mode preview preserves the receiver"
            e2e_cleanup
        done
    done
}

#==============================================================================
# Run Tests
#==============================================================================

log_suite_start "E2E Tests: ru fork-sync"

run_test test_ff_only_sync_succeeds
run_test test_diverged_skipped_ff_only
run_test test_rebase_sync
run_test test_dry_run_no_changes
run_test test_repos_filter
run_test test_already_synced_skipped
run_test test_dirty_working_tree_skipped
run_test test_merge_sync
run_test test_json_reports_each_repo
run_test test_json_without_repos
run_test test_push_failure_is_a_failure
run_test test_nested_config_preserves_enclosing_checkout
run_test test_detached_work_is_restored_and_retained
run_test test_original_branch_identity_survives_shadowing_tag
run_test test_active_git_operation_is_refused_before_fetch
run_test test_conflicted_sync_retains_detached_recovery
run_test test_checkout_hook_changes_are_preserved_without_sync
run_test test_ignored_obstructions_are_preserved
run_test test_branch_switch_preserves_ignored_work
run_test test_noncolliding_ignored_files_allow_sync
run_test test_fork_commands_require_configured_origin
run_test test_fork_commands_honor_the_selected_worktree_ref
run_test test_fork_commands_follow_changed_upstream_default
run_test test_fork_dry_runs_preserve_fetch_state

print_results
exit "$(get_exit_code)"

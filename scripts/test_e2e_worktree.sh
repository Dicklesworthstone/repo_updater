#!/usr/bin/env bash
#
# E2E Test: Review worktree management
#
# Covers bd-33aj scenarios using real git worktree operations:
#   1. Create worktree from main/HEAD
#   2. Create worktree from specific commit (pinned ref)
#   3. Worktree directory respects custom RU_STATE_DIR
#   4. List and validate worktree mapping
#   5. Cleanup removes worktrees and mapping
#   6. Corrupted/non-git repo is refused safely
#   7. Concurrent worktree mapping updates remain valid JSON
#   8. Missing configured repos are cloned with their layout and pin preserved
#   9. Failed clones, occupied destinations, and dry runs never become ready work
#
# shellcheck disable=SC2034  # Variables used by sourced functions

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source the E2E framework (test isolation + assertions)
source "$SCRIPT_DIR/test_e2e_framework.sh"

#------------------------------------------------------------------------------
# Minimal stubs + helpers for isolated worktree tests
#------------------------------------------------------------------------------

log_verbose() { :; }
log_info() { :; }
log_warn() { printf 'WARN: %s\n' "$*" >&2; }
log_error() { printf 'ERROR: %s\n' "$*" >&2; }

# Source required ru functions (avoid sourcing whole script)
source_ru_function "_is_valid_var_name"
source_ru_function "_set_out_var"
source_ru_function "_is_path_under_base"
source_ru_function "_is_safe_path_segment"
source_ru_function "_is_safe_group_path"
source_ru_function "parse_repo_url"
source_ru_function "parse_repo_spec"
source_ru_function "resolve_repo_spec"
source_ru_function "load_repo_list"
source_ru_function "dedupe_repos"
source_ru_function "get_all_repos"
source_ru_function "find_repo_spec_for_repo_id"
source_ru_function "ensure_dir"
source_ru_function "dir_lock_try_acquire"
source_ru_function "dir_lock_release"
source_ru_function "dir_lock_acquire"
source_ru_function "get_worktrees_dir"
source_ru_function "review_checkout_selection"
source_ru_function "get_main_repo_path_from_worktree"
source_ru_function "review_mapped_candidate"
source_ru_function "record_worktree_mapping"
source_ru_function "get_worktree_path"
source_ru_function "worktree_exists"
source_ru_function "list_review_worktrees"
source_ru_function "cleanup_review_worktrees"
source_ru_function "is_git_repo"
source_ru_function "repo_is_dirty"
source_ru_function "ensure_clean_or_fail"
source_ru_function "git_routing_environment_safe"
source_ru_function "prepare_review_worktrees"

# prepare_review_worktrees calls digest helpers; keep tests focused on worktrees.
prepare_repo_digest_for_worktree() { :; }

create_git_repo_with_commits() {
    local repo_path="$1"
    local commits="${2:-1}"

    ensure_dir "$repo_path"
    git -C "$repo_path" init >/dev/null 2>&1
    git -C "$repo_path" config user.email "test@test.com"
    git -C "$repo_path" config user.name "Test User"

    local i
    for ((i=1; i<=commits; i++)); do
        printf 'commit %s\n' "$i" > "$repo_path/file.txt"
        git -C "$repo_path" add file.txt >/dev/null 2>&1
        git -C "$repo_path" commit -m "commit $i" >/dev/null 2>&1
    done

    git -C "$repo_path" branch -M main >/dev/null 2>&1 || true
}

worktree_path_for_repo() {
    local repo_id="$1"
    local worktrees_dir
    worktrees_dir=$(get_worktrees_dir)
    printf '%s/%s\n' "$worktrees_dir" "${repo_id//\//_}"
}

#------------------------------------------------------------------------------
# Tests
#------------------------------------------------------------------------------

test_worktree_create_from_head() {
    log_test_start "worktrees: create from HEAD"
    e2e_setup

    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="wt-head-$$"

    local repo_id="acme/alpha"
    local repo_path="$PROJECTS_DIR/alpha"
    create_git_repo_with_commits "$repo_path" 1
    printf '%s\n' "$repo_id" > "$RU_CONFIG_DIR/repos.d/public.txt"

    local item="${repo_id}|issue|1"
    local rc=0
    prepare_review_worktrees "$item" >/dev/null 2>&1 || rc=$?
    assert_equals "0" "$rc" "prepare_review_worktrees succeeds"

    local wt_path
    wt_path=$(worktree_path_for_repo "$repo_id")
    assert_dir_exists "$wt_path" "Worktree directory created"
    local mapping_file
    mapping_file="$(get_worktrees_dir)/mapping.json"
    assert_file_exists "$mapping_file" "mapping.json written"

    if command -v jq >/dev/null 2>&1; then
        local mapped_path="" mapped_base=""
        mapped_path=$(jq -r --arg r "$repo_id" '.[$r].worktree_path // ""' "$mapping_file")
        mapped_base=$(jq -r --arg r "$repo_id" '.[$r].base_ref // ""' "$mapping_file")
        assert_equals "$wt_path" "$mapped_path" "Mapping stores worktree_path"
        assert_not_equals "" "$mapped_base" "Mapping stores base_ref"
    fi

    local mapped_path=""
    get_worktree_path "$repo_id" mapped_path >/dev/null 2>&1 || true
    assert_equals "$wt_path" "$mapped_path" "get_worktree_path returns worktree path"

    local head_main head_wt
    head_main=$(git -C "$repo_path" rev-parse HEAD 2>/dev/null || echo "")
    head_wt=$(git -C "$wt_path" rev-parse HEAD 2>/dev/null || echo "")
    assert_equals "$head_main" "$head_wt" "Worktree HEAD matches main repo HEAD"

    cleanup_review_worktrees "$REVIEW_RUN_ID" >/dev/null 2>&1 || true
    e2e_cleanup
    log_test_pass "worktrees: create from HEAD"
}

test_worktree_create_from_specific_commit() {
    log_test_start "worktrees: create from specific commit"
    e2e_setup

    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="wt-commit-$$"

    local repo_id="acme/beta"
    local repo_path="$PROJECTS_DIR/beta"
    create_git_repo_with_commits "$repo_path" 2

    local first_commit
    first_commit=$(git -C "$repo_path" rev-list --max-count=1 --reverse HEAD 2>/dev/null || echo "")
    assert_not_equals "" "$first_commit" "First commit SHA discovered"

    # Pinned ref in spec; resolved repo id should still be repo_id without @ref.
    local item="${repo_id}@${first_commit}|issue|1"
    printf '%s@%s\n' "$repo_id" "$first_commit" > "$RU_CONFIG_DIR/repos.d/public.txt"
    local rc=0
    prepare_review_worktrees "$item" >/dev/null 2>&1 || rc=$?
    assert_equals "0" "$rc" "prepare_review_worktrees succeeds with pinned ref"

    local wt_path
    wt_path=$(worktree_path_for_repo "$repo_id")
    assert_dir_exists "$wt_path" "Worktree directory created"

    local head_wt
    head_wt=$(git -C "$wt_path" rev-parse HEAD 2>/dev/null || echo "")
    assert_equals "$first_commit" "$head_wt" "Worktree HEAD matches pinned commit"

    local mapped_path=""
    get_worktree_path "$repo_id" mapped_path >/dev/null 2>&1 || true
    assert_equals "$wt_path" "$mapped_path" "Mapping key uses resolved repo id (no @ref)"

    local mapping_file
    mapping_file="$(get_worktrees_dir)/mapping.json"
    if command -v jq >/dev/null 2>&1; then
        local mapped_base=""
        mapped_base=$(jq -r --arg r "$repo_id" '.[$r].base_ref // ""' "$mapping_file")
        assert_equals "$first_commit" "$mapped_base" "Mapping stores pinned base_ref"
        assert_equals "$first_commit" "$(jq -r --arg r "$repo_id" '.[$r].base_ref_full' "$mapping_file")" "Commit pin retains the immutable full object identity"
    fi

    cleanup_review_worktrees "$REVIEW_RUN_ID" >/dev/null 2>&1 || true
    e2e_cleanup
    log_test_pass "worktrees: create from specific commit"
}

test_worktree_respects_custom_state_dir() {
    log_test_start "worktrees: respects RU_STATE_DIR"
    e2e_setup

    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="wt-state-$$"

    export RU_STATE_DIR="$E2E_TEMP_DIR/custom_state/ru"
    ensure_dir "$RU_STATE_DIR"

    local repo_id="acme/gamma"
    local repo_path="$PROJECTS_DIR/gamma"
    create_git_repo_with_commits "$repo_path" 1
    printf '%s\n' "$repo_id" > "$RU_CONFIG_DIR/repos.d/public.txt"

    local item="${repo_id}|issue|1"
    prepare_review_worktrees "$item" >/dev/null 2>&1 || true

    local wt_dir
    wt_dir=$(get_worktrees_dir)
    assert_contains "$wt_dir" "$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID" "Worktrees dir uses RU_STATE_DIR"

    cleanup_review_worktrees "$REVIEW_RUN_ID" >/dev/null 2>&1 || true
    unset RU_STATE_DIR
    e2e_cleanup
    log_test_pass "worktrees: respects RU_STATE_DIR"
}

test_worktree_list_and_validate() {
    log_test_start "worktrees: list and validate mapping"
    e2e_setup

    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="wt-list-$$"

    local repo_a="acme/delta"
    local repo_b="acme/epsilon"
    create_git_repo_with_commits "$PROJECTS_DIR/delta" 1
    create_git_repo_with_commits "$PROJECTS_DIR/epsilon" 1
    printf '%s\n' "$repo_a" "$repo_b" > "$RU_CONFIG_DIR/repos.d/public.txt"

    prepare_review_worktrees "${repo_a}|issue|1" "${repo_b}|pr|2" >/dev/null 2>&1 || true

    local json
    json=$(list_review_worktrees "$REVIEW_RUN_ID" 2>/dev/null)
    if command -v jq >/dev/null 2>&1; then
        assert_equals "object" "$(printf '%s' "$json" | jq -r 'type')" "list_review_worktrees returns JSON object"
        assert_not_equals "" "$(printf '%s' "$json" | jq -r --arg r "$repo_a" '.[$r].worktree_path // ""')" "Repo A mapping present"
        assert_not_equals "" "$(printf '%s' "$json" | jq -r --arg r "$repo_b" '.[$r].worktree_path // ""')" "Repo B mapping present"
    else
        skip_test "jq not installed - skipping mapping validation"
    fi

    cleanup_review_worktrees "$REVIEW_RUN_ID" >/dev/null 2>&1 || true
    e2e_cleanup
    log_test_pass "worktrees: list and validate mapping"
}

test_worktree_cleanup_removes_all() {
    log_test_start "worktrees: cleanup removes all associated files"
    e2e_setup

    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="wt-clean-$$"

    local repo_id="acme/zeta"
    local repo_path="$PROJECTS_DIR/zeta"
    create_git_repo_with_commits "$repo_path" 1
    printf '%s\n' "$repo_id" > "$RU_CONFIG_DIR/repos.d/public.txt"

    prepare_review_worktrees "${repo_id}|issue|1" >/dev/null 2>&1 || true

    local wt_path
    wt_path=$(worktree_path_for_repo "$repo_id")
    assert_dir_exists "$wt_path" "Worktree created"

    cleanup_review_worktrees "$REVIEW_RUN_ID" >/dev/null 2>&1 || true

    local base_dir="${XDG_STATE_HOME}/ru/worktrees/${REVIEW_RUN_ID}"
    assert_dir_not_exists "$base_dir" "Run worktrees directory removed"

    # Worktree should be gone from git's perspective
    if git -C "$repo_path" worktree list 2>/dev/null | grep -qF "$wt_path"; then
        fail "git worktree list should not include removed worktree"
    else
        pass "git worktree list does not include removed worktree"
    fi

    e2e_cleanup
    log_test_pass "worktrees: cleanup removes all associated files"
}

test_worktree_refuses_corrupted_repo() {
    log_test_start "worktrees: corrupted/non-git repo is refused safely"
    e2e_setup

    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="wt-corrupt-$$"

    local repo_id="acme/broken"
    local repo_path="$PROJECTS_DIR/broken"
    printf '%s\n' "$repo_id" > "$RU_CONFIG_DIR/repos.d/public.txt"
    ensure_dir "$repo_path"
    printf '%s\n' "not a repo" > "$repo_path/README.txt"

    local rc=0
    prepare_review_worktrees "${repo_id}|issue|1" >/dev/null 2>&1 || rc=$?
    assert_equals "1" "$rc" "Preparation reports failure for an occupied non-git destination"
    assert_file_contains "$repo_path/README.txt" "not a repo" "Existing contents are preserved"

    if worktree_exists "$repo_id"; then
        fail "worktree_exists should be false for refused repo"
    else
        pass "worktree_exists is false for refused repo"
    fi

    cleanup_review_worktrees "$REVIEW_RUN_ID" >/dev/null 2>&1 || true
    e2e_cleanup
    log_test_pass "worktrees: corrupted/non-git repo is refused safely"
}

# Exercise the complete configuration, transport, clone, and worktree code in a
# child shell, while the earlier fixtures exercise isolated worktree helpers.
prepare_native_review_worktrees() {
    bash -c '
        source "$1"
        REVIEW_RUN_ID="$2"
        shift 2
        resolve_config || exit 3
        REVIEW_DRY_RUN="${WORKTREE_TEST_DRY_RUN:-false}"
        DRY_RUN="${WORKTREE_TEST_GLOBAL_DRY_RUN:-false}"
        prepare_review_worktrees "$@"
    ' bash "$E2E_RU_SCRIPT" "$REVIEW_RUN_ID" "$@" \
        > "$E2E_TEMP_DIR/preparation.stdout" 2> "$E2E_TEMP_DIR/preparation.stderr"
}

setup_review_clone_fixture() {
    e2e_setup
    export PROJECTS_DIR="$RU_PROJECTS_DIR" LAYOUT=flat
    export RU_STATE_DIR="$XDG_STATE_HOME/ru" REVIEW_RUN_ID="wt-clone-$$"
    create_git_repo_with_commits "$E2E_TEMP_DIR/seed" 2
    git -C "$E2E_TEMP_DIR/seed" branch feature HEAD~1
    git -C "$E2E_TEMP_DIR/seed" tag v1 HEAD~1
    mkdir -p "$E2E_TEMP_DIR/remotes"
    git clone --bare --quiet "$E2E_TEMP_DIR/seed" "$E2E_TEMP_DIR/remotes/alpha"
    # Use real Git with an isolated local transport rewrite. The stored origin
    # remains the configured SSH URL, and no external service is contacted.
    git config --global "url.file://$E2E_TEMP_DIR/remotes/.insteadOf" 'git@github.com:acme/'
    git --git-dir="$E2E_TEMP_DIR/remotes/alpha" show-ref > "$E2E_TEMP_DIR/remote-before"
    cat > "$E2E_MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$E2E_LOG_DIR/unexpected-gh"
exit 91
EOF
    chmod +x "$E2E_MOCK_BIN/gh"
}

test_review_clones_configured_branch_with_group_and_name() {
    log_test_start "review: clone preserves transport, group, name, and branch"
    setup_review_clone_fixture
    printf '%s\n' 'LAYOUT=full' > "$RU_CONFIG_DIR/config"
    printf '%s\n' 'git@github.com:acme/alpha@feature in services/backend as review-copy' > "$RU_CONFIG_DIR/repos.d/public.txt"

    local rc=0
    prepare_native_review_worktrees 'acme/alpha|issue|1' 'acme/alpha|pr|2' || rc=$?
    assert_equals 0 "$rc" "Missing configured repository becomes ready for review"
    local source_path="$PROJECTS_DIR/github.com/acme/services/backend/review-copy"
    local wt_path mapping
    wt_path="$(get_worktrees_dir)/acme_alpha"
    mapping="$(get_worktrees_dir)/mapping.json"
    assert_dir_exists "$source_path/.git" "Clone uses configured layout, group, and custom name"
    assert_file_exists "$wt_path/.git" "Isolated review worktree is created"
    assert_equals 'git@github.com:acme/alpha' "$(git -C "$source_path" config remote.origin.url)" "Configured SSH origin is retained"
    assert_equals "$(git -C "$E2E_TEMP_DIR/seed" rev-parse feature)" "$(git -C "$wt_path" rev-parse HEAD)" "Review starts at the pinned remote branch"
    assert_equals main "$(git -C "$source_path" symbolic-ref --short HEAD)" "Source checkout stays on its original branch"
    assert_equals refs/heads/feature "$(jq -r '.["acme/alpha"].base_ref_full' "$mapping")" "Mapping retains the branch namespace"
    assert_equals 1 "$(jq length "$mapping")" "Multiple work items share one prepared repository"
    assert_file_not_exists "$E2E_LOG_DIR/unexpected-gh" "SSH clone does not route through gh"
    assert_empty "$(cat "$E2E_TEMP_DIR/preparation.stdout")" "Preparation leaves stdout free of clone logs"
    assert_equals "$(cat "$E2E_TEMP_DIR/remote-before")" "$(git --git-dir="$E2E_TEMP_DIR/remotes/alpha" show-ref)" "Review preparation never changes remote refs"
    unset RU_STATE_DIR
    e2e_cleanup
    log_test_pass "review: clone preserves transport, group, name, and branch"
}

test_review_clone_preserves_full_ref_and_commit_pins() {
    log_test_start "review: clone preserves full branch, tag, and commit pins"
    local kind pin expected_full expected_sha rc wt_path mapping
    for kind in branch tag commit; do
        setup_review_clone_fixture
        expected_sha=$(git -C "$E2E_TEMP_DIR/seed" rev-parse v1)
        case "$kind" in
            branch) pin=refs/heads/feature ;;
            tag) pin=refs/tags/v1 ;;
            commit) pin="$expected_sha" ;;
        esac
        expected_full="$pin"
        printf 'git@github.com:acme/alpha@%s as pinned\n' "$pin" > "$RU_CONFIG_DIR/repos.d/public.txt"
        rc=0
        prepare_native_review_worktrees 'acme/alpha|issue|1' || rc=$?
        assert_equals 0 "$rc" "$kind pin can prepare a freshly cloned repository"
        wt_path="$(get_worktrees_dir)/acme_alpha"
        mapping="$(get_worktrees_dir)/mapping.json"
        assert_equals "$expected_sha" "$(git -C "$wt_path" rev-parse HEAD)" "$kind pin selects the exact commit"
        assert_equals "$expected_full" "$(jq -r '.["acme/alpha"].base_ref_full' "$mapping")" "$kind pin retains its original namespace"
        assert_equals main "$(git -C "$PROJECTS_DIR/pinned" symbolic-ref --short HEAD)" "$kind pin does not switch the source checkout"
        assert_file_not_exists "$E2E_LOG_DIR/unexpected-gh" "$kind pin retains the SSH transport"
        unset RU_STATE_DIR
        e2e_cleanup
    done
    log_test_pass "review: clone preserves full branch, tag, and commit pins"
}

test_review_clone_failures_are_not_ready_work() {
    log_test_start "review: failed clones and missing pins fail preparation"
    setup_review_clone_fixture
    printf '%s\n' 'git@github.com:acme/missing as missing' > "$RU_CONFIG_DIR/repos.d/public.txt"
    local rc=0
    prepare_native_review_worktrees 'acme/missing|issue|1' || rc=$?
    assert_equals 1 "$rc" "Clone failure fails preparation"
    assert_file_not_exists "$(get_worktrees_dir)/mapping.json" "Failed clone is not registered as prepared"
    assert_file_contains "$E2E_TEMP_DIR/preparation.stderr" 'Could not prepare the configured review repository' "Clone failure is explained"

    printf '%s\n' 'git@github.com:acme/alpha@missing as preserved' > "$RU_CONFIG_DIR/repos.d/public.txt"
    rc=0
    prepare_native_review_worktrees 'acme/alpha|issue|1' || rc=$?
    assert_equals 1 "$rc" "Missing requested pin fails preparation"
    assert_dir_exists "$PROJECTS_DIR/preserved/.git" "Successful clone is retained after a pin failure"
    assert_file_not_exists "$(get_worktrees_dir)/mapping.json" "Missing pin is not registered as prepared"
    assert_equals main "$(git -C "$PROJECTS_DIR/preserved" symbolic-ref --short HEAD)" "Failed pin leaves source branch intact"
    unset RU_STATE_DIR
    e2e_cleanup
    log_test_pass "review: failed clones and missing pins fail preparation"
}

test_review_clone_refuses_occupied_and_redirected_paths() {
    log_test_start "review: occupied and redirected destinations remain untouched"
    setup_review_clone_fixture
    printf '%s\n' 'existing file' > "$PROJECTS_DIR/file"
    mkdir -p "$PROJECTS_DIR/empty" "$PROJECTS_DIR/occupied" "$E2E_TEMP_DIR/outside"
    printf '%s\n' 'existing directory contents' > "$PROJECTS_DIR/occupied/sentinel"
    ln -s "$E2E_TEMP_DIR/outside" "$PROJECTS_DIR/redirect"
    ln -s "$E2E_TEMP_DIR/absent" "$PROJECTS_DIR/dangling"
    ln -s "$E2E_TEMP_DIR/seed" "$PROJECTS_DIR/linked-repo"
    local suffix rc
    for suffix in 'as file' 'as empty' 'as occupied' 'as redirect' 'as dangling' 'as linked-repo' 'in redirect as nested'; do
        printf 'git@github.com:acme/alpha %s\n' "$suffix" > "$RU_CONFIG_DIR/repos.d/public.txt"
        rc=0
        prepare_native_review_worktrees 'acme/alpha|issue|1' || rc=$?
        assert_equals 1 "$rc" "Preparation refuses destination $suffix"
    done
    assert_equals 'existing file' "$(cat "$PROJECTS_DIR/file")" "Occupied file is preserved"
    assert_equals 'existing directory contents' "$(cat "$PROJECTS_DIR/occupied/sentinel")" "Occupied directory contents are preserved"
    assert_dir_not_exists "$E2E_TEMP_DIR/outside/nested" "Symlink parent cannot redirect a clone"
    assert_dir_not_exists "$E2E_TEMP_DIR/absent" "Dangling symlink target is not created"
    assert_file_not_exists "$(get_worktrees_dir)/mapping.json" "Refused paths never become ready work"
    assert_file_not_exists "$E2E_LOG_DIR/unexpected-gh" "Refused destinations never reach gh"
    unset RU_STATE_DIR
    e2e_cleanup
    log_test_pass "review: occupied and redirected destinations remain untouched"
}

test_review_preparation_dry_run_leaves_checkout_absent() {
    log_test_start "review: dry runs do not create checkouts or worktree state"
    setup_review_clone_fixture
    printf '%s\n' 'git@github.com:acme/alpha' > "$RU_CONFIG_DIR/repos.d/public.txt"
    local rc=0
    WORKTREE_TEST_DRY_RUN=true prepare_native_review_worktrees 'acme/alpha|issue|1' || rc=$?
    assert_equals 0 "$rc" "Review dry run succeeds"
    assert_dir_not_exists "$PROJECTS_DIR/alpha" "Review dry run does not clone"
    assert_dir_not_exists "$(get_worktrees_dir)" "Review dry run does not create worktree state"
    rc=0
    WORKTREE_TEST_GLOBAL_DRY_RUN=true prepare_native_review_worktrees 'acme/alpha|issue|1' || rc=$?
    assert_equals 0 "$rc" "Global dry run succeeds"
    assert_dir_not_exists "$PROJECTS_DIR/alpha" "Global dry run does not clone"
    assert_dir_not_exists "$(get_worktrees_dir)" "Global dry run does not create worktree state"
    assert_file_not_exists "$E2E_LOG_DIR/unexpected-gh" "Dry run invokes no cloning service"
    unset RU_STATE_DIR
    e2e_cleanup
    log_test_pass "review: dry runs do not create checkouts or worktree state"
}

test_worktree_mapping_concurrent_updates() {
    log_test_start "worktrees: concurrent mapping updates stay valid"
    e2e_setup

    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="wt-concurrent-$$"

    local repo_a="acme/cona"
    local repo_b="acme/conb"
    create_git_repo_with_commits "$PROJECTS_DIR/cona" 1
    create_git_repo_with_commits "$PROJECTS_DIR/conb" 1
    printf '%s\n' "$repo_a" "$repo_b" > "$RU_CONFIG_DIR/repos.d/public.txt"

    (
        prepare_review_worktrees "${repo_a}|issue|1" >/dev/null 2>&1 || true
    ) &
    local pid_a=$!
    (
        prepare_review_worktrees "${repo_b}|issue|1" >/dev/null 2>&1 || true
    ) &
    local pid_b=$!

    wait "$pid_a" 2>/dev/null || true
    wait "$pid_b" 2>/dev/null || true

    if command -v jq >/dev/null 2>&1; then
        local mapping_file
        mapping_file="$(get_worktrees_dir)/mapping.json"
        assert_file_exists "$mapping_file" "mapping.json exists after concurrent runs"
        if jq empty "$mapping_file" >/dev/null 2>&1; then
            pass "mapping.json is valid JSON after concurrent updates"
        else
            fail "mapping.json is invalid JSON after concurrent updates"
        fi
        assert_not_equals "" "$(jq -r --arg r "$repo_a" '.[$r].worktree_path // ""' "$mapping_file")" "Repo A mapping present"
        assert_not_equals "" "$(jq -r --arg r "$repo_b" '.[$r].worktree_path // ""' "$mapping_file")" "Repo B mapping present"
    else
        skip_test "jq not installed - skipping concurrent mapping validation"
    fi

    cleanup_review_worktrees "$REVIEW_RUN_ID" >/dev/null 2>&1 || true
    e2e_cleanup
    log_test_pass "worktrees: concurrent mapping updates stay valid"
}

#------------------------------------------------------------------------------
# Run tests
#------------------------------------------------------------------------------

log_suite_start "E2E Tests: worktree management"

run_test test_worktree_create_from_head
run_test test_worktree_create_from_specific_commit
run_test test_worktree_respects_custom_state_dir
run_test test_worktree_list_and_validate
run_test test_worktree_cleanup_removes_all
run_test test_worktree_refuses_corrupted_repo
run_test test_worktree_mapping_concurrent_updates
run_test test_review_clones_configured_branch_with_group_and_name
run_test test_review_clone_preserves_full_ref_and_commit_pins
run_test test_review_clone_failures_are_not_ready_work
run_test test_review_clone_refuses_occupied_and_redirected_paths
run_test test_review_preparation_dry_run_leaves_checkout_absent

print_results
exit "$(get_exit_code)"

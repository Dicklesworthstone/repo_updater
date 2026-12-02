#!/usr/bin/env bash
#
# test_preflight_checks.sh - Comprehensive tests for repo_preflight_check()
#
# Tests all 14 preflight conditions that gate agent-sweep execution:
#   1.  not_a_git_repo - Directory is not a git repository
#   2.  git_email_not_configured - user.email is not set
#   3.  git_name_not_configured - user.name is not set
#   4.  shallow_clone - Repository is a shallow clone
#   5.  dirty_submodules - Submodules have uncommitted changes
#   6.  rebase_in_progress - .git/rebase-apply or rebase-merge exists
#   7.  merge_in_progress - .git/MERGE_HEAD exists
#   8.  cherry_pick_in_progress - .git/CHERRY_PICK_HEAD exists
#   9.  detached_HEAD - Not on a branch
#   10. no_upstream_branch - No tracking branch (when push strategy != none)
#   11. diverged_from_upstream - Both ahead AND behind upstream
#   12. unmerged_paths - Merge conflicts exist
#   13. diff_check_failed - Whitespace errors or conflict markers
#   14. too_many_untracked_files - More than MAX_UNTRACKED files
#
# Also tests run_parallel_preflight() function.
#
# shellcheck disable=SC2034  # Variables used by framework/sourced functions
# shellcheck disable=SC2119  # Functions have default args, calling without args is intentional
# shellcheck disable=SC2120  # Functions have default args, calling without args is intentional

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
RU_SCRIPT="$PROJECT_DIR/ru"

# Source the test framework
source "$SCRIPT_DIR/test_framework.sh"

#==============================================================================
# Setup & Helpers
#==============================================================================

# Global for preflight check result
PREFLIGHT_SKIP_REASON=""
AGENT_SWEEP_STATE_DIR=""
AGENT_SWEEP_PUSH_STRATEGY=""
AGENT_SWEEP_MAX_UNTRACKED=""

# Source required functions from ru
source_preflight_functions() {
    source_ru_function "git_routing_environment_safe"
    source_ru_function "agent_sweep_operation_in_progress"
    source_ru_function "repo_preflight_check"
    source_ru_function "preflight_skip_reason_message"
    # Also need has_uncommitted_changes for some tests
    source_ru_function "has_uncommitted_changes"
}

# Create a valid repo that passes all preflight checks
# Args: [repo_name]
# Returns: path to repo
create_valid_test_repo() {
    local name="${1:-test-repo}"
    local temp_dir repo_dir remote_dir

    temp_dir=$(create_temp_dir)
    remote_dir="$temp_dir/remote.git"
    repo_dir="$temp_dir/$name"

    # Create bare remote
    git init --bare "$remote_dir" >/dev/null 2>&1
    git -C "$remote_dir" symbolic-ref HEAD refs/heads/main

    # Create local repo
    mkdir -p "$repo_dir"
    git -C "$repo_dir" init -b main >/dev/null 2>&1
    git -C "$repo_dir" config user.email "test@test.com"
    git -C "$repo_dir" config user.name "Test User"

    # Create initial commit
    echo "content" > "$repo_dir/file.txt"
    git -C "$repo_dir" add file.txt
    git -C "$repo_dir" commit -m "Initial commit" >/dev/null 2>&1

    # Set up remote and push
    git -C "$repo_dir" remote add origin "$remote_dir"
    git -C "$repo_dir" push -u origin main >/dev/null 2>&1

    echo "$repo_dir"
}

# Create a repo without remote
# NOTE: Most tests using this should set AGENT_SWEEP_PUSH_STRATEGY="none"
# to avoid failing on no_upstream_branch before their specific check.
create_local_only_repo() {
    local name="${1:-test-repo}"
    local temp_dir repo_dir

    temp_dir=$(create_temp_dir)
    repo_dir="$temp_dir/$name"

    mkdir -p "$repo_dir"
    git -C "$repo_dir" init -b main >/dev/null 2>&1
    git -C "$repo_dir" config user.email "test@test.com"
    git -C "$repo_dir" config user.name "Test User"

    echo "content" > "$repo_dir/file.txt"
    git -C "$repo_dir" add file.txt
    git -C "$repo_dir" commit -m "Initial commit" >/dev/null 2>&1

    echo "$repo_dir"
}

#==============================================================================
# Test: Valid Repo Passes All Checks
#==============================================================================

test_preflight_valid_repo_passes() {
    log_test_start "Valid repo passes all preflight checks"
    source_preflight_functions

    local repo
    repo=$(create_valid_test_repo)

    if repo_preflight_check "$repo"; then
        assert_empty "$PREFLIGHT_SKIP_REASON" "No skip reason for valid repo"
    else
        fail "Valid repo should pass preflight check (got: $PREFLIGHT_SKIP_REASON)"
    fi

    log_test_pass "Valid repo passes all preflight checks"
}

#==============================================================================
# Test: Check 1 - Not a Git Repo
#==============================================================================

test_preflight_not_git_repo() {
    log_test_start "Preflight rejects non-git directory"
    source_preflight_functions

    local temp_dir
    temp_dir=$(create_temp_dir)
    mkdir -p "$temp_dir/not-a-repo"

    if repo_preflight_check "$temp_dir/not-a-repo"; then
        fail "Should reject non-git directory"
    else
        assert_equals "not_a_git_repo" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    log_test_pass "Preflight rejects non-git directory"
}

#==============================================================================
# Test: Check 2 & 3 - Git Identity Configuration
#==============================================================================

test_preflight_git_email_not_configured() {
    log_test_start "Preflight rejects repo without user.email"
    source_preflight_functions

    local temp_dir repo_dir
    temp_dir=$(create_temp_dir)
    repo_dir="$temp_dir/repo"

    mkdir -p "$repo_dir"

    # Use isolated HOME to avoid global git config
    HOME="$temp_dir" git -C "$repo_dir" init -b main >/dev/null 2>&1
    HOME="$temp_dir" git -C "$repo_dir" config user.name "Test User"
    # Intentionally not setting user.email

    # Set push strategy to none since we're testing identity, not upstream
    AGENT_SWEEP_PUSH_STRATEGY="none"

    if HOME="$temp_dir" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null repo_preflight_check "$repo_dir"; then
        fail "Should reject repo without user.email"
    else
        assert_equals "git_email_not_configured" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    AGENT_SWEEP_PUSH_STRATEGY=""
    log_test_pass "Preflight rejects repo without user.email"
}

test_preflight_git_name_not_configured() {
    log_test_start "Preflight rejects repo without user.name"
    source_preflight_functions

    local temp_dir repo_dir
    temp_dir=$(create_temp_dir)
    repo_dir="$temp_dir/repo"

    mkdir -p "$repo_dir"

    # Use isolated HOME to avoid global git config
    HOME="$temp_dir" git -C "$repo_dir" init -b main >/dev/null 2>&1
    HOME="$temp_dir" git -C "$repo_dir" config user.email "test@test.com"
    # Intentionally not setting user.name

    # Set push strategy to none since we're testing identity, not upstream
    AGENT_SWEEP_PUSH_STRATEGY="none"

    if HOME="$temp_dir" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null repo_preflight_check "$repo_dir"; then
        fail "Should reject repo without user.name"
    else
        assert_equals "git_name_not_configured" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    AGENT_SWEEP_PUSH_STRATEGY=""
    log_test_pass "Preflight rejects repo without user.name"
}

#==============================================================================
# Test: Check 4 - Shallow Clone
#==============================================================================

test_preflight_shallow_clone() {
    log_test_start "Preflight rejects shallow clone"
    source_preflight_functions

    local temp_dir origin shallow
    temp_dir=$(create_temp_dir)
    origin="$temp_dir/origin"
    shallow="$temp_dir/shallow"

    # Create origin with history
    mkdir -p "$origin"
    git -C "$origin" init -b main >/dev/null 2>&1
    git -C "$origin" config user.email "test@test.com"
    git -C "$origin" config user.name "Test"
    echo "first" > "$origin/file.txt"
    git -C "$origin" add file.txt
    git -C "$origin" commit -m "First" >/dev/null 2>&1
    echo "second" > "$origin/file2.txt"
    git -C "$origin" add file2.txt
    git -C "$origin" commit -m "Second" >/dev/null 2>&1

    # Create shallow clone
    git clone --depth 1 "file://$origin" "$shallow" >/dev/null 2>&1
    git -C "$shallow" config user.email "test@test.com"
    git -C "$shallow" config user.name "Test"

    # Verify it's actually shallow
    if [[ ! -f "$shallow/.git/shallow" ]]; then
        skip_test "Failed to create shallow clone (git version issue?)"
        return 0
    fi

    if repo_preflight_check "$shallow"; then
        fail "Should reject shallow clone"
    else
        assert_equals "shallow_clone" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    log_test_pass "Preflight rejects shallow clone"
}

#==============================================================================
# Test: Check 5 - Dirty Submodules
#==============================================================================

test_preflight_dirty_submodules() {
    log_test_start "Preflight rejects dirty submodules"
    source_preflight_functions

    local temp_dir submod parent
    temp_dir=$(create_temp_dir)
    submod="$temp_dir/submodule"
    parent="$temp_dir/parent"

    # Set push strategy to none since we're testing submodules, not upstream
    AGENT_SWEEP_PUSH_STRATEGY="none"

    # Create submodule repo
    mkdir -p "$submod"
    git -C "$submod" init -b main >/dev/null 2>&1
    git -C "$submod" config user.email "test@test.com"
    git -C "$submod" config user.name "Test"
    echo "sub content" > "$submod/sub.txt"
    git -C "$submod" add sub.txt
    git -C "$submod" commit -m "Submodule init" >/dev/null 2>&1

    # Create parent repo first
    mkdir -p "$parent"
    git -C "$parent" init -b main >/dev/null 2>&1
    git -C "$parent" config user.email "test@test.com"
    git -C "$parent" config user.name "Test"
    echo "parent content" > "$parent/parent.txt"
    git -C "$parent" add parent.txt
    git -C "$parent" commit -m "Parent init" >/dev/null 2>&1

    # This fixture uses only local repositories; file transport must be explicit.
    if ! git -c protocol.file.allow=always -C "$parent" submodule add "file://$submod" sub >/dev/null 2>&1; then
        AGENT_SWEEP_PUSH_STRATEGY=""
        fail "Could not create the local submodule fixture"
        return 1
    fi
    git -C "$parent" commit -m "Add submodule" >/dev/null 2>&1 || return 1
    git -C "$parent/sub" config user.email "test@test.com"
    git -C "$parent/sub" config user.name "Test"
    git -C "$parent" config submodule.sub.ignore all

    # Verify clean submodule passes
    assert_success "Clean submodule passes" repo_preflight_check "$parent"
    assert_empty "$PREFLIGHT_SKIP_REASON" "Clean submodule has no skip reason"

    # A matching gitlink does not make untracked or staged work safe to automate.
    local result=0 original_parent original_submodule submodule_git_dir index_before
    original_parent=$(git -C "$parent" rev-parse HEAD)
    original_submodule=$(git -C "$parent/sub" rev-parse HEAD)
    submodule_git_dir=$(git -C "$parent/sub" rev-parse --absolute-git-dir)
    echo "dirty content" > "$parent/sub/dirty.txt"
    repo_preflight_check "$parent" || result=$?
    assert_equals "1" "$result" "Untracked submodule content blocks automation even when ignored by parent status"
    assert_equals "dirty_submodules" "$PREFLIGHT_SKIP_REASON" "Untracked content has the submodule skip reason"
    assert_file_contains "$parent/sub/dirty.txt" "dirty content" "Refusal preserves untracked content"

    git -C "$parent/sub" add dirty.txt
    index_before=$(git -C "$parent/sub" hash-object "$submodule_git_dir/index")
    result=0
    repo_preflight_check "$parent" || result=$?
    assert_equals "1" "$result" "Staged submodule content blocks automation"
    assert_equals "dirty_submodules" "$PREFLIGHT_SKIP_REASON" "Staged content has the submodule skip reason"
    assert_equals "$index_before" "$(git -C "$parent/sub" hash-object "$submodule_git_dir/index")" "Refusal preserves exact submodule index bytes"
    assert_equals "$original_parent" "$(git -C "$parent" rev-parse HEAD)" "Preflight does not commit the parent"
    assert_equals "$original_submodule" "$(git -C "$parent/sub" rev-parse HEAD)" "Preflight does not commit the submodule"

    git -C "$parent/sub" commit -m "Dirty commit" >/dev/null 2>&1 || return 1
    result=0
    repo_preflight_check "$parent" || result=$?
    assert_equals "1" "$result" "A moved submodule HEAD remains blocked"
    assert_equals "dirty_submodules" "$PREFLIGHT_SKIP_REASON" "A moved HEAD has the submodule skip reason"
    git -C "$parent" add sub
    assert_success "A deliberately staged clean submodule commit passes" repo_preflight_check "$parent"
    git -C "$parent" commit -m "Record submodule commit" >/dev/null 2>&1 || return 1
    assert_success "A deliberately recorded clean submodule commit passes" repo_preflight_check "$parent"

    echo "tracked modification" >> "$parent/sub/sub.txt"
    result=0
    repo_preflight_check "$parent" || result=$?
    assert_equals "1" "$result" "Unstaged tracked submodule content blocks automation"
    assert_equals "dirty_submodules" "$PREFLIGHT_SKIP_REASON" "Tracked modifications have the submodule skip reason"
    assert_file_contains "$parent/sub/sub.txt" "tracked modification" "Refusal preserves tracked modifications"
    git -C "$parent/sub" add sub.txt
    git -C "$parent/sub" commit -m "Preserve tracked modification" >/dev/null 2>&1 || return 1
    git -C "$parent" add sub
    git -C "$parent" commit -m "Record tracked modification" >/dev/null 2>&1 || return 1
    assert_success "Clean control passes after recording tracked changes" repo_preflight_check "$parent"

    # Nested modules and paths containing spaces obey the same contract.
    local nested="$parent/sub/nested module"
    git -c protocol.file.allow=always -C "$parent/sub" submodule add "file://$submod" "nested module" >/dev/null 2>&1 || return 1
    git -C "$parent/sub" commit -m "Add nested submodule" >/dev/null 2>&1 || return 1
    git -C "$parent" add sub
    git -C "$parent" commit -m "Record nested submodule" >/dev/null 2>&1 || return 1
    git -C "$nested" config user.email "test@test.com"
    git -C "$nested" config user.name "Test"
    git -C "$parent/sub" config "submodule.nested module.ignore" all
    assert_success "Clean nested submodules pass" repo_preflight_check "$parent"
    echo "nested work" > "$nested/untracked.txt"
    result=0
    repo_preflight_check "$parent" || result=$?
    assert_equals "1" "$result" "Nested untracked work blocks automation"
    assert_equals "dirty_submodules" "$PREFLIGHT_SKIP_REASON" "Nested work has the submodule skip reason"
    assert_file_contains "$nested/untracked.txt" "nested work" "Refusal preserves nested untracked work"
    git -C "$nested" add untracked.txt
    git -C "$nested" commit -m "Preserve nested work" >/dev/null 2>&1 || return 1
    git -C "$parent/sub" add "nested module"
    git -C "$parent/sub" commit -m "Record nested work" >/dev/null 2>&1 || return 1
    git -C "$parent" add sub
    git -C "$parent" commit -m "Record clean nested modules" >/dev/null 2>&1 || return 1
    assert_success "Clean nested control passes after recording work" repo_preflight_check "$parent"

    local inspection_result
    inspection_result=$(
        git() {
            [[ "$*" != *"submodule foreach"* ]] || return 42
            command git "$@"
        }
        result=0
        repo_preflight_check "$parent" || result=$?
        printf '%s|%s' "$result" "$PREFLIGHT_SKIP_REASON"
    )
    assert_equals "1|dirty_submodules" "$inspection_result" "Failed submodule inspection cannot be treated as clean"

    AGENT_SWEEP_PUSH_STRATEGY=""
    log_test_pass "Preflight rejects dirty submodules"
}

# Build real immediate and nested modules, including a path with whitespace.
# Each module uses Git's normal .git pointer file rather than a .git directory.
create_nested_submodule_test_repo() {
    local parent module_source
    parent=$(create_local_only_repo parent) || return 1
    module_source=$(create_local_only_repo module-source) || return 1
    git -c protocol.file.allow=always -C "$parent" submodule add "$module_source" sub >/dev/null 2>&1 || return 1
    git -C "$parent/sub" config user.name Test || return 1
    git -C "$parent/sub" config user.email test@test.com || return 1
    git -c protocol.file.allow=always -C "$parent/sub" submodule add "$module_source" "nested module" >/dev/null 2>&1 || return 1
    git -C "$parent/sub" commit -qm "Add nested module" || return 1
    git -C "$parent" add .gitmodules sub || return 1
    git -C "$parent" commit -qm "Record nested modules" || return 1
    git -C "$parent" config submodule.sub.ignore all || return 1
    git -C "$parent/sub" config "submodule.nested module.ignore" all || return 1
    printf '%s\n' "$parent"
}

test_preflight_hidden_submodule_work_blocks_resume() {
    log_test_start "Hidden submodule changes block preflight and sweep continuation"
    source_preflight_functions
    source_ru_function "sweep_resume_checkout_ok"
    local AGENT_SWEEP_PUSH_STRATEGY=none
    local parent module relative mode git_dir index_before head ref module_head result
    parent=$(create_nested_submodule_test_repo) || return 1
    head=$(git -C "$parent" rev-parse HEAD) || return 1
    ref=$(git -C "$parent" symbolic-ref HEAD) || return 1
    assert_success "Clean nested checkout can continue" sweep_resume_checkout_ok "$parent" "$ref" "$head"

    for relative in sub "sub/nested module"; do
        module="$parent/$relative"
        git_dir=$(git -C "$module" rev-parse --absolute-git-dir) || return 1
        module_head=$(git -C "$module" rev-parse HEAD) || return 1
        for mode in assume-unchanged skip-worktree fsmonitor; do
            if [[ "$mode" == fsmonitor ]]; then
                # A stale monitor claims that no path changed. Native Git
                # trusts its valid index bits unless the inspector opts out.
                printf '%s\n' '#!/bin/sh' 'printf "fixture-token\0"' > "$git_dir/preflight-monitor"
                chmod +x "$git_dir/preflight-monitor"
                git -C "$module" config core.fsmonitor "'$git_dir/preflight-monitor'" || return 1
                git -C "$module" config core.fsmonitorHookVersion 2 || return 1
                git -C "$module" update-index --fsmonitor || return 1
                git -C "$module" update-index --fsmonitor-valid file.txt || return 1
            else
                git -C "$module" update-index "--$mode" file.txt || return 1
            fi
            printf 'hidden %s work\n' "$mode" > "$module/file.txt"
            assert_success "$relative $mode hides the dirty bytes from ordinary Git diff" \
                env GIT_OPTIONAL_LOCKS=0 git -C "$module" diff --quiet
            index_before=$(git -C "$module" hash-object "$git_dir/index") || return 1
            result=0
            repo_preflight_check "$parent" || result=$?
            assert_equals 1 "$result" "$relative $mode cannot pass preflight"
            assert_equals dirty_submodules "$PREFLIGHT_SKIP_REASON" "$relative $mode explains the submodule refusal"
            assert_fails "$relative $mode cannot authorize resumed work" sweep_resume_checkout_ok "$parent" "$ref" "$head"
            assert_equals "$index_before" "$(git -C "$module" hash-object "$git_dir/index")" "$relative $mode preserves exact index bytes"
            assert_equals "hidden $mode work" "$(cat "$module/file.txt")" "$relative $mode preserves the hidden content"
            assert_equals "$module_head" "$(git -C "$module" rev-parse HEAD)" "$relative $mode preserves module HEAD"
            assert_equals "$head" "$(git -C "$parent" rev-parse HEAD)" "$relative $mode preserves parent HEAD"

            # Restore only the fixture's bytes/flags; the inspector must not
            # clear a user's flags or repair its index in order to proceed.
            printf 'content\n' > "$module/file.txt"
            if [[ "$mode" == fsmonitor ]]; then
                git -C "$module" config --unset core.fsmonitor || return 1
                git -C "$module" update-index --no-fsmonitor || return 1
            else
                git -C "$module" update-index "--no-$mode" file.txt || return 1
            fi
            assert_success "$relative $mode clean control can continue" sweep_resume_checkout_ok "$parent" "$ref" "$head"
        done
    done
    log_test_pass "Hidden submodule changes block preflight and sweep continuation"
}

test_preflight_submodule_operation_blocks_resume() {
    log_test_start "Active submodule operations block a clean-looking sweep continuation"
    source_preflight_functions
    source_ru_function "sweep_resume_checkout_ok"
    local AGENT_SWEEP_PUSH_STRATEGY=none
    local parent module relative git_dir index_before head ref module_head merge_head result
    parent=$(create_nested_submodule_test_repo) || return 1
    head=$(git -C "$parent" rev-parse HEAD) || return 1
    ref=$(git -C "$parent" symbolic-ref HEAD) || return 1
    for relative in sub "sub/nested module"; do
        module="$parent/$relative"
        git_dir=$(git -C "$module" rev-parse --absolute-git-dir) || return 1
        module_head=$(git -C "$module" rev-parse HEAD) || return 1
        git -C "$module" config user.name Test || return 1
        git -C "$module" config user.email test@test.com || return 1
        git -C "$module" checkout -qb pending-merge || return 1
        git -C "$module" commit --allow-empty -qm "Empty feature commit" || return 1
        git -C "$module" checkout -q main || return 1
        git -C "$module" merge --no-ff --no-commit pending-merge >/dev/null 2>&1 || return 1
        merge_head=$(cat "$git_dir/MERGE_HEAD") || return 1
        index_before=$(git -C "$module" hash-object "$git_dir/index") || return 1
        assert_success "$relative pending merge has no tracked diff" git -C "$module" diff --quiet
        assert_success "$relative pending merge has no staged diff" git -C "$module" diff --cached --quiet
        result=0
        repo_preflight_check "$parent" || result=$?
        assert_equals 1 "$result" "$relative pending merge cannot pass preflight"
        assert_equals dirty_submodules "$PREFLIGHT_SKIP_REASON" "$relative operation explains the submodule refusal"
        assert_fails "$relative pending merge cannot authorize resumed work" sweep_resume_checkout_ok "$parent" "$ref" "$head"
        assert_equals "$merge_head" "$(cat "$git_dir/MERGE_HEAD")" "$relative merge evidence is preserved"
        assert_equals "$index_before" "$(git -C "$module" hash-object "$git_dir/index")" "$relative operation preserves exact index bytes"
        assert_equals "$module_head" "$(git -C "$module" rev-parse HEAD)" "$relative operation preserves module HEAD"
        assert_equals "$head" "$(git -C "$parent" rev-parse HEAD)" "$relative operation preserves parent HEAD"
        git -C "$module" merge --quit || return 1
        assert_success "$relative clean control resumes after explicitly ending the operation" sweep_resume_checkout_ok "$parent" "$ref" "$head"

        # Index locks live beside the resolved gitdir, not under module/.git/.
        printf 'peer owns this index\n' > "$git_dir/index.lock"
        assert_fails "$relative locked index blocks continuation" sweep_resume_checkout_ok "$parent" "$ref" "$head"
        assert_equals 'peer owns this index' "$(cat "$git_dir/index.lock")" "$relative lock contents are preserved"
        mv "$git_dir/index.lock" "$git_dir/preserved-preflight-index.lock" || return 1
        assert_success "$relative continuation recovers after the peer releases its lock" sweep_resume_checkout_ok "$parent" "$ref" "$head"
    done
    log_test_pass "Active submodule operations block a clean-looking sweep continuation"
}

#==============================================================================
# Test: Check 6 - Rebase In Progress
#==============================================================================

test_preflight_rebase_in_progress() {
    log_test_start "Preflight rejects repo with rebase in progress"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Simulate rebase in progress by creating the marker directory
    mkdir -p "$repo/.git/rebase-apply"

    if repo_preflight_check "$repo"; then
        fail "Should reject repo with rebase in progress"
    else
        assert_equals "rebase_in_progress" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    # Also test rebase-merge variant
    rmdir "$repo/.git/rebase-apply"
    mkdir -p "$repo/.git/rebase-merge"

    if repo_preflight_check "$repo"; then
        fail "Should reject repo with interactive rebase in progress"
    else
        assert_equals "rebase_in_progress" "$PREFLIGHT_SKIP_REASON" "Correct skip reason for rebase-merge"
    fi

    log_test_pass "Preflight rejects repo with rebase in progress"
}

#==============================================================================
# Test: Check 7 - Merge In Progress
#==============================================================================

test_preflight_linked_worktree_operation() {
    source_preflight_functions
    local repo linked marker
    repo=$(create_valid_test_repo)
    linked="${repo}-linked"
    git -C "$repo" worktree add -q -b linked "$linked" || return 1
    git -C "$linked" branch --set-upstream-to=origin/main >/dev/null || return 1
    # Both trees are clean to ordinary diff checks. Only the linked checkout
    # has a pending merge and must be excluded.
    git -C "$repo" commit -qm "additional commit" --allow-empty || return 1
    git -C "$linked" merge --no-ff --no-commit main >/dev/null 2>&1 || return 1
    assert_fails "Linked checkout with a pending merge is blocked" repo_preflight_check "$linked"
    assert_equals merge_in_progress "$PREFLIGHT_SKIP_REASON" "Pending operation is identified"
    assert_success "Sibling checkout can still run" repo_preflight_check "$repo"
    git -C "$linked" merge --abort || return 1
    marker=$(git -C "$linked" rev-parse --absolute-git-dir)
    mkdir -p "$marker/sequencer"
    assert_fails "A paused sequencer also blocks a sweep" repo_preflight_check "$linked"
    assert_equals git_operation_in_progress "$PREFLIGHT_SKIP_REASON" "Sequencer is identified"
}

test_preflight_merge_in_progress() {
    log_test_start "Preflight rejects repo with merge in progress"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Simulate merge in progress
    echo "dummy_sha" > "$repo/.git/MERGE_HEAD"

    if repo_preflight_check "$repo"; then
        fail "Should reject repo with merge in progress"
    else
        assert_equals "merge_in_progress" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    log_test_pass "Preflight rejects repo with merge in progress"
}

#==============================================================================
# Test: Check 8 - Cherry-pick In Progress
#==============================================================================

test_preflight_cherry_pick_in_progress() {
    log_test_start "Preflight rejects repo with cherry-pick in progress"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Simulate cherry-pick in progress
    echo "dummy_sha" > "$repo/.git/CHERRY_PICK_HEAD"

    if repo_preflight_check "$repo"; then
        fail "Should reject repo with cherry-pick in progress"
    else
        assert_equals "cherry_pick_in_progress" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    log_test_pass "Preflight rejects repo with cherry-pick in progress"
}

#==============================================================================
# Test: Check 9 - Detached HEAD
#==============================================================================

test_preflight_detached_head() {
    log_test_start "Preflight rejects detached HEAD state"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Create second commit for detachment
    echo "more content" > "$repo/file2.txt"
    git -C "$repo" add file2.txt
    git -C "$repo" commit -m "Second commit" >/dev/null 2>&1

    # Detach HEAD by checking out the previous commit
    git -C "$repo" checkout HEAD~1 >/dev/null 2>&1

    if repo_preflight_check "$repo"; then
        fail "Should reject detached HEAD state"
    else
        assert_equals "detached_HEAD" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    log_test_pass "Preflight rejects detached HEAD state"
}

#==============================================================================
# Test: Check 10 - No Upstream Branch
#==============================================================================

test_preflight_no_upstream_with_push_strategy() {
    log_test_start "Preflight rejects repo without upstream (push strategy=push)"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)  # No remote = no upstream

    # Default push strategy is "push" which requires upstream
    AGENT_SWEEP_PUSH_STRATEGY="push"

    if repo_preflight_check "$repo"; then
        fail "Should reject repo without upstream when push strategy is 'push'"
    else
        assert_equals "no_upstream_branch" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    log_test_pass "Preflight rejects repo without upstream (push strategy=push)"
}

test_preflight_no_upstream_with_none_strategy() {
    log_test_start "Preflight accepts repo without upstream when push strategy=none"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)  # No remote = no upstream

    # With push strategy "none", no upstream is OK
    AGENT_SWEEP_PUSH_STRATEGY="none"

    if repo_preflight_check "$repo"; then
        assert_empty "$PREFLIGHT_SKIP_REASON" "No skip reason when push strategy is none"
    else
        fail "Should accept repo without upstream when push strategy is 'none' (got: $PREFLIGHT_SKIP_REASON)"
    fi

    # Reset
    AGENT_SWEEP_PUSH_STRATEGY=""

    log_test_pass "Preflight accepts repo without upstream when push strategy=none"
}

#==============================================================================
# Test: Check 11 - Diverged From Upstream
#==============================================================================

test_preflight_diverged_from_upstream() {
    log_test_start "Preflight rejects repo diverged from upstream"
    source_preflight_functions

    local temp_dir remote_dir repo_dir
    temp_dir=$(create_temp_dir)
    remote_dir="$temp_dir/remote.git"
    repo_dir="$temp_dir/repo"

    # Create bare remote
    git init --bare "$remote_dir" >/dev/null 2>&1
    git -C "$remote_dir" symbolic-ref HEAD refs/heads/main

    # Create local repo
    mkdir -p "$repo_dir"
    git -C "$repo_dir" init -b main >/dev/null 2>&1
    git -C "$repo_dir" config user.email "test@test.com"
    git -C "$repo_dir" config user.name "Test User"
    echo "initial" > "$repo_dir/file.txt"
    git -C "$repo_dir" add file.txt
    git -C "$repo_dir" commit -m "Initial" >/dev/null 2>&1
    git -C "$repo_dir" remote add origin "$remote_dir"
    git -C "$repo_dir" push -u origin main >/dev/null 2>&1

    # Create divergence: add commit on remote
    local clone_dir="$temp_dir/clone"
    git clone "$remote_dir" "$clone_dir" >/dev/null 2>&1
    git -C "$clone_dir" config user.email "test@test.com"
    git -C "$clone_dir" config user.name "Test"
    echo "remote change" > "$clone_dir/remote.txt"
    git -C "$clone_dir" add remote.txt
    git -C "$clone_dir" commit -m "Remote commit" >/dev/null 2>&1
    git -C "$clone_dir" push origin main >/dev/null 2>&1

    # Add local commit (without fetching remote changes)
    echo "local change" > "$repo_dir/local.txt"
    git -C "$repo_dir" add local.txt
    git -C "$repo_dir" commit -m "Local commit" >/dev/null 2>&1

    # Fetch to update tracking (but don't merge)
    git -C "$repo_dir" fetch origin >/dev/null 2>&1

    # Verify divergence
    local ahead behind
    # shellcheck disable=SC1083  # @{u} is valid git syntax for upstream
    read -r ahead behind < <(git -C "$repo_dir" rev-list --left-right --count "HEAD...@{u}" 2>/dev/null)
    if [[ "$ahead" -eq 0 || "$behind" -eq 0 ]]; then
        skip_test "Failed to create diverged state (ahead=$ahead, behind=$behind)"
        return 0
    fi

    if repo_preflight_check "$repo_dir"; then
        fail "Should reject repo diverged from upstream"
    else
        assert_equals "diverged_from_upstream" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    log_test_pass "Preflight rejects repo diverged from upstream"
}

#==============================================================================
# Test: Check 12 - Unmerged Paths
#==============================================================================

test_preflight_unmerged_paths() {
    log_test_start "Preflight rejects repo with merge conflict (unmerged paths)"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Set push strategy to none
    AGENT_SWEEP_PUSH_STRATEGY="none"

    # Create a branch with conflicting changes
    git -C "$repo" checkout -b feature >/dev/null 2>&1
    echo "feature content" > "$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -m "Feature change" >/dev/null 2>&1

    # Create conflicting change on main
    git -C "$repo" checkout main >/dev/null 2>&1
    echo "main content" > "$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -m "Main change" >/dev/null 2>&1

    # Attempt merge (will fail with conflicts)
    git -C "$repo" merge feature >/dev/null 2>&1 || true

    # Verify we have unmerged paths
    if ! git -C "$repo" ls-files --unmerged 2>/dev/null | grep -q .; then
        AGENT_SWEEP_PUSH_STRATEGY=""
        skip_test "Failed to create merge conflict state"
        return 0
    fi

    # Note: merge_in_progress check (7) comes before unmerged_paths (12),
    # so we expect merge_in_progress to be detected first. Both are valid
    # reasons to reject - the preflight catches the earlier condition.
    if repo_preflight_check "$repo"; then
        fail "Should reject repo with merge conflict"
    else
        # Accept either merge_in_progress or unmerged_paths
        if [[ "$PREFLIGHT_SKIP_REASON" == "merge_in_progress" ]] ||
           [[ "$PREFLIGHT_SKIP_REASON" == "unmerged_paths" ]]; then
            pass "Correctly detected merge conflict state ($PREFLIGHT_SKIP_REASON)"
        else
            fail "Expected merge_in_progress or unmerged_paths, got: $PREFLIGHT_SKIP_REASON"
        fi
    fi

    AGENT_SWEEP_PUSH_STRATEGY=""
    log_test_pass "Preflight rejects repo with merge conflict (unmerged paths)"
}

#==============================================================================
# Test: Check 13 - Diff Check Failed (Whitespace/Conflict Markers)
#==============================================================================

test_preflight_diff_check_failed() {
    log_test_start "Preflight rejects repo with whitespace errors"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Set push strategy to none since we're testing diff check, not upstream
    AGENT_SWEEP_PUSH_STRATEGY="none"

    # Modify existing tracked file with trailing whitespace
    # (git diff --check catches unstaged changes to tracked files)
    printf "line with trailing whitespace    \n" >> "$repo/file.txt"

    # Verify git diff --check fails on unstaged changes
    if git -C "$repo" diff --check >/dev/null 2>&1; then
        AGENT_SWEEP_PUSH_STRATEGY=""
        skip_test "Git diff --check did not detect whitespace (git config?)"
        return 0
    fi

    if repo_preflight_check "$repo"; then
        fail "Should reject repo with whitespace errors"
    else
        assert_equals "diff_check_failed" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    AGENT_SWEEP_PUSH_STRATEGY=""
    log_test_pass "Preflight rejects repo with whitespace errors"
}

test_preflight_diff_check_conflict_markers() {
    log_test_start "Preflight rejects repo with conflict markers"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Set push strategy to none since we're testing diff check, not upstream
    AGENT_SWEEP_PUSH_STRATEGY="none"

    # Add conflict markers to existing tracked file (unstaged change)
    # git diff --check catches conflict markers in working tree
    cat >> "$repo/file.txt" << 'EOF'
<<<<<<< HEAD
local changes
=======
remote changes
>>>>>>> feature
EOF

    # Verify git diff --check fails on unstaged changes
    if git -C "$repo" diff --check >/dev/null 2>&1; then
        AGENT_SWEEP_PUSH_STRATEGY=""
        skip_test "Git diff --check did not detect conflict markers"
        return 0
    fi

    if repo_preflight_check "$repo"; then
        fail "Should reject repo with conflict markers"
    else
        assert_equals "diff_check_failed" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    AGENT_SWEEP_PUSH_STRATEGY=""
    log_test_pass "Preflight rejects repo with conflict markers"
}

#==============================================================================
# Test: Check 14 - Too Many Untracked Files
#==============================================================================

test_preflight_too_many_untracked() {
    log_test_start "Preflight rejects repo with too many untracked files"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Set push strategy to none since we're testing untracked count, not upstream
    AGENT_SWEEP_PUSH_STRATEGY="none"

    # Set a low threshold for testing
    AGENT_SWEEP_MAX_UNTRACKED=5

    # Create more than threshold untracked files
    for i in {1..10}; do
        echo "content $i" > "$repo/untracked_$i.txt"
    done

    if repo_preflight_check "$repo"; then
        fail "Should reject repo with too many untracked files"
    else
        assert_equals "too_many_untracked_files" "$PREFLIGHT_SKIP_REASON" "Correct skip reason"
    fi

    # Reset
    AGENT_SWEEP_MAX_UNTRACKED=""
    AGENT_SWEEP_PUSH_STRATEGY=""

    log_test_pass "Preflight rejects repo with too many untracked files"
}

test_preflight_untracked_within_limit() {
    log_test_start "Preflight accepts repo with untracked files within limit"
    source_preflight_functions

    local repo
    repo=$(create_local_only_repo)

    # Set push strategy to none since we're testing untracked count, not upstream
    AGENT_SWEEP_PUSH_STRATEGY="none"

    # Set threshold higher than we'll create
    AGENT_SWEEP_MAX_UNTRACKED=100

    # Create fewer than threshold untracked files
    for i in {1..5}; do
        echo "content $i" > "$repo/untracked_$i.txt"
    done

    if repo_preflight_check "$repo"; then
        assert_empty "$PREFLIGHT_SKIP_REASON" "No skip reason within limit"
    else
        fail "Should accept repo with untracked files within limit (got: $PREFLIGHT_SKIP_REASON)"
    fi

    # Reset
    AGENT_SWEEP_MAX_UNTRACKED=""
    AGENT_SWEEP_PUSH_STRATEGY=""

    log_test_pass "Preflight accepts repo with untracked files within limit"
}

#==============================================================================
# Test: Skip Reason Messages
#==============================================================================

test_preflight_skip_reason_messages() {
    log_test_start "Skip reason messages are human-readable"
    source_preflight_functions

    local reasons=(
        "not_a_git_repo"
        "git_email_not_configured"
        "git_name_not_configured"
        "shallow_clone"
        "dirty_submodules"
        "rebase_in_progress"
        "merge_in_progress"
        "cherry_pick_in_progress"
        "detached_HEAD"
        "no_upstream_branch"
        "diverged_from_upstream"
        "unmerged_paths"
        "diff_check_failed"
        "too_many_untracked_files"
    )

    for reason in "${reasons[@]}"; do
        local msg
        msg=$(preflight_skip_reason_message "$reason")
        assert_not_empty "$msg" "Message exists for $reason"
        # Should not just echo the reason back
        if [[ "$msg" == "$reason" ]]; then
            fail "Message for $reason should be human-readable, not just the code"
        fi
    done

    log_test_pass "Skip reason messages are human-readable"
}

#==============================================================================
# Test: Parallel Preflight
#==============================================================================

test_parallel_preflight() {
    log_test_start "Parallel preflight filters invalid repos"
    source_preflight_functions

    # run_parallel_preflight is designed for actual repo specs (org/repo),
    # not file paths. The individual preflight checks are comprehensively
    # tested above, and E2E tests cover the full parallel preflight flow.
    # Skip this test as it requires real repo specs and complex setup.
    skip_test "Parallel preflight tested in E2E tests (requires full repo spec setup)"
    return 0

    # Also need run_parallel_preflight and its dependencies
    source_ru_function "run_parallel_preflight"
    source_ru_function "repo_spec_to_path"
    source_ru_function "get_repo_name"
    source_ru_function "json_escape"

    # Ensure logging and QUIET/VERBOSE are defined
    QUIET="${QUIET:-false}"
    VERBOSE="${VERBOSE:-false}"
    log_verbose() { :; }

    local temp_dir valid1 valid2 invalid
    temp_dir=$(create_temp_dir)

    # Create two valid repos
    valid1=$(create_valid_test_repo "valid1")
    valid2=$(create_valid_test_repo "valid2")

    # Create an invalid "repo" (not a git repo)
    invalid="$temp_dir/invalid"
    mkdir -p "$invalid"

    # Set up state dir for run_parallel_preflight
    AGENT_SWEEP_STATE_DIR="$temp_dir/state"
    mkdir -p "$AGENT_SWEEP_STATE_DIR"

    # Create array of repos
    local repos=("$valid1" "$valid2" "$invalid")

    # Run parallel preflight
    run_parallel_preflight repos

    # Should have filtered out the invalid repo
    assert_equals "2" "${#repos[@]}" "Should have 2 valid repos after filtering"
    assert_contains "${repos[*]}" "valid1" "Should include valid1"
    assert_contains "${repos[*]}" "valid2" "Should include valid2"
    assert_not_contains "${repos[*]}" "invalid" "Should not include invalid"

    # Check that results file was created
    local results_file="$AGENT_SWEEP_STATE_DIR/preflight_results.ndjson"
    assert_file_exists "$results_file" "Results file created"

    # Verify results content
    local passed_count failed_count
    passed_count=$(grep -c '"status":"passed"' "$results_file" 2>/dev/null || echo 0)
    failed_count=$(grep -c '"status":"failed"' "$results_file" 2>/dev/null || echo 0)

    assert_equals "2" "$passed_count" "Should have 2 passed results"
    assert_equals "1" "$failed_count" "Should have 1 failed result"

    # Reset
    AGENT_SWEEP_STATE_DIR=""

    log_test_pass "Parallel preflight filters invalid repos"
}

#==============================================================================
# Main
#==============================================================================

main() {
    log_suite_start "Preflight Check Tests"

    # Run all tests
    run_test test_preflight_valid_repo_passes

    # Check 1: Not a git repo
    run_test test_preflight_not_git_repo

    # Checks 2-3: Git identity
    run_test test_preflight_git_email_not_configured
    run_test test_preflight_git_name_not_configured

    # Check 4: Shallow clone
    run_test test_preflight_shallow_clone

    # Check 5: Dirty submodules
    run_test test_preflight_dirty_submodules
    run_test test_preflight_hidden_submodule_work_blocks_resume
    run_test test_preflight_submodule_operation_blocks_resume

    # Checks 6-8: In-progress operations
    run_test test_preflight_rebase_in_progress
    run_test test_preflight_merge_in_progress
    run_test test_preflight_linked_worktree_operation
    run_test test_preflight_cherry_pick_in_progress

    # Check 9: Detached HEAD
    run_test test_preflight_detached_head

    # Check 10: No upstream
    run_test test_preflight_no_upstream_with_push_strategy
    run_test test_preflight_no_upstream_with_none_strategy

    # Check 11: Diverged
    run_test test_preflight_diverged_from_upstream

    # Check 12: Unmerged paths
    run_test test_preflight_unmerged_paths

    # Check 13: Diff check
    run_test test_preflight_diff_check_failed
    run_test test_preflight_diff_check_conflict_markers

    # Check 14: Too many untracked
    run_test test_preflight_too_many_untracked
    run_test test_preflight_untracked_within_limit

    # Skip reason messages
    run_test test_preflight_skip_reason_messages

    # Parallel preflight
    run_test test_parallel_preflight

    print_results
    return "$(get_exit_code)"
}

main "$@"

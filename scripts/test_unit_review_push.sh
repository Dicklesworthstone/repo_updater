#!/usr/bin/env bash
#
# Unit tests: Review apply merge/push workflow (bd-be4n)
#
# Covers:
# - verify_push_safe
# - push_worktree_changes (ff-only merge + push + archiving + state recording)
# Uses real local Git repositories and policies. These tests establish local
# push behavior; they do not establish live GitHub publication or qualification.
#
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test
# shellcheck disable=SC2034  # Globals consumed by sourced ru functions

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/test_framework.sh"

review_push_script_dir="$SCRIPT_DIR"
review_push_project_dir="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../ru
source "$review_push_project_dir/ru"
SCRIPT_DIR="$review_push_script_dir"
PROJECT_DIR="$review_push_project_dir"

source_ru_function "ensure_dir"
source_ru_function "get_review_state_dir"
source_ru_function "acquire_state_lock"
source_ru_function "release_state_lock"
source_ru_function "with_state_lock"
source_ru_function "write_json_atomic"
source_ru_function "get_review_state_file"
source_ru_function "init_review_state"
source_ru_function "update_review_state"

source_ru_function "validate_gh_action_arguments"
source_ru_function "validate_review_plan"
source_ru_function "_is_valid_var_name"
source_ru_function "_set_out_var"
source_ru_function "_is_safe_path_segment"
source_ru_function "_is_safe_group_path"
source_ru_function "parse_repo_url"
source_ru_function "parse_repo_spec"
source_ru_function "resolve_repo_spec"
source_ru_function "load_repo_list"
source_ru_function "dedupe_repos"
source_ru_function "get_all_repos"
source_ru_function "find_repo_spec_for_repo_id"
source_ru_function "is_git_repo"
source_ru_function "repo_is_dirty"
source_ru_function "repo_is_dirty_excluding_ru"
source_ru_function "get_worktrees_dir"
source_ru_function "record_worktree_mapping"
source_ru_function "get_review_policy_dir"
source_ru_function "load_policy_for_repo"
source_ru_function "review_plan_digest"
source_ru_function "validate_review_identity"
source_ru_function "ensure_review_approval"
source_ru_function "get_main_repo_path_from_worktree"
source_ru_function "archive_review_plan"
source_ru_function "verify_push_safe"
source_ru_function "record_review_push"
source_ru_function "push_worktree_changes"

# Required global used by acquire_state_lock/release_state_lock (normally set in ru)
export STATE_LOCK_FD=201

# Mock logging used by the functions under test
log_step() { :; }
log_info() { :; }
log_warn() { :; }
log_error() { :; }
log_success() { :; }
log_verbose() { :; }

_create_bare_remote() {
    local path="$1"
    mkdir -p "$path"
    git init --bare --quiet "$path"
    git -C "$path" symbolic-ref HEAD refs/heads/main
}

_init_main_repo_with_origin() {
    local origin_path="$1"
    local main_repo_path="$2"

    git clone --quiet "$origin_path" "$main_repo_path"
    git -C "$main_repo_path" config user.email "test@test.com"
    git -C "$main_repo_path" config user.name "Test User"
    git -C "$main_repo_path" checkout -b main >/dev/null 2>&1 || true
    echo "initial" > "$main_repo_path/file.txt"
    git -C "$main_repo_path" add file.txt
    git -C "$main_repo_path" commit -m "Initial commit" --quiet
    git -C "$main_repo_path" push -u origin main --quiet
}

_setup_review_push_test() {
    local env_root="$1" run_id="$2"
    export RU_STATE_DIR="$env_root/state/ru"
    export RU_CONFIG_DIR="$env_root/config/ru"
    export PROJECTS_DIR="$env_root/projects"
    export LAYOUT="flat"
    export REVIEW_RUN_ID="$run_id"
    export REVIEW_NON_INTERACTIVE=true
    mkdir -p "$PROJECTS_DIR" "$RU_CONFIG_DIR/repos.d" "$RU_CONFIG_DIR/review-policies.d"
    printf '%s\n' 'owner/repo' > "$RU_CONFIG_DIR/repos.d/public.txt"
    printf '%s\n' 'REVIEW_REQUIRE_APPROVAL=false' 'REVIEW_ALLOW_PUSH=true' > "$RU_CONFIG_DIR/review-policies.d/_default"
}

_write_bound_push_plan() {
    local wt_path="$1" wt_branch="$2" base_sha="$3"
    local commits_json
    commits_json=$(git -C "$wt_path" rev-list --reverse --topo-order "$base_sha..HEAD" |
        jq -Rsc 'split("\n") | map(select(length > 0) | {sha:.})') || return 1
    mkdir -p "$wt_path/.ru"
    jq -n --arg run "$REVIEW_RUN_ID" --arg path "$wt_path" \
        --arg branch "$wt_branch" --arg base_sha "$base_sha" --argjson commits "$commits_json" '
        {
            schema_version:1, run_id:$run, repo:"owner/repo", worktree_path:$path,
            items:[], questions:[],
            metadata:{started_at:"2025-01-04T10:30:00Z",completed_at:"2025-01-04T10:45:00Z",model:"unit-test",driver:"local"},
            git:{branch:$branch,base_ref:"main",base_sha:$base_sha,commits:$commits,
                quality_gates_ok:true,quality_gates_warning:false,tests:{ran:true,ok:true}}
        }
    ' > "$wt_path/.ru/review-plan.json"
}

_prepare_review_checkout_fixture() {
    local env_root="$1" run_id="$2"
    _setup_review_push_test "$env_root" "$run_id" || return 1
    local origin="$env_root/origin.git" main_repo="$PROJECTS_DIR/repo"
    _create_bare_remote "$origin" || return 1
    _init_main_repo_with_origin "$origin" "$main_repo" || return 1
    if [[ "${3:-}" == fixed-push ]]; then
        # A fetch-only rewrite must not move the effective push destination.
        git -C "$main_repo" config remote.origin.url "file://$origin" || return 1
        git -C "$main_repo" config remote.origin.pushurl "$origin" || return 1
    fi
    local base_sha wt_branch="ru/review/${REVIEW_RUN_ID}/owner-repo"
    local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
    base_sha=$(git -C "$main_repo" rev-parse HEAD) || return 1
    git -C "$main_repo" worktree add -b "$wt_branch" "$wt_path" main >/dev/null 2>&1 || return 1
    record_worktree_mapping owner/repo "$wt_path" "$wt_branch" main "$main_repo" "$base_sha" || return 1
    printf 'reviewed change\n' >> "$wt_path/file.txt"
    git -C "$wt_path" add file.txt || return 1
    git -C "$wt_path" commit -m 'Reviewed candidate' --quiet || return 1
    _write_bound_push_plan "$wt_path" "$wt_branch" "$base_sha"
}

test_committed_patch_uses_review_mapping() {
    local env_root
    env_root=$(create_test_env)
    _prepare_review_checkout_fixture "$env_root" patch || return 1
    local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
    local mapping="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/mapping.json"
    local summary patch
    # A binary-only follow-up must be inspectable along with the source change.
    printf 'first\000second\n' > "$wt_path/example.bin" || return 1
    git -C "$wt_path" add example.bin || return 1
    git -C "$wt_path" -c user.name=Review -c user.email=review@example.invalid commit -qm 'Binary candidate' || return 1
    printf 'uncommitted draft\n' >> "$wt_path/file.txt"
    summary=$(show_patch_summary "$wt_path" 100 "$wt_path/.ru/review-plan.json" owner/repo)
    assert_contains "$summary" "file.txt" "Committed stats are visible for a linked worktree"
    patch=$(show_review_candidate_diff owner/repo "$wt_path" patch) || return 1
    assert_contains "$patch" "+reviewed change" "Patch includes the earlier committed candidate"
    assert_contains "$patch" "GIT binary patch" "Full inspection contains the committed binary patch"
    assert_not_contains "$patch" "uncommitted draft" "Uncommitted edits are outside the displayed range"

    jq '.["owner/repo"].base_sha = .["owner/repo"].branch' "$mapping" > "$mapping.changed"
    mv "$mapping.changed" "$mapping"
    assert_exit_code 1 "Patch inspection refuses a changed review mapping" show_review_candidate_diff owner/repo "$wt_path" patch
}

test_review_checkout_selection_drift_is_rejected() {
    local scenario
    for scenario in configured-ref fetch-origin fetch-rewrite; do
        local env_root
        env_root=$(create_test_env)
        _prepare_review_checkout_fixture "$env_root" "selection-$scenario" fixed-push || return 1
        local main_repo="$PROJECTS_DIR/repo" origin="$env_root/origin.git" foreign="$env_root/foreign.git"
        local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
        local mapping="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/mapping.json"
        local base_sha candidate_sha original_mapping
        base_sha=$(git -C "$main_repo" rev-parse HEAD)
        candidate_sha=$(git -C "$wt_path" rev-parse HEAD)
        original_mapping=$(cat "$mapping")
        git clone --bare --quiet "$origin" "$foreign" || return 1
        git -C "$main_repo" branch selected-other "$base_sha" || return 1
        if [[ "$scenario" == configured-ref ]]; then
            printf 'resumed provider work\n' >> "$wt_path/file.txt"
            assert_exit_code 0 "Original selection permits resuming uncommitted provider work" prepare_review_worktrees 'owner/repo|issue|42'
            assert_file_contains "$wt_path/file.txt" 'resumed provider work' "Reuse preserves the provider's uncommitted changes"
            git -C "$wt_path" commit -am 'Complete resumed provider work' --quiet || return 1
            _write_bound_push_plan "$wt_path" "$(git -C "$wt_path" symbolic-ref --short HEAD)" "$base_sha" || return 1
            candidate_sha=$(git -C "$wt_path" rev-parse HEAD)
        fi
        assert_exit_code 0 "$scenario: original mapped candidate is valid" validate_review_identity owner/repo "$wt_path" "$wt_path/.ru/review-plan.json"

        case "$scenario" in
            configured-ref) printf 'owner/repo@selected-other\n' > "$RU_CONFIG_DIR/repos.d/public.txt" ;;
            fetch-origin) git -C "$main_repo" config remote.origin.url "file://$foreign" || return 1 ;;
            fetch-rewrite) git -C "$main_repo" config "url.file://$foreign.insteadOf" "file://$origin" || return 1 ;;
        esac
        assert_equals "$origin" "$(git -C "$main_repo" remote get-url --push origin)" "$scenario: original effective publication target remains unchanged"
        if [[ "$scenario" == fetch-rewrite ]]; then
            assert_equals "file://$origin" "$(git -C "$main_repo" config remote.origin.url)" "Fetch rewrite leaves the stored origin untouched"
            assert_equals "file://$foreign" "$(git -C "$main_repo" remote get-url origin)" "Fetch rewrite changes only the effective fetch source"
        fi
        assert_exit_code 1 "$scenario: identity drift revokes the prepared candidate" validate_review_identity owner/repo "$wt_path" "$wt_path/.ru/review-plan.json"
        assert_exit_code 1 "$scenario: patch inspection refuses the stale selection" show_review_candidate_diff owner/repo "$wt_path" patch
        printf 'preserved before resume\n' > "$main_repo/.git/FETCH_HEAD"
        assert_exit_code 1 "$scenario: preparation refuses to reuse the stale candidate" prepare_review_worktrees 'owner/repo|issue|42'
        assert_equals 'preserved before resume' "$(cat "$main_repo/.git/FETCH_HEAD")" "$scenario: stale reuse is refused before fetching"
        assert_exit_code 1 "$scenario: publication refuses the stale candidate" push_worktree_changes owner/repo "$wt_path"
        assert_equals "$base_sha" "$(git -C "$main_repo" rev-parse HEAD)" "$scenario: refusal preserves the source checkout"
        assert_equals "$base_sha" "$(git -C "$origin" rev-parse refs/heads/main)" "$scenario: refusal preserves the original receiver"
        assert_equals "$base_sha" "$(git -C "$foreign" rev-parse refs/heads/main)" "$scenario: refusal preserves the other receiver"
        assert_equals "$candidate_sha" "$(git -C "$wt_path" rev-parse HEAD)" "$scenario: refusal retains the exact candidate for retry"
        assert_equals "$original_mapping" "$(cat "$mapping")" "$scenario: reuse cannot replace the original preparation snapshot"

        case "$scenario" in
            configured-ref) printf 'owner/repo\n' > "$RU_CONFIG_DIR/repos.d/public.txt" ;;
            fetch-origin) git -C "$main_repo" config remote.origin.url "file://$origin" || return 1 ;;
            fetch-rewrite) git -C "$main_repo" config --unset "url.file://$foreign.insteadOf" || return 1 ;;
        esac
        assert_exit_code 0 "$scenario: restoring the original selection permits reuse" prepare_review_worktrees 'owner/repo|issue|42'
        assert_exit_code 0 "$scenario: restored selection publishes the retained candidate" push_worktree_changes owner/repo "$wt_path"
        assert_equals "$candidate_sha" "$(git -C "$origin" rev-parse refs/heads/main)" "$scenario: permitted retry publishes the same reviewed commit"
        assert_equals "$base_sha" "$(git -C "$foreign" rev-parse refs/heads/main)" "$scenario: permitted retry leaves the other receiver untouched"
    done
}

test_review_publication_restores_exact_checkout() {
    local mode
    for mode in detached branch; do
        local env_root
        env_root=$(create_test_env)
        assert_exit_code 0 "$mode: prepare a real review candidate" _prepare_review_checkout_fixture "$env_root" "restore-$mode"
        local main_repo="$PROJECTS_DIR/repo" origin="$env_root/origin.git"
        local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
        local candidate_sha original_head expected_ref="" actual_ref
        candidate_sha=$(git -C "$wt_path" rev-parse HEAD)
        if [[ "$mode" == detached ]]; then
            git -C "$main_repo" checkout --quiet --detach HEAD || return 1
        else
            git -C "$main_repo" checkout --quiet -b personal-work || return 1
            expected_ref=refs/heads/personal-work
        fi
        printf '%s\n' 'useful work outside the reviewed branch' > "$main_repo/personal.txt"
        git -C "$main_repo" add personal.txt || return 1
        git -C "$main_repo" commit -m 'Preserved personal work' --quiet || return 1
        original_head=$(git -C "$main_repo" rev-parse HEAD)

        assert_exit_code 0 "$mode: reviewed candidate is published" push_worktree_changes owner/repo "$wt_path"
        actual_ref=$(git -C "$main_repo" symbolic-ref --quiet HEAD) || actual_ref=""
        assert_equals "$expected_ref" "$actual_ref" "$mode: original symbolic or detached state is restored"
        assert_equals "$original_head" "$(git -C "$main_repo" rev-parse HEAD)" "$mode: exact original commit is restored"
        assert_file_exists "$main_repo/personal.txt" "$mode: original checkout content is restored"
        assert_equals "$candidate_sha" "$(git -C "$main_repo" rev-parse refs/heads/main)" "$mode: local published branch retains the candidate"
        assert_equals "$candidate_sha" "$(git -C "$origin" rev-parse refs/heads/main)" "$mode: receiver retains the candidate"
        assert_equals "$candidate_sha" "$(jq -r '.repos["owner/repo"].last_push_commit' "$(get_review_state_file)")" "$mode: publication records the candidate, not the restored checkout"
        assert_equals "" "$(git -C "$main_repo" status --porcelain)" "$mode: restored checkout is clean"
    done
}

test_review_rejected_push_restores_detached_checkout_and_retries() {
    local env_root
    env_root=$(create_test_env)
    assert_exit_code 0 "prepare rejected-push fixture" _prepare_review_checkout_fixture "$env_root" restore-rejected
    local main_repo="$PROJECTS_DIR/repo" origin="$env_root/origin.git"
    local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
    local base_sha candidate_sha original_head actual_ref
    base_sha=$(git -C "$origin" rev-parse refs/heads/main)
    candidate_sha=$(git -C "$wt_path" rev-parse HEAD)
    git -C "$main_repo" checkout --quiet --detach HEAD || return 1
    printf 'detached work\n' > "$main_repo/personal.txt"
    git -C "$main_repo" add personal.txt || return 1
    git -C "$main_repo" commit -m 'Detached work before rejected publication' --quiet || return 1
    original_head=$(git -C "$main_repo" rev-parse HEAD)
    printf '#!/bin/sh\nexit 1\n' > "$origin/hooks/pre-receive"
    chmod +x "$origin/hooks/pre-receive"

    assert_exit_code 1 "receiver rejection propagates failure" push_worktree_changes owner/repo "$wt_path"
    actual_ref=$(git -C "$main_repo" symbolic-ref --quiet HEAD) || actual_ref=""
    assert_equals "" "$actual_ref" "failed push restores detached state"
    assert_equals "$original_head" "$(git -C "$main_repo" rev-parse HEAD)" "failed push restores exact detached work"
    assert_file_exists "$main_repo/personal.txt" "failed push restores original file content"
    assert_equals "$candidate_sha" "$(git -C "$main_repo" rev-parse refs/heads/main)" "failed publication preserves the local fast-forward for retry"
    assert_equals "$base_sha" "$(git -C "$origin" rev-parse refs/heads/main)" "rejecting receiver has not advanced"

    mkdir -p "$env_root/no-hooks"
    git -C "$origin" config core.hooksPath "$env_root/no-hooks" || return 1
    assert_exit_code 0 "retry publishes the same candidate" push_worktree_changes owner/repo "$wt_path"
    actual_ref=$(git -C "$main_repo" symbolic-ref --quiet HEAD) || actual_ref=""
    assert_equals "" "$actual_ref" "successful retry preserves detached state"
    assert_equals "$original_head" "$(git -C "$main_repo" rev-parse HEAD)" "successful retry restores exact original HEAD"
    assert_equals "$candidate_sha" "$(git -C "$origin" rev-parse refs/heads/main)" "retry reaches the receiver"
}

test_review_checkout_hook_failure_restores_detached_checkout() {
    local env_root
    env_root=$(create_test_env)
    assert_exit_code 0 "prepare failing-checkout fixture" _prepare_review_checkout_fixture "$env_root" restore-hook
    local main_repo="$PROJECTS_DIR/repo" origin="$env_root/origin.git"
    local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
    local original_head actual_ref
    original_head=$(git -C "$main_repo" rev-parse HEAD)
    git -C "$main_repo" checkout --quiet --detach "$original_head" || return 1
    cat > "$main_repo/.git/hooks/post-checkout" <<'EOF'
#!/usr/bin/env bash
if [[ "$(git symbolic-ref --quiet HEAD)" == refs/heads/main ]]; then
    printf 'ran after switch\n' > .git/review-checkout-hook-ran
    exit 73
fi
EOF
    chmod +x "$main_repo/.git/hooks/post-checkout"

    assert_exit_code 1 "post-checkout hook failure is reported" push_worktree_changes owner/repo "$wt_path"
    assert_file_exists "$main_repo/.git/review-checkout-hook-ran" "hook proves checkout switched before failing"
    actual_ref=$(git -C "$main_repo" symbolic-ref --quiet HEAD) || actual_ref=""
    assert_equals "" "$actual_ref" "failed checkout hook restores detached state"
    assert_equals "$original_head" "$(git -C "$main_repo" rev-parse HEAD)" "failed checkout hook restores the original commit"
    assert_equals "$original_head" "$(git -C "$origin" rev-parse refs/heads/main)" "checkout failure prevents remote publication"
}

test_review_restoration_preserves_new_work_after_checkout() {
    local env_root
    env_root=$(create_test_env)
    assert_exit_code 0 "prepare checkout-ownership fixture" _prepare_review_checkout_fixture "$env_root" preserve-hook-work
    local main_repo="$PROJECTS_DIR/repo" origin="$env_root/origin.git"
    local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
    local original_head
    original_head=$(git -C "$main_repo" rev-parse HEAD)
    git -C "$main_repo" checkout --quiet --detach "$original_head" || return 1
    cat > "$main_repo/.git/hooks/post-checkout" <<'EOF'
#!/usr/bin/env bash
if [[ "$(git symbolic-ref --quiet HEAD)" == refs/heads/main ]]; then
    printf 'new local work\n' > personal.txt
    exit 73
fi
EOF
    chmod +x "$main_repo/.git/hooks/post-checkout"

    assert_exit_code 1 "new work during checkout causes a failure" push_worktree_changes owner/repo "$wt_path"
    assert_equals refs/heads/main "$(git -C "$main_repo" symbolic-ref --quiet HEAD)" "restoration does not transfer newly created work to the original checkout"
    assert_equals 'new local work' "$(cat "$main_repo/personal.txt")" "new local work is preserved unchanged"
    assert_equals "$original_head" "$(git -C "$origin" rev-parse refs/heads/main)" "ownership failure prevents publication"
}

test_review_restoration_refuses_to_overwrite_new_ignored_work() {
    local mode
    for mode in detached branch; do
        local env_root
        env_root=$(create_test_env)
        assert_exit_code 0 "$mode: prepare ignored-work restoration fixture" _prepare_review_checkout_fixture "$env_root" "preserve-ignored-$mode"
        local main_repo="$PROJECTS_DIR/repo" origin="$env_root/origin.git"
        local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
        local original_head candidate_sha retaining_refs
        candidate_sha=$(git -C "$wt_path" rev-parse HEAD)
        if [[ "$mode" == detached ]]; then
            git -C "$main_repo" checkout --quiet --detach HEAD || return 1
        else
            git -C "$main_repo" checkout --quiet -b personal-work || return 1
        fi
        printf 'original personal work\n' > "$main_repo/personal.txt"
        git -C "$main_repo" add personal.txt || return 1
        git -C "$main_repo" commit -m 'Personal work to preserve on restoration refusal' --quiet || return 1
        original_head=$(git -C "$main_repo" rev-parse HEAD)
        printf 'personal.txt\n' >> "$main_repo/.git/info/exclude"
        cat > "$main_repo/.git/hooks/post-merge" <<'EOF'
#!/bin/sh
printf 'new ignored work\n' > personal.txt
EOF
        chmod +x "$main_repo/.git/hooks/post-merge"

        assert_exit_code 1 "$mode: publication reports restoration refusal for new ignored work" push_worktree_changes owner/repo "$wt_path"
        assert_equals refs/heads/main "$(git -C "$main_repo" symbolic-ref --quiet HEAD)" "$mode: unsafe restoration leaves the checkout on the published branch"
        assert_equals 'new ignored work' "$(cat "$main_repo/personal.txt")" "$mode: restoration never overwrites ignored data with the original tracked file"
        assert_equals "$candidate_sha" "$(git -C "$main_repo" rev-parse refs/heads/main)" "$mode: restoration refusal does not roll back the published base"
        assert_equals "$candidate_sha" "$(git -C "$origin" rev-parse refs/heads/main)" "$mode: published receiver remains at the verified candidate"
        retaining_refs=$(git -C "$main_repo" for-each-ref --points-at="$original_head" --format='%(refname)' refs/heads/)
        if [[ "$mode" == detached ]]; then
            assert_contains "$retaining_refs" refs/heads/rescue/review_ "detached work remains reachable after restoration refusal"
        else
            assert_contains "$retaining_refs" refs/heads/personal-work "original branch remains unchanged after restoration refusal"
        fi
        assert_equals 'original personal work' "$(git -C "$main_repo" show "$original_head:personal.txt")" "$mode: retained original commit keeps its content"
    done
}

test_verify_push_safe_rejects_unanswered_questions() {
    local test_name="verify_push_safe: rejects unanswered questions"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)

    export RU_STATE_DIR="$env_root/state/ru"

    local plan_file="$env_root/plan.json"
    cat > "$plan_file" <<'EOF'
{
  "schema_version": 1,
  "run_id": "run-unanswered",
  "repo": "owner/repo",
  "worktree_path": "/tmp/review-push-worktree",
  "items": [],
  "questions": [{"id":"q1","prompt":"x","answered":false}],
  "git": {
    "quality_gates_ok": true,
    "quality_gates_warning": false,
    "tests": {"ran": true, "ok": true}
  },
  "metadata": {"started_at":"2025-01-04T10:30:00Z","completed_at":"2025-01-04T10:45:00Z","model":"unit-test","driver":"local"}
}
EOF

    assert_exit_code 0 "unanswered-question fixture is structurally valid" validate_review_plan "$plan_file"
    assert_fails "should refuse push with unanswered questions" verify_push_safe "owner/repo" "$plan_file"
    log_test_pass "$test_name"
}

test_push_worktree_changes_ff_only_and_records_state() {
    local test_name="push_worktree_changes: ff-only merge + push + archive + state"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)

    _setup_review_push_test "$env_root" "test-push-run"

    local origin="$env_root/origin.git"
    _create_bare_remote "$origin"

    local main_repo="$PROJECTS_DIR/repo"
    _init_main_repo_with_origin "$origin" "$main_repo"
    local base_sha
    base_sha=$(git -C "$main_repo" rev-parse HEAD)

    local wt_branch="ru/review/${REVIEW_RUN_ID}/owner-repo"
    local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
    git -C "$main_repo" worktree add -b "$wt_branch" "$wt_path" main >/dev/null 2>&1
    assert_exit_code 0 "worktree identity mapping should be recorded" record_worktree_mapping "owner/repo" "$wt_path" "$wt_branch" "main" "$main_repo" "$base_sha"

    mkdir -p "$wt_path/.ru"
    echo "change" >> "$wt_path/file.txt"
    git -C "$wt_path" add file.txt
    git -C "$wt_path" commit -m "Worktree change" --quiet
    echo "second change" >> "$wt_path/file.txt"
    git -C "$wt_path" add file.txt
    git -C "$wt_path" commit -m "Second worktree change" --quiet
    local wt_commit
    wt_commit=$(git -C "$wt_path" rev-parse HEAD)

    local plan_file="$wt_path/.ru/review-plan.json"
    assert_exit_code 0 "bound plan should be written" _write_bound_push_plan "$wt_path" "$wt_branch" "$base_sha"
    assert_equals "2" "$(jq '.git.commits | length' "$plan_file")" "both candidate commits are recorded in order"
    assert_equals "false" "$(load_policy_for_repo "owner/repo" | jq -r '.require_approval')" "real policy permits this push-focused test without approval prompts"
    assert_exit_code 0 "physical worktree and commits should match the plan" validate_review_identity "owner/repo" "$wt_path" "$plan_file"

    assert_exit_code 0 "verify_push_safe should allow push" verify_push_safe "owner/repo" "$plan_file" "$wt_path"
    assert_exit_code 0 "push_worktree_changes should succeed" push_worktree_changes "owner/repo" "$wt_path"

    local head_commit
    head_commit=$(git -C "$main_repo" rev-parse HEAD)
    assert_equals "$wt_commit" "$head_commit" "main repo HEAD should match worktree commit after merge"

    git -C "$main_repo" fetch --quiet origin
    local remote_commit
    remote_commit=$(git -C "$main_repo" rev-parse origin/main)
    assert_equals "$wt_commit" "$remote_commit" "origin/main should match after push"

    local archive_path
    archive_path="$RU_STATE_DIR/review/applied-plans/$REVIEW_RUN_ID/owner_repo.json"
    assert_file_exists "$archive_path" "plan should be archived"

    local state_file
    state_file=$(get_review_state_file)
    assert_file_exists "$state_file" "review state file should exist"
    assert_equals "main" "$(jq -r '.repos["owner/repo"].last_push_branch' "$state_file")" "state should record pushed branch"

    log_test_pass "$test_name"
}

test_push_worktree_changes_rejects_wrong_commit_order_then_accepts_correct_plan() {
    local test_name="push_worktree_changes: reject wrong commit order before mutation, then push valid candidate"
    log_test_start "$test_name"
    local env_root
    env_root=$(create_test_env)
    _setup_review_push_test "$env_root" "test-ordered-push-run"

    local origin="$env_root/origin.git"
    local main_repo="$PROJECTS_DIR/repo"
    _create_bare_remote "$origin"
    _init_main_repo_with_origin "$origin" "$main_repo"
    local base_sha
    base_sha=$(git -C "$main_repo" rev-parse HEAD)
    local wt_branch="ru/review/${REVIEW_RUN_ID}/owner-repo"
    local wt_path="$RU_STATE_DIR/worktrees/$REVIEW_RUN_ID/owner_repo"
    git -C "$main_repo" worktree add -b "$wt_branch" "$wt_path" main >/dev/null 2>&1
    assert_exit_code 0 "identity mapping should be recorded" record_worktree_mapping "owner/repo" "$wt_path" "$wt_branch" "main" "$main_repo" "$base_sha"

    echo "first change" >> "$wt_path/file.txt"
    git -C "$wt_path" add file.txt
    git -C "$wt_path" commit -m "First candidate commit" --quiet
    echo "second change" >> "$wt_path/file.txt"
    git -C "$wt_path" add file.txt
    git -C "$wt_path" commit -m "Second candidate commit" --quiet
    local wt_commit
    wt_commit=$(git -C "$wt_path" rev-parse HEAD)
    local plan_file="$wt_path/.ru/review-plan.json"
    assert_exit_code 0 "bound candidate plan should be written" _write_bound_push_plan "$wt_path" "$wt_branch" "$base_sha"

    # Both full SHAs are real and present; changing only their order must refuse
    # this otherwise valid candidate before merge, push, archive or state writes.
    jq '.git.commits |= reverse' "$plan_file" > "$wt_path/.ru/reversed-plan.json"
    mv "$wt_path/.ru/reversed-plan.json" "$plan_file"
    assert_exit_code 0 "wrong-order plan remains structurally valid" validate_review_plan "$plan_file"
    assert_exit_code 1 "wrong commit order must refuse push" push_worktree_changes "owner/repo" "$wt_path"
    assert_equals "$base_sha" "$(git -C "$main_repo" rev-parse HEAD)" "main HEAD is preserved on refusal"
    assert_equals "$base_sha" "$(git -C "$origin" rev-parse refs/heads/main)" "remote branch is preserved on refusal"
    assert_equals "$wt_commit" "$(git -C "$wt_path" rev-parse HEAD)" "candidate HEAD is preserved on refusal"
    assert_equals "" "$(git -C "$main_repo" for-each-ref --format='%(refname)' refs/ru/tmp)" "no transient merge ref is created on refusal"
    assert_false "[[ -f '$RU_STATE_DIR/review/applied-plans/$REVIEW_RUN_ID/owner_repo.json' ]]" "rejected plan is not archived as applied"

    assert_exit_code 0 "correct ordering should be restored from real Git history" _write_bound_push_plan "$wt_path" "$wt_branch" "$base_sha"
    assert_exit_code 0 "same candidate with correct ordering must push" push_worktree_changes "owner/repo" "$wt_path"
    assert_equals "$wt_commit" "$(git -C "$main_repo" rev-parse HEAD)" "correct candidate reaches main after push"
    assert_equals "$wt_commit" "$(git -C "$origin" rev-parse refs/heads/main)" "correct candidate reaches local remote after push"
    log_test_pass "$test_name"
}

run_test test_verify_push_safe_rejects_unanswered_questions
run_test test_push_worktree_changes_ff_only_and_records_state
run_test test_push_worktree_changes_rejects_wrong_commit_order_then_accepts_correct_plan
run_test test_committed_patch_uses_review_mapping
run_test test_review_checkout_selection_drift_is_rejected
run_test test_review_publication_restores_exact_checkout
run_test test_review_rejected_push_restores_detached_checkout_and_retries
run_test test_review_checkout_hook_failure_restores_detached_checkout
run_test test_review_restoration_preserves_new_work_after_checkout
run_test test_review_restoration_refuses_to_overwrite_new_ignored_work

print_results
exit "$(get_exit_code)"

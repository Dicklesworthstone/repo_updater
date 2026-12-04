#!/usr/bin/env bash
#
# test_e2e_fork_clean.sh - E2E tests for ru fork-clean command
#
# Tests main branch pollution cleanup with rescue branch backup.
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

setup_fork_env() {
    local repo_name="$1"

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
    git -C "$LOCAL_DIR" remote set-url origin "https://github.com/test_owner/$repo_name.git"
    git -C "$LOCAL_DIR" config "url.$ORIGIN_DIR.insteadOf" "https://github.com/test_owner/$repo_name.git"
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

test_creates_rescue_branch() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "rescuerepo"

    # Pollute main with local commits
    add_local_commit "$LOCAL_DIR" "pollution commit 1"
    add_local_commit "$LOCAL_DIR" "pollution commit 2"

    init_fork_config "test_owner/rescuerepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-clean --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-clean exits 0"
    assert_contains "$output" "rescue branch created" "Reports rescue branch creation"

    # Verify rescue branch exists
    local rescue_branches
    rescue_branches=$(git -C "$LOCAL_DIR" branch --list 'rescue/*' 2>/dev/null)
    if [[ -n "$rescue_branches" ]]; then
        pass "Rescue branch exists"
    else
        fail "Rescue branch should exist"
    fi

    e2e_cleanup
}

test_default_preserves_local_commits() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "resetrepo"

    add_local_commit "$LOCAL_DIR" "pollution"

    local before_rev
    before_rev=$(git -C "$LOCAL_DIR" rev-parse main)

    init_fork_config "test_owner/resetrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-clean --no-fetch --non-interactive --json 2> "$E2E_LOG_DIR/default.stderr") || exit_code=$?

    assert_equals "0" "$exit_code" "fork-clean exits 0"
    assert_contains "$(cat "$E2E_LOG_DIR/default.stderr")" "preserved 1 local commit(s)" "Reports actual preservation"
    assert_contains "$(cat "$E2E_LOG_DIR/default.stderr")" "0 cleaned" "Does not claim removal when main is unchanged"
    assert_equals fork-clean "$(jq -r '.command' <<< "$output")" "JSON identifies the command"
    assert_equals 0 "$(jq -r '.data.summary.removed_commits' <<< "$output")" "JSON reports no removal"
    assert_equals 1 "$(jq -r '.data.summary.retained_commits' <<< "$output")" "JSON reports preserved history"
    assert_equals "$before_rev" "$(jq -r '.data.results[0].before_sha' <<< "$output")" "JSON binds original revision"
    assert_equals "$before_rev" "$(jq -r '.data.results[0].after_sha' <<< "$output")" "JSON binds actual resulting revision"
    assert_equals preserved "$(jq -r '.data.results[0].status' <<< "$output")" "JSON makes the actual outcome explicit"

    local current_rev
    current_rev=$(git -C "$LOCAL_DIR" rev-parse main)
    assert_equals "$before_rev" "$current_rev" "Default cleanup preserves original main"
    assert_equals 1 "$(git -C "$LOCAL_DIR" rev-list --count upstream/main..main)" "Every local commit remains reachable"

    e2e_cleanup
}

test_no_rescue_flag() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "norescuerepo"

    add_local_commit "$LOCAL_DIR" "pollution"

    init_fork_config "test_owner/norescuerepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-clean --no-rescue --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-clean --no-rescue exits 0"
    assert_contains "$output" "preserved 1 local commit(s)" "Reports preservation with --no-rescue"

    # Verify no rescue branch exists
    local rescue_branches
    rescue_branches=$(git -C "$LOCAL_DIR" branch --list 'rescue/*' 2>/dev/null)
    if [[ -z "$rescue_branches" ]]; then
        pass "No rescue branch created with --no-rescue"
    else
        fail "Rescue branch should not exist with --no-rescue"
    fi

    e2e_cleanup
}

test_clean_repo_skipped() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "cleanrepo"

    # Don't add any local commits — repo is clean
    init_fork_config "test_owner/cleanrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-clean --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-clean exits 0 for clean repo"
    assert_contains "$output" "0 cleaned" "Summary shows 0 cleaned"

    e2e_cleanup
}

test_dry_run_no_changes() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "dryrepo"

    add_local_commit "$LOCAL_DIR" "pollution"

    local before_rev
    before_rev=$(git -C "$LOCAL_DIR" rev-parse HEAD)

    init_fork_config "test_owner/dryrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-clean --dry-run --no-fetch 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "fork-clean --dry-run exits 0"
    assert_contains "$output" "dry-run" "Shows dry-run indicator"

    local after_rev
    after_rev=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    assert_equals "$before_rev" "$after_rev" "HEAD unchanged after dry-run"

    # No rescue branch should exist
    local rescue_branches
    rescue_branches=$(git -C "$LOCAL_DIR" branch --list 'rescue/*' 2>/dev/null)
    if [[ -z "$rescue_branches" ]]; then
        pass "No rescue branch in dry-run mode"
    else
        fail "Rescue branch should not exist in dry-run"
    fi

    e2e_cleanup
}

test_reset_requires_force() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "forcerepo"

    add_local_commit "$LOCAL_DIR" "pollution"

    init_fork_config "test_owner/forcerepo"

    local output exit_code=0 before_head before_bytes
    before_head=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    before_bytes=$(git hash-object "$LOCAL_DIR/local_file.txt")
    output=$("$E2E_RU_SCRIPT" fork-clean --reset --no-fetch --json 2> "$E2E_LOG_DIR/reset-refused.stderr") || exit_code=$?

    assert_equals "4" "$exit_code" "fork-clean --reset without --force exits 4"
    assert_contains "$(cat "$E2E_LOG_DIR/reset-refused.stderr")" "requires --force" "Error mentions --force requirement"
    assert_equals fork-clean "$(jq -r '.command' <<< "$output")" "Refused reset still emits the common command envelope"
    assert_equals 4 "$(jq -r '._meta.exit_code' <<< "$output")" "JSON preserves the actual invalid-argument exit"
    assert_equals reset_requires_force "$(jq -r '.data.error' <<< "$output")" "JSON identifies the exact refusal"
    assert_equals "$before_head" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Refused reset preserves original commits"
    assert_equals "$before_bytes" "$(git hash-object "$LOCAL_DIR/local_file.txt")" "Refused reset preserves original file bytes"

    e2e_cleanup
}

test_reset_with_force() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "resetforcerepo"

    add_local_commit "$LOCAL_DIR" "pollution"

    local upstream_rev
    upstream_rev=$(git -C "$LOCAL_DIR" rev-parse upstream/main)
    local original_rev
    original_rev=$(git -C "$LOCAL_DIR" rev-parse main)

    init_fork_config "test_owner/resetforcerepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-clean --reset --force --no-fetch --json 2> "$E2E_LOG_DIR/reset.stderr") || exit_code=$?

    assert_equals "0" "$exit_code" "fork-clean --reset --force exits 0"
    assert_contains "$(cat "$E2E_LOG_DIR/reset.stderr")" "cleaned" "Reports clean success"

    local current_rev
    current_rev=$(git -C "$LOCAL_DIR" rev-parse main)
    assert_equals "$upstream_rev" "$current_rev" "Main reset to upstream"
    assert_contains "$(cat "$E2E_LOG_DIR/reset.stderr")" "removed 1 local commit(s); preserved 0" "Reports revision-derived removal"
    assert_equals 1 "$(jq -r '.data.summary.removed_commits' <<< "$output")" "Reset JSON reports actual removal"
    assert_equals 0 "$(jq -r '.data.summary.retained_commits' <<< "$output")" "Reset JSON reports no remaining pollution"
    assert_equals "$upstream_rev" "$(jq -r '.data.results[0].after_sha' <<< "$output")" "Reset JSON binds resulting upstream revision"
    local rescue_ref
    rescue_ref=$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue/)
    assert_equals "$original_rev" "$(git -C "$LOCAL_DIR" rev-parse "$rescue_ref")" "Rescue branch retains original history"

    e2e_cleanup
}

test_reset_uses_exact_refs_from_detached_checkout() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env shadowrepo
    add_local_commit "$LOCAL_DIR" 'local commit to rescue'
    local before upstream detached rescue out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
    git -C "$LOCAL_DIR" push -q origin refs/heads/main:refs/heads/main
    git -C "$LOCAL_DIR" checkout -q --detach "$upstream"
    git -C "$LOCAL_DIR" -c user.name=Fixture -c user.email=fixture@example.org commit --allow-empty -qm 'detached work'
    detached=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    git -C "$LOCAL_DIR" tag main "$detached"
    git -C "$LOCAL_DIR" tag upstream/main "$before"
    init_fork_config test_owner/shadowrepo

    out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/shadow.stderr") || rc=$?
    assert_equals 0 "$rc" "Reset can publish the precise branch despite shadowing tags"
    assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Local branch moves to the upstream branch"
    assert_equals "$upstream" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Receiver contains the exact reset target"
    assert_equals "$detached" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Detached work stays checked out"
    assert_equals '' "$(git -C "$LOCAL_DIR" symbolic-ref --quiet HEAD)" "HEAD remains detached"
    assert_equals "$detached" "$(git -C "$LOCAL_DIR" rev-parse refs/tags/main)" "Same-named tag is preserved"
    rescue=$(git -C "$LOCAL_DIR" for-each-ref --format='%(objectname)' refs/heads/rescue/)
    assert_equals "$before" "$rescue" "Rescue points at the actual pre-reset branch tip"
    assert_equals "$before $upstream 1" "$(jq -r '.data.results[0] | "\(.before_sha) \(.after_sha) \(.removed_commits)"' <<< "$out")" "Published evidence matches real revisions"
    e2e_cleanup
}

test_dirty_working_tree_skipped() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"

    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env "dirtyrepo"

    add_local_commit "$LOCAL_DIR" "pollution"
    echo "uncommitted" > "$LOCAL_DIR/dirty.txt"
    printf 'unstaged\n' >> "$LOCAL_DIR/README.md"
    local before_rev before_diff
    before_rev=$(git -C "$LOCAL_DIR" rev-parse main)
    before_diff=$(git -C "$LOCAL_DIR" diff)

    init_fork_config "test_owner/dirtyrepo"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" fork-clean --no-fetch --json 2> "$E2E_LOG_DIR/dirty.stderr") || exit_code=$?

    assert_contains "$(cat "$E2E_LOG_DIR/dirty.stderr")" "uncommitted changes" "Notes dirty working tree"
    assert_contains "$(cat "$E2E_LOG_DIR/dirty.stderr")" "0 cleaned" "Does not clean dirty repo"
    assert_equals 1 "$(jq -r '.data.summary.retained_commits' <<< "$output")" "Dirty skip counts preserved local commit"
    assert_equals "$before_rev" "$(jq -r '.data.results[0].before_sha' <<< "$output")" "Dirty skip binds actual original revision"
    assert_equals "$before_rev" "$(jq -r '.data.results[0].after_sha' <<< "$output")" "Dirty skip binds preserved revision"
    assert_equals "$before_rev" "$(git -C "$LOCAL_DIR" rev-parse main)" "Dirty main is preserved"
    assert_equals "$before_diff" "$(git -C "$LOCAL_DIR" diff)" "Tracked dirty bytes are preserved"
    assert_file_contains "$LOCAL_DIR/dirty.txt" uncommitted "Untracked work is preserved"

    e2e_cleanup
}

test_diverged_default_preserves_history() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env divergedrepo
    add_local_commit "$LOCAL_DIR" local-change
    local upstream_clone="$E2E_TEMP_DIR/tmp_clone_divergedrepo"
    printf 'upstream change\n' > "$upstream_clone/upstream.txt"
    git -C "$upstream_clone" add upstream.txt
    git -C "$upstream_clone" commit -q -m upstream-change
    git -C "$upstream_clone" push -q origin main
    git -C "$LOCAL_DIR" fetch -q upstream
    local before_rev output rc=0
    before_rev=$(git -C "$LOCAL_DIR" rev-parse main)
    init_fork_config test_owner/divergedrepo
    output=$("$E2E_RU_SCRIPT" fork-clean --no-fetch --json 2> "$E2E_LOG_DIR/diverged.stderr") || rc=$?
    assert_equals 1 "$rc" "Diverged default reports refusal"
    assert_equals "$before_rev" "$(git -C "$LOCAL_DIR" rev-parse main)" "Diverged history remains intact"
    assert_contains "$(cat "$E2E_LOG_DIR/diverged.stderr")" 'local commits preserved' "Refusal explains preservation"
    assert_contains "$(cat "$E2E_LOG_DIR/diverged.stderr")" '0 cleaned' "Refusal does not claim cleanup"
    assert_equals 1 "$(jq -r '.data.summary.retained_commits' <<< "$output")" "Refused divergence counts actual preserved commit"
    assert_equals 0 "$(jq -r '.data.summary.removed_commits' <<< "$output")" "Refusal removes no commits"
    assert_equals "$before_rev" "$(jq -r '.data.results[0].after_sha' <<< "$output")" "Refusal reports preserved revision"
    assert_file_contains "$LOCAL_DIR/local_file.txt" local-change "Local commit contents survive"
    e2e_cleanup
}

test_push_failure_is_not_success() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env pushfailrepo
    add_local_commit "$LOCAL_DIR" local-change
    local before_rev output rc=0
    before_rev=$(git -C "$LOCAL_DIR" rev-parse main)
    git -C "$LOCAL_DIR" remote set-url --push origin "$E2E_TEMP_DIR/missing-origin.git"
    init_fork_config test_owner/pushfailrepo
    output=$("$E2E_RU_SCRIPT" fork-clean --push --no-fetch --json 2> "$E2E_LOG_DIR/push.stderr") || rc=$?
    assert_equals 1 "$rc" "Requested failed push makes command fail"
    assert_contains "$(cat "$E2E_LOG_DIR/push.stderr")" 'Failed to push' "Push failure is visible"
    assert_contains "$(cat "$E2E_LOG_DIR/push.stderr")" '1 failed' "Failure counted in summary"
    assert_equals 1 "$(jq -r '.data.summary.retained_commits' <<< "$output")" "Push failure still counts local preserved commit"
    assert_equals 1 "$(jq -r '._meta.exit_code' <<< "$output")" "Structured failed push reports nonzero outcome"
    assert_equals "$before_rev" "$(git -C "$LOCAL_DIR" rev-parse main)" "Failed push retains local work"
    e2e_cleanup
}

test_reset_publication_can_be_retried_without_repeating_cleanup() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env retrypushrepo
    add_local_commit "$LOCAL_DIR" 'work retained by the rescue branch'
    git -C "$LOCAL_DIR" push --quiet origin refs/heads/main:refs/heads/main
    init_fork_config test_owner/retrypushrepo

    local original upstream out rc=0 rescue_refs cleanup_reflog original_head
    original=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
    printf '%s\n' '#!/usr/bin/env bash' \
        'printf "push\n" >> "$RU_FORK_TEST_PUSH_LOG"' \
        '[[ "${RU_FORK_TEST_REJECT:-false}" != true ]]' > "$ORIGIN_DIR/hooks/pre-receive"
    chmod +x "$ORIGIN_DIR/hooks/pre-receive"
    local push_log="$E2E_TEMP_DIR/push.calls"

    out=$(RU_FORK_TEST_PUSH_LOG="$push_log" RU_FORK_TEST_REJECT=true \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/retry-first.stderr") || rc=$?
    assert_equals 1 "$rc" "Receiver failure is reported after local cleanup"
    assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Local cleanup finishes before publication fails"
    assert_equals "$original" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Rejected receiver keeps its previous branch"
    rescue_refs=$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)' refs/heads/rescue/)
    assert_contains "$rescue_refs" "$original" "Rescue branch retains the original local work"
    cleanup_reflog=$(git -C "$LOCAL_DIR" reflog show --format='%H %gs' refs/heads/main)

    rc=0
    out=$(RU_FORK_TEST_PUSH_LOG="$push_log" RU_FORK_TEST_REJECT=true \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/retry-failed.stderr") || rc=$?
    assert_equals 1 "$rc" "A clean local branch cannot hide a repeated publication failure"
    assert_equals failed "$(jq -r '.data.results[0].status' <<< "$out")" "Repeated publication failure remains visible in JSON"
    assert_equals 2 "$(wc -l < "$push_log" | tr -d ' ')" "Retry reaches the receiver again"

    # Publication concerns main, but the user's current branch and work must
    # remain intact. A push-only continuation needs no checkout or reset.
    git -C "$LOCAL_DIR" checkout --quiet -b feature
    add_local_commit "$LOCAL_DIR" 'independent feature work'
    original_head=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    rc=0
    out=$(RU_FORK_TEST_PUSH_LOG="$push_log" \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --dry-run --json 2> "$E2E_LOG_DIR/retry-preview.stderr") || rc=$?
    assert_equals 0 "$rc" "Pending publication can be previewed"
    assert_equals dry-run "$(jq -r '.data.results[0].status' <<< "$out")" "Preview reports the pending publication"
    assert_contains "$(jq -r '.data.results[0].message' <<< "$out")" 'push to origin/main' "Preview identifies the receiver branch"
    assert_equals 2 "$(wc -l < "$push_log" | tr -d ' ')" "Preview never invokes the receiver hook"

    rc=0
    out=$(RU_FORK_TEST_PUSH_LOG="$push_log" \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/retry-success.stderr") || rc=$?
    assert_equals 0 "$rc" "Publication succeeds when the receiver recovers"
    assert_equals "$upstream" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Retry actually updates the receiver to the cleaned branch"
    assert_equals 3 "$(wc -l < "$push_log" | tr -d ' ')" "Exactly one successful publication follows the two rejections"
    assert_success "Push-only completion reports publication without inventing local cleanup" jq -e \
        '.data.results[0].status == "published" and .data.summary.published == 1 and .data.summary.cleaned == 0 and .data.summary.rescued == 0 and .data.summary.failed == 0 and .data.summary.removed_commits == 0' <<< "$out"
    assert_equals "$original_head" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Feature work remains checked out"
    assert_equals refs/heads/feature "$(git -C "$LOCAL_DIR" symbolic-ref HEAD)" "Original branch identity is preserved"
    assert_equals "$cleanup_reflog" "$(git -C "$LOCAL_DIR" reflog show --format='%H %gs' refs/heads/main)" "Retries never repeat the local reset"
    assert_equals "$rescue_refs" "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)' refs/heads/rescue/)" "Retries preserve the original rescue evidence without creating duplicate refs"

    # A successful retry is idempotent: inspect the receiver, then report it
    # already published without running a client or receiver push hook again.
    printf '%s\n' '#!/usr/bin/env bash' 'exit 73' > "$LOCAL_DIR/.git/hooks/pre-push"
    chmod +x "$LOCAL_DIR/.git/hooks/pre-push"
    rc=0
    out=$(RU_FORK_TEST_PUSH_LOG="$push_log" \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/retry-idempotent.stderr") || rc=$?
    assert_equals 0 "$rc" "Verified completed publication needs no redundant push"
    assert_contains "$(jq -r '.data.results[0].message' <<< "$out")" 'already published' "Repeat reports observed receiver completion"
    assert_equals 3 "$(wc -l < "$push_log" | tr -d ' ')" "Repeat invokes no receiver mutation"
    e2e_cleanup
}

test_partial_publication_retries_only_unfinished_receivers() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env multipushrepo
    add_local_commit "$LOCAL_DIR" 'local work before partial publication'
    git -C "$LOCAL_DIR" push --quiet origin refs/heads/main:refs/heads/main
    local mirror="$E2E_TEMP_DIR/remotes/mirror.git" original upstream out rc=0 rescue_refs
    local first_log="$E2E_TEMP_DIR/first.calls" second_log="$E2E_TEMP_DIR/second.calls"
    git clone --quiet --bare "$ORIGIN_DIR" "$mirror"
    git -C "$LOCAL_DIR" remote set-url --add --push origin "$ORIGIN_DIR"
    git -C "$LOCAL_DIR" remote set-url --add --push origin "$mirror"
    git -C "$LOCAL_DIR" remote set-url --add --push origin "$mirror"
    original=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
    git -C "$LOCAL_DIR" tag --annotate --message 'must remain local' unrelated-tag "$upstream"
    git -C "$LOCAL_DIR" config push.followTags true
    printf '%s\n' '#!/usr/bin/env bash' \
        'printf "push\n" >> "$RU_FORK_TEST_FIRST_LOG"' > "$ORIGIN_DIR/hooks/pre-receive"
    printf '%s\n' '#!/usr/bin/env bash' \
        'printf "push\n" >> "$RU_FORK_TEST_SECOND_LOG"' \
        '[[ "${RU_FORK_TEST_REJECT_SECOND:-false}" != true ]]' > "$mirror/hooks/pre-receive"
    chmod +x "$ORIGIN_DIR/hooks/pre-receive" "$mirror/hooks/pre-receive"
    init_fork_config test_owner/multipushrepo

    out=$(RU_FORK_TEST_FIRST_LOG="$first_log" RU_FORK_TEST_SECOND_LOG="$second_log" RU_FORK_TEST_REJECT_SECOND=true \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/multi-first.stderr") || rc=$?
    assert_equals 1 "$rc" "Failure at one receiver prevents overall publication success"
    assert_equals "$upstream" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "First receiver accepts the exact cleaned branch"
    assert_equals "$original" "$(git -C "$mirror" rev-parse refs/heads/main)" "Rejecting receiver preserves its original branch"
    assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Local cleanup remains available for retry"
    assert_equals 1 "$(wc -l < "$first_log" | tr -d ' ')" "First receiver was published once"
    assert_equals 1 "$(wc -l < "$second_log" | tr -d ' ')" "Explicit per-receiver lease reaches the second receiver despite updated origin tracking"
    rescue_refs=$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)' refs/heads/rescue/)

    rc=0
    out=$(RU_FORK_TEST_FIRST_LOG="$first_log" RU_FORK_TEST_SECOND_LOG="$second_log" \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/multi-retry.stderr") || rc=$?
    assert_equals 0 "$rc" "Partial publication converges after the remaining receiver recovers"
    assert_equals "$upstream" "$(git -C "$mirror" rev-parse refs/heads/main)" "Retry publishes the exact branch to the remaining receiver"
    assert_equals 1 "$(wc -l < "$first_log" | tr -d ' ')" "Completed receiver is never republished"
    assert_equals 2 "$(wc -l < "$second_log" | tr -d ' ')" "Remaining receiver is retried exactly once despite its duplicate push URL"
    assert_equals "$rescue_refs" "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname) %(objectname)' refs/heads/rescue/)" "Partial retry creates no duplicate rescue refs"
    assert_success "Multi-receiver recovery reports verified publication without repeating cleanup" jq -e \
        '.data.results[0].status == "published" and .data.summary.published == 1 and .data.summary.cleaned == 0 and .data.summary.rescued == 0 and .data.summary.failed == 0' <<< "$out"
    assert_equals '' "$(git -C "$ORIGIN_DIR" for-each-ref --format='%(refname)' refs/tags)" "Origin receives no unrelated tags from push.followTags"
    assert_equals '' "$(git -C "$mirror" for-each-ref --format='%(refname)' refs/tags)" "Mirror receives no unrelated tags from push.followTags"
    e2e_cleanup
}

test_publication_lease_preserves_concurrent_receiver_work() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env receiveracerepo
    add_local_commit "$LOCAL_DIR" 'local work before cleanup'
    git -C "$LOCAL_DIR" push --quiet origin refs/heads/main:refs/heads/main
    local original upstream concurrent out rc=0
    local peer="$E2E_TEMP_DIR/peer" hook_log="$E2E_TEMP_DIR/pre-push.calls"
    original=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
    git clone --quiet "$ORIGIN_DIR" "$peer"
    printf 'concurrent receiver work\n' > "$peer/concurrent.txt"
    git -C "$peer" add concurrent.txt
    git -C "$peer" commit --quiet -m 'concurrent receiver work'
    concurrent=$(git -C "$peer" rev-parse HEAD)
    # Transfer the new object under another ref. The local pre-push hook moves
    # receiver main after Git advertises its old tip to the cleanup push.
    git -C "$peer" push --quiet origin HEAD:refs/heads/concurrent-work
    git -C "$LOCAL_DIR" fetch --quiet origin refs/heads/concurrent-work:refs/remotes/origin/concurrent-work
    printf '%s\n' '#!/usr/bin/env bash' \
        'printf "hook\n" >> "$RU_FORK_TEST_HOOK_LOG"' \
        'git --git-dir="$RU_FORK_TEST_RECEIVER" update-ref refs/heads/main "$RU_FORK_TEST_CONCURRENT" "$RU_FORK_TEST_OLD"' \
        'git update-ref refs/remotes/origin/main "$RU_FORK_TEST_CONCURRENT" "$RU_FORK_TEST_OLD"' > "$LOCAL_DIR/.git/hooks/pre-push"
    chmod +x "$LOCAL_DIR/.git/hooks/pre-push"
    init_fork_config test_owner/receiveracerepo

    out=$(RU_FORK_TEST_HOOK_LOG="$hook_log" RU_FORK_TEST_RECEIVER="$ORIGIN_DIR" \
        RU_FORK_TEST_CONCURRENT="$concurrent" RU_FORK_TEST_OLD="$original" \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/receiver-race.stderr") || rc=$?
    assert_equals 1 "$rc" "Concurrent receiver change rejects the destructive publication"
    assert_equals 1 "$(wc -l < "$hook_log" | tr -d ' ')" "The real project hook ran after receiver inspection"
    assert_equals "$concurrent" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Receiver keeps the concurrent commit"
    assert_equals "$concurrent" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/origin/main)" "A newly refreshed tracking ref cannot weaken the captured lease"
    assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Verified local cleanup remains intact for inspection"
    assert_contains "$(git -C "$LOCAL_DIR" for-each-ref --format='%(objectname)' refs/heads/rescue/)" "$original" "The original local work remains reachable through its rescue ref"
    assert_success "Concurrent receiver failure never claims publication" jq -e \
        '.data.summary.failed == 1 and .data.summary.published == 0 and .data.results[0].status == "failed" and ._meta.exit_code == 1' <<< "$out"
    e2e_cleanup
}

test_publication_refuses_unretained_receiver_history() {
    local mode
    for mode in unknown tracking mirror no-rescue; do
        e2e_setup
        mkdir -p "$E2E_TEMP_DIR/remotes"
        local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
        setup_fork_env "unretained-${mode}"
        add_local_commit "$LOCAL_DIR" 'known local pollution'
        git -C "$LOCAL_DIR" push --quiet origin refs/heads/main:refs/heads/main
        local receiver="$ORIGIN_DIR" mirror="$E2E_TEMP_DIR/remotes/mirror.git"
        local peer="$E2E_TEMP_DIR/peer" before remote_tip index_before bytes_before reflog_before out rc=0
        local push_log="$E2E_TEMP_DIR/push.calls"
        before=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
        if [[ "$mode" == mirror ]]; then
            git clone --quiet --bare "$ORIGIN_DIR" "$mirror"
            git -C "$LOCAL_DIR" remote set-url --add --push origin "$ORIGIN_DIR"
            git -C "$LOCAL_DIR" remote set-url --add --push origin "$mirror"
            receiver="$mirror"
        fi
        git clone --quiet "$receiver" "$peer"
        printf 'remote work not in local main\n' > "$peer/remote-work.txt"
        git -C "$peer" add remote-work.txt
        git -C "$peer" commit --quiet -m 'remote work not retained locally'
        git -C "$peer" push --quiet origin refs/heads/main:refs/heads/main
        remote_tip=$(git -C "$receiver" rev-parse refs/heads/main)
        if [[ "$mode" == tracking ]]; then
            git -C "$LOCAL_DIR" fetch --quiet origin
            assert_equals "$remote_tip" "$(git -C "$LOCAL_DIR" rev-parse refs/remotes/origin/main)" "Fixture has the remote object through a tracking ref only"
            assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --contains="$remote_tip" --format='%(refname)' refs/heads refs/tags)" "No local branch or tag retains remote work"
        else
            assert_fails "Fixture receiver history is unknown locally: $mode" git -C "$LOCAL_DIR" cat-file -e "$remote_tip^{commit}"
        fi
        printf '%s\n' '#!/usr/bin/env bash' 'printf "push\n" >> "$RU_FORK_TEST_PUSH_LOG"' > "$ORIGIN_DIR/hooks/pre-receive"
        chmod +x "$ORIGIN_DIR/hooks/pre-receive"
        if [[ "$mode" == mirror ]]; then
            cp "$ORIGIN_DIR/hooks/pre-receive" "$mirror/hooks/pre-receive"
        fi
        index_before=$(git -C "$LOCAL_DIR" write-tree)
        bytes_before=$(git hash-object "$LOCAL_DIR/local_file.txt")
        reflog_before=$(git -C "$LOCAL_DIR" reflog show --format='%H %gs' refs/heads/main)
        init_fork_config "test_owner/unretained-${mode}"
        local -a extra_args=()
        [[ "$mode" != no-rescue ]] || extra_args+=(--no-rescue)

        out=$(RU_FORK_TEST_PUSH_LOG="$push_log" "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json \
            ${extra_args[@]+"${extra_args[@]}"} 2> "$E2E_LOG_DIR/unretained-$mode.stderr") || rc=$?
        assert_equals 1 "$rc" "Destructive publication refuses unretained receiver history: $mode"
        assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Refusal precedes local cleanup: $mode"
        assert_equals "$index_before" "$(git -C "$LOCAL_DIR" write-tree)" "Refusal preserves the original index: $mode"
        assert_equals "$bytes_before" "$(git hash-object "$LOCAL_DIR/local_file.txt")" "Refusal preserves committed file bytes: $mode"
        assert_equals "$reflog_before" "$(git -C "$LOCAL_DIR" reflog show --format='%H %gs' refs/heads/main)" "Refusal leaves the local branch reflog unchanged: $mode"
        assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue/)" "Refusal precedes rescue creation: $mode"
        assert_equals "$remote_tip" "$(git -C "$receiver" rev-parse refs/heads/main)" "Unretained remote work survives: $mode"
        assert_file_not_exists "$push_log" "All receivers are checked before the first push: $mode"
        if [[ "$mode" == mirror ]]; then
            assert_equals "$before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Unsafe second receiver prevents publication to the first receiver"
        fi
        assert_success "JSON reports no cleanup or publication after retention refusal: $mode" jq -e \
            '.data.summary.failed == 1 and .data.summary.cleaned == 0 and .data.summary.rescued == 0 and .data.summary.published == 0 and .data.results[0].status == "failed" and ._meta.exit_code == 1' <<< "$out"
        e2e_cleanup
    done
}

test_publication_accepts_receiver_history_retained_by_local_refs() {
    local mode
    for mode in branch tag; do
        e2e_setup
        mkdir -p "$E2E_TEMP_DIR/remotes"
        local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
        setup_fork_env "retained-${mode}"
        add_local_commit "$LOCAL_DIR" 'local work to clean'
        git -C "$LOCAL_DIR" push --quiet origin refs/heads/main:refs/heads/main
        local peer="$E2E_TEMP_DIR/peer" remote_tip upstream retained_ref out rc=0
        git clone --quiet "$ORIGIN_DIR" "$peer"
        printf 'remote work with a durable local reference\n' > "$peer/retained.txt"
        git -C "$peer" add retained.txt
        git -C "$peer" commit --quiet -m 'retained remote work'
        git -C "$peer" push --quiet origin refs/heads/main:refs/heads/main
        git -C "$LOCAL_DIR" fetch --quiet origin
        remote_tip=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)
        upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
        if [[ "$mode" == branch ]]; then
            retained_ref=refs/heads/retained-remote-work
            git -C "$LOCAL_DIR" branch retained-remote-work "$remote_tip"
        else
            retained_ref=refs/tags/retained-remote-work
            git -C "$LOCAL_DIR" tag --annotate --message 'keep remote work' retained-remote-work "$remote_tip"
        fi
        init_fork_config "test_owner/retained-${mode}"

        out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/retained-$mode.stderr") || rc=$?
        assert_equals 0 "$rc" "Publication can proceed when a local $mode preserves receiver history"
        assert_equals "$upstream" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Local cleanup reaches upstream with retained $mode"
        assert_equals "$upstream" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Publication reaches upstream with retained $mode"
        assert_equals "$remote_tip" "$(git -C "$LOCAL_DIR" rev-parse "$retained_ref^{commit}")" "Remote work remains reachable through the original local $mode"
        assert_success "Retained-history publication reports verified completion: $mode" jq -e \
            '.data.summary.cleaned == 1 and .data.summary.published == 1 and .data.summary.failed == 0 and ._meta.exit_code == 0' <<< "$out"
        e2e_cleanup
    done
}

test_publication_destination_change_prevents_local_cleanup() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env destinationchange
    add_local_commit "$LOCAL_DIR" 'local work must survive destination change'
    git -C "$LOCAL_DIR" push --quiet origin refs/heads/main:refs/heads/main
    local mirror="$E2E_TEMP_DIR/remotes/mirror.git" upload_pack="$E2E_TEMP_DIR/upload-pack" before out rc=0
    git clone --quiet --bare "$ORIGIN_DIR" "$mirror"
    before=$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)
    printf '%s\n' '#!/usr/bin/env bash' \
        'git -C "$RU_FORK_TEST_REPO" remote set-url --push origin "$RU_FORK_TEST_NEW_DEST" || exit 1' \
        'exec git-upload-pack "$@"' > "$upload_pack"
    chmod +x "$upload_pack"
    git -C "$LOCAL_DIR" config remote.origin.uploadpack "$upload_pack"
    init_fork_config test_owner/destinationchange

    out=$(RU_FORK_TEST_REPO="$LOCAL_DIR" RU_FORK_TEST_NEW_DEST="$mirror" \
        "$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/destination-change.stderr") || rc=$?
    assert_equals 1 "$rc" "Changing push destinations during inspection refuses cleanup"
    assert_equals "$mirror" "$(git -C "$LOCAL_DIR" remote get-url --push origin)" "Native upload-pack fixture actually changed the destination"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse refs/heads/main)" "Destination change preserves local history"
    assert_equals "$before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Original receiver stays unchanged"
    assert_equals "$before" "$(git -C "$mirror" rev-parse refs/heads/main)" "Replacement receiver stays unchanged"
    assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue/)" "Destination refusal precedes rescue creation"
    assert_success "JSON identifies the changed publication destination" jq -e \
        '.data.summary.failed == 1 and .data.summary.cleaned == 0 and .data.summary.published == 0 and (.data.results[0].message | contains("destinations changed"))' <<< "$out"
    e2e_cleanup
}

test_clean_publication_refuses_dirty_checkout_and_stale_local_branch() {
    local mode
    for mode in dirty behind; do
        e2e_setup
        mkdir -p "$E2E_TEMP_DIR/remotes"
        local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
        setup_fork_env "refuse${mode}repo"
        local seed="$E2E_TEMP_DIR/tmp_clone_refuse${mode}repo" upstream old_head out rc=0 index_before
        old_head=$(git -C "$LOCAL_DIR" rev-parse HEAD)
        printf 'upstream change\n' >> "$seed/README.md"
        git -C "$seed" commit --quiet -am 'upstream change'
        git -C "$seed" push --quiet origin main
        git -C "$LOCAL_DIR" fetch --quiet upstream
        upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
        if [[ "$mode" == dirty ]]; then
            git -C "$LOCAL_DIR" merge --quiet --ff-only refs/remotes/upstream/main
            printf 'uncommitted work\n' >> "$LOCAL_DIR/README.md"
            printf 'staged work\n' > "$LOCAL_DIR/staged.txt"
            git -C "$LOCAL_DIR" add staged.txt
        else
            git -C "$seed" push --quiet "$ORIGIN_DIR" main
            # Keep the origin tracking ref current: an ordinary force lease
            # would allow a stale local branch to rewind this receiver.
            git -C "$LOCAL_DIR" fetch --quiet origin
        fi
        index_before=$(git -C "$LOCAL_DIR" write-tree)
        init_fork_config "test_owner/refuse${mode}repo"
        out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --push --no-fetch --json 2> "$E2E_LOG_DIR/refuse-$mode.stderr") || rc=$?
        assert_equals 1 "$rc" "Unmet publication is reported as a failure: $mode"
        assert_equals failed "$(jq -r '.data.results[0].status' <<< "$out")" "JSON never reports a successful clean publication: $mode"
        assert_equals "$index_before" "$(git -C "$LOCAL_DIR" write-tree)" "Refusal preserves the index: $mode"
        assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue/)" "Refusal creates no unnecessary rescue branch: $mode"
        if [[ "$mode" == dirty ]]; then
            assert_equals "$old_head" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Dirty checkout is never published"
            assert_file_contains "$LOCAL_DIR/README.md" 'uncommitted work' "Dirty worktree bytes survive"
            assert_file_contains "$LOCAL_DIR/staged.txt" 'staged work' "Staged file survives"
        else
            assert_equals "$old_head" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Behind checkout is not reset during push-only recovery"
            assert_equals "$upstream" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "A stale local branch cannot rewind an up-to-date receiver"
            assert_contains "$(jq -r '.data.results[0].message' <<< "$out")" 'behind upstream' "Refusal explains the required synchronization"
        fi
        e2e_cleanup
    done
}

#==============================================================================
# Run Tests
#==============================================================================

test_empty_and_uninitialized_json_results() {
    local mode output rc
    for mode in empty uninitialized; do
        e2e_setup
        if [[ "$mode" == uninitialized ]]; then
            export RU_CONFIG_DIR="$E2E_TEMP_DIR/not-created-config"
        else
            mkdir -p "$XDG_CONFIG_HOME/ru/repos.d"
            printf '# Empty fixture\n' > "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
        fi
        rc=0
        output=$("$E2E_RU_SCRIPT" fork-clean --no-fetch --non-interactive --json 2> "$E2E_LOG_DIR/empty-$mode.stderr") || rc=$?
        assert_equals 0 "$rc" "Zero configured repositories is a successful no-op: $mode"
        assert_success "Zero-item result is one actual envelope with truthful counts: $mode" jq -e -s 'length == 1 and (.[0] | .command == "fork-clean" and ._meta.exit_code == 0 and .data.results == [] and .data.summary.configured == 0 and .data.summary.removed_commits == 0 and .data.summary.retained_commits == 0)' <<< "$output"
        unset RU_CONFIG_DIR
        e2e_cleanup
    done
}

test_missing_repository_reports_unknown_counts() {
    e2e_setup
    mkdir -p "$XDG_CONFIG_HOME/ru/repos.d" "$RU_PROJECTS_DIR"
    printf 'test_owner/not-cloned\n' > "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    local output rc=0
    output=$("$E2E_RU_SCRIPT" fork-clean --no-fetch --json 2> "$E2E_LOG_DIR/missing.stderr") || rc=$?
    assert_equals 0 "$rc" "An uncloned configured repository is skipped"
    assert_success "Missing repository remains visible with unavailable counts" jq -e '.data.summary.skipped == 1 and .data.summary.counts_complete == false and .data.results[0].status == "skipped" and .data.results[0].counts_available == false and .data.results[0].removed_commits == null and .data.results[0].retained_commits == null' <<< "$output"
    assert_dir_not_exists "$RU_PROJECTS_DIR/not-cloned" "Reporting an unavailable repository creates no clone"
    e2e_cleanup
}

test_nested_config_cannot_reset_enclosing_checkout() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env parentrepo
    add_local_commit "$LOCAL_DIR" 'parent work must not be cleaned'
    mkdir "$LOCAL_DIR/child"
    local before fetch_file bytes out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    fetch_file=$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")
    bytes=$(git hash-object "$LOCAL_DIR/local_file.txt")
    init_fork_config 'test_owner/child in parentrepo'

    out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --json 2> "$E2E_LOG_DIR/nested.stderr") || rc=$?
    assert_equals 1 "$rc" "Reset cannot target an enclosing repository through a configured child"
    assert_success "Unsafe checkout has explicit failure and unavailable counts" jq -e \
        '.data.summary.failed == 1 and .data.summary.cleaned == 0 and .data.results[0].status == "failed" and .data.results[0].counts_available == false and (.data.results[0].message | contains("root of a Git checkout"))' <<< "$out"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Parent branch and HEAD are unchanged"
    assert_equals "$bytes" "$(git hash-object "$LOCAL_DIR/local_file.txt")" "Parent committed file bytes survive"
    assert_equals "$fetch_file" "$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")" "Preflight refuses before fetching into the parent"
    assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue/)" "Refusal creates no rescue refs in the unrelated parent"
    e2e_cleanup
}

test_active_git_operation_cannot_be_reset() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env activerepo
    add_local_commit "$LOCAL_DIR" 'work owned by active bisect'
    git -C "$LOCAL_DIR" bisect start >/dev/null
    local before fetch_file bisect_file out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    fetch_file=$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")
    bisect_file=$(git hash-object "$LOCAL_DIR/.git/BISECT_START")
    init_fork_config test_owner/activerepo

    out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --json 2> "$E2E_LOG_DIR/active.stderr") || rc=$?
    assert_equals 1 "$rc" "Explicit reset still refuses an active Git operation"
    assert_success "Refusal names the active operation" jq -e \
        '.data.summary.failed == 1 and (.data.results[0].message | contains("Git operation in progress (BISECT_START)"))' <<< "$out"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Bisect checkout remains at the inspected commit"
    assert_equals "$bisect_file" "$(git hash-object "$LOCAL_DIR/.git/BISECT_START")" "Bisect state is not reset or removed"
    assert_equals "$fetch_file" "$(git hash-object "$LOCAL_DIR/.git/FETCH_HEAD")" "Refusal precedes all remote work"
    assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue/)" "No cleanup refs are created while another operation owns Git"
    e2e_cleanup
}

test_linked_checkout_keeps_its_original_identity() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env worktreerepo
    add_local_commit "$LOCAL_DIR" 'work kept by an independent branch'
    local original upstream primary="$LOCAL_DIR" linked="$RU_PROJECTS_DIR/linkedrepo" out rc=0
    original=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    upstream=$(git -C "$UPSTREAM_DIR" rev-parse refs/heads/main)
    git -C "$LOCAL_DIR" checkout --quiet -b feature
    git -C "$LOCAL_DIR" worktree add --quiet --detach "$linked" "$original"
    init_fork_config 'test_owner/worktreerepo as linkedrepo'

    out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --no-fetch --json 2> "$E2E_LOG_DIR/linked.stderr") || rc=$?
    assert_equals 0 "$rc" "Exact-root preflight supports linked worktrees"
    assert_equals "$upstream" "$(git -C "$linked" rev-parse refs/heads/main)" "Unoccupied default branch is cleaned"
    assert_equals "$original" "$(git -C "$linked" rev-parse HEAD)" "Linked detached checkout is preserved"
    assert_equals '' "$(git -C "$linked" symbolic-ref --quiet HEAD)" "Linked checkout stays detached"
    assert_equals "$original" "$(git -C "$primary" rev-parse HEAD)" "Other worktree commit is preserved"
    assert_equals refs/heads/feature "$(git -C "$primary" symbolic-ref --quiet HEAD)" "Other worktree branch is preserved"
    assert_success "Linked checkout reports the verified cleanup" jq -e \
        '.data.summary.cleaned == 1 and .data.summary.failed == 0 and .data.summary.removed_commits == 1' <<< "$out"
    e2e_cleanup
}

test_reset_preserves_ignored_work() {
    e2e_setup
    mkdir -p "$E2E_TEMP_DIR/remotes"
    local UPSTREAM_DIR ORIGIN_DIR LOCAL_DIR
    setup_fork_env ignoredreset
    printf 'upstream tracked contents\n' > "$LOCAL_DIR/valuable.env"
    git -C "$LOCAL_DIR" add valuable.env
    git -C "$LOCAL_DIR" commit --quiet -m 'Upstream data'
    git -C "$LOCAL_DIR" push --quiet upstream main
    printf '*.env\n' >> "$LOCAL_DIR/.git/info/exclude"
    git -C "$LOCAL_DIR" update-index --force-remove -- valuable.env
    git -C "$LOCAL_DIR" commit --quiet -m 'Stop tracking local data'
    printf 'useful ignored work\n' > "$LOCAL_DIR/valuable.env"
    init_fork_config test_owner/ignoredreset
    local before index_before origin_before out rc=0
    before=$(git -C "$LOCAL_DIR" rev-parse HEAD)
    index_before=$(git hash-object "$LOCAL_DIR/.git/index")
    origin_before=$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)

    out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --push --json 2> "$E2E_LOG_DIR/ignored.stderr") || rc=$?
    assert_equals 1 "$rc" "Reset refuses to overwrite ignored work even with --force"
    assert_equals "$before" "$(git -C "$LOCAL_DIR" rev-parse HEAD)" "Refused reset preserves HEAD"
    assert_equals "$index_before" "$(git hash-object "$LOCAL_DIR/.git/index")" "Refused reset preserves the index"
    assert_equals 'useful ignored work' "$(cat "$LOCAL_DIR/valuable.env")" "Ignored bytes survive refusal"
    assert_equals "$origin_before" "$(git -C "$ORIGIN_DIR" rev-parse refs/heads/main)" "Refused reset never publishes"
    assert_equals '' "$(git -C "$LOCAL_DIR" for-each-ref --format='%(refname)' refs/heads/rescue)" "Refusal occurs before creating a rescue branch"
    assert_success "Obstruction is recorded without claiming cleanup" jq -e \
        '._meta.exit_code == 1 and .data.summary.failed == 1 and .data.summary.cleaned == 0 and (.data.results[0].message | contains("ignored"))' <<< "$out"

    # Moving the data explicitly out of the way makes the original request
    # executable; the guard must not turn a safe reset into a permanent block.
    mv "$LOCAL_DIR/valuable.env" "$E2E_TEMP_DIR/preserved.env"
    rc=0
    out=$("$E2E_RU_SCRIPT" fork-clean --reset --force --push --json 2> "$E2E_LOG_DIR/retry.stderr") || rc=$?
    assert_equals 0 "$rc" "Cleanup succeeds after the user preserves the obstructing data"
    assert_equals 'useful ignored work' "$(cat "$E2E_TEMP_DIR/preserved.env")" "Preserved copy remains intact"
    assert_equals 'upstream tracked contents' "$(cat "$LOCAL_DIR/valuable.env")" "Reset installs the requested upstream contents"
    assert_success "Recovery reports one verified cleanup and publication" jq -e \
        '.data.summary.cleaned == 1 and .data.summary.failed == 0 and .data.summary.published == 1' <<< "$out"
    e2e_cleanup
}

log_suite_start "E2E Tests: ru fork-clean"

run_test test_creates_rescue_branch
run_test test_default_preserves_local_commits
run_test test_no_rescue_flag
run_test test_clean_repo_skipped
run_test test_dry_run_no_changes
run_test test_reset_requires_force
run_test test_reset_with_force
run_test test_reset_uses_exact_refs_from_detached_checkout
run_test test_dirty_working_tree_skipped
run_test test_diverged_default_preserves_history
run_test test_push_failure_is_not_success
run_test test_reset_publication_can_be_retried_without_repeating_cleanup
run_test test_partial_publication_retries_only_unfinished_receivers
run_test test_publication_lease_preserves_concurrent_receiver_work
run_test test_publication_refuses_unretained_receiver_history
run_test test_publication_accepts_receiver_history_retained_by_local_refs
run_test test_publication_destination_change_prevents_local_cleanup
run_test test_clean_publication_refuses_dirty_checkout_and_stale_local_branch
run_test test_empty_and_uninitialized_json_results
run_test test_missing_repository_reports_unknown_counts
run_test test_nested_config_cannot_reset_enclosing_checkout
run_test test_active_git_operation_cannot_be_reset
run_test test_linked_checkout_keeps_its_original_identity
run_test test_reset_preserves_ignored_work

print_results
exit "$(get_exit_code)"

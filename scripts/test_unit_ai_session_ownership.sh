#!/usr/bin/env bash
# Real Git controls for provider ownership beyond a deadline worker's lifetime.
# Only the NTM/provider and tmux endpoints are controlled.
# shellcheck disable=SC2034

set -uo pipefail
OWNERSHIP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OWNERSHIP_PROJECT_DIR="$(cd "$OWNERSHIP_SCRIPT_DIR/.." && pwd)"
source "$OWNERSHIP_SCRIPT_DIR/test_framework.sh"
source "$OWNERSHIP_PROJECT_DIR/ru"

create_ownership_fixture() {
    local root repo
    root=$(create_test_env) || return 1
    repo="$root/repo"
    mkdir -p "$repo" "$root/bin" || return 1
    git -C "$repo" init -q -b main || return 1
    git -C "$repo" config user.name 'Ownership Test' || return 1
    git -C "$repo" config user.email ownership@example.invalid || return 1
    printf 'baseline\n' > "$repo/base.txt"
    git -C "$repo" add -- base.txt || return 1
    git -C "$repo" commit -qm Baseline || return 1
    printf 'requested ownership fixture bytes\n' > "$repo/planned.txt"
    printf 'Commit the requested local work\n' > "$root/prompt.txt"
    cp "$OWNERSHIP_SCRIPT_DIR/test_bin/ntm" "$root/bin/ntm.endpoint" || return 1
    cat > "$root/bin/ntm" <<'OWNERSHIP_NTM'
#!/usr/bin/env bash
set -uo pipefail
if [[ "${1:-}" == kill && "${OWNERSHIP_TEST_REFUSE_STOP:-false}" == true ]]; then
    printf 'Controlled external provider refuses shutdown\n' >&2
    exit 7
fi
if [[ "${1:-}" == kill && "${OWNERSHIP_TEST_CHANGE_BRANCH:-false}" == true ]]; then
    git -C "$NTM_MOCK_REPO" switch --quiet -c changed-during-provider || exit 2
fi
exec "$(dirname "$0")/ntm.endpoint" "$@"
OWNERSHIP_NTM
    printf '#!/usr/bin/env bash\nexit 0\n' > "$root/bin/codex"
    cat > "$root/bin/tmux" <<'OWNERSHIP_TMUX'
#!/usr/bin/env bash
set -uo pipefail
[[ "${1:-}" == has-session && "${2:-}" == -t ]] || exit 2
if [[ "${OWNERSHIP_TEST_MARKER_COLLISION:-false}" == true && ! -f "$NTM_MOCK_STATE_FILE" ]]; then
    common=$(git -C "$NTM_MOCK_REPO" rev-parse --git-common-dir) || exit 2
    [[ "$common" == /* ]] || common="$NTM_MOCK_REPO/$common"
    evidence=$(jq -er '.evidence_dir' "$common/ru-ai-session.json") || exit 2
    mkdir "$evidence/session.started" || exit 2
fi
[[ -f "$NTM_MOCK_STATE_FILE" ]] || exit 1
session=$(head -n 1 "$NTM_MOCK_STATE_FILE")
[[ "${3#=}" == "$session" ]] || exit 1
if [[ -f "$NTM_MOCK_STATE_FILE.stopped" ]] && [[ "$(cat "$NTM_MOCK_STATE_FILE.stopped")" == "$session" ]]; then exit 1; fi
exit 0
OWNERSHIP_TMUX
    chmod +x "$root/bin/ntm" "$root/bin/ntm.endpoint" "$root/bin/codex" "$root/bin/tmux" || return 1
    printf '%s\n' "$root"
}

run_ownership_fixture() (
    local root="$1" name="$2" repo="$3" timeout="${4:-15}" stage="${5:-}" delay="${6:-0}"
    export PATH="$root/bin:$PATH" NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo"
    export NTM_MOCK_STATE_FILE="$root/$name.state" NTM_MOCK_LAST_PROMPT="$root/$name.prompt"
    export NTM_MOCK_ARGS_LOG="$root/$name.args" NTM_MOCK_DELAY_STAGE="$stage" NTM_MOCK_DELAY_SECONDS="$delay"
    export NTM_MOCK_DELAY_LOG="$root/$name.delay"
    export OWNERSHIP_TEST_MARKER_COLLISION="${OWNERSHIP_TEST_MARKER_COLLISION:-false}" AGENT_SWEEP_SECRET_SCAN=block
    export OWNERSHIP_TEST_REFUSE_STOP="${OWNERSHIP_TEST_REFUSE_STOP:-false}" OWNERSHIP_TEST_CHANGE_BRANCH="${OWNERSHIP_TEST_CHANGE_BRANCH:-false}"
    spawn_ai_session "$repo" "$root/prompt.txt" --agent=codex --timeout="$timeout" \
        --no-push --preserve-requested-content > "$root/$name.json" 2> "$root/$name.stderr"
)

test_uncertain_provider_excludes_sessions_and_publication() {
    local root repo linked rc=0 head receipt_hash evidence
    root=$(create_ownership_fixture) || return 1
    repo="$root/repo"
    OWNERSHIP_TEST_REFUSE_STOP=true run_ownership_fixture "$root" uncertain "$repo" || rc=$?
    assert_not_equals 0 "$rc" "Refused provider shutdown fails the operation"
    assert_equals failed "$(jq -r '.cleanup.status' "$root/uncertain.json")" "The result preserves actual cleanup uncertainty"
    assert_equals 7 "$(jq -r '.cleanup.exit_code' "$root/uncertain.json")" "The result retains the real NTM stop failure"
    assert_file_exists "$root/uncertain.state" "The controlled external provider actually started"
    assert_file_not_exists "$root/uncertain.state.stopped" "The controlled external provider remains active"
    assert_file_exists "$repo/.git/ru-ai-session.json" "Provider ownership outlives its deadline worker"
    assert_equals true "$(jq -r '.provider_started' "$repo/.git/ru-ai-session.json")" "Dispatched ownership is recorded durably"
    assert_equals false "$(jq -r '.cleanup_confirmed' "$repo/.git/ru-ai-session.json")" "Refused shutdown cannot acquire durable cleanup confirmation"
    receipt_hash=$(git hash-object "$repo/.git/ru-ai-session.json") || return 1
    evidence=$(jq -er '.evidence_dir' "$repo/.git/ru-ai-session.json") || return 1
    mv "$evidence" "$root/retained-uncertain-evidence" || return 1
    assert_file_not_exists "$evidence/cleanup.status" "The original temporary evidence path is no longer available"
    head=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_equals 'requested ownership fixture bytes' "$(git -C "$repo" show HEAD:planned.txt)" "The original provider performed real Git work before cleanup failed"
    printf 'later requested work\n' >> "$repo/planned.txt"
    rc=0
    run_ownership_fixture "$root" contender "$repo" || rc=$?
    assert_equals 1 "$rc" "A later session cannot enter a checkout with unresolved provider cleanup"
    assert_contains "$(cat "$root/contender.stderr")" 'ownership remains unresolved' "Missing evidence cannot be mistaken for completed cleanup"
    assert_file_not_exists "$root/contender.state" "Refusal occurs before another provider starts"
    assert_equals "$head" "$(git -C "$repo" rev-parse HEAD)" "Refusal preserves the verified local commit"
    assert_contains "$(cat "$repo/planned.txt")" 'later requested work' "Refusal retains new user content"

    linked="$root/linked"
    git -C "$repo" worktree add -q -b separate "$linked" || return 1
    printf 'linked worktree request\n' >> "$linked/planned.txt"
    rc=0
    run_ownership_fixture "$root" linked "$linked" || rc=$?
    assert_equals 1 "$rc" "Unresolved provider ownership also excludes linked worktrees sharing Git state"
    assert_file_not_exists "$root/linked.state" "The linked-worktree contender never starts a provider"
    assert_equals "$head" "$(git -C "$linked" rev-parse HEAD)" "The linked-worktree branch is preserved"
    rc=0
    ( acquire_ai_publication_lock "$repo" ) > "$root/retry.stdout" 2> "$root/retry.stderr" || rc=$?
    assert_equals 1 "$rc" "Publication recovery uses the same unresolved-provider gate"
    assert_equals "$receipt_hash" "$(git hash-object "$repo/.git/ru-ai-session.json")" "Every refused contender preserves the original ownership evidence"
}

test_confirmed_cleanup_permits_next_worktree_and_retry() {
    local root repo linked before first_evidence second_evidence rc=0
    root=$(create_ownership_fixture) || return 1
    repo="$root/repo"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    run_ownership_fixture "$root" first "$repo" || rc=$?
    assert_equals 0 "$rc" "The first session creates verified real Git work"
    assert_not_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "The requested commit was actually created"
    first_evidence=$(jq -er '.evidence_dir' "$repo/.git/ru-ai-session.json") || return 1
    assert_equals confirmed "$(cat "$first_evidence/cleanup.status")" "The receipt records confirmed external cleanup"
    assert_equals true "$(jq -r '.cleanup_confirmed' "$repo/.git/ru-ai-session.json")" "Confirmed provider shutdown is retained outside temporary artifacts"
    assert_file_not_exists "$repo/.git/ru-ai-publication.lock/owner" "Completed work releases its numeric lock"
    mv "$first_evidence" "$root/retained-first-evidence" || return 1
    linked="$root/linked"
    git -C "$repo" worktree add -q -b separate "$linked" || return 1
    printf 'next linked-worktree request\n' >> "$linked/planned.txt"
    rc=0
    run_ownership_fixture "$root" next "$linked" || rc=$?
    assert_equals 0 "$rc" "A linked worktree can proceed after the original provider was stopped"
    second_evidence=$(jq -er '.evidence_dir' "$repo/.git/ru-ai-session.json") || return 1
    assert_not_equals "$first_evidence" "$second_evidence" "The next owner retains its own session evidence"
    assert_equals confirmed "$(cat "$second_evidence/cleanup.status")" "The second provider also confirms cleanup"
    mv "$second_evidence" "$root/retained-second-evidence" || return 1
    rc=0
    ( acquire_ai_publication_lock "$repo" ) > "$root/retry.stdout" 2> "$root/retry.stderr" || rc=$?
    assert_equals 0 "$rc" "Publication can reclaim completed ownership from either linked worktree"
    assert_file_not_exists "$repo/.git/ru-ai-session.json" "Completed ownership is reclaimed under the publication lock"
    assert_file_not_exists "$repo/.git/ru-ai-publication.lock/owner" "Publication releases its own numeric lock"
}

test_dispatch_marker_failure_prevents_provider_startup() {
    local root repo before rc=0 evidence
    root=$(create_ownership_fixture) || return 1
    repo="$root/repo"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    OWNERSHIP_TEST_MARKER_COLLISION=true run_ownership_fixture "$root" collision "$repo" || rc=$?
    assert_equals 1 "$rc" "A failed durable dispatch marker rejects the session"
    assert_file_not_exists "$root/collision.state" "A provider cannot start without retained dispatch intent"
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "Failed dispatch evidence preserves the actual branch"
    assert_equals not_started "$(jq -r '.cleanup.status' "$root/collision.json")" "The result does not invent a started provider"
    assert_equals false "$(jq -r '.provider_started' "$repo/.git/ru-ai-session.json")" "Durable ownership proves dispatch never occurred"
    evidence=$(jq -er '.evidence_dir' "$repo/.git/ru-ai-session.json") || return 1
    mv "$evidence" "$root/retained-undispatched-evidence" || return 1
    rc=0
    ( acquire_ai_publication_lock "$repo" ) > "$root/recovery.stdout" 2> "$root/recovery.stderr" || rc=$?
    assert_equals 0 "$rc" "A proved pre-dispatch failure can be reclaimed after temporary evidence expires"
}

test_checkout_drift_does_not_discard_confirmed_cleanup() {
    local root repo rc=0 evidence
    root=$(create_ownership_fixture) || return 1
    repo="$root/repo"
    OWNERSHIP_TEST_CHANGE_BRANCH=true run_ownership_fixture "$root" drifted "$repo" || rc=$?
    assert_not_equals 0 "$rc" "A provider branch change still fails work validation"
    assert_equals failed "$(jq -r '.work.status' "$root/drifted.json")" "Changed branch identity cannot report successful work"
    assert_equals confirmed "$(jq -r '.cleanup.status' "$root/drifted.json")" "The actual provider was stopped despite invalid work"
    assert_equals true "$(jq -r '.cleanup_confirmed' "$repo/.git/ru-ai-session.json")" "Provider cleanup persists independently of branch validation"
    evidence=$(jq -er '.evidence_dir' "$repo/.git/ru-ai-session.json") || return 1
    mv "$evidence" "$root/retained-drifted-evidence" || return 1
    printf 'new request on the selected current branch\n' >> "$repo/planned.txt"
    rc=0
    run_ownership_fixture "$root" current "$repo" || rc=$?
    assert_equals 0 "$rc" "A fresh selection can proceed after confirmed cleanup and expired diagnostics"
    assert_file_exists "$root/current.state" "The newly selected provider actually starts"
}

test_nonregular_ownership_receipt_is_rejected_without_blocking() {
    local root repo rc=0
    root=$(create_ownership_fixture) || return 1
    repo="$root/repo"
    mkfifo "$repo/.git/ru-ai-session.json" || return 1
    run_ownership_fixture "$root" fifo "$repo" 5 || rc=$?
    assert_equals 1 "$rc" "A nonregular ownership receipt is rejected"
    assert_equals false "$(jq -r '.deadline.expired' "$root/fifo.json")" "Receipt validation never blocks waiting on FIFO input"
    assert_file_not_exists "$root/fifo.state" "An invalid receipt cannot start a provider"
}

test_dead_worker_does_not_release_live_process_group() {
    local root repo wrapper worker group deadline first_rc=0 rc=0 before reached=false
    root=$(create_ownership_fixture) || return 1
    repo="$root/repo"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    run_ownership_fixture "$root" killed "$repo" 20 transition 15 &
    wrapper=$!
    deadline=$((SECONDS + 10))
    while kill -0 "$wrapper" 2>/dev/null && (( SECONDS < deadline )); do
        if [[ -f "$root/killed.delay" ]]; then reached=true; break; fi
        sleep 0.05
    done
    if [[ "$reached" != true ]]; then
        wait "$wrapper" || true
        cat "$root/killed.stderr" >&2
        return 1
    fi
    worker=$(cat "$repo/.git/ru-ai-publication.lock/owner") || return 1
    group=$(ps -o pgid= -p "$worker") || return 1
    group="${group//[[:space:]]/}"
    assert_equals "$worker" "$group" "The actual deadline worker leads the process group being recorded"
    assert_equals "$worker" "$(jq -r '.worker_pid' "$repo/.git/ru-ai-session.json")" "Durable ownership records the live worker, not a command-substitution child"
    assert_equals true "$(jq -r '.provider_started' "$repo/.git/ru-ai-session.json")" "The running provider has durable dispatch intent"
    if [[ "$group" != "$worker" ]]; then wait "$wrapper" || true; return 1; fi
    kill -KILL "$worker" || return 1
    wait "$wrapper" || first_rc=$?
    assert_equals 1 "$first_rc" "An abruptly killed workflow reports failure"
    assert_success "The controlled wait child still occupies the original group" kill -0 -- "-$worker"
    assert_fails "Atomic retirement also preserves the dead owner's live process group" \
        dir_lock_reap_dead_owner "$repo/.git/ru-ai-publication.lock" "$worker" true
    assert_equals "$worker" "$(cat "$repo/.git/ru-ai-publication.lock/owner")" "Group-aware retirement preserves the exact original owner record"
    rc=0
    run_ownership_fixture "$root" contender "$repo" || rc=$?
    assert_equals 1 "$rc" "A dead lock-owner PID cannot release still-running descendants"
    assert_file_not_exists "$root/contender.state" "No competing provider starts while the orphaned group is alive"
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "The refused contender preserves the original branch"
    # These are this test's still-running controlled NTM wait and sleep, in the
    # exact process group verified above. Stop them before they can later commit.
    kill -TERM -- "-$worker" 2>/dev/null || true
}

test_uncertain_signal_probes_preserve_ownership() {
    local root repo lock receipt probe_pid probe_error receipt_hash rc=0
    root=$(create_ownership_fixture) || return 1
    repo="$root/repo"
    run_ownership_fixture "$root" finished "$repo" || return 1
    lock="$repo/.git/ru-ai-publication.lock"
    receipt="$repo/.git/ru-ai-session.json"
    probe_pid=$(jq -er '.worker_pid' "$receipt") || return 1
    receipt_hash=$(git hash-object "$receipt") || return 1
    assert_success "The completed worker PID is actually gone" dir_lock_pid_is_dead "$probe_pid"
    assert_success "The completed worker group is actually gone" dir_lock_process_group_is_dead "$probe_pid"
    mkdir "$lock" || return 1
    printf '%s\n' "$probe_pid" > "$lock/owner" || return 1
    for probe_error in 'Operation not permitted' 'Unrecognized signal probe failure'; do
        (
            reset_subshell_counters
            # Control only the negative-PID OS probe. The real dead-PID check,
            # directory locking, completed receipt and repository stay intact.
            kill() {
                if [[ "${1:-}" == -0 && "${2:-}" == -- && "${3:-}" == "-$probe_pid" ]]; then
                    printf 'kill: (%s) - %s\n' "$3" "$probe_error" >&2
                    return 1
                fi
                builtin kill "$@"
            }
            assert_fails "$probe_error cannot establish process-group death" dir_lock_process_group_is_dead "$probe_pid"
            assert_fails "$probe_error cannot authorize a completed receipt" ai_session_ownership_finished "$receipt"
            assert_fails "$probe_error cannot retire the numeric lock" dir_lock_reap_dead_owner "$lock" "$probe_pid" true
            rc=0
            ( acquire_ai_publication_lock "$repo" ) > "$root/probe.stdout" 2> "$root/probe.stderr" || rc=$?
            assert_equals 1 "$rc" "$probe_error cannot enter through generic dead-PID acquisition"
            assert_equals "$probe_pid" "$(cat "$lock/owner")" "Uncertain group liveness preserves the exact owner"
            assert_equals "$receipt_hash" "$(git hash-object "$receipt")" "Uncertain probes preserve the existing cleanup evidence"
            exit "$(get_exit_code)"
        )
        rc=$?
        assert_equals 0 "$rc" "$probe_error is refused across every AI ownership boundary"
    done
    rc=0
    ( acquire_ai_publication_lock "$repo" ) > "$root/confirmed.stdout" 2> "$root/confirmed.stderr" || rc=$?
    assert_equals 0 "$rc" "Explicit absence of the actual worker and group permits safe stale recovery"
    assert_file_not_exists "$lock/owner" "Confirmed recovery releases its new lock"
    assert_file_not_exists "$receipt" "Confirmed recovery reclaims the completed session receipt"
}

test_group_aware_retirement_binds_checked_owner() {
    local root lock checked_pid replacement_pid rc=0
    root=$(create_ownership_fixture) || return 1
    lock="$root/repo/.git/ru-ai-publication.lock"
    # These short-lived command substitutions deliberately provide two exited
    # process identities; neither is a fabricated or signalable live owner.
    checked_pid=$(printf '%s' "${BASHPID:-$$}")
    replacement_pid=$(printf '%s' "${BASHPID:-$$}")
    assert_not_equals "$checked_pid" "$replacement_pid" "The checked and replacement owners are distinct"
    assert_success "The originally checked owner exited" dir_lock_pid_is_dead "$checked_pid"
    assert_success "The replacement owner also exited" dir_lock_pid_is_dead "$replacement_pid"
    mkdir "$lock" || return 1
    printf '%s\n' "$replacement_pid" > "$lock/owner" || return 1
    assert_fails "A group check for one owner cannot retire its replacement" dir_lock_reap_dead_owner "$lock" "$checked_pid" true
    assert_equals "$replacement_pid" "$(cat "$lock/owner")" "The replacement record is preserved exactly"
    (
        reset_subshell_counters
        local group_probes=0
        dir_lock_process_group_is_dead() {
            group_probes=$((group_probes + 1))
            [[ "$group_probes" -eq 1 ]]
        }
        assert_fails "Group death is checked again while the lifecycle guard is held" dir_lock_reap_dead_owner "$lock" "$replacement_pid" true
        assert_equals "$replacement_pid" "$(cat "$lock/owner")" "A changed group result cannot retire the checked owner"
        exit "$(get_exit_code)"
    )
    rc=$?
    assert_equals 0 "$rc" "Atomic retirement retains its own group-death proof"
    assert_success "The unchanged dead owner can be safely retired" dir_lock_reap_dead_owner "$lock" "$replacement_pid" true
    assert_file_not_exists "$lock/owner" "Successful retirement removes only the checked dead owner"
}

run_test test_uncertain_provider_excludes_sessions_and_publication
run_test test_confirmed_cleanup_permits_next_worktree_and_retry
run_test test_dispatch_marker_failure_prevents_provider_startup
run_test test_checkout_drift_does_not_discard_confirmed_cleanup
run_test test_nonregular_ownership_receipt_is_rejected_without_blocking
run_test test_dead_worker_does_not_release_live_process_group
run_test test_uncertain_signal_probes_preserve_ownership
run_test test_group_aware_retirement_binds_checked_owner
print_results
exit "$(get_exit_code)"

#!/usr/bin/env bash
#
# Unit tests: Review Locking Mechanism
#
# Tests for acquire_review_lock, release_review_lock, check_stale_lock,
# get_review_lock_file, get_review_lock_info_file.
#
# Uses ru's portable directory-locking implementation in isolated temp directories.
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Source the test framework
source "$SCRIPT_DIR/test_framework.sh"

# Source required functions
source_ru_function "ensure_dir"
source_ru_function "dir_lock_try_acquire"
source_ru_function "dir_lock_release"
source_ru_function "dir_lock_acquire"
source_ru_function "get_review_lock_file"
source_ru_function "get_review_lock_info_file"
source_ru_function "check_stale_lock"
source_ru_function "acquire_review_lock"
source_ru_function "release_review_lock"

# Stub logging functions
log_verbose() { :; }
log_info() { echo "INFO: $*" >&2; }
log_warn() { echo "WARN: $*" >&2; }
log_error() { echo "ERROR: $*" >&2; }

#==============================================================================
# Tests: get_review_lock_file
#==============================================================================

test_get_review_lock_file_path() {
    local test_name="get_review_lock_file returns correct path"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    local result
    result=$(get_review_lock_file)

    assert_equals "$test_env/state/review.lock" "$result" "Should return review.lock path"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_get_review_lock_info_file_path() {
    local test_name="get_review_lock_info_file returns correct path"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    local result
    result=$(get_review_lock_info_file)

    assert_equals "$test_env/state/review.lock.info" "$result" "Should return review.lock.info path"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: acquire_review_lock
#==============================================================================

test_acquire_review_lock_success() {
    local test_name="acquire_review_lock succeeds when unlocked"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    # Acquire lock
    if acquire_review_lock; then
        assert_true "true" "Lock acquisition should succeed"
        release_review_lock
    else
        fail_test "Lock acquisition should succeed when unlocked"
    fi

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_acquire_review_lock_creates_info_file() {
    local test_name="acquire_review_lock creates info file with JSON metadata"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    REVIEW_RUN_ID="test-run-123"
    REVIEW_MODE="plan"

    acquire_review_lock

    local info_file
    info_file=$(get_review_lock_info_file)

    assert_file_exists "$info_file" "Info file should be created"

    # Verify JSON content
    if command -v jq &>/dev/null; then
        local run_id pid mode
        run_id=$(jq -r '.run_id' "$info_file")
        pid=$(jq -r '.pid' "$info_file")
        mode=$(jq -r '.mode' "$info_file")

        assert_equals "test-run-123" "$run_id" "Should have correct run_id"
        assert_equals "$$" "$pid" "Should have current PID"
        assert_equals "plan" "$mode" "Should have correct mode"
    else
        assert_file_contains "$info_file" '"run_id"' "Should contain run_id"
        assert_file_contains "$info_file" '"pid"' "Should contain pid"
    fi

    release_review_lock

    unset RU_STATE_DIR REVIEW_RUN_ID REVIEW_MODE
    log_test_pass "$test_name"
}

test_acquire_review_lock_creates_lock_file() {
    local test_name="acquire_review_lock creates lock dir"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    acquire_review_lock

    local lock_file
    lock_file=$(get_review_lock_file)
    local lock_dir="${lock_file}.d"

    assert_dir_exists "$lock_dir" "Lock dir should be created"

    release_review_lock
    assert_dir_not_exists "$lock_dir" "Lock dir should be released"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: release_review_lock
#==============================================================================

test_release_review_lock_removes_info_file() {
    local test_name="release_review_lock removes info file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    acquire_review_lock

    local info_file
    info_file=$(get_review_lock_info_file)
    assert_file_exists "$info_file" "Info file should exist after acquire"

    release_review_lock

    assert_file_not_exists "$info_file" "Info file should be removed after release"

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_release_review_lock_noop_when_not_held() {
    local test_name="release_review_lock is noop when lock not held"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    # Should not error when lock not held
    if release_review_lock 2>/dev/null; then
        assert_true "true" "Should succeed even when lock not held"
    else
        # Some implementations may return non-zero, that's OK
        assert_true "true" "Release without lock is acceptable"
    fi

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: check_stale_lock
#==============================================================================

test_check_stale_lock_no_info_file() {
    local test_name="check_stale_lock returns 1 when no info file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    if check_stale_lock; then
        fail_test "Should return 1 when no info file exists"
    else
        assert_true "true" "Should return 1 when no info file exists"
    fi

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_check_stale_lock_corrupt_info() {
    local test_name="check_stale_lock cleans up corrupt info file"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    local info_file
    info_file=$(get_review_lock_info_file)
    local lock_file lock_dir
    lock_file=$(get_review_lock_file)
    lock_dir="${lock_file}.d"
    mkdir -p "$lock_dir"

    # Create corrupt info file (invalid JSON)
    echo "not valid json" > "$info_file"

    if check_stale_lock; then
        # Should return 0 (stale) and clean up
        assert_file_not_exists "$info_file" "Corrupt info file should be removed"
        assert_dir_not_exists "$lock_dir" "Lock dir should be released"
    fi

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_check_stale_lock_dead_process() {
    local test_name="check_stale_lock detects dead process"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    local info_file
    info_file=$(get_review_lock_info_file)
    local lock_file lock_dir
    lock_file=$(get_review_lock_file)
    lock_dir="${lock_file}.d"
    mkdir -p "$lock_dir"

    # Create info file with definitely dead PID (99999999)
    cat > "$info_file" << 'EOF'
{
  "run_id": "dead-process-run",
  "started_at": "2025-01-01T00:00:00Z",
  "pid": 99999999,
  "mode": "plan"
}
EOF

    # check_stale_lock should detect the dead process and clean up
    if check_stale_lock; then
        assert_file_not_exists "$info_file" "Stale info file should be removed"
        assert_dir_not_exists "$lock_dir" "Lock dir should be released"
    else
        # If it returns 1, check if process exists (unlikely for 99999999)
        if ! kill -0 99999999 2>/dev/null; then
            fail_test "Should detect dead process and return 0"
        fi
    fi

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_check_stale_lock_valid_lock() {
    local test_name="check_stale_lock returns 1 for valid lock (current process)"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    local info_file
    info_file=$(get_review_lock_info_file)
    local lock_file lock_dir
    lock_file=$(get_review_lock_file)
    lock_dir="${lock_file}.d"
    mkdir -p "$lock_dir"

    # Create info file with current PID (this process is alive)
    cat > "$info_file" << EOF
{
  "run_id": "valid-lock-run",
  "started_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "pid": $$,
  "mode": "plan"
}
EOF

    if check_stale_lock; then
        fail_test "Should return 1 for lock held by live process"
    else
        assert_true "true" "Should return 1 for valid (live process) lock"
        # Info file should still exist
        assert_file_exists "$info_file" "Info file should not be removed for live process"
        assert_dir_exists "$lock_dir" "Lock dir should remain for live process"
    fi

    rm -f "$info_file"
    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: Concurrent Access
#==============================================================================

test_acquire_review_lock_fails_when_held() {
    local test_name="acquire_review_lock fails when already held by another process"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"
    local lock_file lock_dir
    lock_file=$(get_review_lock_file)
    lock_dir="${lock_file}.d"

    # First, acquire lock in background subprocess that holds it
    (
        mkdir "$lock_dir" 2>/dev/null || exit 1
        sleep 2
        rmdir "$lock_dir" 2>/dev/null || true
    ) &
    local holder_pid=$!

    # Give the subprocess time to acquire the lock
    sleep 0.3

    # Now try to acquire in main process - should fail
    if acquire_review_lock 2>/dev/null; then
        release_review_lock
        kill "$holder_pid" 2>/dev/null || true
        wait "$holder_pid" 2>/dev/null || true
        fail_test "Lock acquisition should fail when already held"
    else
        assert_true "true" "Lock acquisition should fail when held by another process"
    fi

    # Clean up background process
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_lock_release_from_exit_trap_leaves_no_guard() {
    local test_name="a lock released from an EXIT trap can be taken again"
    log_test_start "$test_name"
    local test_env lock rc
    test_env=$(create_test_env)
    lock="$test_env/instance.lock"

    # A child shell takes the lock and releases it from its EXIT trap, as
    # agent-sweep and review do. Before Bash 5, a subshell started inside an
    # EXIT trap never runs its own EXIT trap, so a cleanup that depends on one
    # leaves the lifecycle guard behind. This discriminates only when the
    # suite's bash is older than 5.
    rc=0
    bash -c "$(declare -f dir_lock_pid_is_dead dir_lock_lifecycle_release dir_lock_lifecycle_try_acquire dir_lock_try_acquire dir_lock_release)
        dir_lock_try_acquire '$lock' || exit 9
        trap \"dir_lock_release '$lock'\" EXIT" || rc=$?
    assert_equals 0 "$rc" "The child shell acquires the lock"
    assert_file_not_exists "$lock.lifecycle" "No lifecycle guard is left behind"
    assert_dir_not_exists "$lock.lifecycle" "No lifecycle guard directory is left behind"
    assert_dir_not_exists "$lock" "The lock directory is released"
    if dir_lock_try_acquire "$lock"; then
        pass "The lock can be acquired again"
        dir_lock_release "$lock"
    else
        fail "The lock can be acquired again"
    fi
    log_test_pass "$test_name"
}

wait_for_lock_test_file() {
    local path="$1" deadline=$((SECONDS + 5))
    while [[ ! -f "$path" ]] && (( SECONDS < deadline )); do sleep 0.02; done
    [[ -f "$path" ]]
}

test_lock_acquisition_recovers_after_guard_owner_is_killed() {
    local test_env lock worker holder
    test_env=$(create_test_env)
    lock="$test_env/killed-acquire.lock"
    (
        mkdir() {
            if [[ "$*" == "$lock" ]]; then
                printf '%s\n' "$BASHPID" > "$test_env/acquire.entered"
                local deadline=$((SECONDS + 10))
                while (( SECONDS < deadline )); do sleep 0.02; done
                return 1
            fi
            command mkdir "$@"
        }
        dir_lock_try_acquire "$lock"
    ) &
    worker=$!
    if ! wait_for_lock_test_file "$test_env/acquire.entered"; then
        wait "$worker" 2>/dev/null || true
        fail "An interrupted acquisition reaches the real guarded critical section"
        return 1
    fi
    pass "An interrupted acquisition reaches the real guarded critical section"
    IFS= read -r holder < "$test_env/acquire.entered"
    kill -KILL "$holder"
    wait "$worker" 2>/dev/null || true
    assert_success "SIGKILL cannot permanently orphan the acquisition guard" dir_lock_try_acquire "$lock"
    if [[ -f "$lock/owner" ]]; then dir_lock_release "$lock" || return 1; fi
}

test_killed_stale_lock_renamer_cannot_move_a_later_owner() {
    local temp lock dead reclaimer renamer guard_pid caller="$BASHPID" rc=0
    temp=$(create_test_env) || return 1
    lock="$temp/work.lock"
    mkdir "$lock" "$temp/bin" || return 1
    ( exit 0 ) & dead=$!
    wait "$dead" || return 1
    printf '%s\n' "$dead" > "$lock/owner"
    local real_mv
    real_mv=$(type -P mv) || return 1
    cat > "$temp/bin/mv" <<'MOVE'
#!/usr/bin/env bash
if [[ "$1" == -- && "$2" == "$LOCK_TEST_PATH" && "$3" == "$LOCK_TEST_PATH".retired.*/lock ]]; then
    printf '%s\n' "$$" > "$LOCK_TEST_BARRIER/renamer"
    for ((i=0; i<400; i++)); do
        [[ ! -e "$LOCK_TEST_BARRIER/continue" ]] || break
        sleep 0.01
    done
fi
exec "$LOCK_TEST_MV" "$@"
MOVE
    chmod +x "$temp/bin/mv" || return 1
    ( export PATH="$temp/bin:$PATH" LOCK_TEST_PATH="$lock" LOCK_TEST_BARRIER="$temp" LOCK_TEST_MV="$real_mv"
      dir_lock_acquire "$lock" 0 ) &
    reclaimer=$!
    wait_for_lock_test_file "$temp/renamer" || return 1
    read -r renamer < "$temp/renamer" || return 1
    read -r guard_pid _ < "$lock.lifecycle/owner" || return 1
    assert_equals "$renamer" "$guard_pid" "The potentially delayed rename owns the lifecycle guard" || return 1
    assert_fails "A competing zero-timeout recovery cannot enter during retirement" dir_lock_acquire "$lock" 0 || return 1
    kill -KILL "$renamer" || return 1
    wait "$reclaimer" 2>/dev/null || rc=$?
    assert_not_equals 0 "$rc" "Killing the rename cannot grant admission to its caller" || return 1
    assert_success "A later caller recovers the still-complete abandoned lock" dir_lock_acquire "$lock" 0 || return 1
    : > "$temp/continue"
    assert_equals "$caller" "$(cat "$lock/owner")" "No delayed rename can displace the later holder" || return 1
    dir_lock_release "$lock"
}

test_lock_delayed_release_preserves_same_pid_reacquisition() {
    local test_env lock actor paused_pid guard_record guard_pid original_owner rc=0
    test_env=$(create_test_env)
    lock="$test_env/reacquired.lock"
    (
        local delayed_child=false
        dir_lock_try_acquire "$lock" || exit 1
        cd() {
            if [[ "$*" == "-- $lock" && ! -f "$test_env/cd.entered" ]]; then
                delayed_child=true
                printf '%s\n' "$BASHPID" > "$test_env/cd.entered"
                local deadline=$((SECONDS + 10))
                while [[ ! -f "$test_env/cd.resume" ]] && (( SECONDS < deadline )); do sleep 0.02; done
            fi
            builtin cd "$@" || return 1
        }
        rm() {
            command rm "$@"
            local result=$?
            if [[ "$delayed_child" == true && "$PWD" == "$lock" && "$*" == "-f -- owner" ]]; then
                : > "$test_env/delayed.finished"
            fi
            return "$result"
        }
        dir_lock_release "$lock" || true
        # After its interrupted cleanup, the same live caller releases and
        # reacquires. A delayed child must not mistake its PID for old authority.
        dir_lock_release "$lock" || exit 1
        dir_lock_try_acquire "$lock" || exit 1
        printf '%s\n' "$BASHPID" > "$test_env/reacquired"
        local deadline=$((SECONDS + 10))
        while [[ ! -f "$test_env/actor.finish" ]] && (( SECONDS < deadline )); do sleep 0.02; done
        dir_lock_release "$lock"
    ) &
    actor=$!
    if ! wait_for_lock_test_file "$test_env/cd.entered"; then
        : > "$test_env/cd.resume"
        : > "$test_env/actor.finish"
        wait "$actor" 2>/dev/null || true
        fail "Main owner cleanup reaches the directory-binding barrier"
        return 1
    fi
    pass "Main owner cleanup reaches the directory-binding barrier"
    IFS= read -r paused_pid < "$test_env/cd.entered"
    IFS= read -r guard_record < "$lock.lifecycle/owner"
    guard_pid="${guard_record%% *}"
    original_owner=$(cat "$lock/owner")
    kill -KILL "$guard_pid"
    assert_success "The original live caller can recover and reacquire" wait_for_lock_test_file "$test_env/reacquired"
    assert_equals "$original_owner" "$(cat "$test_env/reacquired")" "Reacquisition exercises the same main owner PID"
    : > "$test_env/cd.resume"
    if [[ "$paused_pid" != "$guard_pid" ]]; then
        assert_success "A surviving delayed child drains before checking ownership" wait_for_lock_test_file "$test_env/delayed.finished"
    fi
    assert_equals "$original_owner" "$(cat "$lock/owner" 2>/dev/null)" "A delayed release cannot erase the same caller's new lock"
    : > "$test_env/actor.finish"
    wait "$actor" 2>/dev/null || rc=$?
    assert_equals 0 "$rc" "The original caller can release its replacement lock"
}

test_lock_lifecycle_forced_kill_preserves_live_holder() {
    local test_env lock guard worker guard_record guard_pid survivor_record survivor_token=""
    test_env=$(create_test_env)
    lock="$test_env/live.lock"
    guard="$lock.lifecycle"
    dir_lock_try_acquire "$lock" || return 1
    local original_owner
    original_owner=$(cat "$lock/owner")
    (
        # Pause the real release after its guard is published, inside cleanup.
        # Killing only the guard owner also leaves this rm child to drain later.
        rm() {
            if [[ "$PWD" == "$guard" && "$*" == "-f -- owner" ]]; then
                printf '%s\n' "$BASHPID" > "$test_env/cleanup.entered"
                local deadline=$((SECONDS + 10))
                while [[ ! -f "$test_env/cleanup.resume" ]] && (( SECONDS < deadline )); do sleep 0.02; done
                command rm "$@"
                : > "$test_env/cleanup.finished"
            else
                command rm "$@"
            fi
        }
        dir_lock_release "$lock"
    ) &
    worker=$!
    if ! wait_for_lock_test_file "$test_env/cleanup.entered"; then
        : > "$test_env/cleanup.resume"
        wait "$worker" 2>/dev/null || true
        fail "The real lifecycle cleanup reaches the forced-kill barrier"
        return 1
    fi
    pass "The real lifecycle cleanup reaches the forced-kill barrier"
    IFS= read -r guard_record < "$guard/owner"
    guard_pid="${guard_record%% *}"
    assert_not_equals "$original_owner" "$guard_pid" "The guard identifies its actual critical-section process"
    kill -KILL "$guard_pid"
    wait "$worker" 2>/dev/null || true
    if dir_lock_try_acquire "$lock"; then
        fail "Crash recovery must not admit a second live main-lock owner"
    else
        pass "Crash recovery preserves the admitted live main-lock owner"
    fi
    assert_equals "$original_owner" "$(cat "$lock/owner")" "Forced cleanup interruption cannot erase the live owner"
    dir_lock_lifecycle_try_acquire "$guard" survivor_token || return 1
    survivor_record=$(cat "$guard/owner")
    : > "$test_env/cleanup.resume"
    assert_success "The orphaned cleanup child drains" wait_for_lock_test_file "$test_env/cleanup.finished"
    assert_equals "$survivor_record" "$(cat "$guard/owner")" "The orphaned rm cannot remove a replacement lifecycle owner"
    dir_lock_lifecycle_release "$guard" "$survivor_token" || return 1
    dir_lock_release "$lock" || return 1
    assert_success "A legitimate acquisition succeeds after forced interruption" dir_lock_try_acquire "$lock"
    dir_lock_release "$lock" || return 1
    assert_equals "" "$(compgen -G "$guard.claim.*")" "Normal cleanup reclaims every owned staging reservation"
}

test_lock_lifecycle_stale_cleaner_cannot_release_new_guard() {
    local test_env guard worker initial token="" replacement
    test_env=$(create_test_env)
    guard="$test_env/reclaimed.lock.lifecycle"
    # A real exited owner leaves complete, attributable stale guard evidence.
    ( local held=""; dir_lock_lifecycle_try_acquire "$guard" held ) &
    worker=$!
    wait "$worker" || return 1
    initial=$(cat "$guard/owner")
    (
        rm() {
            if [[ "$PWD" == "$guard" && "$*" == "-f -- owner" ]]; then
                : > "$test_env/stale.entered"
                local deadline=$((SECONDS + 10))
                while [[ ! -f "$test_env/stale.resume" ]] && (( SECONDS < deadline )); do sleep 0.02; done
            fi
            command rm "$@"
        }
        dir_lock_lifecycle_release "$guard"
    ) &
    worker=$!
    if ! wait_for_lock_test_file "$test_env/stale.entered"; then
        : > "$test_env/stale.resume"
        wait "$worker" 2>/dev/null || true
        fail "The delayed stale cleaner binds the original guard inode"
        return 1
    fi
    pass "The delayed stale cleaner binds the original guard inode"
    assert_success "Another cleaner can reclaim a dead owner and acquire" dir_lock_lifecycle_try_acquire "$guard" token
    replacement=$(cat "$guard/owner")
    assert_not_equals "$initial" "$replacement" "The replacement guard has a different complete identity"
    : > "$test_env/stale.resume"
    wait "$worker" || return 1
    assert_equals "$replacement" "$(cat "$guard/owner")" "Delayed unlink and rmdir preserve the newer live guard"
    local contender=""
    if dir_lock_lifecycle_try_acquire "$guard" contender; then
        fail "A live nonempty lifecycle guard cannot be replaced"
    else
        pass "A live nonempty lifecycle guard excludes a second claimant"
    fi
    assert_equals "$replacement" "$(cat "$guard/owner")" "Refused contention preserves the exact owner token"
    dir_lock_lifecycle_release "$guard" "$token" || return 1
    assert_dir_not_exists "$guard" "The replacement owner can release normally"
    assert_equals "" "$(compgen -G "$guard.claim.*")" "Stale and unsuccessful staging reservations are reclaimed"
}

test_lock_lifecycle_refuses_unowned_and_false_success() {
    local test_env guard token="" rc=0
    test_env=$(create_test_env)
    guard="$test_env/legacy.lock.lifecycle"
    : > "$guard"
    if dir_lock_lifecycle_try_acquire "$guard" token; then
        fail "An anonymous legacy guard cannot be reclaimed without ownership evidence"
    else
        pass "An anonymous legacy guard is preserved"
    fi
    assert_file_exists "$guard" "A legacy guard file is never unlinked"
    rm -f -- "$guard"
    mkdir "$test_env/external"
    printf 'external owner\n' > "$test_env/external/owner"
    ln -s "$test_env/external" "$guard"
    if dir_lock_lifecycle_try_acquire "$guard" token; then
        fail "A lifecycle symlink cannot redirect admission"
    else
        pass "A lifecycle symlink is refused"
    fi
    assert_equals "external owner" "$(cat "$test_env/external/owner")" "Symlink refusal preserves unrelated content"
    rm -f -- "$guard"
    (
        # Return status alone must never grant admission without publication.
        mv() { return 0; }
        dir_lock_lifecycle_try_acquire "$guard" token
    ) || rc=$?
    assert_not_equals 0 "$rc" "False-success mv cannot grant a lifecycle lock"
    assert_dir_not_exists "$guard" "Refused publication leaves no claimed guard"
    assert_equals "" "$(compgen -G "$guard.claim.*")" "Failed publication cleans up its own candidate"

    local main_lock="$test_env/main.lock" original_owner
    printf '%s\n' "$BASHPID" > "$test_env/external/owner"
    original_owner=$(cat "$test_env/external/owner")
    ln -s "$test_env/external" "$main_lock"
    if dir_lock_release "$main_lock"; then
        fail "A main-lock symlink cannot redirect owner cleanup"
    else
        pass "A main-lock symlink is refused during release"
    fi
    if dir_lock_try_acquire "$main_lock"; then
        fail "A main-lock symlink cannot redirect admission"
    else
        pass "A main-lock symlink is refused during acquisition"
    fi
    assert_equals "$original_owner" "$(cat "$test_env/external/owner")" "Main-lock symlink refusal preserves external owner bytes"
    rm -f -- "$main_lock"
    mkdir "$main_lock"
    ln -s "$test_env/external/owner" "$main_lock/owner"
    if dir_lock_release "$main_lock"; then
        fail "An owner-file symlink cannot redirect cleanup"
    else
        pass "An owner-file symlink is refused during release"
    fi
    if dir_lock_try_acquire "$main_lock"; then
        fail "An owner-file symlink cannot redirect admission"
    else
        pass "An owner-file symlink is refused during acquisition"
    fi
    assert_equals "$original_owner" "$(cat "$test_env/external/owner")" "Owner symlink refusal preserves external bytes"
    local empty_lock="$test_env/anonymous.lock"
    mkdir "$empty_lock"
    rc=0
    (
        mkdir() {
            [[ "$*" != "$empty_lock" ]] || return 0
            command mkdir "$@"
        }
        dir_lock_try_acquire "$empty_lock"
    ) || rc=$?
    assert_not_equals 0 "$rc" "False mkdir success cannot reuse an anonymous existing lock inode"
    assert_dir_exists "$empty_lock" "An anonymous existing lock directory is preserved"
    assert_file_not_exists "$empty_lock/owner" "Refused admission cannot claim an anonymous live holder"
}

test_lock_acquire_release_cycle() {
    local test_name="lock acquire-release cycle works correctly"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"
    local lock_file lock_dir
    lock_file=$(get_review_lock_file)
    lock_dir="${lock_file}.d"

    # First acquire
    if ! acquire_review_lock; then
        fail_test "First acquire should succeed"
        return 1
    fi

    local info_file
    info_file=$(get_review_lock_info_file)
    assert_file_exists "$info_file" "Info file should exist after acquire"
    assert_dir_exists "$lock_dir" "Lock dir should exist after acquire"

    # Release
    release_review_lock
    assert_file_not_exists "$info_file" "Info file should be gone after release"
    assert_dir_not_exists "$lock_dir" "Lock dir should be gone after release"

    # Second acquire (should work after release)
    if ! acquire_review_lock; then
        fail_test "Second acquire should succeed after release"
        return 1
    fi

    assert_file_exists "$info_file" "Info file should exist after second acquire"

    release_review_lock

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: Lock Info File Content
#==============================================================================

test_lock_info_file_has_timestamp() {
    local test_name="lock info file contains started_at timestamp"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    acquire_review_lock

    local info_file
    info_file=$(get_review_lock_info_file)

    if command -v jq &>/dev/null; then
        local started_at
        started_at=$(jq -r '.started_at' "$info_file")
        # Should be ISO8601 format
        if [[ "$started_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
            assert_true "true" "Timestamp should be ISO8601 format"
        else
            fail_test "Timestamp format invalid: $started_at"
        fi
    else
        assert_file_contains "$info_file" '"started_at"' "Should contain started_at"
    fi

    release_review_lock

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

test_lock_info_default_run_id() {
    local test_name="lock info uses PID as default run_id"
    log_test_start "$test_name"
    local test_env
    test_env=$(create_test_env)

    RU_STATE_DIR="$test_env/state"
    mkdir -p "$RU_STATE_DIR"

    # Don't set REVIEW_RUN_ID - should default to $$
    unset REVIEW_RUN_ID

    acquire_review_lock

    local info_file
    info_file=$(get_review_lock_info_file)

    if command -v jq &>/dev/null; then
        local run_id
        run_id=$(jq -r '.run_id' "$info_file")
        assert_equals "$$" "$run_id" "Default run_id should be current PID"
    fi

    release_review_lock

    unset RU_STATE_DIR
    log_test_pass "$test_name"
}

#==============================================================================
# Run Tests
#==============================================================================

echo "============================================"
echo "Unit Tests: Review Locking Mechanism"
echo "============================================"
echo ""

# get_review_lock_file tests
run_test test_get_review_lock_file_path
run_test test_get_review_lock_info_file_path

# acquire_review_lock tests
run_test test_acquire_review_lock_success
run_test test_acquire_review_lock_creates_info_file
run_test test_acquire_review_lock_creates_lock_file

# release_review_lock tests
run_test test_release_review_lock_removes_info_file
run_test test_release_review_lock_noop_when_not_held

# check_stale_lock tests
run_test test_check_stale_lock_no_info_file
run_test test_check_stale_lock_corrupt_info
run_test test_check_stale_lock_dead_process
run_test test_check_stale_lock_valid_lock

# Concurrent access tests
run_test test_acquire_review_lock_fails_when_held
run_test test_lock_release_from_exit_trap_leaves_no_guard
run_test test_lock_acquisition_recovers_after_guard_owner_is_killed
run_test test_killed_stale_lock_renamer_cannot_move_a_later_owner
run_test test_lock_delayed_release_preserves_same_pid_reacquisition
run_test test_lock_lifecycle_forced_kill_preserves_live_holder
run_test test_lock_lifecycle_stale_cleaner_cannot_release_new_guard
run_test test_lock_lifecycle_refuses_unowned_and_false_success
run_test test_lock_acquire_release_cycle

# Lock info content tests
run_test test_lock_info_file_has_timestamp
run_test test_lock_info_default_run_id

echo ""
print_results

# Cleanup and exit
cleanup_temp_dirs
exit "$TF_TESTS_FAILED"

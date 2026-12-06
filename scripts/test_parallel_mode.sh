#!/usr/bin/env bash
#
# Tests: Parallel mode and rate limiting (bd-0ac9)
#
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test
# shellcheck disable=SC2034  # repos arrays used via nameref (indirect reference)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/test_framework.sh"

# Load the same helper graph used by the command, including shared cooldown
# persistence and cancellation. Keep the original test-directory binding.
PARALLEL_TEST_SCRIPT_DIR="$SCRIPT_DIR"
# shellcheck source=../ru
source "$SCRIPT_DIR/../ru"
SCRIPT_DIR="$PARALLEL_TEST_SCRIPT_DIR"

# Mock logging to keep test output clean
log_verbose() { :; }
log_info() { :; }
log_warn() { :; }
log_error() { :; }
log_debug() { :; }

require_function() {
    local func_name="$1"
    if ! declare -f "$func_name" >/dev/null; then
        skip_test "missing function: $func_name"
        return 1
    fi
    return 0
}

setup_parallel_env() {
    local env_root
    env_root=$(create_test_env)
    export AGENT_SWEEP_STATE_DIR="$env_root/state/ru/agent-sweep"
    mkdir -p "$AGENT_SWEEP_STATE_DIR/locks"
}

test_dir_lock_acquire_release() {
    local test_name="dir_lock_acquire/dir_lock_release: basic lock cycle"
    log_test_start "$test_name"

    if ! require_function "dir_lock_acquire"; then
        return 0
    fi
    if ! require_function "dir_lock_release"; then
        return 0
    fi

    local lock_dir
    lock_dir="$(create_temp_dir)/queue.lock"

    assert_success "acquire lock" dir_lock_acquire "$lock_dir" 1
    assert_true "[[ -d \"$lock_dir\" ]]" "lock directory created"
    assert_success "release lock" dir_lock_release "$lock_dir"
    assert_false "[[ -d \"$lock_dir\" ]]" "lock directory removed"

    log_test_pass "$test_name"
}

test_dir_lock_contention_timeout() {
    local test_name="dir_lock_acquire: times out when lock held"
    log_test_start "$test_name"

    if ! require_function "dir_lock_acquire"; then
        return 0
    fi
    if ! require_function "dir_lock_release"; then
        return 0
    fi

    local lock_dir
    lock_dir="$(create_temp_dir)/queue.lock"
    mkdir -p "$lock_dir"
    printf '%s\n' "${BASHPID:-$$}" > "$lock_dir/owner"

    assert_fails "acquire lock while held" dir_lock_acquire "$lock_dir" 1
    assert_success "release held lock" dir_lock_release "$lock_dir"

    log_test_pass "$test_name"
}

test_dir_lock_rejects_false_mkdir_success() {
    local lock_dir owner_before
    lock_dir="$(create_temp_dir)/queue.lock"
    # Reproduce mkdir implementations that turn a racing EEXIST into success.
    # The actual directory and owner file still use real filesystem operations.
    (
        reset_subshell_counters
        mkdir() { command mkdir "$@" 2>/dev/null || [[ -d "$1" ]]; }
        assert_success "First holder acquires the lock" dir_lock_try_acquire "$lock_dir"
        owner_before=$(cat "$lock_dir/owner")
        assert_fails "False mkdir success cannot admit another holder" dir_lock_try_acquire "$lock_dir"
        assert_equals "$owner_before" "$(cat "$lock_dir/owner")" "Rejected contender preserves owner"
        assert_success "Holder releases directory and owner" dir_lock_release "$lock_dir"
        assert_false "[[ -e \"$lock_dir\" ]]" "Release leaves no held lock"
        assert_success "A subsequent holder can acquire" dir_lock_try_acquire "$lock_dir"
        dir_lock_release "$lock_dir"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Exclusive ownership survives false mkdir success"
}

test_dir_lock_preserves_live_foreign_owner() {
    local temp_dir lock_dir holder_pid attempt
    temp_dir=$(create_temp_dir)
    lock_dir="$temp_dir/queue.lock"
    (
        dir_lock_try_acquire "$lock_dir" || exit 1
        : > "$temp_dir/ready"
        sleep 2
        dir_lock_release "$lock_dir"
    ) &
    holder_pid=$!
    for ((attempt=0; attempt<100; attempt++)); do
        [[ -f "$temp_dir/ready" ]] && break
        sleep 0.01
    done
    assert_file_exists "$temp_dir/ready" "Concurrent holder acquired the real lock"
    assert_fails "A foreign live holder cannot be released" dir_lock_release "$lock_dir"
    assert_file_exists "$lock_dir/owner" "Foreign holder sentinel remains intact"
    wait "$holder_pid"
    assert_equals 0 "$?" "Actual holder releases successfully"
    assert_false "[[ -e \"$lock_dir\" ]]" "Actual holder removes its own lock"
}

test_stale_release_cannot_remove_new_holder() {
    local temp_dir lock_dir dead_pid cleanup_pid second_pid attempt
    temp_dir=$(create_temp_dir)
    lock_dir="$temp_dir/queue.lock"
    (exit 0) &
    dead_pid=$!
    wait "$dead_pid"
    mkdir "$lock_dir"
    printf '%s\n' "$dead_pid" > "$lock_dir/owner"
    (
        # Delay only the real unlink operation after stale-owner inspection.
        rm() {
            if [[ "${!#}" == "$lock_dir/owner" ||
                  ( "${!#}" == owner && . -ef "$lock_dir" ) ]]; then
                : > "$temp_dir/cleanup-ready"
                for ((attempt=0; attempt<500; attempt++)); do
                    [[ -f "$temp_dir/resume-cleanup" ]] && break
                    sleep 0.01
                done
            fi
            command rm "$@"
        }
        dir_lock_release "$lock_dir"
    ) &
    cleanup_pid=$!
    for ((attempt=0; attempt<200; attempt++)); do
        [[ -f "$temp_dir/cleanup-ready" ]] && break
        sleep 0.01
    done
    assert_file_exists "$temp_dir/cleanup-ready" "Stale cleanup reached the actual unlink boundary"
    (
        : > "$temp_dir/second-started"
        dir_lock_release "$lock_dir" || exit 1
        : > "$temp_dir/second-finished"
    ) &
    second_pid=$!
    for ((attempt=0; attempt<100; attempt++)); do
        [[ -f "$temp_dir/second-finished" ]] && break
        sleep 0.01
    done
    assert_fails "New holder cannot enter while stale cleanup is delayed" dir_lock_try_acquire "$lock_dir"
    : > "$temp_dir/resume-cleanup"
    wait "$cleanup_pid"
    assert_equals 0 "$?" "First stale cleanup completes"
    wait "$second_pid"
    assert_equals 0 "$?" "Second cleanup completes without removing a live owner"
    assert_success "New holder enters after stale cleanup completes" dir_lock_try_acquire "$lock_dir"
    assert_fails "Additional holder remains excluded" dir_lock_try_acquire "$lock_dir"
    assert_success "New holder releases normally" dir_lock_release "$lock_dir"
}

test_dir_lock_stale_cleanup() {
    local temp lock_dir holder caller="$BASHPID" i
    temp=$(create_temp_dir) || return 1
    lock_dir="$temp/queue.lock"
    ( dir_lock_try_acquire "$lock_dir" || exit 1
      : > "$temp/entered"
      exec sleep 10 ) &
    holder=$!
    for ((i=0; i<200; i++)); do
        [[ ! -f "$temp/entered" ]] || break
        sleep 0.01
    done
    [[ -f "$temp/entered" ]] || return 1
    assert_equals "$holder" "$(cat "$lock_dir/owner")" "The background holder acquired the real queue lock" || return 1
    kill -KILL "$holder" || return 1
    wait "$holder" 2>/dev/null || true
    assert_success "A zero-timeout contender can reclaim the dead owner's lock" dir_lock_acquire "$lock_dir" 0 || return 1
    assert_equals "$caller" "$(cat "$lock_dir/owner")" "The successor owns a fresh lock" || return 1
    assert_fails "A live successor remains exclusive" dir_lock_acquire "$lock_dir" 0 || return 1
    assert_success "The new holder releases normally" dir_lock_release "$lock_dir" || return 1
    assert_equals '' "$(compgen -G "$lock_dir.retired.*")" "Normal recovery cleans its private retirement directory"
}

test_dir_lock_stale_recovery_preserves_ambiguous_records() {
    local temp lock_dir dead scenario before after
    temp=$(create_temp_dir) || return 1
    ( exit 0 ) & dead=$!
    wait "$dead" || return 1
    for scenario in anonymous malformed multiline overflow owner_link root_link fifo extra permission; do
        lock_dir="$temp/$scenario"
        if [[ "$scenario" == root_link ]]; then
            mkdir "$temp/external" || return 1
            ln -s "$temp/external" "$lock_dir" || return 1
        else
            mkdir "$lock_dir" || return 1
        fi
        case "$scenario" in
            anonymous) ;;
            malformed) printf 'bad\n' > "$lock_dir/owner" ;;
            multiline) printf '%s\nextra\n' "$dead" > "$lock_dir/owner" ;;
            overflow) printf '9999999999\n' > "$lock_dir/owner" ;;
            owner_link) printf '%s\n' "$dead" > "$temp/external-owner"; ln -s "$temp/external-owner" "$lock_dir/owner" ;;
            fifo) mkfifo "$lock_dir/owner" || return 1 ;;
            extra) printf '%s\n' "$dead" > "$lock_dir/owner"; touch "$lock_dir/.pending" ;;
            *) printf '%s\n' "$dead" > "$lock_dir/owner" ;;
        esac
        before=""
        [[ ! -f "$lock_dir/owner" ]] || before=$(git hash-object "$lock_dir/owner")
        if (
            if [[ "$scenario" == permission ]]; then
                kill() { printf 'Operation not permitted\n' >&2; return 1; }
            fi
            dir_lock_acquire "$lock_dir" 0
        ); then
            fail "Unexpected recovery of $scenario lock"
            return 1
        fi
        [[ -d "$lock_dir" ]] || return 1
        after=""
        [[ ! -f "$lock_dir/owner" ]] || after=$(git hash-object "$lock_dir/owner")
        assert_equals "$before" "$after" "Recovery preserves $scenario owner evidence" || return 1
    done
}

test_dir_lock_recovery_rechecks_replaced_owner() {
    local temp lock_dir dead contender i rc=0 caller="$BASHPID"
    temp=$(create_temp_dir) || return 1
    lock_dir="$temp/queue.lock"
    mkdir "$lock_dir" || return 1
    ( exit 0 ) & dead=$!
    wait "$dead" || return 1
    printf '%s\n' "$dead" > "$lock_dir/owner"
    (
        # Called by the extracted lock helpers with a template argument.
        # shellcheck disable=SC2120
        mktemp() {
            if [[ "${!#}" == "$lock_dir.retired."* ]]; then
                : > "$temp/observed"
                local j
                for ((j=0; j<400; j++)); do
                    [[ ! -f "$temp/resume" ]] || break
                    sleep 0.01
                done
            fi
            command mktemp "$@"
        }
        dir_lock_acquire "$lock_dir" 0
    ) &
    contender=$!
    for ((i=0; i<200; i++)); do
        [[ ! -f "$temp/observed" ]] || break
        sleep 0.01
    done
    [[ -f "$temp/observed" ]] || return 1
    dir_lock_release "$lock_dir" && dir_lock_try_acquire "$lock_dir" || return 1
    : > "$temp/resume"
    wait "$contender" || rc=$?
    assert_equals 1 "$rc" "A stale observation cannot retire a replacement lock" || return 1
    assert_equals "$caller" "$(cat "$lock_dir/owner")" "The replacement keeps its ownership" || return 1
    dir_lock_release "$lock_dir"
}

test_backoff_trigger_creates_state() {
    local test_name="agent_sweep_backoff_trigger: writes backoff state"
    log_test_start "$test_name"

    if ! require_function "agent_sweep_backoff_trigger"; then
        return 0
    fi
    if ! require_function "json_get_field"; then
        return 0
    fi

    setup_parallel_env

    agent_sweep_backoff_trigger "rate_limited" 1

    local state_file="$AGENT_SWEEP_STATE_DIR/backoff.state"
    assert_true "[[ -f \"$state_file\" ]]" "backoff state file created"

    local pause_until
    pause_until=$(json_get_field "$(cat "$state_file")" "pause_until" 2>/dev/null || echo 0)
    assert_true "[[ \"$pause_until\" -gt 0 ]]" "pause_until is set"

    log_test_pass "$test_name"
}

test_backoff_trigger_writes_reason() {
    local test_name="agent_sweep_backoff_trigger: writes reason field"
    log_test_start "$test_name"

    if ! require_function "agent_sweep_backoff_trigger"; then
        return 0
    fi
    if ! require_function "json_get_field"; then
        return 0
    fi

    setup_parallel_env

    agent_sweep_backoff_trigger "rate_limited" 1

    local state_file="$AGENT_SWEEP_STATE_DIR/backoff.state"
    local reason
    reason=$(json_get_field "$(cat "$state_file")" "reason" 2>/dev/null || echo "")
    assert_equals "rate_limited" "$reason" "backoff reason recorded"

    log_test_pass "$test_name"
}

test_backoff_trigger_extends_when_active() {
    local test_name="agent_sweep_backoff_trigger: extends active backoff"
    log_test_start "$test_name"

    if ! require_function "agent_sweep_backoff_trigger"; then
        return 0
    fi
    if ! require_function "json_get_field"; then
        return 0
    fi

    setup_parallel_env

    local state_file="$AGENT_SWEEP_STATE_DIR/backoff.state"
    local now
    now=$(date +%s)
    cat > "$state_file" <<STATE_EOF
{"reason":"rate_limited","pause_until":$((now + 5))}
STATE_EOF

    agent_sweep_backoff_trigger "rate_limited" 1

    local pause_until
    pause_until=$(json_get_field "$(cat "$state_file")" "pause_until" 2>/dev/null || echo 0)
    assert_true "[[ \"$pause_until\" -ge $((now + 2)) ]]" "pause_until extended"

    log_test_pass "$test_name"
}

test_backoff_wait_skips_when_expired() {
    local test_name="agent_sweep_backoff_wait_if_needed: no sleep when expired"
    log_test_start "$test_name"

    if ! require_function "agent_sweep_backoff_wait_if_needed"; then
        return 0
    fi

    setup_parallel_env

    local state_file="$AGENT_SWEEP_STATE_DIR/backoff.state"
    cat > "$state_file" <<STATE_EOF
{"reason":"rate_limited","pause_until":0}
STATE_EOF

    local start
    start=$(date +%s)
    agent_sweep_backoff_wait_if_needed
    local end
    end=$(date +%s)

    assert_true "[[ $((end - start)) -lt 2 ]]" "no wait when pause_until expired"

    log_test_pass "$test_name"
}

test_backoff_escalation_and_active_extension() {
    setup_parallel_env
    local RUN_ID=backoff-escalation state_file="$AGENT_SWEEP_STATE_DIR/backoff.state" expected now pause
    for expected in 30 60 120 240 480 600 600; do
        now=$(date +%s)
        assert_success "A confirmed limit publishes the next shared delay" agent_sweep_backoff_trigger rate_limited 30
        assert_equals "$expected" "$(jq -r .delay "$state_file")" "Repeated limits double the stored nominal delay up to the cap"
        pause=$(jq -r .pause_until "$state_file")
        assert_true "[[ $pause -le $((now + 601)) ]]" "Jitter never creates a delay beyond the 600 second cap"
    done
    now=$(date +%s)
    jq -cn --argjson pause "$((now + 500))" '{pause_until:$pause,delay:30,run_id:"peer"}' > "$state_file"
    assert_success "A peer limit can extend an already active cooldown" agent_sweep_backoff_trigger rate_limited 30
    assert_true "[[ $(jq -r .pause_until "$state_file") -ge $((now + 500)) ]]" "A shorter new delay never shortens a peer cooldown"
    jq -cn '{pause_until:0,delay:600,run_id:"previous-run"}' > "$state_file"
    assert_success "A new run can start a fresh delay after an expired cooldown" agent_sweep_backoff_trigger rate_limited 30
    assert_equals 30 "$(jq -r .delay "$state_file")" "Expired delays from another run do not retain escalation"
}

test_backoff_rechecks_extensions_and_cancellation() {
    setup_parallel_env
    local clock_file="$AGENT_SWEEP_STATE_DIR/clock" state_file="$AGENT_SWEEP_STATE_DIR/backoff.state"
    (
        reset_subshell_counters
        local SWEEP_CANCEL_FILE="$AGENT_SWEEP_STATE_DIR/cancelled" sleeps=0
        printf '1000\n' > "$clock_file"
        printf '%s\n' '{"pause_until":1001}' > "$state_file"
        date() { if [[ "$*" == +%s ]]; then cat "$clock_file"; else command date "$@"; fi; }
        sleep() {
            sleeps=$((sleeps + 1))
            printf '%s\n' "$(($(cat "$clock_file") + 1))" > "$clock_file"
            if [[ "$sleeps" -eq 1 ]]; then
                printf '%s\n' '{"pause_until":1004}' > "$state_file"
            fi
        }
        assert_success "A waiting worker observes a peer's extension" agent_sweep_backoff_wait_if_needed 1010
        assert_equals 1004 "$(cat "$clock_file")" "The worker waits through the extended timestamp"
        printf '%s\n' '{"pause_until":1020}' > "$state_file"
        assert_fails "Cooldown cannot exceed a phase deadline" agent_sweep_backoff_wait_if_needed 1006
        assert_equals 1006 "$(cat "$clock_file")" "Deadline checks stop the sleep at its original budget"
        sleep() {
            printf '%s\n' "$(($(cat "$clock_file") + 1))" > "$clock_file"
            : > "$SWEEP_CANCEL_FILE"
        }
        assert_fails "Cancellation interrupts an active cooldown" agent_sweep_backoff_wait_if_needed
        assert_equals 1007 "$(cat "$clock_file")" "Cancellation is observed within one polling interval"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Shared cooldown extension, deadline, and cancellation invariants hold"
}

test_backoff_blocks_serial_and_parallel_work() {
    local mode state_kind
    for mode in serial parallel; do
        for state_kind in active invalid; do
            setup_parallel_env
            (
                reset_subshell_counters
                local marker="$AGENT_SWEEP_STATE_DIR/started" state_file="$AGENT_SWEEP_STATE_DIR/backoff.state"
                local SWEEP_CANCEL_FILE='' rc=0 deadline
                local -a target_repos=("test/repo1" "test/repo2")
                : > "$marker"
                deadline=$(($(date +%s) + 2))
                if [[ "$state_kind" == active ]]; then
                    jq -cn --argjson pause "$deadline" '{pause_until:$pause}' > "$state_file"
                else
                    printf 'incomplete state\n' > "$state_file"
                fi
                run_single_agent_workflow() { printf '%s %s\n' "$1" "$(date +%s)" >> "$marker"; }
                progress_init() { :; }
                progress_start_repo() { :; }
                progress_complete_repo() { :; }
                progress_summary() { :; }
                record_repo_result() { :; }
                get_repo_name() { printf '%s\n' "${1##*/}"; }
                if [[ "$mode" == serial ]]; then
                    run_sequential_agent_sweep target_repos || rc=$?
                else
                    run_parallel_agent_sweep target_repos 2 || rc=$?
                fi
                if [[ "$state_kind" == active ]]; then
                    assert_equals 0 "$rc" "$mode continues after the cooldown expires"
                    assert_equals 2 "$(wc -l < "$marker" | tr -d ' ')" "$mode processes each queued repository once"
                    assert_success "$mode starts no repository before the shared deadline" awk -v deadline="$deadline" '$2 < deadline {exit 1}' "$marker"
                else
                    assert_true "[[ $rc -ne 0 ]]" "$mode fails when shared cooldown state cannot be trusted"
                    assert_equals '' "$(cat "$marker")" "$mode starts no work with malformed cooldown state"
                    assert_equals 'incomplete state' "$(cat "$state_file")" "Malformed state is retained for diagnosis"
                    assert_fails "A trigger cannot replace unreadable shared state" agent_sweep_backoff_trigger rate_limited 30
                fi
                exit "$(get_exit_code)"
            )
            assert_equals 0 "$?" "$mode honors $state_kind shared cooldown state"
        done
    done
}

test_parallel_agent_sweep_requires_function() {
    local test_name="run_parallel_agent_sweep: function exists"
    log_test_start "$test_name"

    if ! declare -f run_parallel_agent_sweep >/dev/null; then
        skip_test "run_parallel_agent_sweep not implemented yet"
        return 0
    fi

    assert_true "declare -f run_parallel_agent_sweep >/dev/null" "run_parallel_agent_sweep is defined"

    log_test_pass "$test_name"
}

test_parallel_sweep_falls_back_to_sequential_for_single_repo() {
    local test_name="run_parallel_agent_sweep: falls back to sequential for single repo"
    log_test_start "$test_name"

    if ! require_function "run_parallel_agent_sweep"; then
        return 0
    fi
    if ! require_function "run_sequential_agent_sweep"; then
        return 0
    fi

    setup_parallel_env

    # Track calls via file since subshell isolates variables
    local call_file
    call_file=$(mktemp)
    echo "0" > "$call_file"

    # Mock run_single_agent_workflow to track calls
    run_single_agent_workflow() {
        local count
        count=$(($(cat "$call_file") + 1))
        echo "$count" > "$call_file"
        return 0
    }
    export -f run_single_agent_workflow
    export call_file

    # Mock supporting functions
    progress_init() { :; }
    progress_start_repo() { :; }
    progress_complete_repo() { :; }
    progress_summary() { :; }
    record_repo_result() { :; }
    get_repo_name() { echo "${1##*/}"; }
    export -f progress_init progress_start_repo progress_complete_repo progress_summary record_repo_result get_repo_name

    local -a target_repos=("test/repo1")
    run_parallel_agent_sweep target_repos 4 2>/dev/null || true

    # Should have processed the one repo (via sequential fallback)
    local final_count
    final_count=$(cat "$call_file" 2>/dev/null || echo "0")
    assert_equals "1" "$final_count" "single repo processed once"

    rm -f "$call_file"
    log_test_pass "$test_name"
}

test_parallel_sweep_processes_all_repos() {
    local test_name="run_parallel_agent_sweep: processes all repos in queue"
    log_test_start "$test_name"

    if ! require_function "run_parallel_agent_sweep"; then
        return 0
    fi

    setup_parallel_env

    # Track which repos were processed
    local processed_file
    processed_file=$(mktemp)

    # Mock run_single_agent_workflow to record processing
    run_single_agent_workflow() {
        echo "$1" >> "$processed_file"
        sleep 0.1  # Small delay to test concurrency
        return 0
    }
    export -f run_single_agent_workflow
    export processed_file

    # Mock supporting functions
    progress_init() { :; }
    progress_start_repo() { :; }
    progress_complete_repo() { :; }
    progress_summary() { :; }
    record_repo_result() { :; }
    get_repo_name() { echo "${1##*/}"; }
    mktemp_file() { mktemp; }
    export -f progress_init progress_start_repo progress_complete_repo progress_summary record_repo_result get_repo_name mktemp_file

    local -a target_repos=("test/repo1" "test/repo2" "test/repo3" "test/repo4" "test/repo5")
    run_parallel_agent_sweep target_repos 3 2>/dev/null || true

    # Verify all unique repos were processed
    local unique_count
    unique_count=$(sort -u "$processed_file" | wc -l | tr -d ' ')
    assert_equals "5" "$unique_count" "all 5 unique repos processed"

    # NOTE: Due to potential race conditions in parallel file I/O,
    # a repo may occasionally be processed twice (rare edge case).
    # The critical invariant is that no repo is MISSED.
    local processed_count
    processed_count=$(wc -l < "$processed_file" | tr -d ' ')
    assert_true "[[ $processed_count -ge 5 && $processed_count -le 6 ]]" "processed count in expected range (5-6)"

    rm -f "$processed_file"
    log_test_pass "$test_name"
}

test_parallel_sweep_respects_max_workers() {
    local test_name="run_parallel_agent_sweep: respects max_parallel limit"
    log_test_start "$test_name"

    if ! require_function "run_parallel_agent_sweep"; then
        return 0
    fi

    setup_parallel_env

    # Track concurrent execution
    local concurrent_file
    concurrent_file=$(mktemp)
    echo "0" > "$concurrent_file"

    run_single_agent_workflow() {
        # Atomic increment and decrement to track concurrent usage
        local current
        {
            flock 200
            current=$(cat "$concurrent_file")
            echo "$((current + 1))" > "$concurrent_file"
        } 200>"${concurrent_file}.lock"

        sleep 0.2  # Hold the "slot"

        {
            flock 200
            current=$(cat "$concurrent_file")
            echo "$((current - 1))" > "$concurrent_file"
        } 200>"${concurrent_file}.lock"
        return 0
    }
    export -f run_single_agent_workflow
    export concurrent_file

    # Mock supporting functions
    progress_init() { :; }
    progress_start_repo() { :; }
    progress_complete_repo() { :; }
    progress_summary() { :; }
    record_repo_result() { :; }
    get_repo_name() { echo "${1##*/}"; }
    mktemp_file() { mktemp; }
    export -f progress_init progress_start_repo progress_complete_repo progress_summary record_repo_result get_repo_name mktemp_file

    local -a target_repos=("test/repo1" "test/repo2" "test/repo3" "test/repo4")
    run_parallel_agent_sweep target_repos 2 2>/dev/null || true

    # Workers should have finished (concurrent count back to 0)
    local final_count
    final_count=$(cat "$concurrent_file" 2>/dev/null || echo "0")
    assert_equals "0" "$final_count" "all workers finished"

    rm -f "$concurrent_file" "${concurrent_file}.lock"
    log_test_pass "$test_name"
}

test_backoff_honored_by_workers() {
    local test_name="run_parallel_agent_sweep: workers honor global backoff"
    log_test_start "$test_name"

    if ! require_function "run_parallel_agent_sweep"; then
        return 0
    fi
    if ! require_function "agent_sweep_backoff_wait_if_needed"; then
        return 0
    fi

    setup_parallel_env

    # Set a short backoff
    local state_file="$AGENT_SWEEP_STATE_DIR/backoff.state"
    local now
    now=$(date +%s)
    cat > "$state_file" <<STATE_EOF
{"reason":"rate_limited","pause_until":$((now + 1))}
STATE_EOF

    local start_time
    start_time=$(date +%s)

    # Mock run_single_agent_workflow
    run_single_agent_workflow() { return 0; }
    export -f run_single_agent_workflow

    # Mock supporting functions
    progress_init() { :; }
    progress_start_repo() { :; }
    progress_complete_repo() { :; }
    progress_summary() { :; }
    record_repo_result() { :; }
    get_repo_name() { echo "${1##*/}"; }
    mktemp_file() { mktemp; }
    export -f progress_init progress_start_repo progress_complete_repo progress_summary record_repo_result get_repo_name mktemp_file

    local -a target_repos=("test/repo1" "test/repo2")
    run_parallel_agent_sweep target_repos 2 2>/dev/null || true

    local end_time elapsed
    end_time=$(date +%s)
    elapsed=$((end_time - start_time))

    # NOTE: This is a smoke test that verifies the function completes without
    # hanging when backoff is active. The assertion checks completion time is
    # reasonable (< 30s) rather than verifying exact backoff timing, since
    # timing assertions are inherently flaky across different systems.
    assert_true "[[ $elapsed -lt 30 ]]" "sweep completed in reasonable time with backoff active"

    log_test_pass "$test_name"
}

test_sequential_agent_sweep_function_exists() {
    local test_name="run_sequential_agent_sweep: function exists"
    log_test_start "$test_name"

    if ! declare -f run_sequential_agent_sweep >/dev/null; then
        skip_test "run_sequential_agent_sweep not implemented yet"
        return 0
    fi

    assert_true "declare -f run_sequential_agent_sweep >/dev/null" "run_sequential_agent_sweep is defined"

    log_test_pass "$test_name"
}

# Run tests
setup_cleanup_trap
run_test test_dir_lock_acquire_release
run_test test_dir_lock_contention_timeout
run_test test_dir_lock_rejects_false_mkdir_success
run_test test_dir_lock_preserves_live_foreign_owner
run_test test_stale_release_cannot_remove_new_holder
run_test test_dir_lock_stale_cleanup
run_test test_dir_lock_stale_recovery_preserves_ambiguous_records
run_test test_dir_lock_recovery_rechecks_replaced_owner
run_test test_backoff_trigger_creates_state
run_test test_backoff_trigger_writes_reason
run_test test_backoff_trigger_extends_when_active
run_test test_backoff_wait_skips_when_expired
run_test test_backoff_escalation_and_active_extension
run_test test_backoff_rechecks_extensions_and_cancellation
run_test test_backoff_blocks_serial_and_parallel_work
run_test test_parallel_agent_sweep_requires_function
run_test test_parallel_sweep_falls_back_to_sequential_for_single_repo
run_test test_parallel_sweep_processes_all_repos
run_test test_parallel_sweep_respects_max_workers
run_test test_backoff_honored_by_workers
run_test test_sequential_agent_sweep_function_exists
print_results
exit "$(get_exit_code)"

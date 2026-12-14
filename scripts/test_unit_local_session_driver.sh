#!/usr/bin/env bash
#
# Unit tests: Local session driver (bd-ctzj)
#
# Tests the generated runner against a controlled Claude/tmux boundary and,
# when available, native tmux lifecycle behavior.
#
# Functions tested:
# - local_driver_session_alive(): Check session status
# - local_driver_stop_session(): Stop session
# - local_driver_list_sessions(): List all sessions
# - local_driver_get_session_state(): Get session state
# - local_driver_send_to_session(): Acknowledge and resume question answers
# - local_driver_interrupt_session(): Send Ctrl-C
#
# The controlled provider validates exact arguments, consumes finite stdin,
# and emits typed results; the production runner and queue functions execute.
#
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/test_framework.sh"

# Source required functions from ru
# Load the production functions; driver tests must not shadow their runtime.
source_ru_function "local_driver_session_alive"
source_ru_function "local_driver_stop_session"
source_ru_function "local_driver_list_sessions"
source_ru_function "local_driver_send_to_session"
source_ru_function "local_driver_interrupt_session"

source_ru_function "local_driver_get_session_state"
source_ru_function "local_driver_exit_receipt"
source_ru_function "local_driver_session_record"
source_ru_function "local_driver_owned_pane"
source_ru_function "local_driver_question_event"
source_ru_function "local_driver_question_prompt"
source_ru_function "local_driver_publish_turn"
source_ru_function "local_driver_publish_exit"
source_ru_function "local_driver_run_turns"
source_ru_function "local_driver_start_session"
source_ru_function "get_session_recent_output"
source_ru_function "get_session_log_path"
source_ru_function "session_has_result"
source_ru_function "session_has_error"
source_ru_function "detect_session_state_raw"
source_ru_function "calculate_output_velocity"
source_ru_function "get_last_output_time"
source_ru_function "detect_ask_user_question"
source_ru_function "extract_question_info"
source_ru_function "format_wait_info"
source_ru_function "detect_wait_reason"
source_ru_function "ensure_dir"
source_ru_function "_is_valid_var_name"
source_ru_function "_set_out_var"
source_ru_function "get_review_state_dir"
source_ru_function "get_questions_file"
source_ru_function "acquire_state_lock"
source_ru_function "release_state_lock"
source_ru_function "with_state_lock"
source_ru_function "write_json_atomic"
source_ru_function "normalize_questions_json"
source_ru_function "load_questions_queue"
source_ru_function "write_questions_queue"
source_ru_function "read_questions_queue_snapshot"
source_ru_function "queue_question_locked"
source_ru_function "update_question_in_queue_locked"
source_ru_function "question_group_members"
source_ru_function "queue_question"
source_ru_function "update_question_in_queue"
source_ru_function "mark_question_answered"
source_ru_function "mark_question_skipped"
source_ru_function "question_get_id"
source_ru_function "question_get_session_id"
source_ru_function "send_question_answer"

# Test session prefix - unique per test run to avoid conflicts
TEST_SESSION_PREFIX="ru-test-$$"

# Stubs for logging
log_error() { echo "ERROR: $*" >&2; }
log_verbose() { :; }
log_warn() { :; }
log_debug() { :; }

get_worktree_for_session() {
    [[ -n "${LOCAL_WORKTREE:-}" && "$1" == "${LOCAL_SESSION_NAME:-}" ]] || return 1
    printf '%s\n' "$LOCAL_WORKTREE"
}

# Helper: Create a simple test tmux session
# Args: session_name [command]
create_test_session() {
    local session_name="$1"
    local command="${2:-sleep 300}"

    tmux new-session -d -s "$session_name" "$command" 2>/dev/null
}

# Helper: Kill test session if exists
cleanup_test_session() {
    local session_name="$1"
    tmux kill-session -t "$session_name" 2>/dev/null || true
}

# Cleanup function for test suite - kill all test sessions
cleanup_all_test_sessions() {
    local sessions
    sessions=$(tmux list-sessions -F "#{session_name}" 2>/dev/null | grep "^${TEST_SESSION_PREFIX}" || true)
    for session in $sessions; do
        tmux kill-session -t "$session" 2>/dev/null || true
    done
}

# Ensure cleanup on exit
trap cleanup_all_test_sessions EXIT

#==============================================================================
# Tests: local_driver_session_alive
#==============================================================================

test_session_alive_returns_true_for_existing() {
    local test_name="local_driver_session_alive: returns 0 for existing session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-alive-1"
    cleanup_test_session "$session"

    create_test_session "$session"

    if local_driver_session_alive "$session"; then
        pass "returns 0 for existing session"
    else
        fail "returns 0 for existing session" "expected 0" "$?"
    fi

    cleanup_test_session "$session"
    log_test_pass "$test_name"
}

test_session_alive_returns_false_for_nonexistent() {
    local test_name="local_driver_session_alive: returns 1 for nonexistent session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-nonexistent"
    cleanup_test_session "$session"  # Ensure it doesn't exist

    if local_driver_session_alive "$session"; then
        fail "returns 1 for nonexistent session" "expected 1" "0"
    else
        pass "returns 1 for nonexistent session"
    fi

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: local_driver_stop_session
#==============================================================================

test_stop_session_kills_existing() {
    local test_name="local_driver_stop_session: kills existing session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-stop-1"
    cleanup_test_session "$session"

    create_test_session "$session"

    # Verify session exists
    assert_true "tmux has-session -t '$session' 2>/dev/null" "session exists before stop"

    # Stop the session
    local_driver_stop_session "$session"

    # Verify session is gone
    if tmux has-session -t "$session" 2>/dev/null; then
        fail "session stopped" "session should not exist" "session still exists"
    else
        pass "session stopped"
    fi

    log_test_pass "$test_name"
}

test_stop_session_handles_nonexistent() {
    local test_name="local_driver_stop_session: handles nonexistent gracefully"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-stop-nonexistent"
    cleanup_test_session "$session"  # Ensure it doesn't exist

    # Should not error
    local_driver_stop_session "$session"
    local rc=$?

    assert_equals "0" "$rc" "returns 0 for nonexistent session"

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: local_driver_list_sessions
#==============================================================================

test_list_sessions_finds_ru_prefixed() {
    local test_name="local_driver_list_sessions: finds ru- prefixed sessions"
    log_test_start "$test_name"

    # Create sessions with ru- prefix
    local session1="ru-${TEST_SESSION_PREFIX}-list-1"
    local session2="ru-${TEST_SESSION_PREFIX}-list-2"
    cleanup_test_session "$session1"
    cleanup_test_session "$session2"

    create_test_session "$session1"
    create_test_session "$session2"

    local sessions
    sessions=$(local_driver_list_sessions)

    assert_contains "$sessions" "$session1" "lists first session"
    assert_contains "$sessions" "$session2" "lists second session"

    cleanup_test_session "$session1"
    cleanup_test_session "$session2"
    log_test_pass "$test_name"
}

test_list_sessions_excludes_non_ru_prefixed() {
    local test_name="local_driver_list_sessions: excludes non-ru sessions"
    log_test_start "$test_name"

    # Create session without ru- prefix (use "test-" prefix instead)
    local session="test-$$-noru"
    cleanup_test_session "$session"

    create_test_session "$session"

    local sessions
    sessions=$(local_driver_list_sessions)

    if echo "$sessions" | grep -q "$session"; then
        fail "excludes non-ru session" "should not contain $session" "found $session"
    else
        pass "excludes non-ru session"
    fi

    cleanup_test_session "$session"
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: local_driver_get_session_state
#==============================================================================

test_get_state_dead_for_nonexistent() {
    local test_name="local_driver_get_session_state: returns dead for nonexistent"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-state-nonexistent"
    cleanup_test_session "$session"

    local state
    state=$(local_driver_get_session_state "$session")

    local state_value
    state_value=$(echo "$state" | jq -r '.state' 2>/dev/null)

    assert_equals "dead" "$state_value" "state is dead for nonexistent session"

    log_test_pass "$test_name"
}

test_get_state_for_running_session() {
    local test_name="local_driver_get_session_state: returns state for running session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-state-running"
    cleanup_test_session "$session"

    # Create session with a long-running process
    create_test_session "$session" "sleep 300"

    # Give tmux a moment to start the process
    sleep 0.2

    local state
    state=$(local_driver_get_session_state "$session")

    local state_value session_id
    state_value=$(echo "$state" | jq -r '.state' 2>/dev/null)
    session_id=$(echo "$state" | jq -r '.session_id' 2>/dev/null)

    assert_equals "$session" "$session_id" "session_id matches"
    # State should be either "generating" (process running) or "complete" (process done)
    # For our sleep command, it should be "generating"
    if [[ "$state_value" == "generating" || "$state_value" == "complete" ]]; then
        pass "state is valid"
    else
        fail "state is valid" "generating or complete" "$state_value"
    fi

    cleanup_test_session "$session"
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: local_driver_send_to_session
#==============================================================================

test_send_to_session_returns_error_for_nonexistent() {
    local test_name="local_driver_send_to_session: errors on nonexistent session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-send-nonexistent"
    cleanup_test_session "$session"

    local rc=0
    local_driver_send_to_session "$session" "test message" 2>/dev/null || rc=$?

    assert_equals "1" "$rc" "returns 1 for nonexistent session"

    log_test_pass "$test_name"
}

test_send_to_session_sends_to_existing() {
    local test_name="local_driver_send_to_session: sends to existing session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-send-existing"
    cleanup_test_session "$session"

    # Create session with cat to capture input
    create_test_session "$session" "cat"
    sleep 0.2

    local rc=0
    local_driver_send_to_session "$session" "test message" || rc=$?

    assert_not_equals "0" "$rc" "does not send answers to an unowned terminal session"

    cleanup_test_session "$session"
    log_test_pass "$test_name"
}

#==============================================================================
# Tests: local_driver_interrupt_session
#==============================================================================

test_interrupt_session_returns_error_for_nonexistent() {
    local test_name="local_driver_interrupt_session: errors on nonexistent session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-interrupt-nonexistent"
    cleanup_test_session "$session"

    local rc=0
    local_driver_interrupt_session "$session" 2>/dev/null || rc=$?

    assert_equals "1" "$rc" "returns 1 for nonexistent session"

    log_test_pass "$test_name"
}

test_interrupt_session_sends_ctrl_c() {
    local test_name="local_driver_interrupt_session: sends Ctrl-C to running session"
    log_test_start "$test_name"

    local session="${TEST_SESSION_PREFIX}-interrupt-running"
    cleanup_test_session "$session"

    # Create session with sleep command
    create_test_session "$session" "sleep 300"
    sleep 0.2

    local rc=0
    local_driver_interrupt_session "$session" || rc=$?

    assert_not_equals "0" "$rc" "does not interrupt an unowned terminal session"

    cleanup_test_session "$session"
    log_test_pass "$test_name"
}

#==============================================================================
# Print-mode protocol: real generated runner, controlled Claude/tmux boundary
#==============================================================================

LOCAL_ORIGINAL_PATH="$PATH"
LOCAL_FIXTURE_ROOTS=()

local_fixture_alive() {
    [[ -f "$LOCAL_TEST_ROOT/pid" && ! -f "$LOCAL_TEST_ROOT/ended" ]] || return 1
    local pid state
    pid=$(cat "$LOCAL_TEST_ROOT/pid")
    kill -0 "$pid" 2>/dev/null || return 1
    state=$(ps -o stat= -p "$pid" 2>/dev/null) || return 1
    [[ "$state" != *Z* ]]
}

local_fixture_tmux() {
    local operation="$1"; shift
    local target="" name="" cwd="" command="" format="" arg
    while [[ $# -gt 0 ]]; do
        arg="$1"; shift
        case "$arg" in
            -t) target="$1"; shift ;;
            -s) name="$1"; shift ;;
            -c) cwd="$1"; shift ;;
            -F) format="$1"; shift ;;
            -d|-p|-P) ;;
            *) command="$arg" ;;
        esac
    done
    local tmux_id='$42' pane_uid='%43'
    if [[ -f "$LOCAL_TEST_ROOT/replaced" ]]; then tmux_id='$99'; pane_uid='%100'; fi
    case "$operation" in
        new-session)
            local_fixture_alive && return 1
            [[ "$name" == "$LOCAL_SESSION_NAME" && "$cwd" == "$LOCAL_WORKTREE" ]] || return 1
            # Job control gives this fixture its own process group, including
            # the actual provider and tee children, without requiring setsid.
            set -m
            (cd "$cwd" && bash -c "$command"
                [[ "$LOCAL_TEST_MODE" != receipt_before_exit ]] || sleep 300
                printf 'ended\n' > "$LOCAL_TEST_ROOT/ended") \
                </dev/null > "$LOCAL_TEST_ROOT/terminal.log" 2>&1 &
            local pid=$!
            printf '%s\n' "$pid" > "$LOCAL_TEST_ROOT/pid"
            disown "$pid"
            set +m
            if [[ "$LOCAL_TEST_MODE" == malformed_identity ]]; then
                printf 'invalid|identity\n'
                return 0
            fi
            printf '%s|%s\n' "$tmux_id" "$pane_uid"
            ;;
        has-session)
            [[ "$target" == "=$LOCAL_SESSION_NAME" || "$target" == "$LOCAL_SESSION_NAME" ]] && local_fixture_alive
            ;;
        display-message)
            [[ "$target" == "$pane_uid" || "$target" == "$tmux_id" ]] && local_fixture_alive || return 1
            if [[ "$command" == '#{session_id}|#{session_name}' ]]; then
                if [[ -f "$LOCAL_TEST_ROOT/reused-id" ]]; then
                    printf '%s|unrelated-user-work\n' "$tmux_id"
                else
                    printf '%s|%s\n' "$tmux_id" "$LOCAL_SESSION_NAME"
                fi
                return 0
            fi
            printf '%s|%s|%s|0\n' "$tmux_id" "$LOCAL_SESSION_NAME" "$pane_uid"
            ;;
        list-sessions)
            local_fixture_alive || return 0
            if [[ "$format" == '#{session_id}' ]]; then printf '%s\n' "$tmux_id"; else printf '%s\n' "$LOCAL_SESSION_NAME"; fi
            ;;
        kill-session)
            printf '%s\n' "$target" >> "$LOCAL_TEST_ROOT/kill-targets"
            [[ "$target" == "$tmux_id" || "$target" == "=$LOCAL_SESSION_NAME" || "$target" == "$LOCAL_SESSION_NAME" ]] || return 1
            local_fixture_stop
            ;;
        send-keys)
            printf '%s\n' "$target|$command" >> "$LOCAL_TEST_ROOT/keystrokes"
            return 64
            ;;
        *) return 64 ;;
    esac
}

local_fixture_stop() {
    if [[ -f "${LOCAL_TEST_ROOT:-}/pid" ]]; then
        local pid
        pid=$(cat "$LOCAL_TEST_ROOT/pid")
        kill -TERM -- "-$pid" 2>/dev/null || true
        printf 'stopped\n' > "$LOCAL_TEST_ROOT/ended"
    fi
}

setup_local_protocol_fixture() {
    local_fixture_stop
    LOCAL_TEST_ROOT=$(create_temp_dir)
    LOCAL_FIXTURE_ROOTS+=("$LOCAL_TEST_ROOT")
    export LOCAL_TEST_ROOT LOCAL_TEST_MODE="$1"
    export LOCAL_WORKTREE="$LOCAL_TEST_ROOT/worktree with spaces"
    export LOCAL_SESSION_NAME="${TEST_SESSION_PREFIX}-protocol"
    export RU_STATE_DIR="$LOCAL_TEST_ROOT/state"
    mkdir -p "$LOCAL_TEST_ROOT/bin" "$LOCAL_WORKTREE" "$RU_STATE_DIR/review"
    export PATH="$LOCAL_TEST_ROOT/bin:$LOCAL_ORIGINAL_PATH"
    export LOADED_DRIVER=local
    # shellcheck disable=SC2034  # Read by extracted state-lock functions.
    STATE_LOCK_DIR=""
    # shellcheck disable=SC2034  # Read by extracted session_has_error.
    SESSION_ERROR_PATTERNS=(unauthorized 'connection refused' 'rate.limit' SIGSEGV 429)
    tmux() { local_fixture_tmux "$@"; }
    driver_get_session_state() { local_driver_get_session_state "$@"; }
    driver_send_to_session() { local_driver_send_to_session "$@"; }
    cat > "$LOCAL_TEST_ROOT/bin/claude" <<'PROVIDER'
#!/usr/bin/env bash
set -uo pipefail
turn=1
[[ ! -f "$LOCAL_TEST_ROOT/calls" ]] || turn=$(( $(cat "$LOCAL_TEST_ROOT/calls") + 1 ))
printf '%s\n' "$turn" > "$LOCAL_TEST_ROOT/calls"
jq -nc --args '$ARGS.positional' -- "$@" >> "$LOCAL_TEST_ROOT/argv.jsonl"
prompt=$(cat)
printf '%s\n' "$prompt" > "$LOCAL_TEST_ROOT/call-$turn.prompt"
provider_id=11111111-1111-4111-8111-111111111111
[[ "$#" -eq 4 || "$#" -eq 6 ]] || exit 79
[[ "$1" == -p && "$2" == --output-format && "$3" == stream-json && "$4" == --verbose ]] || exit 78
if [[ "$turn" -eq 1 ]]; then
    [[ "$#" -eq 4 ]] || exit 77
else
    [[ "$#" -eq 6 && "$5" == --resume && "$6" == "$provider_id" ]] || exit 76
fi
if [[ "$LOCAL_TEST_MODE" == quiet_resume && "$turn" -gt 1 ]]; then sleep 300; exit 1; fi
printf '{"type":"assistant","message":{"content":[{"type":"text","text":"Investigating unauthorized, connection refused, rate limit, SIGSEGV and issue #429."}]}}\n'
case "$LOCAL_TEST_MODE" in
    hung_provider) sleep 300; exit 1 ;;
    missing_result) exit 0 ;;
    error_result) printf '{"type":"result","subtype":"error_during_execution","is_error":true}\n'; exit 0 ;;
    exit42) printf '{"type":"result","subtype":"success","is_error":false}\n'; exit 42 ;;
    resumed_exit42) [[ "$turn" -eq 1 ]] || exit 42 ;;
    multiple_results|multiple_results_error|multiple_results_identity)
        earlier_id="$provider_id"
        [[ "$LOCAL_TEST_MODE" != multiple_results_identity ]] || earlier_id=22222222-2222-4222-8222-222222222222
        jq -nc --arg sid "$earlier_id" '{type:"result",subtype:"success",is_error:false,session_id:$sid}'
        printf '{"type":"system","subtype":"task_notification","status":"completed"}\n'
        if [[ "$LOCAL_TEST_MODE" == multiple_results_error ]]; then
            jq -nc --arg sid "$provider_id" '{type:"result",subtype:"error_during_execution",is_error:true,session_id:$sid}'
        fi
        ;;
esac
if [[ "$turn" -eq 1 || ( "$LOCAL_TEST_MODE" == two_questions && "$turn" -eq 2 ) ]]; then
    question_file=$(printf '%s\n' "$prompt" | sed -n 's/^Request path: //p' | tail -1)
    [[ -n "$question_file" ]] || exit 75
    attempt_dir="${question_file%/*}"
    question_turn="$turn"
    [[ "$LOCAL_TEST_MODE" != malformed_question ]] || question_turn=0
    jq -n --arg attempt_id "${attempt_dir##*/}" --argjson turn "$question_turn" \
        '{schema_version:1,attempt_id:$attempt_id,turn:$turn,question:"Should I fix the unauthorized timeout?",
          options:[{label:"Fix",description:"Repair the parser"},{label:"Skip",description:"Leave unchanged"}],recommended:"Fix"}' \
        > "$question_file"
    if [[ "$LOCAL_TEST_MODE" == symlink_question ]]; then
        mv -- "$question_file" "$LOCAL_TEST_ROOT/external-question.json"
        ln -s "$LOCAL_TEST_ROOT/external-question.json" "$question_file"
    fi
else
    printf '{"provider_completed":true}\n' > .ru/review-plan.json
    [[ "$LOCAL_TEST_MODE" != changed_provider_id ]] || provider_id=22222222-2222-4222-8222-222222222222
fi
jq -nc --arg sid "$provider_id" '{type:"result",subtype:"success",is_error:false,session_id:$sid}'
PROVIDER
    chmod +x "$LOCAL_TEST_ROOT/bin/claude"
}

wait_local_state() {
    local desired="$1" wanted_turn="${2:-}" deadline=$((SECONDS + 10)) state attempt turn
    while (( SECONDS <= deadline )); do
        state=$(local_driver_get_session_state "$LOCAL_SESSION_NAME" | jq -r .state)
        if [[ "$state" == "$desired" ]]; then
            [[ -n "$wanted_turn" ]] || return 0
            attempt=$(jq -r .attempt_dir "$LOCAL_WORKTREE/.ru/session.state")
            turn=$(jq -r .turn "$attempt/current.json" 2>/dev/null || true)
            [[ "$turn" != "$wanted_turn" ]] || return 0
        fi
        [[ "$state" != error && "$state" != dead ]] || return 1
        sleep 0.05
    done
    return 1
}

local_fixture_question() {
    local event wait_info
    event=$(get_session_recent_output "$LOCAL_SESSION_NAME") || return 1
    wait_info=$(detect_wait_reason "$LOCAL_SESSION_NAME" "$event" "$event") || return 1
    queue_question "$LOCAL_SESSION_NAME" "$wait_info" owner/repo || return 1
    load_questions_queue | jq -c '.[-1]'
}

test_local_dialogue_resumes_exact_provider() {
    setup_local_protocol_fixture two_questions
    local prompt answer first second code=0
    prompt=$(head -c 180000 /dev/zero | tr '\0' p)
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "$prompt" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state waiting 1 || return 1
    assert_equals "waiting" "$(detect_session_state_raw "$LOCAL_SESSION_NAME")" "a successful question turn waits instead of completing"
    assert_file_not_exists "$LOCAL_WORKTREE/.ru/session.exit" "question turns have no terminal exit receipt"
    first=$(local_fixture_question) || return 1
    assert_equals "Should I fix the unauthorized timeout?" "$(printf '%s' "$first" | jq -r .prompt)" "question reaches the shared queue"
    answer=$'Fix only the parser. Keep $HOME literal and $(touch should-not-exist).\nPreserve \'quotes\' and Unicode: café.'
    send_question_answer "$first" "$answer" || return 1
    wait_local_state waiting 2 || return 1
    send_question_answer "$first" "$answer" || return 1
    assert_equals 2 "$(cat "$LOCAL_TEST_ROOT/calls")" "an identical delivery retry reconciles its receipt without another turn"
    send_question_answer "$first" stale >/dev/null 2>&1 || code=$?
    assert_not_equals 0 "$code" "an old queued question cannot answer a later turn"
    second=$(local_fixture_question) || return 1
    send_question_answer "$second" "Skip the feature" || return 1
    wait_local_state complete || return 1
    assert_equals 3 "$(cat "$LOCAL_TEST_ROOT/calls")" "exactly two answers produce exactly two resumes"
    assert_equals 0 "$(cat "$LOCAL_WORKTREE/.ru/session.exit")" "final receipt records provider success"
    assert_equals "$answer" "$(sed '/^LOCAL REVIEW QUESTION TRANSPORT/,$d' "$LOCAL_TEST_ROOT/call-2.prompt")" "complete multiline answer reaches provider literally"
    assert_true "jq -es '.[0] == [\"-p\",\"--output-format\",\"stream-json\",\"--verbose\"] and all(.[1:][]; . == [\"-p\",\"--output-format\",\"stream-json\",\"--verbose\",\"--resume\",\"11111111-1111-4111-8111-111111111111\"])' '$LOCAL_TEST_ROOT/argv.jsonl' >/dev/null" "all followups resume the exact provider conversation"
    assert_true "[[ \$(wc -c < '$LOCAL_TEST_ROOT/call-1.prompt') -gt 180000 ]]" "large prompt is delivered through finite stdin"
    assert_file_not_exists "$LOCAL_TEST_ROOT/keystrokes" "no answers are sent as terminal keystrokes"
    assert_file_not_exists "$LOCAL_WORKTREE/should-not-exist" "answer text is not executed by the shell"
    local_fixture_stop
}

test_local_turn_failures_preserve_real_exit() {
    local mode expected actual
    for mode in missing_result error_result malformed_question symlink_question exit42 multiple_results_error multiple_results_identity; do
        setup_local_protocol_fixture "$mode"
        local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review the code" > "$LOCAL_TEST_ROOT/start.json" || return 1
        wait_local_state error || return 1
        expected=1
        [[ "$mode" != exit42 ]] || expected=42
        actual=$(cat "$LOCAL_WORKTREE/.ru/session.exit")
        assert_equals "$expected" "$actual" "$mode has a real failure receipt"
        assert_equals 1 "$(cat "$LOCAL_TEST_ROOT/calls")" "$mode cannot start a resume"
        assert_file_not_exists "$LOCAL_TEST_ROOT/keystrokes" "$mode does not inject terminal input"
        local_fixture_stop
    done
}

test_local_multiple_results_preserve_dialogue() {
    setup_local_protocol_fixture multiple_results
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state waiting || return 1
    assert_equals 2 "$(jq -s '[.[] | select(.type == "result")] | length' "$LOCAL_WORKTREE/.ru/session.log")" "a background followup may emit a second successful result"
    local_driver_send_to_session "$LOCAL_SESSION_NAME" "Fix" || return 1
    wait_local_state complete || return 1
    assert_equals 2 "$(cat "$LOCAL_TEST_ROOT/calls")" "multiple result events do not create extra resumes"
    assert_equals 0 "$(cat "$LOCAL_WORKTREE/.ru/session.exit")" "the final successful provider invocation completes"
    local_fixture_stop
}

test_local_terminal_receipt_binds_current_attempt() {
    local scenario mode attempt observed deadline expected_state expected_code
    for scenario in complete complete_live failed stale_waiting stale_generating missing_receipt mismatched_exit wrong_attempt wrong_turn wrong_phase wrong_current_attempt invalid symlink_receipt symlink_current symlink_exit; do
        mode=multiple_results
        [[ "$scenario" != failed ]] || mode=resumed_exit42
        [[ "$scenario" != complete_live ]] || mode=receipt_before_exit
        setup_local_protocol_fixture "$mode"
        local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
        wait_local_state waiting || return 1
        attempt=$(jq -r .attempt_dir "$LOCAL_WORKTREE/.ru/session.state")
        case "$scenario" in
            stale_waiting|stale_generating)
                [[ "$scenario" != stale_generating ]] ||
                    local_driver_publish_turn "$attempt" 2 generating 11111111-1111-4111-8111-111111111111 || return 1
                printf '0\n' > "$LOCAL_WORKTREE/.ru/session.exit"
                ;;
            *)
                local_driver_send_to_session "$LOCAL_SESSION_NAME" Fix || return 1
                deadline=$((SECONDS + 10))
                while [[ ! -f "$LOCAL_WORKTREE/.ru/session.exit" ]] ||
                      { [[ "$scenario" != complete_live ]] && local_fixture_alive; }; do
                    (( SECONDS <= deadline )) || return 1
                    sleep 0.05
                done
                assert_file_exists "$attempt/exit.json" "$scenario publishes an attempt-bound terminal receipt"
                case "$scenario" in
                    missing_receipt)
                        mv -- "$attempt/exit.json" "$LOCAL_TEST_ROOT/displaced-exit.json" || return 1
                        ;;
                    mismatched_exit) printf '42\n' > "$LOCAL_WORKTREE/.ru/session.exit" ;;
                    wrong_attempt)
                        jq '.attempt_id = "local-attempt.Other001"' "$attempt/exit.json" > "$attempt/changed.json" &&
                            mv -- "$attempt/changed.json" "$attempt/exit.json" || return 1
                        ;;
                    wrong_turn)
                        jq '.turn = 1' "$attempt/exit.json" > "$attempt/changed.json" &&
                            mv -- "$attempt/changed.json" "$attempt/exit.json" || return 1
                        ;;
                    wrong_phase)
                        local_driver_publish_turn "$attempt" 2 generating 11111111-1111-4111-8111-111111111111 || return 1
                        ;;
                    wrong_current_attempt)
                        jq '.attempt_id = "local-attempt.Other001"' "$attempt/current.json" > "$attempt/changed.json" &&
                            mv -- "$attempt/changed.json" "$attempt/current.json" || return 1
                        ;;
                    invalid) printf 'not-an-exit-code\n' > "$LOCAL_WORKTREE/.ru/session.exit" ;;
                    symlink_receipt)
                        mv -- "$attempt/exit.json" "$LOCAL_TEST_ROOT/displaced-exit.json" &&
                            ln -s "$LOCAL_TEST_ROOT/displaced-exit.json" "$attempt/exit.json" || return 1
                        ;;
                    symlink_current)
                        mv -- "$attempt/current.json" "$LOCAL_TEST_ROOT/displaced-current.json" &&
                            ln -s "$LOCAL_TEST_ROOT/displaced-current.json" "$attempt/current.json" || return 1
                        ;;
                    symlink_exit)
                        mv -- "$LOCAL_WORKTREE/.ru/session.exit" "$LOCAL_TEST_ROOT/displaced.exit" &&
                            ln -s "$LOCAL_TEST_ROOT/displaced.exit" "$LOCAL_WORKTREE/.ru/session.exit" || return 1
                        ;;
                esac
                ;;
        esac
        observed=$(local_driver_get_session_state "$LOCAL_SESSION_NAME") || return 1
        expected_state=error expected_code=null
        case "$scenario" in
            complete|complete_live) expected_state=complete expected_code=0 ;;
            failed) expected_code=42 ;;
        esac
        assert_equals "$expected_state" "$(printf '%s' "$observed" | jq -r .state)" "$scenario only accepts a result for the current attempt and phase"
        assert_equals "$expected_code" "$(printf '%s' "$observed" | jq -r .exit_code)" "$scenario never adopts an unbound exit code"
        if [[ "$scenario" == complete_live ]]; then
            assert_true local_fixture_alive "an owned pane may still be alive after publishing its valid terminal receipt"
        fi
        local_fixture_stop
    done
}

test_local_completion_during_ownership_observation() {
    local scenario observed race_attempt expected_state expected_reason mode
    for scenario in complete failed invalid stale_waiting stale_generating wrong_attempt changed_attempt replacement missing symlink symlink_attempt; do
        mode=multiple_results
        [[ "$scenario" != failed ]] || mode=resumed_exit42
        setup_local_protocol_fixture "$mode"
        local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
        wait_local_state waiting || return 1
        race_attempt=$(jq -r .attempt_dir "$LOCAL_WORKTREE/.ru/session.state")
        : > "$LOCAL_TEST_ROOT/finish-on-observation"
        tmux() {
            if [[ "$1" == display-message && -f "$LOCAL_TEST_ROOT/finish-on-observation" ]]; then
                # Hold the outer state query during its ownership observation.
                # The real runner then consumes an answer and exits before
                # that query can finish observing the original pane.
                mv -- "$LOCAL_TEST_ROOT/finish-on-observation" "$LOCAL_TEST_ROOT/finish-observed" || return 1
                case "$scenario" in
                    complete|failed|invalid|wrong_attempt|changed_attempt|symlink_attempt)
                        local_driver_send_to_session "$LOCAL_SESSION_NAME" Fix || return 1
                        local deadline=$((SECONDS + 10))
                        while local_fixture_alive; do
                            (( SECONDS <= deadline )) || return 1
                            sleep 0.05
                        done
                        [[ -f "$LOCAL_WORKTREE/.ru/session.exit" ]] || return 1
                        case "$scenario" in
                            invalid) printf 'not-an-exit-code\n' > "$LOCAL_WORKTREE/.ru/session.exit" ;;
                            wrong_attempt)
                                jq '.attempt_id = "local-attempt.Other001"' "$race_attempt/current.json" > "$race_attempt/changed.json" &&
                                    mv -- "$race_attempt/changed.json" "$race_attempt/current.json" || return 1
                                ;;
                            changed_attempt)
                                mkdir -p "$LOCAL_WORKTREE/.ru/local-attempt.Other001"
                                jq '.attempt_id = "local-attempt.Other001" | .attempt_dir = (.worktree + "/.ru/" + .attempt_id)' \
                                    "$LOCAL_WORKTREE/.ru/session.state" > "$LOCAL_TEST_ROOT/changed.state" &&
                                    mv -- "$LOCAL_TEST_ROOT/changed.state" "$LOCAL_WORKTREE/.ru/session.state" || return 1
                                ;;
                            symlink_attempt)
                                mv -- "$race_attempt" "$LOCAL_TEST_ROOT/displaced-attempt" &&
                                    ln -s "$LOCAL_TEST_ROOT/displaced-attempt" "$race_attempt" || return 1
                                ;;
                        esac
                        ;;
                    replacement)
                        : > "$LOCAL_TEST_ROOT/replaced"
                        printf '0\n' > "$LOCAL_WORKTREE/.ru/session.exit"
                        ;;
                    *)
                        local_fixture_stop
                        case "$scenario" in
                            stale_waiting|stale_generating)
                                [[ "$scenario" != stale_generating ]] ||
                                    local_driver_publish_turn "$race_attempt" 2 generating 11111111-1111-4111-8111-111111111111 || return 1
                                printf '0\n' > "$LOCAL_WORKTREE/.ru/session.exit"
                                ;;
                            symlink)
                                printf '0\n' > "$LOCAL_TEST_ROOT/stale.exit"
                                ln -s "$LOCAL_TEST_ROOT/stale.exit" "$LOCAL_WORKTREE/.ru/session.exit" || return 1
                                ;;
                        esac
                        ;;
                esac
                : > "$LOCAL_TEST_ROOT/finish-applied"
            fi
            local_fixture_tmux "$@"
        }
        observed=$(local_driver_get_session_state "$LOCAL_SESSION_NAME") || return 1
        assert_file_exists "$LOCAL_TEST_ROOT/finish-observed" "$scenario changes during the ownership observation"
        assert_file_exists "$LOCAL_TEST_ROOT/finish-applied" "$scenario completes the controlled observation boundary"
        expected_state=error
        [[ "$scenario" != complete ]] || expected_state=complete
        assert_equals "$expected_state" "$(printf '%s' "$observed" | jq -r .state)" "$scenario preserves the authoritative terminal state"
        case "$scenario" in
            complete|failed)
                expected_reason=0
                [[ "$scenario" != failed ]] || expected_reason=42
                assert_equals "$expected_reason" "$(printf '%s' "$observed" | jq -r .exit_code)" "$scenario preserves the actual provider exit code"
                assert_equals 2 "$(cat "$LOCAL_TEST_ROOT/calls")" "$scenario runs exactly one continuation"
                ;;
            *)
                expected_reason="owned session changed"
                [[ "$scenario" != invalid ]] || expected_reason="invalid provider exit code"
                assert_equals "$expected_reason" "$(printf '%s' "$observed" | jq -r .reason)" "$scenario cannot become a successful completion"
                ;;
        esac
        local_fixture_stop
    done
}

test_local_partial_launch_clears_prior_ownership() {
    setup_local_protocol_fixture malformed_identity
    # shellcheck disable=SC2034  # Read by extracted local launch/stop functions.
    REVIEW_LAUNCH_OWNED_SESSION="$LOCAL_SESSION_NAME"
    REVIEW_LAUNCH_OWNED_TMUX_ID='$999'
    local code=0
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || code=$?
    assert_not_equals 0 "$code" "malformed tmux identity refuses launch completion"
    assert_equals "" "$REVIEW_LAUNCH_OWNED_TMUX_ID" "partial launch cannot retain an earlier owned tmux ID"
    local_driver_stop_session "$LOCAL_SESSION_NAME" || return 1
    assert_equals "=$LOCAL_SESSION_NAME" "$(cat "$LOCAL_TEST_ROOT/kill-targets")" "cleanup does not target the stale session ID"
    assert_false local_fixture_alive "partial launch cleanup stops the new runner"
}

test_local_resumed_failure_and_identity_drift() {
    local mode code expected
    for mode in resumed_exit42 changed_provider_id; do
        setup_local_protocol_fixture "$mode"
        local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review the code" > "$LOCAL_TEST_ROOT/start.json" || return 1
        wait_local_state waiting || return 1
        local_driver_send_to_session "$LOCAL_SESSION_NAME" "Fix the parser" || return 1
        wait_local_state error || return 1
        expected=1
        [[ "$mode" != resumed_exit42 ]] || expected=42
        assert_equals "$expected" "$(cat "$LOCAL_WORKTREE/.ru/session.exit")" "$mode cannot adopt an earlier successful result"
        code=0
        local_driver_send_to_session "$LOCAL_SESSION_NAME" retry >/dev/null 2>&1 || code=$?
        assert_not_equals 0 "$code" "$mode refuses an unowned retry"
        assert_equals 2 "$(cat "$LOCAL_TEST_ROOT/calls")" "$mode performs exactly one resume"
        local_fixture_stop
    done
}

test_local_reply_ownership_and_duplicates() {
    setup_local_protocol_fixture question
    local first code=0 attempt original_state
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state waiting || return 1
    first=$(local_fixture_question) || return 1
    attempt=$(jq -r .attempt_dir "$LOCAL_WORKTREE/.ru/session.state")
    original_state=$(cat "$attempt/current.json")
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Duplicate" >/dev/null 2>&1 || code=$?
    assert_not_equals 0 "$code" "duplicate launch refuses the active logical session"
    assert_equals "" "$REVIEW_LAUNCH_OWNED_TMUX_ID" "rejected launch clears transient ownership"
    assert_equals "$original_state" "$(cat "$attempt/current.json")" "duplicate launch preserves the live question"
    printf 'replacement\n' > "$LOCAL_TEST_ROOT/replaced"
    code=0
    send_question_answer "$first" "Fix" >/dev/null 2>&1 || code=$?
    assert_not_equals 0 "$code" "replacement pane cannot receive the answer"
    assert_file_not_exists "$attempt/turn-1.reply.json" "refused replacement does not consume the question"
    local_driver_stop_session "$LOCAL_SESSION_NAME" || return 1
    assert_file_not_exists "$LOCAL_TEST_ROOT/kill-targets" "an absent original session never authorizes killing its replacement"
    assert_true local_fixture_alive "same-name replacement is not killed"
    local_fixture_stop
}

test_local_concurrent_answers_resume_once() {
    setup_local_protocol_fixture question
    local first pid_a pid_b rc_a rc_b attempt
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state waiting || return 1
    first=$(local_fixture_question) || return 1
    send_question_answer "$first" "First" >/dev/null 2>&1 & pid_a=$!
    send_question_answer "$first" "Second" >/dev/null 2>&1 & pid_b=$!
    rc_a=0; wait "$pid_a" || rc_a=$?
    rc_b=0; wait "$pid_b" || rc_b=$?
    assert_equals 1 "$(( (rc_a == 0) + (rc_b == 0) ))" "one concurrent answer is accepted"
    wait_local_state complete || return 1
    assert_equals 2 "$(cat "$LOCAL_TEST_ROOT/calls")" "concurrent replies start one continuation"
    attempt=$(jq -r .attempt_dir "$LOCAL_WORKTREE/.ru/session.state")
    assert_true "cmp -s '$attempt/turn-1.reply.json' '$attempt/turn-1.accepted.json'" "accepted answer is immutable"
    local_fixture_stop
}

test_local_reused_tmux_id_is_not_owned() {
    setup_local_protocol_fixture question
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state waiting || return 1
    printf 'reused\n' > "$LOCAL_TEST_ROOT/reused-id"
    local code=0
    local_driver_stop_session "$LOCAL_SESSION_NAME" || code=$?
    assert_not_equals 0 "$code" "a reused tmux ID with a different name is not confirmed stopped"
    assert_file_not_exists "$LOCAL_TEST_ROOT/kill-targets" "a restarted server cannot transfer shutdown ownership"
    assert_true local_fixture_alive "the unrelated session survives the refused stop"
    local_fixture_stop
}

test_local_provider_inactivity_and_resume_window() {
    setup_local_protocol_fixture hung_provider
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state generating || return 1
    local deadline=$((SECONDS + 10))
    while [[ ! -s "$LOCAL_WORKTREE/.ru/session.log" ]]; do
        (( SECONDS <= deadline )) || return 1
        sleep 0.05
    done
    touch -t 200001010000 "$LOCAL_WORKTREE/.ru/session.log"
    assert_equals stalled "$(detect_session_state_raw "$LOCAL_SESSION_NAME")" "a live provider with stale output still reaches stall recovery"
    assert_file_not_exists "$LOCAL_WORKTREE/.ru/session.exit" "an inactive provider has no fabricated exit receipt"
    local_driver_stop_session "$LOCAL_SESSION_NAME" || return 1

    setup_local_protocol_fixture quiet_resume
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state waiting || return 1
    touch -t 200001010000 "$LOCAL_WORKTREE/.ru/session.log"
    assert_equals waiting "$(detect_session_state_raw "$LOCAL_SESSION_NAME")" "human question waits do not become provider stalls"
    local_driver_send_to_session "$LOCAL_SESSION_NAME" "Fix" || return 1
    deadline=$((SECONDS + 10))
    while [[ "$(cat "$LOCAL_TEST_ROOT/calls")" != 2 ]]; do
        (( SECONDS <= deadline )) || return 1
        sleep 0.05
    done
    local state
    state=$(detect_session_state_raw "$LOCAL_SESSION_NAME")
    assert_true "[[ '$state' == generating || '$state' == thinking ]]" "a resumed provider receives a fresh inactivity window before emitting output"
    touch -t 200001010000 "$LOCAL_WORKTREE/.ru/session.log"
    assert_equals stalled "$(detect_session_state_raw "$LOCAL_SESSION_NAME")" "a resumed provider can still time out after inactivity"
    local_driver_stop_session "$LOCAL_SESSION_NAME" || return 1
}

test_local_error_words_are_data() {
    setup_local_protocol_fixture question
    local_driver_start_session "$LOCAL_WORKTREE" "$LOCAL_SESSION_NAME" "Review" > "$LOCAL_TEST_ROOT/start.json" || return 1
    wait_local_state waiting || return 1
    if session_has_error "$LOCAL_SESSION_NAME"; then
        fail "issue content is not a provider failure"
    else
        pass "issue content is not a provider failure"
    fi
    assert_equals waiting "$(detect_session_state_raw "$LOCAL_SESSION_NAME")" "typed question state survives error vocabulary"
    local_driver_stop_session "$LOCAL_SESSION_NAME" || return 1
    assert_false local_fixture_alive "cancellation stops the owned runner process group"
    local code=0
    local_driver_send_to_session "$LOCAL_SESSION_NAME" "late" >/dev/null 2>&1 || code=$?
    assert_not_equals 0 "$code" "cancelled review cannot start a new provider turn"
    assert_equals 1 "$(cat "$LOCAL_TEST_ROOT/calls")" "cancellation preserves completed provider evidence"
}

#==============================================================================
# Run Tests
#==============================================================================

log_suite_start "Unit Tests: Local Session Driver"

run_native_tmux_test test_session_alive_returns_true_for_existing
run_native_tmux_test test_session_alive_returns_false_for_nonexistent
run_native_tmux_test test_stop_session_kills_existing
run_native_tmux_test test_stop_session_handles_nonexistent
run_native_tmux_test test_list_sessions_finds_ru_prefixed
run_native_tmux_test test_list_sessions_excludes_non_ru_prefixed
run_native_tmux_test test_get_state_dead_for_nonexistent
run_native_tmux_test test_get_state_for_running_session
run_native_tmux_test test_send_to_session_returns_error_for_nonexistent
run_native_tmux_test test_send_to_session_sends_to_existing
run_native_tmux_test test_interrupt_session_returns_error_for_nonexistent
run_native_tmux_test test_interrupt_session_sends_ctrl_c

run_test test_local_dialogue_resumes_exact_provider
run_test test_local_turn_failures_preserve_real_exit
run_test test_local_multiple_results_preserve_dialogue
run_test test_local_terminal_receipt_binds_current_attempt
run_test test_local_completion_during_ownership_observation
run_test test_local_partial_launch_clears_prior_ownership
run_test test_local_resumed_failure_and_identity_drift
run_test test_local_reply_ownership_and_duplicates
run_test test_local_concurrent_answers_resume_once
run_test test_local_reused_tmux_id_is_not_owned
run_test test_local_provider_inactivity_and_resume_window
run_test test_local_error_words_are_data
local_fixture_stop

print_results
exit "$(get_exit_code)"

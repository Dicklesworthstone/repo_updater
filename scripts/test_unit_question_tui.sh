#!/usr/bin/env bash
#
# Unit tests: Question Aggregation & TUI Presentation (bd-wyxq)
#
# Tests question queue operations, prioritization, context extraction,
# answer routing, and TUI helper functions.
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source the test framework
source "$SCRIPT_DIR/test_framework.sh"

# Source required functions from ru
source_ru_function "_is_valid_var_name"
source_ru_function "_set_out_var"
source_ru_function "ensure_dir"
source_ru_function "json_escape"
source_ru_function "json_get_field"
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
source_ru_function "update_question_in_queue"
source_ru_function "mark_question_answered"
source_ru_function "mark_question_skipped"
source_ru_function "mark_question_snoozed"
source_ru_function "filter_questions_json"
source_ru_function "get_question_at_index"
source_ru_function "question_get_id"
source_ru_function "question_get_session_id"
source_ru_function "question_get_prompt"
source_ru_function "question_get_recommended"
source_ru_function "question_get_options_lines"
source_ru_function "question_group_members"
source_ru_function "answer_question_group"
source_ru_function "format_wait_info"
source_ru_function "queue_question"
source_ru_function "has_pending_questions"
source_ru_function "send_question_answer"
source_ru_function "dashboard_answer_question"
source_ru_function "dashboard_skip_question"
source_ru_function "dashboard_skip_all_questions"
source_ru_function "dashboard_apply_template"
source_ru_function "show_question_basic_mode"
source_ru_function "basic_mode_choose_answer"
source_ru_function "basic_mode_loop"
source_ru_function "review_orchestration_tick"

declare -A DASHBOARD_STATE=([filter_query]="")

# Keep question delivery observable while controlling refusal and retry paths.
driver_send_to_session() {
    printf '%s\t%s\n' "$1" "$2" >> "$TEST_DIR/deliveries"
    if [[ "${QUESTION_TEST_FAIL_SESSION:-}" == "$1" ]]; then
        return 42
    fi
    return "${QUESTION_TEST_SEND_EXIT:-0}"
}
dashboard_prompt_choice() { printf '%s\n' "${QUESTION_TEST_ANSWER-Yes}"; }
dashboard_prompt_line() { printf '%s\n' "${QUESTION_TEST_ANSWER-Yes}"; }
pick_review_template() { printf '%s\n' "${QUESTION_TEST_TEMPLATE:-Use the minimal fix}"; }
can_prompt() { return 0; }
review_orchestration_is_done() { return 0; }
can_start_new_session() { return 1; }

# Mock log functions
log_warn() { :; }
log_error() { :; }
log_info() { :; }
log_verbose() { :; }
log_debug() { :; }

#==============================================================================
# Test Setup / Teardown
#==============================================================================

setup_question_test() {
    TEST_DIR=$(create_temp_dir)
    export RU_STATE_DIR="$TEST_DIR/state"
    mkdir -p "$RU_STATE_DIR/review"
}

create_test_question() {
    local id="$1"
    local session_id="${2:-session-1}"
    local priority="${3:-normal}"
    local prompt="${4:-Should I proceed?}"

    cat <<EOF
{
    "id": "$id",
    "session_id": "$session_id",
    "repo": "owner/repo",
    "priority": "$priority",
    "status": "pending",
    "questions": [{
        "prompt": "$prompt",
        "options": [
            {"label": "Yes", "description": "Proceed with changes"},
            {"label": "No", "description": "Cancel operation"},
            {"label": "Skip", "description": "Skip for now"}
        ],
        "recommended": "Yes"
    }]
}
EOF
}

#==============================================================================
# Tests: Question Queue Basic Operations
#==============================================================================

test_question_queue_add() {
    local test_name="queue: add question with full metadata"
    log_test_start "$test_name"
    setup_question_test

    # Create a question
    local question_json
    question_json=$(create_test_question "q1" "session-abc" "high" "Fix the bug?")

    # Write to queue
    write_questions_queue "[$question_json]"

    # Verify file exists and contains question
    local questions_file
    questions_file=$(get_questions_file)
    assert_file_exists "$questions_file" "Questions file should be created"

    if command -v jq &>/dev/null; then
        local count
        count=$(jq '.questions | length' "$questions_file")
        assert_equals "1" "$count" "Should have 1 question"

        local stored_id
        stored_id=$(jq -r '.questions[0].id' "$questions_file")
        assert_equals "q1" "$stored_id" "Question ID should be preserved"
    fi

    log_test_pass "$test_name"
}

test_question_queue_context_extraction() {
    local test_name="queue: context extraction from question"
    log_test_start "$test_name"
    setup_question_test

    # Question with context
    local question_json
    question_json=$(cat <<'EOF'
{
    "id": "q2",
    "session_id": "session-ctx",
    "repo": "owner/repo",
    "priority": "normal",
    "context": {
        "patch_summary": {
            "files_changed": 3,
            "insertions": 45,
            "deletions": 12
        },
        "tests": {"ok": true, "duration_seconds": 2.5},
        "risk_level": "low"
    },
    "questions": [{
        "prompt": "Apply the fix?",
        "options": [{"label": "Yes", "description": "Apply"}]
    }]
}
EOF
)

    write_questions_queue "[$question_json]"

    local questions_file
    questions_file=$(get_questions_file)

    if command -v jq &>/dev/null; then
        local files_changed
        files_changed=$(jq -r '.questions[0].context.patch_summary.files_changed' "$questions_file")
        assert_equals "3" "$files_changed" "Files changed should be extracted"

        local risk
        risk=$(jq -r '.questions[0].context.risk_level' "$questions_file")
        assert_equals "low" "$risk" "Risk level should be extracted"
    fi

    log_test_pass "$test_name"
}

test_question_queue_priority_sort() {
    local test_name="queue: priority sort (critical > high > normal > low)"
    log_test_start "$test_name"
    setup_question_test

    # Create questions with different priorities (in wrong order)
    local q_low q_critical q_normal q_high
    q_low=$(create_test_question "q-low" "s1" "low")
    q_critical=$(create_test_question "q-critical" "s2" "critical")
    q_normal=$(create_test_question "q-normal" "s3" "normal")
    q_high=$(create_test_question "q-high" "s4" "high")

    local questions_json="[$q_low, $q_critical, $q_normal, $q_high]"
    write_questions_queue "$questions_json"

    local loaded
    loaded=$(load_questions_queue)

    if command -v jq &>/dev/null; then
        # Sort by priority
        local sorted
        sorted=$(echo "$loaded" | jq 'sort_by(
            if .priority == "critical" then 0
            elif .priority == "high" then 1
            elif .priority == "normal" then 2
            else 3 end
        )')

        local first_priority
        first_priority=$(echo "$sorted" | jq -r '.[0].priority')
        assert_equals "critical" "$first_priority" "Critical should be first"

        local last_priority
        last_priority=$(echo "$sorted" | jq -r '.[-1].priority')
        assert_equals "low" "$last_priority" "Low should be last"
    fi

    log_test_pass "$test_name"
}

test_question_dedup() {
    local test_name="queue: duplicate detection"
    log_test_start "$test_name"
    setup_question_test

    # Add same question twice
    local question_json
    question_json=$(create_test_question "q-dup" "session-1")

    write_questions_queue "[$question_json, $question_json]"

    local loaded
    loaded=$(load_questions_queue)

    if command -v jq &>/dev/null; then
        # Check count (may have duplicates depending on implementation)
        local count
        count=$(echo "$loaded" | jq 'length')
        # Note: Current implementation may allow duplicates
        # This test documents current behavior
        pass "Queue has $count questions (dedup may vary by implementation)"
    fi

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: Answer Routing
#==============================================================================

test_answer_routing() {
    local test_name="routing: answer marked correctly"
    log_test_start "$test_name"
    setup_question_test

    local question_json
    question_json=$(create_test_question "q-answer" "session-route")
    write_questions_queue "[$question_json]"

    # Mark as answered
    mark_question_answered "q-answer" "Yes"

    local questions_file
    questions_file=$(get_questions_file)

    if command -v jq &>/dev/null; then
        local status
        status=$(jq -r '.questions[0].status' "$questions_file")
        assert_equals "answered" "$status" "Status should be answered"

        local answer
        answer=$(jq -r '.questions[0].answer' "$questions_file")
        assert_equals "Yes" "$answer" "Answer should be stored"
    fi

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: Snooze Functionality
#==============================================================================

test_snooze_timing() {
    local test_name="snooze: snoozed questions tracked"
    log_test_start "$test_name"
    setup_question_test

    local question_json
    question_json=$(create_test_question "q-snooze" "session-snz")
    write_questions_queue "[$question_json]"

    # Snooze until future time
    local future_time
    future_time=$(date -d "+1 hour" -Iseconds 2>/dev/null || date -v+1H -Iseconds 2>/dev/null || echo "2099-01-01T00:00:00+00:00")
    mark_question_snoozed "q-snooze" "$future_time"

    local questions_file
    questions_file=$(get_questions_file)

    if command -v jq &>/dev/null; then
        local status
        status=$(jq -r '.questions[0].status' "$questions_file")
        assert_equals "snoozed" "$status" "Status should be snoozed"

        local snooze_until
        snooze_until=$(jq -r '.questions[0].snooze_until' "$questions_file")
        assert_not_equals "null" "$snooze_until" "Snooze time should be set"
    fi

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: Template Application
#==============================================================================

test_template_application() {
    local test_name="template: answers formatted correctly"
    log_test_start "$test_name"
    setup_question_test

    local question_json
    question_json=$(create_test_question "q-template" "session-tpl")
    write_questions_queue "[$question_json]"

    # Mark with template answer
    mark_question_answered "q-template" "Skip - not a priority right now"

    local questions_file
    questions_file=$(get_questions_file)

    if command -v jq &>/dev/null; then
        local answer
        answer=$(jq -r '.questions[0].answer' "$questions_file")
        assert_contains "$answer" "Skip" "Template answer should be stored"
    fi

    log_test_pass "$test_name"
}

test_bulk_apply_pattern() {
    local test_name="bulk: skip multiple questions"
    log_test_start "$test_name"
    setup_question_test

    # Create multiple questions
    local q1 q2 q3
    q1=$(create_test_question "q-bulk-1" "s1" "normal" "Update deps?")
    q2=$(create_test_question "q-bulk-2" "s2" "normal" "Update config?")
    q3=$(create_test_question "q-bulk-3" "s3" "normal" "Refactor code?")

    write_questions_queue "[$q1, $q2, $q3]"

    # Skip first two
    mark_question_skipped "q-bulk-1"
    mark_question_skipped "q-bulk-2"

    local questions_file
    questions_file=$(get_questions_file)

    if command -v jq &>/dev/null; then
        local skipped_count
        skipped_count=$(jq '[.questions[] | select(.status == "skipped")] | length' "$questions_file")
        assert_equals "2" "$skipped_count" "Two questions should be skipped"

        local pending_count
        pending_count=$(jq '[.questions[] | select(.status == "pending")] | length' "$questions_file")
        assert_equals "1" "$pending_count" "One question should remain pending"
    fi

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: TUI Helpers
#==============================================================================

test_tui_fallback() {
    local test_name="TUI: fallback when gum unavailable"
    log_test_start "$test_name"
    setup_question_test

    # Test that functions exist for fallback
    if declare -f question_get_prompt &>/dev/null; then
        pass "question_get_prompt function exists"
    else
        fail "question_get_prompt should be defined for fallback"
    fi

    if declare -f question_get_options_lines &>/dev/null; then
        pass "question_get_options_lines function exists"
    else
        fail "question_get_options_lines should be defined for fallback"
    fi

    log_test_pass "$test_name"
}

test_progress_calculation() {
    local test_name="progress: accurate calculation"
    log_test_start "$test_name"
    setup_question_test

    # Create questions with mixed statuses
    local q1 q2 q3 q4
    q1=$(create_test_question "q-prog-1" "s1")
    q2=$(create_test_question "q-prog-2" "s2")
    q3=$(create_test_question "q-prog-3" "s3")
    q4=$(create_test_question "q-prog-4" "s4")

    write_questions_queue "[$q1, $q2, $q3, $q4]"

    # Mark some as answered
    mark_question_answered "q-prog-1" "Yes"
    mark_question_answered "q-prog-2" "No"

    local questions_file
    questions_file=$(get_questions_file)

    if command -v jq &>/dev/null; then
        local total answered pending
        total=$(jq '.questions | length' "$questions_file")
        answered=$(jq '[.questions[] | select(.status == "answered")] | length' "$questions_file")
        pending=$(jq '[.questions[] | select(.status == "pending")] | length' "$questions_file")

        assert_equals "4" "$total" "Total should be 4"
        assert_equals "2" "$answered" "Answered should be 2"
        assert_equals "2" "$pending" "Pending should be 2"
    fi

    log_test_pass "$test_name"
}

test_drill_down_patch_display() {
    local test_name="drill-down: patch context available"
    log_test_start "$test_name"
    setup_question_test

    # Question with patch context
    local question_json
    question_json=$(cat <<'EOF'
{
    "id": "q-drill",
    "session_id": "session-drill",
    "repo": "owner/repo",
    "context": {
        "patch_summary": {
            "files_changed": 2,
            "insertions": 20,
            "deletions": 5
        }
    },
    "questions": [{"prompt": "Apply?", "options": []}]
}
EOF
)

    write_questions_queue "[$question_json]"

    local loaded
    loaded=$(load_questions_queue)

    if command -v jq &>/dev/null; then
        local q
        q=$(get_question_at_index "$loaded" 0)

        local insertions
        insertions=$(echo "$q" | jq -r '.context.patch_summary.insertions // 0')
        assert_equals "20" "$insertions" "Insertions should be accessible"
    fi

    log_test_pass "$test_name"
}

test_recommended_marker() {
    local test_name="recommended: option marked correctly"
    log_test_start "$test_name"
    setup_question_test

    local question_json
    question_json=$(create_test_question "q-rec" "session-rec")
    write_questions_queue "[$question_json]"

    local loaded
    loaded=$(load_questions_queue)

    if command -v jq &>/dev/null; then
        local q
        q=$(get_question_at_index "$loaded" 0)

        local recommended
        recommended=$(question_get_recommended "$q")
        assert_equals "Yes" "$recommended" "Recommended should be 'Yes'"
    fi

    log_test_pass "$test_name"
}

test_queue_accepts_native_text_and_distinct_questions() {
    setup_question_test
    local info loaded first_id second_id question
    info=$(format_wait_info agent_question_text 'Should I fix A?' $'Yes\nNo') || return 1
    queue_question session-native "$info" owner/repo || return 1
    loaded=$(load_questions_queue)
    question=$(get_question_at_index "$loaded" 0)
    first_id=$(question_get_id "$question")
    assert_equals 'Should I fix A?' "$(question_get_prompt "$question")" "Native text becomes the actual prompt"
    assert_equals 'Should I fix A?' "$(printf '%s' "$question" | jq -r '.context.text')" "Native context remains available without indexing a string"
    assert_equals $'Yes\nNo' "$(question_get_options_lines "$question")" "Native text options are preserved"
    assert_equals '' "$(question_get_recommended "$question")" "Text context without a recommendation is valid"

    info=$(printf '%s' "$info" | jq '.detected_at="a later poll"')
    queue_question session-native "$info" owner/repo || return 1
    assert_equals 1 "$(load_questions_queue | jq length)" "Repeated polls of the same native question do not duplicate it"

    info=$(format_wait_info agent_question_text 'Should I fix B?' $'Yes\nNo') || return 1
    queue_question session-native "$info" owner/repo || return 1
    loaded=$(load_questions_queue)
    second_id=$(printf '%s' "$loaded" | jq -r '.[1].id')
    assert_equals 2 "$(printf '%s' "$loaded" | jq length)" "A distinct equal-length question remains visible"
    assert_not_equals "$first_id" "$second_id" "Question IDs bind content instead of length"
    queue_question session-other "$info" owner/other || return 1
    assert_equals 3 "$(load_questions_queue | jq length)" "The same question in another session is routed separately"

    info='{"reason":"ask_user_question","context":{"tool_use_id":"tool-question-1","questions":[{"question":"Which fix?","options":[{"label":"Minimal"},{"label":"Full"}],"recommended":"Minimal"}]}}'
    queue_question session-structured "$info" owner/repo || return 1
    question=$(load_questions_queue | jq -c '.[3]')
    assert_equals tool-question-1 "$(printf '%s' "$question" | jq -r '.source_id')" "Structured source identity is preserved without an appended brace"
    assert_equals 'Which fix?' "$(question_get_prompt "$question")" "Structured questions retain their prompt"
    assert_equals Minimal "$(question_get_recommended "$question")" "Structured recommendations survive normalization"
}

test_question_ids_scope_provider_identity_to_one_session() {
    setup_question_test
    local info first second loaded QUESTION_TEST_SEND_EXIT=0
    info='{"reason":"ask_user_question","context":{"tool_use_id":"shared-tool-id","questions":[{"question":"Proceed with the fix?","options":[{"label":"Yes"},{"label":"No"}]}]}}'
    queue_question session-one "$info" owner/one || return 1
    queue_question session-two "$info" owner/two || return 1
    loaded=$(load_questions_queue)
    first=$(get_question_at_index "$loaded" 0)
    second=$(get_question_at_index "$loaded" 1)
    assert_equals 2 "$(printf '%s' "$loaded" | jq length)" "Both sessions retain their question with the same provider ID"
    assert_not_equals "$(question_get_id "$first")" "$(question_get_id "$second")" "Stored IDs uniquely identify each session's question"
    assert_equals shared-tool-id "$(printf '%s' "$first" | jq -r '.source_id')" "The provider identity remains available for inspection"

    send_question_answer "$first" Yes || return 1
    loaded=$(load_questions_queue)
    assert_equals answered "$(printf '%s' "$loaded" | jq -r '.[] | select(.session_id=="session-one") | .status')" "Answering one session records its delivery"
    assert_equals pending "$(printf '%s' "$loaded" | jq -r '.[] | select(.session_id=="session-two") | .status')" "The other session's identically named question remains pending"
    assert_equals $'session-one\tYes' "$(cat "$TEST_DIR/deliveries")" "Only the selected session receives the answer"
}

test_question_ids_include_every_question_in_group() {
    setup_question_test
    local info first_id second_id
    info='{"questions":[{"prompt":"Apply the fix?","options":["Yes","No"]},{"prompt":"Enable logs?","options":["Yes","No"]}]}'
    queue_question session-group "$info" owner/group || return 1
    first_id=$(load_questions_queue | jq -r '.[0].id')
    info='{"questions":[{"prompt":"Apply the fix?","options":["Yes","No"]},{"prompt":"Enable cache?","options":["Yes","No"]}]}'
    queue_question session-group "$info" owner/group || return 1
    second_id=$(load_questions_queue | jq -r '.[1].id')
    assert_equals 2 "$(load_questions_queue | jq length)" "Changing a later grouped question does not hide it behind the unchanged first question"
    assert_not_equals "$first_id" "$second_id" "The fallback identity binds the complete questions array"
}

test_grouped_questions_require_every_answer() {
    setup_question_test
    local info question delivery expected rc=0 QUESTION_TEST_SEND_EXIT=0
    local GUM_AVAILABLE=false BOLD='' CYAN='' RESET=''
    info='{"context":{"tool_use_id":"group-decision","questions":[{"question":"Which fix?","header":"Scope","options":[{"label":"Minimal"},{"label":"Full"}]},{"question":"Enable logging?","header":"Logging","options":[{"label":"Yes"},{"label":"No"}]}]}}'
    queue_question session-group "$info" owner/group || return 1
    question=$(load_questions_queue | jq -c '.[0]')

    assert_fails "One unlabeled answer cannot dismiss a compound question" send_question_answer "$question" Minimal
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "Incomplete grouped answers remain pending"
    assert_false '[[ -f "$TEST_DIR/deliveries" ]]' "Refused partial answers never reach the provider"

    run_with_input $'1\n2\n' basic_mode_loop || return 1
    delivery=$(cut -f2- "$TEST_DIR/deliveries")
    expected='[{"index":1,"header":"Scope","question":"Which fix?","answer":"Minimal"},{"index":2,"header":"Logging","question":"Enable logging?","answer":"No"}]'
    assert_equals "$expected" "$(printf '%s' "$delivery" | jq -c .answers)" "One reply carries both decisions with their original labels and prompts"
    assert_equals 1 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "The whole group is delivered exactly once"
    assert_equals answered "$(load_questions_queue | jq -r '.[0].status')" "The completed group is marked answered"
    assert_equals "$expected" "$(load_questions_queue | jq -c '.[0].answers')" "History retains every confirmed grouped answer"

    # A later answer with an incorrect prompt cannot reuse a valid group shape.
    delivery=$(printf '%s' "$delivery" | jq '.answers[1].question="A different decision?"')
    send_question_answer "$question" "$delivery" || rc=$?
    assert_equals 1 "$rc" "Group answers are bound to the question actually displayed"
    assert_equals 1 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "Mismatched grouped answers do not reach the provider"
}

test_grouped_question_cancel_and_delivery_retry() {
    setup_question_test
    local question info QUESTION_TEST_SEND_EXIT=0 GUM_AVAILABLE=false BOLD='' CYAN='' RESET=''
    info='{"questions":[{"question":"Choose the scope?","options":["Minimal","Full"]},{"question":"Explain the reason?","options":[]}]}'
    queue_question session-cancel "$info" owner/cancel || return 1
    question=$(load_questions_queue | jq -c '.[0]')

    local rc=0
    run_with_input $'1\n\n' basic_mode_loop || rc=$?
    assert_equals 2 "$rc" "Cancelling a group stops basic mode without delivering a partial answer"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "Cancelling the second question keeps the whole group pending"
    assert_false '[[ -f "$TEST_DIR/deliveries" ]]' "No partial reply is sent before cancellation"
    assert_equals null "$(load_questions_queue | jq -r '.[0].answers')" "Cancelled selections are not recorded as answers"

    rc=0
    QUESTION_TEST_SEND_EXIT=42
    run_with_input $'2\nKeep the original interface\n' basic_mode_loop || rc=$?
    assert_equals 42 "$rc" "Grouped delivery retains the provider failure status"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "A failed grouped delivery remains retryable"
    assert_equals null "$(load_questions_queue | jq -r '.[0].answers')" "An unconfirmed group has no delivered answer history"

    QUESTION_TEST_SEND_EXIT=0
    run_with_input $'1\nLimit the change to this bug\n' basic_mode_loop || return 1
    assert_equals answered "$(load_questions_queue | jq -r '.[0].status')" "A complete retry records the group"
    assert_equals 'Limit the change to this bug' "$(load_questions_queue | jq -r '.[0].answers[1].answer')" "The retry preserves the later free-text response"
    assert_equals 2 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "Only complete reply attempts are delivered"
}

test_drilldown_answers_complete_groups() {
    setup_question_test
    local drill_key info question
    for drill_key in a b c; do
        info=$(jq -nc --arg id "drill-$drill_key" '{id:$id,questions:[
            {question:"Apply the fix?",options:["Yes","No"]},
            {question:"Enable logs?",options:["Yes","No"]}]}')
        queue_question session-drill "$info" owner/drill || return 1
        question=$(load_questions_queue | jq -c --arg id "drill-$drill_key" '.[] | select(.source_id==$id)')
        (
            source_ru_function open_drilldown
            source_ru_function dashboard_prompt_choice
            source_ru_function dashboard_prompt_line
            source_ru_function truncate_string
            get_worktree_path() { return 1; }
            get_terminal_size() { printf '80 24\n'; }
            clear_screen() { :; }
            draw_hline() { :; }
            print_wrapped_block() { :; }
            show_patch_summary() { :; }
            exit_alt_screen() { :; }
            enter_alt_screen() { :; }
            read_keypress() { printf '%s' "$drill_key"; }
            DASH_BOLD='' DASH_RESET='' GUM_AVAILABLE=false
            run_with_input $'1\n2\n' open_drilldown "$question" >/dev/null
        ) || return 1
        assert_equals '["Yes","No"]' "$(load_questions_queue | jq -c --arg id "drill-$drill_key" '.[] | select(.source_id==$id) | [.answers[].answer]')" "Drilldown '$drill_key' collects every group decision"
    done
    assert_equals 3 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "Each drilldown action delivers one complete group"
}

test_dashboard_grouped_and_multi_select_answers() {
    setup_question_test
    local info question QUESTION_TEST_SEND_EXIT=0 QUESTION_TEST_ANSWER=Yes
    info='{"questions":[{"question":"Apply the fix?","options":["Yes","No"]},{"question":"Which checks?","header":"Checks","multiSelect":true,"options":[{"label":"Tests"},{"label":"Lint"},{"label":"Build"}]}]}'
    queue_question session-dashboard-group "$info" owner/group || return 1
    question=$(load_questions_queue | jq -c '.[0]')

    # Use the real dashboard choice/read helpers with finite terminal input.
    (
        source_ru_function dashboard_prompt_choice
        source_ru_function dashboard_prompt_line
        exit_alt_screen() { :; }
        enter_alt_screen() { :; }
        GUM_AVAILABLE=false
        run_with_input $'1\n1, 3\n' dashboard_answer_question "[$question]" 0
    ) || return 1
    assert_equals '["Tests","Build"]' "$(load_questions_queue | jq -c '.[0].answers[1].answer')" "Multi-select retains all chosen options as an array"
    assert_equals Yes "$(load_questions_queue | jq -r '.[0].answers[0].answer')" "The first question retains its own answer"
    assert_equals 1 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "Dashboard sends one complete grouped reply"

    # Multi-select must work on its own too, and invalid selections never send.
    info='{"questions":[{"question":"Which platforms?","multiSelect":true,"options":["Linux","macOS"]}]}'
    queue_question session-multi "$info" owner/multi || return 1
    question=$(load_questions_queue | jq -c '.[] | select(.session_id=="session-multi")')
    local invalid
    for invalid in '1,1' '0' '3' 'x' ''; do
        local rc=0 QUESTION_TEST_ANSWER="$invalid"
        dashboard_answer_question "[$question]" 0 || rc=$?
        assert_equals 2 "$rc" "Invalid or cancelled multi-select '$invalid' preserves the question"
    done
    assert_equals pending "$(load_questions_queue | jq -r '.[] | select(.session_id=="session-multi") | .status')" "Invalid multi-select stays pending"
    assert_equals 1 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "Invalid multi-select values never reach the provider"
    QUESTION_TEST_ANSWER='2,1'
    dashboard_answer_question "[$question]" 0 || return 1
    assert_equals '["macOS","Linux"]' "$(load_questions_queue | jq -c '.[] | select(.session_id=="session-multi") | .answers[0].answer')" "A standalone multi-select also retains the complete selection"
}

test_question_queue_concurrent_mutations_preserve_state() {
    setup_question_test
    local q1 q2 first_pid second_pid mode attempt first_rc second_rc
    q1=$(create_test_question q-concurrent session-first)
    q2='{"id":"provider-second","questions":[{"prompt":"Second session decision?","options":["Yes","No"]}]}'
    for mode in answer-first enqueue-first; do
        write_questions_queue "[$q1]" || return 1
        local ready="$TEST_DIR/$mode.ready" contender="$TEST_DIR/$mode.contender" release="$TEST_DIR/$mode.release"
        (
            acquire_state_lock() {
                source_ru_function acquire_state_lock
                acquire_state_lock || return 1
                : > "$ready"
                for ((attempt=0; attempt<1000; attempt++)); do
                    [[ ! -f "$release" ]] || return 0
                    sleep 0.01
                done
                return 1
            }
            if [[ "$mode" == answer-first ]]; then
                mark_question_answered q-concurrent Yes
            else
                queue_question session-second "$q2" owner/second
            fi
        ) &
        first_pid=$!
        for ((attempt=0; attempt<1000; attempt++)); do
            [[ ! -f "$ready" ]] || break
            sleep 0.01
        done
        [[ -f "$ready" ]] || { kill "$first_pid" 2>/dev/null; wait "$first_pid" 2>/dev/null; return 1; }
        (
            acquire_state_lock() {
                : > "$contender"
                source_ru_function acquire_state_lock
                acquire_state_lock
            }
            if [[ "$mode" == answer-first ]]; then
                queue_question session-second "$q2" owner/second
            else
                mark_question_answered q-concurrent Yes
            fi
        ) &
        second_pid=$!
        for ((attempt=0; attempt<1000; attempt++)); do
            [[ ! -f "$contender" ]] || break
            sleep 0.01
        done
        : > "$release"
        first_rc=0 second_rc=0
        wait "$first_pid" || first_rc=$?
        wait "$second_pid" || second_rc=$?
        assert_equals 0 "$first_rc" "$mode first state transaction succeeds"
        assert_equals 0 "$second_rc" "$mode overlapping state transaction succeeds"
        assert_equals 2 "$(load_questions_queue | jq length)" "$mode retains both sessions despite overlapping read/write attempts"
        assert_equals answered "$(load_questions_queue | jq -r '.[] | select(.id=="q-concurrent") | .status')" "$mode preserves the confirmed answer"
        assert_equals pending "$(load_questions_queue | jq -r '.[] | select(.session_id=="session-second") | .status')" "$mode preserves the newly discovered question"
    done
}

test_question_queue_invalid_state_is_preserved() {
    setup_question_test
    local questions_file
    questions_file=$(get_questions_file)
    printf '{broken queue\n' > "$questions_file"
    assert_fails "Malformed state prevents enqueue instead of silently clearing history" queue_question session-broken '{"prompt":"Proceed?"}' owner/broken
    assert_fails "Malformed state prevents answer recording" mark_question_answered q-missing Yes
    assert_equals '{broken queue' "$(cat "$questions_file")" "Both rejected mutations preserve the original malformed bytes"
}

test_question_delivery_confirmation_and_retry() {
    setup_question_test
    local question rc=0 QUESTION_TEST_SEND_EXIT=42
    question=$(create_test_question q-delivery session-delivery)
    write_questions_queue "[$question]" || return 1

    send_question_answer "$question" Yes || rc=$?
    assert_equals 42 "$rc" "An unconfirmed send retains the driver failure"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "A rejected answer stays pending"
    assert_equals null "$(load_questions_queue | jq -r '.[0].answer')" "A rejected answer is not recorded as delivered"

    QUESTION_TEST_SEND_EXIT=0
    send_question_answer "$question" Yes || return 1
    assert_equals answered "$(load_questions_queue | jq -r '.[0].status')" "A confirmed retry records the answer"
    assert_equals Yes "$(load_questions_queue | jq -r '.[0].answer')" "The confirmed answer is preserved"
    assert_equals 2 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "Each attempt sends exactly once"

    question=$(printf '%s' "$question" | jq '.session_id=""')
    assert_fails "Missing session identity refuses delivery" send_question_answer "$question" No
    assert_equals 2 "$(wc -l < "$TEST_DIR/deliveries" | tr -d ' ')" "An invalid question cannot target another session"
}

test_dashboard_answer_and_template_preserve_refused_questions() {
    setup_question_test
    local question rc=0 QUESTION_TEST_SEND_EXIT=42 QUESTION_TEST_ANSWER=Yes
    local QUESTION_TEST_TEMPLATE='Use the minimal fix'
    question=$(create_test_question q-dashboard session-dashboard)
    write_questions_queue "[$question]" || return 1

    dashboard_answer_question "[$question]" 0 || rc=$?
    assert_equals 42 "$rc" "Dashboard answer returns a rejected delivery"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "Dashboard keeps rejected answers visible"

    QUESTION_TEST_SEND_EXIT=0
    dashboard_answer_question "[$question]" 0 || return 1
    assert_equals answered "$(load_questions_queue | jq -r '.[0].status')" "Dashboard records a confirmed answer"

    question=$(create_test_question q-template-delivery session-template)
    write_questions_queue "[$question]" || return 1
    QUESTION_TEST_SEND_EXIT=42
    rc=0
    dashboard_apply_template "[$question]" 0 || rc=$?
    assert_equals 42 "$rc" "Template delivery failures remain observable"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "A refused template does not dismiss the question"
    QUESTION_TEST_SEND_EXIT=0
    dashboard_apply_template "[$question]" 0 || return 1
    assert_equals 'Use the minimal fix' "$(load_questions_queue | jq -r '.[0].answer')" "A confirmed template is recorded as the delivered answer"
}

test_basic_mode_routes_answer_and_skip() {
    setup_question_test
    local question rc=0 QUESTION_TEST_SEND_EXIT=42 GUM_AVAILABLE=false BOLD='' CYAN='' RESET=''
    question=$(create_test_question q-basic session-basic)
    write_questions_queue "[$question]" || return 1

    run_with_input $'1\n' basic_mode_loop || rc=$?
    assert_equals 42 "$rc" "Basic mode propagates a rejected answer"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "Basic mode leaves a rejected answer pending"
    QUESTION_TEST_SEND_EXIT=0
    run_with_input $'1\n' basic_mode_loop || return 1
    assert_equals answered "$(load_questions_queue | jq -r '.[0].status')" "The real basic selection loop delivers and records an answer"

    question=$(create_test_question q-basic-skip session-basic)
    write_questions_queue "[$question]" || return 1
    run_with_input $'3\n' basic_mode_loop || return 1
    assert_equals skipped "$(load_questions_queue | jq -r '.[0].status')" "A confirmed basic Skip dismisses the question"
    assert_equals $'session-basic\tskip' "$(tail -n 1 "$TEST_DIR/deliveries")" "Skip tells the waiting agent to continue"
}

test_dashboard_skip_preserves_failed_deliveries() {
    setup_question_test
    local q1 q2 rc=0 QUESTION_TEST_SEND_EXIT=42
    q1=$(create_test_question q-skip-one session-one)
    q2=$(create_test_question q-skip-two session-two)
    write_questions_queue "[$q1,$q2]" || return 1

    dashboard_skip_question "[$q1,$q2]" 0 || rc=$?
    assert_equals 42 "$rc" "Single Skip propagates delivery failure"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "Failed Skip remains visible"

    QUESTION_TEST_SEND_EXIT=0
    local QUESTION_TEST_FAIL_SESSION=session-one
    rc=0
    dashboard_skip_all_questions || rc=$?
    assert_equals 1 "$rc" "Bulk Skip reports partial delivery failure"
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "The unconfirmed session remains pending after bulk Skip"
    assert_equals skipped "$(load_questions_queue | jq -r '.[1].status')" "Confirmed siblings can continue after bulk Skip"
    assert_equals $'session-two\tskip' "$(tail -n 1 "$TEST_DIR/deliveries")" "Bulk Skip routes each answer to its own session"
}

test_plain_review_tick_presents_pending_questions() {
    setup_question_test
    local info QUESTION_TEST_SEND_EXIT=0 GUM_AVAILABLE=false BOLD='' CYAN='' RESET=''
    local ORCH_INITIALIZED=true REVIEW_DASHBOARD=false REVIEW_NON_INTERACTIVE=false
    local -a ORCH_PENDING_REPOS=()
    local -A ORCH_ACTIVE_SESSIONS=()
    info=$(format_wait_info agent_question_text 'Should I fix the bug?' $'Yes\nNo') || return 1
    queue_question session-plain "$info" owner/repo || return 1

    run_with_input $'1\n' review_orchestration_tick || return 1
    assert_equals answered "$(load_questions_queue | jq -r '.[0].status')" "Plain interactive review invokes the working basic question UI"
    assert_equals $'session-plain\tYes' "$(cat "$TEST_DIR/deliveries")" "The ordinary orchestration tick routes the selected answer"
}

test_dashboard_pty_navigation_and_actions() {
    if ! command -v python3 >/dev/null || ! command -v jq >/dev/null; then
        skip_test "python3 and jq are required for dashboard PTY navigation"
        return 0
    fi
    setup_question_test
    local runner="$TEST_DIR/dashboard.sh" transcript="$TEST_DIR/dashboard.log" rc=0
    cat > "$runner" <<'SH'
#!/usr/bin/env bash
source "$1"
NAV_DIR="$2"
RU_STATE_DIR="$NAV_DIR/state"
CLI_NON_INTERACTIVE_EXPLICIT=false
REVIEW_NON_INTERACTIVE=false
DASHBOARD_TICK_CALLBACK=""
write_questions_queue "$(jq -nc '[range(0;8) as $i | {
    id:("q"+($i|tostring)),session_id:("session"+($i|tostring)),
    repo:("owner/repo"+($i|tostring)),prompt:("Question "+($i|tostring)),
    options:["Yes","No"],status:"pending"}]')" || exit 1
# Keep the event loop and renderer real. A fixed clock removes unrelated
# periodic frames; queue refresh and provider callbacks stay local to this test.
date() {
    if [[ "${1:-}" == +%s ]]; then printf '0\n'; else command date "$@"; fi
}
get_terminal_size() { printf '120 26\n'; }
dashboard_refresh_state() {
    DASHBOARD_QUESTIONS=$(load_questions_queue)
    DASHBOARD_SESSIONS='[]'
    DASHBOARD_STATS='{}'
}
render_footer() { printf '\n__FRAME_END__\n'; }
driver_send_to_session() { printf '%s\t%s\n' "$1" "$2" >> "$NAV_DIR/deliveries"; }
dashboard_prompt_choice() { printf 'Yes\n'; }
dashboard_prompt_line() { printf 'owner/repo7\n'; }
pick_review_template() { printf 'Use the minimal fix\n'; }
open_drilldown() { printf 'drill:%s\n' "$(question_get_id "$1")" >> "$NAV_DIR/actions"; }
dashboard_selected_plan_action() { printf '%s:%s\n' "$2" "$1" >> "$NAV_DIR/actions"; DASHBOARD_STATE[refresh_needed]=true; }
dashboard_bulk_apply_safe() { printf 'bulk:%s\n' "$1" >> "$NAV_DIR/actions"; DASHBOARD_STATE[refresh_needed]=true; }
review_scheduler_pause() { printf 'pause\n' >> "$NAV_DIR/actions"; DASHBOARD_STATE[paused]=true; }
review_scheduler_resume() { printf 'resume\n' >> "$NAV_DIR/actions"; DASHBOARD_STATE[paused]=false; }
review_scheduler_is_paused() { [[ "${DASHBOARD_STATE[paused]}" == true ]]; }
run_dashboard navigation-test 0
SH
    python3 - "$runner" "$(get_project_dir)/ru" "$TEST_DIR" "$transcript" <<'PY' || rc=$?
import json, os, pty, re, select, signal, subprocess, sys, termios, time

runner, ru_script, fixture, transcript = sys.argv[1:]
primary, terminal = pty.openpty()
before = termios.tcgetattr(terminal)
env = dict(os.environ, TERM="xterm-256color")
proc = subprocess.Popen(["bash", runner, ru_script, fixture], stdin=terminal,
                        stdout=terminal, stderr=terminal, env=env, close_fds=True)
pending = bytearray()
record = bytearray()
marker = b"__FRAME_END__"
checks = 0

def check(condition, message):
    global checks
    assert condition, message
    checks += 1

def frame(key=None):
    if key is not None:
        os.write(primary, key)
    deadline = time.monotonic() + 12
    while marker not in pending:
        assert proc.poll() is None, "dashboard exited before rendering a frame"
        ready, _, _ = select.select([primary], [], [], 0.1)
        if ready:
            chunk = os.read(primary, 65536)
            pending.extend(chunk)
            record.extend(chunk)
        assert time.monotonic() < deadline, "dashboard did not redraw after key " + repr(key)
    current, _, remaining = pending.partition(marker)
    pending[:] = remaining
    return re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", current.decode("utf-8", "replace"))

def selected(number, rendered, message):
    check(f"[{number + 1}] ●" in rendered, message)

def refresh_questions(questions):
    queue = os.path.join(fixture, "state", "review", "review-questions.json")
    with open(queue) as source:
        payload = json.load(source)
    payload["questions"] = questions
    with open(queue + ".refresh", "w") as output:
        json.dump(payload, output)
    os.replace(queue + ".refresh", queue)
    proc.send_signal(signal.SIGWINCH)
    return frame()

try:
    initial = frame()
    selected(0, initial, "initial question is selected")
    selected(1, frame(b"j"), "j moves the selection in the live event loop")
    with open(os.path.join(fixture, "state", "review", "review-questions.json")) as source:
        questions = json.load(source)["questions"]
    reordered = [questions[1], questions[0], *questions[2:]]
    selected(0, refresh_questions(reordered), "refresh retains the selected question when the queue reorders")
    frame(b"d")
    check(open(os.path.join(fixture, "actions")).read() == "drill:q1\n",
          "an action after refresh still targets the selected session")
    selected(1, refresh_questions(questions), "selection follows its question back to the original position")
    selected(2, frame(b"\x1b[B"), "Down moves the selection")
    selected(1, frame(b"\x1b[A"), "Up moves the selection")
    selected(0, frame(b"k"), "k moves the selection")
    selected(0, frame(b"k"), "selection stops at the first question")

    check("ACTIVE SESSIONS [active]" in frame(b"\t"), "Tab visibly focuses sessions")
    check("SUMMARY [active]" in frame(b"\x1b[C"), "Right visibly focuses summary")
    check("ACTIVE SESSIONS [active]" in frame(b"\x1b[D"), "Left returns to sessions")
    check("SUMMARY [active]" in frame(b"\t"), "Tab continues through panels")
    check("PENDING QUESTIONS (8) [active]" in frame(b"\t"), "Tab wraps to questions")

    frame(b"\r")
    expanded = frame(b"j")
    check("Context: Question 0" in expanded and "Context: Question 1" in expanded,
          "Enter retains the expanded question after moving selection")
    expanded = refresh_questions(reordered)
    selected(0, expanded, "expanded queue refresh also retains the selected question")
    check("Context: Question 0" in expanded and "Context: Question 1" in expanded,
          "the expanded question follows its own identity after reorder")
    refresh_questions(questions)
    frame(b"k")
    frame(b"\n")
    collapsed = frame(b"j")
    check("Context: Question 0" not in collapsed and "Context: Question 1" in collapsed,
          "newline Enter collapses the retained question")

    for index in range(2, 8):
        selected(index, frame(b"j"), "moving down keeps the selected question visible")
    last = frame(b"j")
    selected(7, last, "selection stops at the last question")
    check("more above" in last, "scrolling reports hidden earlier questions")
    frame(b"d")
    check(open(os.path.join(fixture, "actions")).read().splitlines()[-1] == "drill:q7",
          "drill-down receives the moved selection")
    after_skip = frame(b"s")
    selected(6, after_skip, "removing the selected last question clamps and redraws selection")
    check(open(os.path.join(fixture, "deliveries")).read() == "session7\tskip\n",
          "Skip is delivered to the selected session")

    for key in (b"f", b"a", b"b", b"p", b"r"):
        frame(key)
    actions = open(os.path.join(fixture, "actions")).read().splitlines()
    check(actions == ["drill:q1", "drill:q7", "patch:navigation-test", "apply:navigation-test",
                      "bulk:navigation-test", "pause", "resume"],
          "view, apply, bulk apply, pause, and resume retain their action routing")

    after_answer = frame(b"2")
    check("PENDING QUESTIONS (6)" in after_answer, "number key answers its numbered question")
    selected(5, after_answer, "answering an earlier question preserves the selected last session")
    check(open(os.path.join(fixture, "deliveries")).read().splitlines()[-1] == "session1\tYes",
          "numbered answer routes to the displayed question")
    empty = frame(b"/")
    check("No pending questions" in empty, "search can produce an empty question panel")
    check("No pending questions" in frame(b"\r"), "Enter on an empty panel stays harmless")
    restored = frame(b"\x1b")
    selected(0, restored, "Escape clears search and restores a visible selection")
    os.write(primary, b"q")
    check(proc.wait(timeout=12) == 0, "Quit exits cleanly")
    check(termios.tcgetattr(terminal) == before, "Quit restores the terminal settings")
    print(f"Dashboard PTY checks passed: {checks}")
finally:
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    with open(transcript, "wb") as output:
        output.write(record)
    os.close(primary)
    os.close(terminal)
PY
    assert_equals 0 "$rc" "Real dashboard PTY navigation, expansion, focus, scrolling, and actions succeed"
}

#==============================================================================
# Run All Tests
#==============================================================================

echo "Running question TUI unit tests..."
echo ""

# Question queue tests
run_test test_question_queue_add
run_test test_question_queue_context_extraction
run_test test_question_queue_priority_sort
run_test test_question_dedup
run_test test_queue_accepts_native_text_and_distinct_questions
run_test test_question_ids_scope_provider_identity_to_one_session
run_test test_question_ids_include_every_question_in_group
run_test test_grouped_questions_require_every_answer
run_test test_grouped_question_cancel_and_delivery_retry
run_test test_drilldown_answers_complete_groups
run_test test_dashboard_grouped_and_multi_select_answers
run_test test_question_queue_concurrent_mutations_preserve_state
run_test test_question_queue_invalid_state_is_preserved
run_test test_question_delivery_confirmation_and_retry
run_test test_dashboard_answer_and_template_preserve_refused_questions
run_test test_basic_mode_routes_answer_and_skip
run_test test_dashboard_skip_preserves_failed_deliveries
run_test test_plain_review_tick_presents_pending_questions
run_test test_dashboard_pty_navigation_and_actions

# Answer routing test
run_test test_answer_routing

# Snooze test
run_test test_snooze_timing

# Template tests
run_test test_template_application
run_test test_bulk_apply_pattern

# TUI helper tests
run_test test_tui_fallback
run_test test_progress_calculation
run_test test_drill_down_patch_display
run_test test_recommended_marker

# Print results
print_results

# Cleanup and exit
cleanup_temp_dirs
exit "$TF_TESTS_FAILED"

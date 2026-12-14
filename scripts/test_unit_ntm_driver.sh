#!/usr/bin/env bash
#
# Tests: NTM Driver Functions Unit Tests (bd-m3a5)
#
# Tests for:
# - json_get_field(), json_is_success(), json_escape()
# - ntm_check_available()
# - has_uncommitted_changes()
# - is_file_denied()
#
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC2123  # PATH modification is intentional for testing
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$SCRIPT_DIR/test_framework.sh"

# Import the actual runtime through its advertised Bash source API.
NTM_TEST_SCRIPT_DIR="$SCRIPT_DIR"
NTM_TEST_PROJECT_DIR="$PROJECT_DIR"
# shellcheck source=../ru
source "$PROJECT_DIR/ru"
SCRIPT_DIR="$NTM_TEST_SCRIPT_DIR"
PROJECT_DIR="$NTM_TEST_PROJECT_DIR"

# Define the denylist patterns (needed for is_file_denied tests)
# This matches the patterns in ru's AGENT_SWEEP_DENYLIST_PATTERNS array
declare -a AGENT_SWEEP_DENYLIST_PATTERNS=(
    # Secrets and credentials
    ".env"
    ".env.*"
    "*.pem"
    "*.key"
    "id_rsa"
    "id_rsa.*"
    "*.p12"
    "*.pfx"
    "credentials.json"
    "secrets.json"
    "*.secret"
    "*.secrets"
    ".netrc"
    ".npmrc"
    ".pypirc"
    # Build artifacts
    "node_modules"
    "node_modules/*"
    "__pycache__"
    "__pycache__/*"
    "*.pyc"
    "*.pyo"
)

# Initialize AGENT_SWEEP_DENYLIST_EXTRA_LOCAL (used by is_file_denied, normally loaded from config)
declare -ga AGENT_SWEEP_DENYLIST_EXTRA_LOCAL=()

#==============================================================================
# JSON Parsing Tests: json_get_field()
#==============================================================================

test_json_get_field_string() {
    log_test_start "json_get_field extracts string values"

    local json='{"name":"test","value":"hello world"}'
    local result

    result=$(json_get_field "$json" "name")
    assert_equals "test" "$result" "Extract simple string field"

    result=$(json_get_field "$json" "value")
    assert_equals "hello world" "$result" "Extract string with space"

    log_test_pass "json_get_field extracts string values"
}

test_json_get_field_number() {
    log_test_start "json_get_field extracts numeric values"

    local json='{"count":42,"rate":3.14}'
    local result

    result=$(json_get_field "$json" "count")
    assert_equals "42" "$result" "Extract integer"

    result=$(json_get_field "$json" "rate")
    assert_equals "3.14" "$result" "Extract float"

    log_test_pass "json_get_field extracts numeric values"
}

test_json_get_field_boolean() {
    log_test_start "json_get_field extracts boolean values"

    local json='{"success":true,"failed":false}'
    local result

    result=$(json_get_field "$json" "success")
    assert_equals "true" "$result" "Extract true boolean"

    result=$(json_get_field "$json" "failed")
    assert_equals "false" "$result" "Extract false boolean"

    log_test_pass "json_get_field extracts boolean values"
}

test_json_get_field_missing() {
    log_test_start "json_get_field returns empty for missing fields"

    local json='{"name":"test"}'
    local result

    result=$(json_get_field "$json" "nonexistent")
    assert_empty "$result" "Missing field returns empty"

    log_test_pass "json_get_field returns empty for missing fields"
}

test_json_get_field_null() {
    log_test_start "json_get_field handles null values"

    local json='{"name":null}'
    local result

    result=$(json_get_field "$json" "name")
    assert_empty "$result" "Null field returns empty"

    log_test_pass "json_get_field handles null values"
}

test_json_get_field_nested() {
    log_test_start "json_get_field returns JSON for nested objects"

    local json='{"data":{"nested":"value"},"list":[1,2,3]}'
    local result

    result=$(json_get_field "$json" "data")
    assert_contains "$result" "nested" "Nested object contains key"

    result=$(json_get_field "$json" "list")
    assert_contains "$result" "1" "Array contains element"

    log_test_pass "json_get_field returns JSON for nested objects"
}

test_json_get_field_special_chars() {
    log_test_start "json_get_field handles special characters"

    local json='{"msg":"hello\nworld","path":"C:\\Users"}'
    local result

    result=$(json_get_field "$json" "msg")
    assert_not_empty "$result" "Handles escaped newline"

    result=$(json_get_field "$json" "path")
    assert_not_empty "$result" "Handles backslash"

    log_test_pass "json_get_field handles special characters"
}

test_json_get_field_empty_input() {
    log_test_start "json_get_field handles empty input"

    local result

    # Empty JSON
    result=$(json_get_field "" "field")
    assert_empty "$result" "Empty JSON returns empty"

    # Empty field name
    result=$(json_get_field '{"a":"b"}' "")
    assert_empty "$result" "Empty field name returns empty"

    log_test_pass "json_get_field handles empty input"
}

#==============================================================================
# JSON Parsing Tests: json_is_success()
#==============================================================================

test_json_is_success_true() {
    log_test_start "json_is_success returns 0 for success:true"

    if json_is_success '{"success":true,"data":"test"}'; then
        pass "success:true returns 0"
    else
        fail "success:true should return 0"
    fi

    log_test_pass "json_is_success returns 0 for success:true"
}

test_json_is_success_false() {
    log_test_start "json_is_success returns 1 for success:false"

    if json_is_success '{"success":false,"error":"test"}'; then
        fail "success:false should return 1"
    else
        pass "success:false returns 1"
    fi

    log_test_pass "json_is_success returns 1 for success:false"
}

test_json_is_success_missing() {
    log_test_start "json_is_success returns 1 for missing success field"

    if json_is_success '{"data":"test"}'; then
        fail "missing success should return 1"
    else
        pass "missing success returns 1"
    fi

    log_test_pass "json_is_success returns 1 for missing success field"
}

#==============================================================================
# JSON Parsing Tests: json_escape()
#==============================================================================

test_json_escape_quotes() {
    log_test_start "json_escape escapes double quotes"

    local result
    result=$(json_escape 'say "hello"')
    assert_equals 'say \"hello\"' "$result" "Escape quotes"

    log_test_pass "json_escape escapes double quotes"
}

test_json_escape_backslash() {
    log_test_start "json_escape escapes backslashes"

    local result
    result=$(json_escape 'path\to\file')
    assert_equals 'path\\to\\file' "$result" "Escape backslashes"

    log_test_pass "json_escape escapes backslashes"
}

test_json_escape_newline() {
    log_test_start "json_escape escapes newlines"

    local result
    result=$(json_escape $'line1\nline2')
    assert_equals 'line1\nline2' "$result" "Escape newline"

    log_test_pass "json_escape escapes newlines"
}

test_json_escape_tab() {
    log_test_start "json_escape escapes tabs"

    local result
    result=$(json_escape $'col1\tcol2')
    assert_equals 'col1\tcol2' "$result" "Escape tab"

    log_test_pass "json_escape escapes tabs"
}

test_json_escape_combined() {
    log_test_start "json_escape handles multiple special chars"

    local result
    result=$(json_escape $'quote"\nbackslash\\')
    # Result should be: quote\"\nbackslash\\
    assert_contains "$result" '\"' "Contains escaped quote"
    assert_contains "$result" '\n' "Contains escaped newline"
    assert_contains "$result" '\\' "Contains escaped backslash"

    log_test_pass "json_escape handles multiple special chars"
}

test_json_escape_empty() {
    log_test_start "json_escape handles empty string"

    local result
    result=$(json_escape "")
    assert_empty "$result" "Empty input returns empty"

    log_test_pass "json_escape handles empty string"
}

#==============================================================================
# ntm_check_available Tests
#==============================================================================

test_ntm_check_available_not_installed() {
    log_test_start "ntm_check_available returns 1 when not installed"

    # Override PATH to ensure ntm is not found
    local old_path="$PATH"
    PATH="/nonexistent"

    ntm_check_available
    local exit_code=$?

    PATH="$old_path"

    assert_equals "1" "$exit_code" "Returns 1 when ntm not in PATH"

    log_test_pass "ntm_check_available returns 1 when not installed"
}

test_ntm_check_available_with_mock() {
    log_test_start "ntm_check_available returns 0 with mock ntm"

    local temp_bin
    temp_bin=$(create_temp_dir)

    # Create mock ntm that responds to --robot-status
    cat > "$temp_bin/ntm" << 'MOCK_EOF'
#!/usr/bin/env bash
case "$1" in
    --robot-status) echo '{"success":true}'; exit 0 ;;
    *) exit 1 ;;
esac
MOCK_EOF
    chmod +x "$temp_bin/ntm"

    local old_path="$PATH"
    PATH="$temp_bin:$PATH"

    ntm_check_available
    local exit_code=$?

    PATH="$old_path"

    assert_equals "0" "$exit_code" "Returns 0 with working mock ntm"

    log_test_pass "ntm_check_available returns 0 with mock ntm"
}

test_ntm_check_available_broken() {
    log_test_start "ntm_check_available returns 2 when ntm is broken"

    local temp_bin
    temp_bin=$(create_temp_dir)

    # Create mock ntm that fails on --robot-status
    cat > "$temp_bin/ntm" << 'MOCK_EOF'
#!/usr/bin/env bash
exit 1
MOCK_EOF
    chmod +x "$temp_bin/ntm"

    local old_path="$PATH"
    PATH="$temp_bin:$PATH"

    ntm_check_available
    local exit_code=$?

    PATH="$old_path"

    assert_equals "2" "$exit_code" "Returns 2 when ntm is broken"

    log_test_pass "ntm_check_available returns 2 when ntm is broken"
}

#==============================================================================
# Agent-sweep robot transport contracts
#==============================================================================

create_sweep_ntm_reply_fixture() {
    local fixture_dir
    fixture_dir=$(create_temp_dir) || return 1
    cat > "$fixture_dir/ntm" <<'MOCK_EOF'
#!/usr/bin/env bash
[[ -z "${NTM_REPLY_CALLS:-}" ]] || printf '%s\n' "$1" >> "$NTM_REPLY_CALLS"
[[ -z "${NTM_REPLY_ARGUMENTS:-}" ]] || printf '%s\n' "$@" > "$NTM_REPLY_ARGUMENTS"
for argument in "$@"; do
    case "$argument" in
        --msg-file=-) cat > "${NTM_REPLY_INPUT:-/dev/null}" ;;
        --msg=*) printf '%s' "${argument#--msg=}" > "${NTM_REPLY_INPUT:-/dev/null}" ;;
    esac
done
[[ -z "${NTM_REPLY_WARNING:-}" ]] || printf '%s\n' "$NTM_REPLY_WARNING" >&2
printf '%s' "$NTM_REPLY_JSON"
exit "${NTM_REPLY_EXIT:-0}"
MOCK_EOF
    chmod +x "$fixture_dir/ntm" || return 1
    printf '%s\n' "$fixture_dir"
}

# The exported fixture values are literal JSON, never shell command arguments.
# shellcheck disable=SC2089,SC2090
test_sweep_ntm_requires_confirmed_robot_results() {
    local fixture_dir response operation output rc expected
    fixture_dir=$(create_sweep_ntm_reply_fixture) || return 1
    local PATH="$fixture_dir:$PATH"
    local NTM_REPLY_JSON NTM_REPLY_EXIT=0
    export PATH NTM_REPLY_JSON NTM_REPLY_EXIT

    for response in '' 'not JSON' '{}' '[]' '{"success":"true"}' \
        '{"success":false,"error":"controlled refusal"}' \
        $'{"success":true}\n{"success":true}' \
        '{"success":true,"error":"still failed"}' \
        '{"success":true,"dry_run":true}' \
        '{"success":true,"session":"another-session"}'; do
        NTM_REPLY_JSON="$response"
        for operation in spawn send wait; do
            rc=0
            case "$operation" in
                spawn) output=$(ntm_spawn_session owned "$fixture_dir" 1) || rc=$?; expected=1 ;;
                send) output=$(ntm_send_prompt owned 'inspect the repository') || rc=$?; expected=1 ;;
                wait) output=$(ntm_wait_completion owned 1) || rc=$?; expected=2 ;;
            esac
            assert_equals "$expected" "$rc" "$operation refuses unconfirmed exit-zero result: $response"
            if [[ -n "$response" ]]; then
                assert_equals "$response" "$output" "The original $operation response is retained for diagnosis"
            else
                assert_equals false "$(printf '%s' "$output" | jq -r .success)" "Empty $operation output never becomes synthetic success"
            fi
        done
    done

    NTM_REPLY_JSON='{"success":true,"session":"owned","agents":[{"ready":false}]}'
    assert_fails "Spawn must confirm the requested agent is ready" ntm_spawn_session owned "$fixture_dir" 1
    NTM_REPLY_JSON='{"success":true,"condition":"generating"}'
    assert_fails "Waiting for idle cannot accept a different condition" ntm_wait_completion owned 1
    NTM_REPLY_JSON='{"success":true,"condition":"idle","timed_out":true}'
    assert_fails "Timed out observations never confirm completion" ntm_wait_completion owned 1
    NTM_REPLY_JSON='{"success":true,"condition":"idle","agents":[]}'
    assert_fails "An explicit empty agent set cannot confirm completion" ntm_wait_completion owned 1
    NTM_REPLY_JSON='{"success":true,"condition":"idle","agents":[{"pane":"0.1","state":"ERROR"}]}'
    assert_fails "An explicit agent error cannot confirm idle completion" ntm_wait_completion owned 1
    NTM_REPLY_JSON='{"success":true,"successful":["0.1"],"targets":["0.1","0.2"],"failed":[]}'
    assert_fails "Partial target delivery cannot authorize the next phase" ntm_send_prompt owned prompt
    NTM_REPLY_JSON='{"success":true,"delivered":false}'
    assert_fails "An undelivered prompt cannot authorize the next phase" ntm_send_prompt owned prompt
    NTM_REPLY_JSON='{"success":true}'
    assert_fails "Bare success without delivery evidence cannot authorize the next phase" ntm_send_prompt owned prompt
    NTM_REPLY_JSON='{"success":true,"targets":[],"failed":[]}'
    assert_fails "An empty target list is not delivery evidence" ntm_send_prompt owned prompt
    NTM_REPLY_JSON='{"success":true,"blocked":true}'
    assert_fails "A blocked prompt cannot authorize the next phase" ntm_send_prompt owned prompt
}

# The exported fixture values are literal JSON, never shell command arguments.
# shellcheck disable=SC2089,SC2090
test_sweep_ntm_preserves_success_and_process_errors() {
    local fixture_dir output rc
    fixture_dir=$(create_sweep_ntm_reply_fixture) || return 1
    local PATH="$fixture_dir:$PATH"
    local NTM_REPLY_JSON NTM_REPLY_EXIT=0 NTM_REPLY_WARNING='controlled diagnostic on stderr'
    export PATH NTM_REPLY_JSON NTM_REPLY_EXIT NTM_REPLY_WARNING

    NTM_REPLY_JSON='{"success":true,"session":"owned","agents":[{"pane":"0.1","ready":true}]}'
    rc=0
    output=$(ntm_spawn_session owned "$fixture_dir" 1 2>"$fixture_dir/spawn.stderr") || rc=$?
    assert_equals 0 "$rc" "Confirmed readiness succeeds despite a stderr diagnostic"
    assert_equals "$NTM_REPLY_JSON" "$output" "Robot stdout stays separate from diagnostics"
    assert_contains "$(cat "$fixture_dir/spawn.stderr")" "$NTM_REPLY_WARNING" "Spawn diagnostics remain available on stderr"

    NTM_REPLY_JSON='{"success":true,"session":"owned","targets":["0.1"],"successful":["0.1"],"failed":[],"blocked":false}'
    assert_success "A confirmed NTM delivery receipt succeeds" ntm_send_prompt owned prompt
    NTM_REPLY_JSON='{"success":true,"session":"owned","condition":"idle","agents_pending":[]}'
    assert_success "A confirmed idle transition succeeds" ntm_wait_completion owned 1
    NTM_REPLY_JSON='{"success":true,"session":"owned","condition":"idle","agents":[{"pane":"0.1","state":"WAITING"}],"agents_pending":[]}'
    assert_success "The native NTM idle-agent envelope succeeds" ntm_wait_completion owned 1

    NTM_REPLY_EXIT=3
    rc=0
    ntm_spawn_session owned "$fixture_dir" 1 >/dev/null 2>&1 || rc=$?
    assert_equals 3 "$rc" "Spawn preserves the actual failed process status"
    rc=0
    ntm_send_prompt owned prompt >/dev/null 2>&1 || rc=$?
    assert_equals 3 "$rc" "Delivery preserves the actual failed process status"
    rc=0
    ntm_wait_completion owned 1 >/dev/null 2>&1 || rc=$?
    assert_equals 3 "$rc" "Completion preserves the actual failed process status"
}

# The exported fixture values are literal JSON, never shell command arguments.
# shellcheck disable=SC2089,SC2090
test_sweep_ntm_prompt_delivery_is_atomic() {
    local fixture_dir prompt output rc=0 padding
    fixture_dir=$(create_sweep_ntm_reply_fixture) || return 1
    local PATH="$fixture_dir:$PATH"
    local NTM_REPLY_JSON='{"success":true,"session":"owned","successful":["0.1"],"targets":["0.1"],"failed":[]}' NTM_REPLY_EXIT=0
    local NTM_REPLY_CALLS="$fixture_dir/calls"
    local NTM_REPLY_INPUT="$fixture_dir/delivered" NTM_REPLY_ARGUMENTS="$fixture_dir/arguments" NTM_REPLY_WARNING=''
    export PATH NTM_REPLY_JSON NTM_REPLY_EXIT NTM_REPLY_CALLS NTM_REPLY_INPUT NTM_REPLY_ARGUMENTS NTM_REPLY_WARNING
    printf -v padding '%0262144d' 1
    local short_prompt=$'Read the complete instruction: café / λ.\nKeep trailing newlines.\n\n'
    local long_prompt=$'RU_COMPLETE_PROMPT_BEGIN\nUnicode café / λ, literal $(do not execute), quotes " and \'\n'"$padding"$'\nRU_COMPLETE_PROMPT_END\n\n'
    for prompt in "$short_prompt" "$long_prompt"; do
        printf '%s' "$prompt" > "$fixture_dir/expected"
        : > "$NTM_REPLY_CALLS"
        rc=0
        output=$(ntm_send_prompt owned "$prompt") || rc=$?
        assert_equals 0 "$rc" "The complete ${#prompt}-character prompt is accepted"
        assert_equals 1 "$(wc -l < "$NTM_REPLY_CALLS" | tr -d ' ')" "One logical prompt produces exactly one submission"
        assert_success "The receiver gets every byte, sentinel and trailing newline" cmp -s "$fixture_dir/expected" "$NTM_REPLY_INPUT"
        assert_contains "$(cat "$NTM_REPLY_ARGUMENTS")" '--msg-file=-' "NTM receives the prompt through its stdin file API"
        assert_not_contains "$(cat "$NTM_REPLY_ARGUMENTS")" '--msg=' "Prompt content is absent from process arguments"
        assert_equals "$NTM_REPLY_JSON" "$output" "The native delivery receipt is retained"
    done

    NTM_REPLY_JSON='{"success":false,"error":"not delivered"}'
    : > "$NTM_REPLY_CALLS"
    rc=0
    output=$(ntm_send_prompt owned "$prompt") || rc=$?
    assert_equals 1 "$rc" "An unconfirmed full prompt remains a failure"
    assert_equals 1 "$(wc -l < "$NTM_REPLY_CALLS" | tr -d ' ')" "A refusal never causes partial or fallback submissions"
    assert_equals "$NTM_REPLY_JSON" "$output" "Refusal details are preserved"

    NTM_REPLY_EXIT=3
    NTM_REPLY_WARNING='controlled delivery diagnostic'
    : > "$NTM_REPLY_CALLS"
    rc=0
    output=$(ntm_send_prompt owned "$prompt" 2> "$fixture_dir/send.stderr") || rc=$?
    assert_equals 3 "$rc" "Large prompt delivery preserves the actual nonzero process status"
    assert_equals 1 "$(wc -l < "$NTM_REPLY_CALLS" | tr -d ' ')" "A failed operation is submitted once"
    assert_equals "$NTM_REPLY_JSON" "$output" "Native error stdout remains unchanged"
    assert_contains "$(cat "$fixture_dir/send.stderr")" "$NTM_REPLY_WARNING" "Native diagnostics remain on stderr"
}

create_native_sweep_ntm_fixture() {
    local fixture_dir
    fixture_dir=$(create_temp_dir) || return 1
    : > "$fixture_dir/ntm.calls"
    : > "$fixture_dir/tmux.calls"
    cat > "$fixture_dir/ntm" <<'NTM_SWEEP'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$SWEEP_NATIVE_ROOT/ntm.calls"
case "${1:-}" in
    --robot-spawn=*)
        session=${1#--robot-spawn=}
        printf '%s\n' "$session" > "$SWEEP_NATIVE_ROOT/session"
        case "$SWEEP_NATIVE_SCENARIO" in
            resource_busy)
                printf 'replaced\n' > "$SWEEP_NATIVE_ROOT/replaced"
                jq -cn --arg session "$session" '{success:false,session:$session,error_code:"RESOURCE_BUSY",agents:[{pane:"0.1",pane_id:"%201",type:"claude",ready:false}]}'
                exit 1 ;;
            partial_unknown)
                printf '%s\n' '{"success":false,"error_code":"INTERNAL_ERROR","error":"created without attributable pane evidence"}'
                exit 3 ;;
            partial_owned)
                jq -cn --arg session "$session" '{success:false,session:$session,error_code:"INTERNAL_ERROR",agents:[{pane:"0.1",pane_id:"%101",type:"claude",ready:false}]}'
                exit 3 ;;
            missing_uid)
                jq -cn --arg session "$session" '{success:true,session:$session,agents:[{pane:"0.1",type:"claude",ready:true}]}'
                exit 0 ;;
            replace_spawn) printf 'replaced\n' > "$SWEEP_NATIVE_ROOT/replaced" ;;
        esac
        jq -cn --arg session "$session" '{success:true,session:$session,agents:[{pane:"0.0",pane_id:"%100",type:"user",ready:true},{pane:"0.1",pane_id:"%101",type:"claude",ready:true}]}'
        ;;
    --robot-send=*)
        [[ "$#" == 4 && "$2" == --msg-file=- && "$3" == --panes=%101 && "$4" == --type=claude ]] || exit 4
        [[ ! -f "$SWEEP_NATIVE_ROOT/replaced" && ! -f "$SWEEP_NATIVE_ROOT/stopped" ]] || exit 3
        cat > "$SWEEP_NATIVE_ROOT/delivered"
        if [[ "$SWEEP_NATIVE_SCENARIO" == replace_send ]]; then printf 'replaced\n' > "$SWEEP_NATIVE_ROOT/replaced"; fi
        printf '%s\n' '{"success":true,"targets":["0.1"],"successful":["0.1"],"failed":[]}'
        ;;
    --robot-wait=*)
        if [[ "$SWEEP_NATIVE_SCENARIO" == replace_wait ]]; then printf 'replaced\n' > "$SWEEP_NATIVE_ROOT/replaced"; fi
        case "$SWEEP_NATIVE_SCENARIO" in
            rate_limit_*|agent_error_native)
                condition=idle
                targeted=false
                typed=false
                for arg in "$@"; do
                    case "$arg" in
                        --condition=*) condition=${arg#*=} ;;
                        --panes=%101) targeted=true ;;
                        --type=claude) typed=true ;;
                    esac
                done
                [[ "$targeted" == true && "$typed" == true ]] || exit 4
                case "$condition" in
                    rate_limited)
                        if [[ "$SWEEP_NATIVE_SCENARIO" == agent_error_native ]]; then
                            jq -cn --arg session "${1#*=}" '{success:false,session:$session,condition:"rate_limited",timed_out:true,error_code:"TIMEOUT",agents:[]}'
                            exit 1
                        fi
                        pane=%101
                        [[ "$SWEEP_NATIVE_SCENARIO" != rate_limit_wrong_pane ]] || pane=%102
                        jq -cn --arg session "${1#*=}" --arg pane "$pane" '{success:true,session:$session,condition:"rate_limited",agents:[{pane:$pane,state:"ERROR",agent_type:"claude"}],agents_pending:[]}'
                        exit 0
                        ;;
                    rate_limit_lifted)
                        if [[ "$SWEEP_NATIVE_SCENARIO" == rate_limit_replace_clearance ]]; then
                            printf 'replaced\n' > "$SWEEP_NATIVE_ROOT/replaced"
                        fi
                        pane=%101
                        [[ "$SWEEP_NATIVE_SCENARIO" != rate_limit_bad_clearance ]] || pane=%102
                        jq -cn --arg session "${1#*=}" --arg pane "$pane" '{success:true,session:$session,condition:"rate_limit_lifted",agents:[{pane:$pane,state:"WAITING",agent_type:"claude"}],agents_pending:[]}'
                        exit 0
                        ;;
                    idle)
                        if [[ ! -f "$SWEEP_NATIVE_ROOT/observed-error" ]]; then
                            : > "$SWEEP_NATIVE_ROOT/observed-error"
                            jq -cn --arg session "${1#*=}" '{success:false,session:$session,condition:"idle",error_code:"AGENT_ERROR",error:"agent error detected",agents:[{pane:"%101",state:"ERROR",agent_type:"claude"}]}'
                            exit 1
                        fi
                        ;;
                esac
                ;;
        esac
        jq -cn --arg session "${1#*=}" '{success:true,session:$session,condition:"idle",agents:[{pane:"%101",state:"WAITING",agent_type:"claude"}],agents_pending:[]}'
        ;;
    *) printf 'unowned endpoint operation\n' > "$SWEEP_NATIVE_ROOT/forbidden"; exit 4 ;;
esac
NTM_SWEEP
    cat > "$fixture_dir/tmux" <<'TMUX_SWEEP'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$SWEEP_NATIVE_ROOT/tmux.calls"
case "${1:-}" in
    has-session)
        [[ "$SWEEP_NATIVE_SCENARIO" != unknown ]] || exit 2
        [[ "$SWEEP_NATIVE_SCENARIO" != existing ]] || exit 0
        [[ -f "$SWEEP_NATIVE_ROOT/session" && ! -f "$SWEEP_NATIVE_ROOT/stopped" ]] || exit 1
        [[ "${3#=}" == "$(cat "$SWEEP_NATIVE_ROOT/session")" ]] || exit 1
        ;;
    display-message)
        [[ -f "$SWEEP_NATIVE_ROOT/session" && ! -f "$SWEEP_NATIVE_ROOT/stopped" ]] || exit 1
        server_pid=7777
        [[ ! -f "$SWEEP_NATIVE_ROOT/restarted" ]] || server_pid=8888
        if [[ "${4:-}" == %101 && ! -f "$SWEEP_NATIVE_ROOT/replaced" ]]; then
            printf '%s %s 0.1 %%101 %s\n' '$42' "$(cat "$SWEEP_NATIVE_ROOT/session")" "$server_pid"
        elif [[ "${4:-}" == %201 && -f "$SWEEP_NATIVE_ROOT/replaced" ]]; then
            printf '%s %s 0.1 %%201 %s\n' '$43' "$(cat "$SWEEP_NATIVE_ROOT/session")" "$server_pid"
        else exit 1; fi
        ;;
    capture-pane)
        [[ "${2:-}" == -t && "${3:-}" == %101 && ! -f "$SWEEP_NATIVE_ROOT/replaced" && ! -f "$SWEEP_NATIVE_ROOT/stopped" ]] || exit 2
        printf 'owned sweep pane\n'
        if [[ "$SWEEP_NATIVE_SCENARIO" == replace_capture ]]; then printf 'replaced\n' > "$SWEEP_NATIVE_ROOT/replaced"; fi
        ;;
    kill-session)
        printf 'unguarded kill\n' > "$SWEEP_NATIVE_ROOT/forbidden"
        exit 2
        ;;
    if-shell)
        [[ "${2:-}" == -F && "${3:-}" == -t && "${4:-}" == '$42:' ]] || exit 2
        if [[ "$SWEEP_NATIVE_SCENARIO" == restart_cleanup ]]; then printf 'restarted\n' > "$SWEEP_NATIVE_ROOT/restarted"; fi
        [[ ! -f "$SWEEP_NATIVE_ROOT/replaced" && ! -f "$SWEEP_NATIVE_ROOT/stopped" ]] || exit 1
        server_pid=7777
        [[ ! -f "$SWEEP_NATIVE_ROOT/restarted" ]] || server_pid=8888
        session=$(cat "$SWEEP_NATIVE_ROOT/session")
        expected="#{&&:#{==:#{pid},$server_pid},#{&&:#{==:#{session_id},\$42},#{==:#{session_name},$session}}}"
        [[ "${5:-}" == "$expected" ]] || exit 0
        [[ "${6:-}" == "kill-session -t '\$42'" ]] || { printf 'unowned kill\n' > "$SWEEP_NATIVE_ROOT/forbidden"; exit 2; }
        cat "$SWEEP_NATIVE_ROOT/session" > "$SWEEP_NATIVE_ROOT/stopped"
        printf '%s\n' '{"cleanup":"owned"}'
        ;;
    list-sessions)
        server_pid=7777
        [[ ! -f "$SWEEP_NATIVE_ROOT/restarted" ]] || server_pid=8888
        if [[ -f "$SWEEP_NATIVE_ROOT/replaced" ]]; then printf '%s %s %s\n' "$server_pid" '$43' "$(cat "$SWEEP_NATIVE_ROOT/session")";
        elif [[ -f "$SWEEP_NATIVE_ROOT/session" && ! -f "$SWEEP_NATIVE_ROOT/stopped" ]]; then printf '%s %s %s\n' "$server_pid" '$42' "$(cat "$SWEEP_NATIVE_ROOT/session")"; fi
        ;;
    *) printf 'unowned tmux operation\n' > "$SWEEP_NATIVE_ROOT/forbidden"; exit 4 ;;
esac
TMUX_SWEEP
    chmod +x "$fixture_dir/ntm" "$fixture_dir/tmux" || return 1
    printf '%s\n' "$fixture_dir"
}

test_sweep_refused_spawn_never_adopts_existing_session() {
    local fixture_dir mode rc original_path="$PATH"
    local PATH="$original_path" SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
    local RUN_ID=native-sweep RUN_ARTIFACTS_DIR SWEEP_SESSION_DIR SWEEP_CANCEL_FILE
    local SWEEP_JOURNAL_FAILED=false AGENT_SWEEP_KEEP_SESSIONS=false AGENT_SWEEP_KEEP_SESSIONS_ON_FAIL=false
    local rp="$PROJECT_DIR" rn=ownership repo_key=native_fixture artifact_dir session_name SWEEP_LAST_SESSION_NAME
    export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
    for mode in existing unknown resource_busy partial_unknown missing_uid replace_spawn; do
        fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
        PATH="$fixture_dir:$original_path" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO="$mode"
        RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
        mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" || return 1
        artifact_dir=$(setup_repo_artifact_dir "$rp") || return 1
        session_name='' SWEEP_LAST_SESSION_NAME=''
        rc=0
        start_sweep_workflow_session > "$fixture_dir/start.stdout" 2> "$fixture_dir/start.stderr" || rc=$?
        assert_equals 1 "$rc" "$mode cannot start an owned sweep session"
        assert_equals '' "$SWEEP_LAST_SESSION_NAME" "$mode never records an unowned session as its own"
        assert_file_not_exists "$SWEEP_SESSION_DIR/$session_name.json" "$mode leaves no ownership record"
        assert_fails "$mode cannot send to the requested name" sweep_send_prompt "$session_name" 'Unowned instruction'
        assert_fails "$mode cannot capture the requested name" sweep_capture_pane_output "$session_name"
        cleanup_agent_sweep_sessions true
        : > "$SWEEP_CANCEL_FILE"
        assert_fails "$mode cancellation remains a failure" agent_sweep_check_cancelled "$rp" "$session_name"
        assert_file_not_exists "$fixture_dir/delivered" "$mode sends no instruction"
        assert_file_not_exists "$fixture_dir/stopped" "$mode preserves the existing or unconfirmed session"
        assert_file_not_exists "$fixture_dir/forbidden" "$mode performs no name-based fallback"
        assert_not_contains "$(cat "$fixture_dir/tmux.calls")" 'capture-pane' "$mode never reads an unowned pane"
        assert_not_contains "$(cat "$fixture_dir/tmux.calls")" 'kill-session' "$mode never kills an unowned session"
        if [[ "$mode" == existing || "$mode" == unknown ]]; then
            assert_equals '' "$(cat "$fixture_dir/ntm.calls")" "$mode refuses before any native spawn"
        fi
    done
}

test_sweep_partial_spawn_cleanup_uses_confirmed_identity() {
    local fixture_dir rc=0
    fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO=partial_owned
    local RUN_ID=native-sweep RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions" SWEEP_CANCEL_FILE=''
    local SWEEP_JOURNAL_FAILED=false AGENT_SWEEP_KEEP_SESSIONS=false AGENT_SWEEP_KEEP_SESSIONS_ON_FAIL=false
    local rp="$PROJECT_DIR" rn=ownership repo_key=native_fixture artifact_dir session_name='' SWEEP_LAST_SESSION_NAME=''
    export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
    mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" || return 1
    artifact_dir=$(setup_repo_artifact_dir "$rp") || return 1
    start_sweep_workflow_session > "$fixture_dir/start.stdout" 2> "$fixture_dir/start.stderr" || rc=$?
    assert_equals 1 "$rc" "A partially created session remains a failed workflow"
    assert_equals '' "$(cat "$fixture_dir/start.stdout")" "Cleanup output cannot corrupt the sweep JSON stream"
    assert_equals "$session_name" "$(cat "$fixture_dir/stopped")" "Only the explicitly identified partial session is stopped"
    assert_success "The retained ownership record binds stable identities" jq -e \
        '.tmux_session_id == "$42" and .server_pid == "7777" and .pane_uid == "%101" and .pane == "0.1"' "$SWEEP_SESSION_DIR/$session_name.json"
    assert_contains "$(cat "$fixture_dir/tmux.calls")" 'capture-pane -t %101' "Partial creation captures only its identified pane"
    assert_contains "$(cat "$fixture_dir/tmux.calls")" "kill-session -t '\$42'" "Partial cleanup uses the stable session ID"
    assert_file_not_exists "$fixture_dir/delivered" "An unready partial session receives no prompt"
    assert_file_not_exists "$fixture_dir/forbidden" "Partial cleanup never falls back to a session name"
}

test_sweep_native_rate_limit_recovery() {
    local fixture_dir
    fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
    (
        reset_subshell_counters
        local PATH="$fixture_dir:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO=rate_limit_recover
        local RUN_ID=native-cooldown RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions"
        local AGENT_SWEEP_STATE_DIR="$fixture_dir/state" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
        local SWEEP_JOURNAL_FAILED=false rp="$PROJECT_DIR" rn=cooldown repo_key=native_cooldown artifact_dir session_name='' SWEEP_LAST_SESSION_NAME=''
        local clock_file="$fixture_dir/clock" output rc=0 calls elapsed remaining
        export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
        mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" "$AGENT_SWEEP_STATE_DIR/locks"
        printf '1000\n' > "$clock_file"
        # Only time is controlled: native-shaped CLI receipts, session/pane
        # binding, shared-state I/O, and prompt transport all run normally.
        date() { if [[ "$*" == +%s ]]; then cat "$clock_file"; else command date "$@"; fi; }
        sleep() {
            if [[ "$1" == 0.05 ]]; then command sleep "$@"; return; fi
            printf '%s\n' "$(($(cat "$clock_file") + 1))" > "$clock_file"
        }
        artifact_dir=$(setup_repo_artifact_dir "$rp") || exit 1
        assert_success "Recovery fixture owns its ready session" start_sweep_workflow_session
        assert_success "The planning prompt is delivered once" sweep_send_prompt "$session_name" 'One retained planning turn' 1120
        output=$(sweep_wait_completion "$session_name" 120 1120) || rc=$?
        assert_equals 0 "$rc" "A native-confirmed provider limit recovers within the phase budget"
        assert_success "Recovered receipt confirms the original pane" sweep_wait_receipt_matches "$output" "$session_name" idle %101
        calls=$(cat "$fixture_dir/ntm.calls")
        assert_equals 1 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Recovery never resends the planning prompt"
        assert_equals 2 "$(grep -c -- '--condition=idle' "$fixture_dir/ntm.calls")" "Only the retained turn is waited twice"
        assert_equals 1 "$(grep -c -- '--transition' "$fixture_dir/ntm.calls")" "Recovery does not require a second busy transition"
        assert_contains "$calls" '--condition=rate_limited --wait-timeout=1s --panes=%101 --type=claude' "Native predicate confirms only the owned pane"
        elapsed=$(($(cat "$clock_file") - 1000))
        remaining=$((120 - elapsed))
        assert_true "[[ $elapsed -ge 23 && $elapsed -le 37 ]]" "The first shared cooldown uses 30 seconds with bounded jitter"
        assert_contains "$calls" "--condition=rate_limit_lifted --wait-timeout=${remaining}s --panes=%101 --type=claude" "Provider recovery receives only the remaining phase budget"
        assert_contains "$calls" "--condition=idle --wait-timeout=${remaining}s --exit-on-error --panes=%101 --type=claude" "The final completion wait shares the original deadline"
        assert_equals 30 "$(jq -r .delay "$AGENT_SWEEP_STATE_DIR/backoff.state")" "The nominal shared delay is persisted"
        assert_file_not_exists "$fixture_dir/forbidden" "No recovery operation falls back to an unowned endpoint"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native rate-limit recovery invariants hold"
}

test_sweep_native_rate_limit_failure_boundaries() {
    local mode fixture_dir
    for mode in agent_error_native rate_limit_wrong_pane rate_limit_bad_clearance rate_limit_replace_clearance rate_limit_deadline rate_limit_cancel; do
        fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
        (
            reset_subshell_counters
            local PATH="$fixture_dir:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO="$mode"
            local RUN_ID=native-cooldown RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions"
            local AGENT_SWEEP_STATE_DIR="$fixture_dir/state" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
            local SWEEP_JOURNAL_FAILED=false rp="$PROJECT_DIR" rn=cooldown repo_key=native_cooldown artifact_dir session_name='' SWEEP_LAST_SESSION_NAME=''
            local clock_file="$fixture_dir/clock" output rc=0 deadline=1120 expected=AGENT_ERROR
            export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
            mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" "$AGENT_SWEEP_STATE_DIR/locks"
            printf '1000\n' > "$clock_file"
            date() { if [[ "$*" == +%s ]]; then cat "$clock_file"; else command date "$@"; fi; }
            sleep() {
                if [[ "$1" == 0.05 ]]; then command sleep "$@"; return; fi
                printf '%s\n' "$(($(cat "$clock_file") + 1))" > "$clock_file"
                if [[ "$mode" == rate_limit_cancel ]]; then : > "$SWEEP_CANCEL_FILE"; fi
            }
            artifact_dir=$(setup_repo_artifact_dir "$rp") || exit 1
            assert_success "$mode starts with an owned session" start_sweep_workflow_session
            assert_success "$mode delivers one prompt" sweep_send_prompt "$session_name" 'One retained planning turn' "$deadline"
            case "$mode" in
                rate_limit_bad_clearance) expected=INVALID_RESPONSE ;;
                rate_limit_replace_clearance) expected=SESSION_NOT_FOUND ;;
                rate_limit_deadline) deadline=1002; expected=TIMEOUT ;;
                rate_limit_cancel) expected=CANCELED ;;
            esac
            output=$(sweep_wait_completion "$session_name" 120 "$deadline") || rc=$?
            assert_true "[[ $rc -ne 0 ]]" "$mode remains a failed phase"
            assert_equals "$expected" "$(printf '%s' "$output" | jq -r .error_code)" "$mode reports its actual failure kind"
            assert_equals 1 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "$mode never retries the prompt"
            assert_equals 1 "$(grep -c -- '--condition=idle' "$fixture_dir/ntm.calls")" "$mode never accepts a later idle reply"
            case "$mode" in
                agent_error_native|rate_limit_wrong_pane)
                    assert_file_not_exists "$AGENT_SWEEP_STATE_DIR/backoff.state" "$mode cannot publish an unconfirmed global cooldown"
                    assert_equals 1000 "$(cat "$clock_file")" "$mode adds no synthetic retry wait"
                    ;;
                rate_limit_deadline)
                    assert_equals 1002 "$(cat "$clock_file")" "Cooldown ends at the original phase deadline"
                    assert_not_contains "$(cat "$fixture_dir/ntm.calls")" '--condition=rate_limit_lifted' "An expired phase cannot start another provider wait"
                    ;;
                rate_limit_cancel)
                    assert_equals 1001 "$(cat "$clock_file")" "Cancellation interrupts cooldown after one polling interval"
                    assert_not_contains "$(cat "$fixture_dir/ntm.calls")" '--condition=rate_limit_lifted' "Cancellation cannot start another provider wait"
                    ;;
            esac
            assert_file_not_exists "$fixture_dir/forbidden" "$mode never uses an unowned endpoint"
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode recovery boundary is enforced"
    done
}

test_sweep_cooldown_before_prompt_failures() {
    local mode fixture_dir
    for mode in deadline cancel invalid artifact; do
        fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
        (
            reset_subshell_counters
            local PATH="$fixture_dir:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO=ok
            local RUN_ID=native-cooldown RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions"
            local AGENT_SWEEP_STATE_DIR="$fixture_dir/state" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
            local SWEEP_JOURNAL_FAILED=false rp="$PROJECT_DIR" rn=cooldown repo_key=native_cooldown artifact_dir session_name='' SWEEP_LAST_SESSION_NAME=''
            local RESULTS_FILE="$fixture_dir/results" RESULTS_LOCK_DIR='' clock_file="$fixture_dir/clock" expected rc=0
            export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
            mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" "$AGENT_SWEEP_STATE_DIR/locks"
            printf '1000\n' > "$clock_file"
            date() { if [[ "$*" == +%s ]]; then cat "$clock_file"; else command date "$@"; fi; }
            sleep() {
                if [[ "$1" == 0.05 ]]; then command sleep "$@"; return; fi
                printf '%s\n' "$(($(cat "$clock_file") + 1))" > "$clock_file"
            }
            log_activity_snapshot() { :; }
            artifact_dir=$(setup_repo_artifact_dir "$rp") || exit 1
            assert_success "$mode begins with an owned session" start_sweep_workflow_session
            printf '%s\n' '{"pause_until":1020}' > "$AGENT_SWEEP_STATE_DIR/backoff.state"
            case "$mode" in
                deadline) expected=TIMEOUT ;;
                cancel) expected=CANCELED; : > "$SWEEP_CANCEL_FILE" ;;
                invalid) expected=COOLDOWN_ERROR; printf 'incomplete\n' > "$AGENT_SWEEP_STATE_DIR/backoff.state" ;;
                artifact) expected=ARTIFACT_ERROR; mkdir "$artifact_dir/phase2_send.log" ;;
            esac
            sweep_run_phase_step phase2 send 1000 sweep_send_prompt "$session_name" 'Must remain undelivered' 1002 || rc=$?
            assert_equals 1 "$rc" "$mode remains a failed phase before prompt delivery"
            assert_success "$mode persists the actual phase failure" jq -es --arg expected "$expected" \
                'any(.[]; .action == "phase2" and .message == $expected)' "$RESULTS_FILE"
            assert_file_not_exists "$fixture_dir/delivered" "$mode never submits a prompt"
            assert_not_contains "$(cat "$fixture_dir/ntm.calls")" '--robot-wait=' "$mode starts no completion wait"
            if [[ "$mode" == deadline ]]; then
                assert_success "The timeout records time spent waiting for the peer cooldown" jq -es \
                    'any(.[]; .action == "phase2" and .status == "timeout" and .duration == 2)' "$RESULTS_FILE"
            fi
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode pre-delivery cooldown boundary is enforced"
    done
}

test_sweep_replacement_cannot_receive_work_or_cleanup() {
    local fixture_dir mode rc expected_rc record original_path="$PATH"
    local PATH="$original_path" SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
    local RUN_ID=native-sweep RUN_ARTIFACTS_DIR SWEEP_SESSION_DIR SWEEP_CANCEL_FILE
    local SWEEP_JOURNAL_FAILED=false AGENT_SWEEP_KEEP_SESSIONS=false AGENT_SWEEP_KEEP_SESSIONS_ON_FAIL=false
    local rp="$PROJECT_DIR" rn=ownership repo_key=native_fixture artifact_dir session_name SWEEP_LAST_SESSION_NAME
    export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
    for mode in replace_before_send replace_send replace_wait replace_capture restart_before_send restart_cleanup; do
        fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
        PATH="$fixture_dir:$original_path" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO="$mode"
        RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
        mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" || return 1
        artifact_dir=$(setup_repo_artifact_dir "$rp") || return 1
        session_name='' SWEEP_LAST_SESSION_NAME=''
        assert_success "$mode initially owns its ready session" start_sweep_workflow_session
        record=$(sweep_session_record "$session_name") || return 1
        assert_equals '$42' "$(printf '%s' "$record" | jq -r .tmux_session_id)" "$mode retains the original session ID"
        rc=0 expected_rc=1
        case "$mode" in
            replace_before_send)
                printf 'replaced\n' > "$fixture_dir/replaced"
                sweep_send_prompt "$session_name" 'Complete instruction' > "$fixture_dir/result" || rc=$?
                assert_file_not_exists "$fixture_dir/delivered" "A replacement before send receives no prompt"
                ;;
            replace_send)
                sweep_send_prompt "$session_name" 'Complete instruction' > "$fixture_dir/result" || rc=$?
                assert_equals 'Complete instruction' "$(cat "$fixture_dir/delivered")" "The original pane receives the one complete instruction"
                assert_contains "$(cat "$fixture_dir/ntm.calls")" '--panes=%101' "Delivery is restricted to the owned stable pane"
                ;;
            replace_wait)
                (
                    # This tests replacement, not expiry. Leave both the fake
                    # phase clock and real host supervisor enough time to inspect
                    # the receipt; hostile-deadline tests cover actual timeouts.
                    date() { if [[ "$*" == +%s ]]; then printf '1000\n'; else command date "$@"; fi; }
                    sweep_wait_completion "$session_name" 30
                ) > "$fixture_dir/result" || rc=$?
                assert_file_exists "$fixture_dir/replaced" "The session is replaced inside the native wait"
                assert_success "Completion reports the changed session binding" jq -e \
                    '.success == false and .error_code == "SESSION_NOT_FOUND"' "$fixture_dir/result"
                ;;
            replace_capture)
                sweep_capture_pane_output "$session_name" > "$fixture_dir/result" || rc=$?
                assert_equals '' "$(cat "$fixture_dir/result")" "Replaced capture cannot release stale pane output"
                ;;
            restart_before_send)
                printf 'restarted\n' > "$fixture_dir/restarted"
                sweep_send_prompt "$session_name" 'Complete instruction' > "$fixture_dir/result" || rc=$?
                assert_file_not_exists "$fixture_dir/delivered" "Reused pane/session IDs on a new server receive no prompt"
                ;;
            restart_cleanup)
                expected_rc=0
                sweep_stop_session "$session_name" || rc=$?
                assert_file_exists "$fixture_dir/restarted" "The fixture restarts the server inside the cleanup request"
                ;;
        esac
        assert_equals "$expected_rc" "$rc" "$mode acts only on the original server and session"
        cleanup_agent_sweep_sessions true
        : > "$SWEEP_CANCEL_FILE"
        assert_fails "$mode cancellation refuses further work" agent_sweep_check_cancelled "$rp" "$session_name"
        assert_file_not_exists "$fixture_dir/stopped" "$mode preserves the replacement session"
        assert_file_not_exists "$fixture_dir/forbidden" "$mode never kills a name or replacement ID"
        assert_contains "$(cat "$fixture_dir/tmux.calls")" "kill-session -t '\$42'" "$mode cleanup remains pinned to the original session ID"
    done
}

test_sweep_worker_registry_survives_parallel_shell_scope() {
    local fixture_dir
    fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO=ok
    local RUN_ID=native-sweep RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
    local SWEEP_JOURNAL_FAILED=false AGENT_SWEEP_KEEP_SESSIONS=true AGENT_SWEEP_KEEP_SESSIONS_ON_FAIL=false
    local rp="$PROJECT_DIR" rn=ownership repo_key=native_fixture artifact_dir session_name='' SWEEP_LAST_SESSION_NAME=''
    export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO
    mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" || return 1
    artifact_dir=$(setup_repo_artifact_dir "$rp") || return 1
    assert_success "A worker shell records its confirmed ownership" bash -c '
        source "$1/ru"
        RUN_ID=native-sweep RUN_ARTIFACTS_DIR="$2/artifacts" SWEEP_SESSION_DIR="$2/sessions"
        rp="$1" rn=ownership repo_key=native_fixture artifact_dir="$2/artifacts" session_name=""
        start_sweep_workflow_session
    ' _ "$PROJECT_DIR" "$fixture_dir"
    cleanup_agent_sweep_sessions
    assert_file_not_exists "$fixture_dir/stopped" "Normal parent cleanup honors session retention"
    cleanup_agent_sweep_sessions true
    assert_equals "$(cat "$fixture_dir/session")" "$(cat "$fixture_dir/stopped")" "Cancellation finds the worker record and stops exactly its session"
    assert_file_not_exists "$fixture_dir/forbidden" "Parent cleanup never enumerates or stops unrelated names"
}

# Native endpoints that ignore TERM and leave a child behind unless the host
# drains their entire process group. Unblocked operations use the existing
# native-shaped fixture, including stable session/pane ownership checks.
create_sweep_blocking_transport_fixture() {
    local fixture_dir
    fixture_dir=$(create_native_sweep_ntm_fixture) || return 1
    mkdir "$fixture_dir/blocking" || return 1
    cat > "$fixture_dir/blocking/endpoint" <<'SWEEP_BLOCKING'
#!/usr/bin/env bash
set -uo pipefail
tool=${0##*/}
stage=''
case "$tool:${1:-}" in
    ntm:--robot-status) stage=status ;;
    ntm:--robot-spawn=*) stage=spawn ;;
    ntm:--robot-send=*) stage=send ;;
    ntm:--robot-wait=*)
        stage=wait
        for arg in "$@"; do
            case "$arg" in
                --condition=rate_limited) stage=rate_limited ;;
                --condition=rate_limit_lifted) stage=rate_limit_lifted ;;
            esac
        done ;;
    tmux:has-session) stage=has_session ;;
    tmux:display-message) stage=binding ;;
    tmux:capture-pane) stage=capture ;;
    tmux:if-shell)
        [[ "${SWEEP_BLOCK_STAGE:-}" != cleanup_list ]] || exit 1
        stage=cleanup ;;
    tmux:list-sessions) stage=cleanup_list ;;
esac
if [[ -n "$stage" && "$stage" == "${SWEEP_BLOCK_STAGE:-}" ]]; then
    if [[ "${SWEEP_BLOCK_RECEIPT:-false}" == true ]]; then
        "$SWEEP_NATIVE_ROOT/$tool" "$@" || true
    fi
    trap '' TERM
    endpoint_pid=$BASHPID
    endpoint_group=$(ps -o pgid= -p "$endpoint_pid")
    printf '%s %s\n' "$endpoint_pid" "$endpoint_group" >> "$SWEEP_NATIVE_ROOT/blocked.pids"
    (
        trap '' TERM
        child_pid=$BASHPID
        child_group=$(ps -o pgid= -p "$child_pid")
        printf '%s %s\n' "$child_pid" "$child_group" >> "$SWEEP_NATIVE_ROOT/blocked.pids"
        sleep 8
        printf '%s\n' "$stage" > "$SWEEP_NATIVE_ROOT/late-side-effect"
    ) &
    wait "$!"
    exit 0
fi
if [[ "$stage" == status ]]; then printf '{"success":true}\n'; exit 0; fi
exec "$SWEEP_NATIVE_ROOT/$tool" "$@"
SWEEP_BLOCKING
    chmod +x "$fixture_dir/blocking/endpoint" || return 1
    ln -s endpoint "$fixture_dir/blocking/ntm" || return 1
    ln -s endpoint "$fixture_dir/blocking/tmux" || return 1
    printf '%s\n' "$fixture_dir"
}

assert_sweep_blocked_transport_stopped() {
    local fixture_dir="$1" pid group state seen=0 member_group member_state live_members=0
    assert_file_exists "$fixture_dir/blocked.pids" "The actual blocking endpoint and child started"
    [[ -f "$fixture_dir/blocked.pids" ]] || return 1
    while read -r pid group; do
        ((seen++))
        state=$(ps -o stat= -p "$pid" 2>/dev/null) || state=''
        state="${state//[[:space:]]/}"
        assert_true "[[ -z '$state' || '$state' == Z* ]]" "Owned process $pid is no longer live after transport cancellation"
        while read -r member_group member_state; do
            if [[ "$member_group" == "$group" && "$member_state" != Z* ]]; then ((live_members++)); fi
        done < <(ps -ax -o pgid= -o stat=)
    done < "$fixture_dir/blocked.pids"
    assert_equals 2 "$seen" "The TERM-resistant endpoint and its real child are both observed"
    assert_equals 0 "$live_members" "No live stdin writer, endpoint, or descendant remains in the owned group"
    assert_file_not_exists "$fixture_dir/late-side-effect" "A killed child cannot perform its delayed side effect"
}

test_sweep_relative_transport_budget() {
    local fixture_dir
    fixture_dir=$(create_temp_dir) || return 1
    (
        reset_subshell_counters
        local artifact_dir="$fixture_dir" SWEEP_CANCEL_FILE='' output rc attempt clock_file="$fixture_dir/clock"
        printf '1000\n' > "$clock_file"
        # A forward wall-clock tick must not shorten a relative one-second
        # command budget. Absolute planning deadlines are tested separately.
        date() {
            if [[ "$*" == +%s ]]; then
                local tick
                tick=$(cat "$clock_file")
                printf '%s\n' "$((tick + 1))" > "$clock_file"
                printf '%s\n' "$tick"
            else command date "$@"; fi
        }
        rc=0
        sweep_capture_transport output 0 1 printf '%s' complete || rc=$?
        assert_equals 0 "$rc" "A wall-clock rollover cannot time out an immediate relative operation"
        assert_equals complete "$output" "The immediate command response is retained"
        unset -f date
        # Repeated real work crosses SECONDS boundaries as well as wall-clock
        # boundaries. Each operation completes within its full relative budget.
        relative_transport_work() { command sleep 0.2; printf '%s' complete; }
        for ((attempt=0; attempt<12; attempt++)); do
            rc=0
            sweep_capture_transport output 0 1 relative_transport_work || rc=$?
            assert_equals 0 "$rc" "Relative operation $attempt receives its complete one-second budget"
            assert_equals complete "$output" "Relative operation $attempt retains its completed response"
        done
        assert_equals '' "$(jobs -pr)" "Completed captures leave no running watchdog timers"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Relative deadlines retain precision across integral clock boundaries"
}

test_sweep_transport_expired_error_classification() {
    local fixture_dir
    fixture_dir=$(create_temp_dir) || return 1
    (
        reset_subshell_counters
        local artifact_dir="$fixture_dir" SWEEP_CANCEL_FILE='' output rc
        local poll_owner="$BASHPID" delay_owner_poll=false clock_file="$fixture_dir/clock"
        early_transport_failure() { printf '%s' early-failure; return 7; }
        late_transport_failure() { command sleep 1.1; printf '%s' late-failure; return 7; }
        # Delay only the owning shell's poll until the real worker and timer
        # have finished. The shared supervisor and its process group run
        # normally, so this forces the post-wait deadline check deterministically.
        sleep() {
            if [[ "$BASHPID" == "$poll_owner" && "$delay_owner_poll" == true && "$*" == 0.05 ]]; then
                # shellcheck disable=SC2154 # Dynamically scoped local in the active sweep supervisor.
                wait "$sweep_supervisor_pid" 2>/dev/null || true
                # shellcheck disable=SC2154 # Dynamically scoped local in the active sweep supervisor.
                wait "$sweep_timer_pid" 2>/dev/null || true
            else command sleep "$@"; fi
        }
        rc=0
        sweep_capture_transport output 0 1 early_transport_failure || rc=$?
        assert_equals 7 "$rc" "A native error before the relative deadline retains its process status"
        assert_equals early-failure "$output" "An early native error retains its response"
        delay_owner_poll=true
        # Start the integral fallback clock at a known boundary; the real
        # relative timer expires first, before the worker's ordinary failure.
        SECONDS=0
        rc=0
        sweep_capture_transport output 0 1 late_transport_failure || rc=$?
        assert_equals late-failure "$output" "The late worker actually completed with its native error response"
        assert_equals 124 "$rc" "An expired relative timer takes precedence over a late native error"
        delay_owner_poll=false
        printf '1000\n' > "$clock_file"
        date() {
            if [[ "$*" == +%s ]]; then
                local tick
                tick=$(cat "$clock_file")
                printf '%s\n' "$((tick + 1))" > "$clock_file"
                printf '%s\n' "$tick"
            else command date "$@"; fi
        }
        rc=0
        sweep_capture_transport output 1001 1 early_transport_failure || rc=$?
        assert_equals 124 "$rc" "An absolute phase deadline takes precedence over a late native error"
        assert_equals early-failure "$output" "An expired phase preserves its command evidence"
        assert_equals '' "$(jobs -pr)" "Error captures leave no running watchdog timers"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Expired transport budgets classify native errors consistently"
}

test_sweep_host_deadline_transport_stages() {
    local mode fixture_dir
    for mode in status has_session spawn send wait rate_limited rate_limit_lifted binding capture; do
        fixture_dir=$(create_sweep_blocking_transport_fixture) || return 1
        (
            reset_subshell_counters
            local PATH="$fixture_dir/blocking:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO=ok
            local SWEEP_BLOCK_STAGE='' SWEEP_BLOCK_RECEIPT=false
            local RUN_ID=hard-deadline RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions"
            local AGENT_SWEEP_STATE_DIR="$fixture_dir/state" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
            local SWEEP_JOURNAL_FAILED=false rp="$PROJECT_DIR" rn=deadline repo_key=deadline artifact_dir session_name='' SWEEP_LAST_SESSION_NAME=''
            local RESULTS_FILE="$fixture_dir/results" RESULTS_LOCK_DIR='' output='' rc=0 deadline started elapsed padding expected=124
            export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO SWEEP_BLOCK_STAGE SWEEP_BLOCK_RECEIPT
            mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" "$AGENT_SWEEP_STATE_DIR/locks" || exit 1
            artifact_dir=$(setup_repo_artifact_dir "$rp") || exit 1
            case "$mode" in
                status|has_session|spawn) session_name=ru_sweep_deadline_fixture ;;
                *) assert_success "$mode starts with a confirmed owned session" start_sweep_workflow_session ;;
            esac
            # A blocked stdin receiver exercises the whole prompt writer too.
            printf -v padding '%262144s' ''
            SWEEP_BLOCK_STAGE="$mode"
            started=$(date +%s)
            deadline=$((started + 2))
            # Clearance follows real receipt validation and several ownership
            # probes. Reach that endpoint with one extra setup second; retain
            # the same five-second outer bound and eight-second blocked child.
            if [[ "$mode" == rate_limit_lifted ]]; then deadline=$((started + 3)); fi
            local sweep_phase_deadline="$deadline"
            case "$mode" in
                status) expected=2; ntm_check_available > "$fixture_dir/result" || rc=$? ;;
                has_session) expected=1; start_sweep_workflow_session > "$fixture_dir/result" 2> "$fixture_dir/error" || rc=$? ;;
                spawn) ntm_spawn_session "$session_name" "$rp" 2 > "$fixture_dir/result" || rc=$? ;;
                send) sweep_send_prompt "$session_name" "Complete instruction $padding" "$deadline" > "$fixture_dir/result" || rc=$? ;;
                wait) sweep_wait_completion "$session_name" 2 "$deadline" > "$fixture_dir/result" || rc=$? ;;
                rate_limited|rate_limit_lifted)
                    SWEEP_NATIVE_SCENARIO=rate_limit_recover
                    # The existing recovery tests exercise actual shared cooldown
                    # state. Here only that delay is removed to reach the blocked
                    # native predicate/clearance within one real phase budget.
                    agent_sweep_backoff_trigger() { :; }
                    agent_sweep_backoff_wait_if_needed() { :; }
                    sweep_wait_completion "$session_name" 2 "$deadline" > "$fixture_dir/result" || rc=$?
                    ;;
                binding) sweep_send_prompt "$session_name" 'Must stay undelivered' "$deadline" > "$fixture_dir/result" || rc=$? ;;
                capture)
                    expected=1
                    sweep_capture_phase_output phase2 "$started" "$deadline" "$session_name" output || rc=$?
                    assert_equals '' "$output" "Timed-out pane inspection returns no stale plan"
                    assert_success "Pane inspection records the phase deadline failure" jq -es \
                        'any(.[]; .action == "phase2" and .status == "timeout" and .message == "TIMEOUT")' "$RESULTS_FILE"
                    ;;
            esac
            elapsed=$(( $(date +%s) - started ))
            assert_equals "$expected" "$rc" "$mode preserves its deadline exit contract"
            if [[ "$mode" == has_session ]]; then
                assert_true "[[ $elapsed -le 7 ]]" "Startup ownership inspection has its own bounded wait"
                assert_equals '' "$(cat "$fixture_dir/ntm.calls")" "A blocked ownership preflight never starts NTM"
            else
                assert_true "[[ $elapsed -le 5 ]]" "$mode stops before the eight-second native block completes"
            fi
            case "$mode" in
                status|has_session|capture) ;;
                *) assert_success "$mode cannot accept an unfinished native process as success" jq -e \
                    '.success == false and .error_code == "TIMEOUT" and .timed_out == true' "$fixture_dir/result" ;;
            esac
            assert_sweep_blocked_transport_stopped "$fixture_dir"
            assert_file_not_exists "$fixture_dir/forbidden" "$mode never falls back to an unowned operation"
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode host-enforced deadline and process ownership hold"
    done
}

test_sweep_host_timeout_preserves_partial_spawn_ownership() {
    local mode fixture_dir
    for mode in ok resource_busy; do
        fixture_dir=$(create_sweep_blocking_transport_fixture) || return 1
        (
            reset_subshell_counters
            local PATH="$fixture_dir/blocking:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO="$mode"
            local SWEEP_BLOCK_STAGE=spawn SWEEP_BLOCK_RECEIPT=true
            local RUN_ID=hard-deadline RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions" SWEEP_CANCEL_FILE=''
            local session=ru_sweep_partial_deadline output='' rc=0
            export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO SWEEP_BLOCK_STAGE SWEEP_BLOCK_RECEIPT
            mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" || exit 1
            output=$(ntm_spawn_session "$session" "$PROJECT_DIR" 2) || rc=$?
            assert_equals 124 "$rc" "An early $mode spawn receipt cannot bypass the hard deadline"
            assert_success "A blocked process invalidates even an early success envelope" jq -e \
                '.success == false and .error_code == "TIMEOUT"' <<< "$output"
            if [[ "$mode" == ok ]]; then
                assert_success "Attributable partial topology remains available for cleanup" sweep_register_session "$session" "$output"
                assert_success "Guarded partial-spawn cleanup succeeds after timeout" sweep_stop_session "$session"
                assert_equals "$session" "$(cat "$fixture_dir/stopped")" "Exactly the identified partial session was stopped"
            else
                assert_fails "A refused existing session cannot be adopted after timeout" sweep_register_session "$session" "$output"
                cleanup_agent_sweep_sessions true
                assert_file_not_exists "$fixture_dir/stopped" "The preexisting refused session is preserved"
            fi
            assert_sweep_blocked_transport_stopped "$fixture_dir"
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode partial-spawn ownership survives the deadline boundary"
    done
}

test_sweep_host_cancellation_and_cleanup_budgets() {
    local mode fixture_dir
    for mode in cancel cleanup cleanup_list artifact; do
        fixture_dir=$(create_sweep_blocking_transport_fixture) || return 1
        (
            reset_subshell_counters
            local PATH="$fixture_dir/blocking:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO=ok
            local SWEEP_BLOCK_STAGE='' SWEEP_BLOCK_RECEIPT=false
            local RUN_ID=hard-cancel RUN_ARTIFACTS_DIR="$fixture_dir/artifacts" SWEEP_SESSION_DIR="$fixture_dir/sessions"
            local AGENT_SWEEP_STATE_DIR="$fixture_dir/state" SWEEP_CANCEL_FILE="$fixture_dir/cancelled"
            local SWEEP_JOURNAL_FAILED=false rp="$PROJECT_DIR" rn=cancel repo_key=cancel artifact_dir session_name='' SWEEP_LAST_SESSION_NAME=''
            local rc=0 started elapsed marker_pid='' output='' sweep_phase_deadline=1
            export PATH SWEEP_NATIVE_ROOT SWEEP_NATIVE_SCENARIO SWEEP_BLOCK_STAGE SWEEP_BLOCK_RECEIPT
            mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" "$AGENT_SWEEP_STATE_DIR/locks" || exit 1
            artifact_dir=$(setup_repo_artifact_dir "$rp") || exit 1
            assert_success "$mode begins with confirmed ownership" start_sweep_workflow_session
            started=$(date +%s)
            if [[ "$mode" == cancel ]]; then
                SWEEP_BLOCK_STAGE='wait'
                (
                    local marker_deadline=$((SECONDS + 10))
                    while [[ ! -f "$fixture_dir/blocked.pids" || "$(wc -l < "$fixture_dir/blocked.pids" 2>/dev/null || printf 0)" -lt 2 ]]; do
                        (( SECONDS < marker_deadline )) || break
                        sleep 0.05
                    done
                    : > "$SWEEP_CANCEL_FILE"
                ) &
                marker_pid=$!
                sweep_wait_completion "$session_name" 20 "$((started + 20))" > "$fixture_dir/result" || rc=$?
                wait "$marker_pid" || true
                assert_equals 143 "$rc" "A peer cancellation interrupts a blocked native wait"
                assert_success "Cancellation retains its distinct failure kind" jq -e \
                    '.success == false and .error_code == "CANCELED"' "$fixture_dir/result"
            else
                : > "$SWEEP_CANCEL_FILE"
                if [[ "$mode" == artifact ]]; then
                    SWEEP_BLOCK_STAGE=capture
                    capture_final_artifacts "$rp" "$session_name" || rc=$?
                    assert_file_exists "$artifact_dir/pane_tail.txt" "Final inspection failure leaves a retained artifact"
                    assert_not_contains "$(cat "$artifact_dir/pane_tail.txt")" 'owned sweep pane' "A blocked pane never becomes trusted output"
                else
                    SWEEP_BLOCK_STAGE="$mode"
                    sweep_stop_session "$session_name" || rc=$?
                    assert_equals 124 "$rc" "$mode cannot block cleanup indefinitely"
                    assert_file_not_exists "$fixture_dir/stopped" "An unfinished guarded cleanup is not confirmed"
                fi
            fi
            elapsed=$(( $(date +%s) - started ))
            assert_true "[[ $elapsed -le 7 ]]" "$mode remains bounded despite cancellation or an expired planning phase"
            assert_sweep_blocked_transport_stopped "$fixture_dir"
            SWEEP_BLOCK_STAGE=''
            assert_success "Cancellation still allows a fresh bounded cleanup attempt" sweep_stop_session "$session_name"
            assert_equals "$session_name" "$(cat "$fixture_dir/stopped")" "Recovery stops only the original owned session"
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode cancellation and independent cleanup invariants hold"
    done
}

test_sweep_host_signal_drains_transport_before_checkpoint() {
    local mode fixture_dir worker_pid rc deadline
    for mode in wait spawn pre_spawn; do
        fixture_dir=$(create_sweep_blocking_transport_fixture) || return 1
        (
            export PATH="$fixture_dir/blocking:$PATH" SWEEP_NATIVE_ROOT="$fixture_dir" SWEEP_NATIVE_SCENARIO=ok
            export SWEEP_BLOCK_STAGE='' SWEEP_BLOCK_RECEIPT=false
            exec bash -c '
                source "$1/ru"
                RUN_ID=signal-checkpoint RUN_ARTIFACTS_DIR="$2/artifacts" SWEEP_SESSION_DIR="$2/sessions"
                AGENT_SWEEP_STATE_DIR="$2/state" SWEEP_CANCEL_FILE="$2/cancelled"
                SWEEP_STATE_ACTIVE=true SWEEP_OPTIONS="{}" SWEEP_JOURNAL_FAILED=false
                rp="$1" rn=signal repo_key=signal artifact_dir="" session_name=""
                mkdir -p "$RUN_ARTIFACTS_DIR" "$SWEEP_SESSION_DIR" "$AGENT_SWEEP_STATE_DIR/locks"
                printf "%s\n" "{\"type\":\"header\",\"run_id\":\"signal-checkpoint\"}" > "$AGENT_SWEEP_STATE_DIR/results.ndjson"
                artifact_dir=$(setup_repo_artifact_dir "$rp") || exit 3
                setup_agent_sweep_traps
                if [[ "$3" == pre_spawn ]]; then
                    driver_pid=$BASHPID
                    mktemp() {
                        if [[ "$*" == *spawn.transport.* ]]; then kill -TERM "$driver_pid"; fi
                        command mktemp "$@"
                    }
                    start_sweep_workflow_session
                elif [[ "$3" == spawn ]]; then
                    SWEEP_BLOCK_STAGE=spawn SWEEP_BLOCK_RECEIPT=true
                    start_sweep_workflow_session
                else
                    start_sweep_workflow_session || exit 3
                    SWEEP_BLOCK_STAGE=wait
                    sweep_wait_completion "$session_name" 30 "$(($(date +%s) + 30))"
                fi
                exit 97
            ' _ "$PROJECT_DIR" "$fixture_dir" "$mode"
        ) > "$fixture_dir/worker.stdout" 2> "$fixture_dir/worker.stderr" &
        worker_pid=$!
        if [[ "$mode" != pre_spawn ]]; then
            deadline=$((SECONDS + 10))
            while [[ ! -f "$fixture_dir/blocked.pids" || "$(wc -l < "$fixture_dir/blocked.pids" 2>/dev/null || printf 0)" -lt 2 ]]; do
                (( SECONDS < deadline )) || break
                sleep 0.05
            done
            # The outer subshell explicitly execs Bash, so this is the
            # actual CLI shell with the real agent-sweep checkpoint handlers.
            kill -TERM "$worker_pid" 2>/dev/null || true
        fi
        rc=0
        wait "$worker_pid" || rc=$?
        assert_equals 5 "$rc" "$mode signal reaches the real CLI interruption contract"
        assert_success "$mode signal writes the real interrupted checkpoint" jq -e \
            '.run_id == "signal-checkpoint" and .status == "interrupted"' "$fixture_dir/state/state.json"
        if [[ "$mode" == pre_spawn ]]; then
            assert_equals '' "$(cat "$fixture_dir/ntm.calls")" "A deferred startup signal prevents any provider launch"
            assert_file_not_exists "$fixture_dir/session" "Preparation cancellation creates no session to adopt or stop"
        else
            assert_sweep_blocked_transport_stopped "$fixture_dir"
            assert_equals "$(cat "$fixture_dir/session")" "$(cat "$fixture_dir/stopped")" "$mode signal cleans its attributable owned session before exiting"
        fi
        assert_file_not_exists "$fixture_dir/forbidden" "$mode signal never falls back to an unowned name"
    done
}

create_native_review_ntm_fixture() {
    local fixture_dir
    fixture_dir=$(create_temp_dir) || return 1
    cat > "$fixture_dir/ntm" <<'NTM_NATIVE'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$NTM_NATIVE_ROOT/ntm.calls"
case "${1:-}" in
    --robot-status)
        if [[ -n "${NTM_NATIVE_STATUS_JSON_FILE:-}" ]]; then cat "$NTM_NATIVE_STATUS_JSON_FILE";
        else printf '%s\n' '{"success":true,"sessions":[{"name":"review-owned","agent_count":1,"health":{"status":"ok"}},{"name":"review-other","agent_count":1,"health":{"status":"ok"}}]}'; fi
        ;;
    --robot-spawn=*)
        session=${1#--robot-spawn=}
        shift
        for argument in "$@"; do
            case "$argument" in
                --spawn-cc=1|--spawn-wait|--spawn-dir=*|--ready-timeout=*) ;;
                *) printf '%s\n' '{"success":false,"error_code":"INVALID_FLAG"}'; exit 4 ;;
            esac
        done
        if [[ "${NTM_NATIVE_SPAWN_EXIT:-0}" != 0 ]]; then
            printf '%s\n' '{"success":false,"error":"controlled spawn refusal"}'
            exit "$NTM_NATIVE_SPAWN_EXIT"
        fi
        printf '%s' "$session" > "$NTM_NATIVE_ROOT/session"
        if [[ "${NTM_NATIVE_REPLACE_ON_SPAWN:-false}" == true ]]; then
            printf 'replacement\n' > "$NTM_NATIVE_ROOT/replaced"
        fi
        jq -cn --arg session "$session" '{success:true,session:$session,agents:[{pane:"0.0",pane_id:"%100",type:"user",ready:true},{pane:"0.1",pane_id:"%101",type:"claude",ready:true}]}'
        ;;
    --robot-send=*)
        session=${1#--robot-send=}
        [[ "$#" -eq 4 && "$2" == --msg-file=- && "$3" == --panes=%101 && "$4" == --type=claude ]] || {
            printf '%s\n' '{"success":false,"error_code":"INVALID_FLAG"}'
            exit 4
        }
        if [[ "${NTM_NATIVE_COMPACT_BLOCK:-false}" == true ]]; then
            printf '%s\n' "$BASHPID" > "$NTM_NATIVE_ROOT/compact.pid"
            sleep 8
            printf 'late compact\n' > "$NTM_NATIVE_ROOT/late-compact"
        fi
        cat > "$NTM_NATIVE_ROOT/delivered"
        if [[ "${NTM_NATIVE_REPLACE_ON_SEND:-false}" == true ]]; then
            printf 'replacement\n' > "$NTM_NATIVE_ROOT/replaced"
        fi
        if [[ "${NTM_NATIVE_REPLACE_SERVER_ON_SEND:-false}" == true ]]; then
            printf '41002\n' > "$NTM_NATIVE_ROOT/server-pid"
        fi
        if [[ -n "${NTM_NATIVE_SEND_BLOCK:-}" ]]; then
            printf 'ready\n' > "$NTM_NATIVE_SEND_BLOCK.ready"
            for ((attempt=0; attempt<500; attempt++)); do
                [[ ! -f "$NTM_NATIVE_SEND_BLOCK.release" ]] || break
                sleep 0.02
            done
            [[ -f "$NTM_NATIVE_SEND_BLOCK.release" ]] || exit 3
        fi
        if [[ -n "${NTM_NATIVE_SEND_REWRITE_STATE:-}" ]]; then
            jq '.completion_token="replacement-turn" | .request_delivered=false' "$NTM_NATIVE_SEND_REWRITE_STATE" > "$NTM_NATIVE_ROOT/replaced-state"
            mv "$NTM_NATIVE_ROOT/replaced-state" "$NTM_NATIVE_SEND_REWRITE_STATE"
        fi
        if [[ "${NTM_NATIVE_SEND_REFUSE:-false}" == true || "${NTM_NATIVE_SEND_EXIT:-0}" != 0 ]]; then
            printf '%s\n' '{"success":false,"error":"controlled delivery refusal"}'
            printf 'controlled native diagnostic\n' >&2
            exit "${NTM_NATIVE_SEND_EXIT:-0}"
        fi
        jq -cn --arg session "$session" '{success:true,session:$session,targets:["0.1"],successful:["0.1"],failed:[]}'
        ;;
    --robot-activity=review-owned)
        [[ -n "${NTM_NATIVE_ACTIVITY_JSON_FILE:-}" ]] || exit 2
        cat "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        exit "${NTM_NATIVE_ACTIVITY_EXIT:-0}"
        ;;
    --robot-health=review-owned) printf '%s\n' '{"success":true,"session":"review-owned","alerts":[]}' ;;
    --robot-interrupt=review-owned)
        if [[ "${NTM_NATIVE_INTERRUPT_BLOCK:-false}" == true ]]; then
            printf '%s\n' "$BASHPID" > "$NTM_NATIVE_ROOT/interrupt.pid"
            sleep 8
            printf 'late interrupt\n' > "$NTM_NATIVE_ROOT/late-interrupt"
        fi
        printf '%s' review-owned > "$NTM_NATIVE_ROOT/interrupted"
        if [[ "$#" == 1 ]]; then
            printf '%s\n' '%101' '%102' >> "$NTM_NATIVE_ROOT/interrupted-panes"
        elif [[ "$#" == 4 && "$2" == --panes=%101 && "$3" == --type=claude && "$4" == --timeout=10s ]]; then
            printf '%s\n' '%101' >> "$NTM_NATIVE_ROOT/interrupted-panes"
        else
            printf '%s\n' '{"success":false,"error_code":"INVALID_FLAG"}'
            exit 4
        fi
        if [[ "${NTM_NATIVE_REPLACE_ON_INTERRUPT:-false}" == true ]]; then
            printf 'replacement\n' > "$NTM_NATIVE_ROOT/replaced"
        fi
        if [[ "${NTM_NATIVE_REPLACE_SERVER_ON_INTERRUPT:-false}" == true ]]; then
            printf '41002\n' > "$NTM_NATIVE_ROOT/server-pid"
        fi
        if [[ -n "${NTM_NATIVE_INTERRUPT_REWRITE_STATE:-}" ]]; then
            jq '.completion_token="replacement-turn"' "$NTM_NATIVE_INTERRUPT_REWRITE_STATE" > "$NTM_NATIVE_ROOT/replaced-state"
            mv "$NTM_NATIVE_ROOT/replaced-state" "$NTM_NATIVE_INTERRUPT_REWRITE_STATE"
        fi
        if [[ -n "${NTM_NATIVE_INTERRUPT_JSON_FILE:-}" ]]; then
            cat "$NTM_NATIVE_INTERRUPT_JSON_FILE"
        else
            jq -cn --arg key "${NTM_NATIVE_INTERRUPT_KEY:-1}" --arg mode "${NTM_NATIVE_INTERRUPT_MODE:-active}" \
                '{success:true,session:"review-owned",method:"ctrl_c",message_sent:false,timed_out:false,failed:[],
                  interrupted:(if $mode == "idle" then [] else [$key] end),ready_for_input:[$key],
                  previous_states:{($key):{state:$mode,agent_type:"claude"}}}'
        fi
        exit "${NTM_NATIVE_INTERRUPT_EXIT:-0}"
        ;;
    kill) printf '%s' "$2" > "$NTM_NATIVE_ROOT/stopped" ;;
    *) printf '%s\n' '{"success":false,"error_code":"INVALID_FLAG"}'; exit 4 ;;
esac
NTM_NATIVE
    cat > "$fixture_dir/tmux" <<'TMUX_NATIVE'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$NTM_NATIVE_ROOT/tmux.calls"
server_pid="${NTM_NATIVE_SERVER_PID:-41001}"
[[ ! -f "$NTM_NATIVE_ROOT/server-pid" ]] || server_pid=$(cat "$NTM_NATIVE_ROOT/server-pid")
case "${1:-}" in
    display-message)
        if [[ "${NTM_NATIVE_BLOCK_OWNERSHIP:-false}" == true ]]; then
            printf '%s\n' "$BASHPID" > "$NTM_NATIVE_ROOT/ownership.pid"
            sleep 8
            printf 'late ownership\n' > "$NTM_NATIVE_ROOT/late-ownership"
        fi
        if [[ "${4:-}" == %101 ]]; then
            [[ ! -f "$NTM_NATIVE_ROOT/replaced" ]] || exit 1
            if [[ "${5:-}" == *'#{pid}'* ]]; then
                printf '%s %s %s %s %s\n' '$42' "$(cat "$NTM_NATIVE_ROOT/session")" '0.1' '%101' "$server_pid"
            else
                printf '%s %s %s %s\n' '$42' "$(cat "$NTM_NATIVE_ROOT/session")" '0.1' '%101'
            fi
        elif [[ -f "$NTM_NATIVE_ROOT/replaced" ]]; then printf '%s\n' '$43';
        else printf '%s\n' '$42'; fi
        ;;
    has-session)
        [[ "${NTM_NATIVE_OWNERSHIP_ERROR:-false}" != true ]] || exit 2
        if [[ "${NTM_NATIVE_MAX_CHECKS:-0}" -gt 0 ]]; then
            printf 'checked\n' >> "$NTM_NATIVE_ROOT/presence.calls"
            [[ "$(wc -l < "$NTM_NATIVE_ROOT/presence.calls")" -le "$NTM_NATIVE_MAX_CHECKS" ]] || exit 1
        fi
        [[ "${NTM_NATIVE_EXISTING:-false}" != true ]] || exit 0
        [[ -f "$NTM_NATIVE_ROOT/session" && ! -f "$NTM_NATIVE_ROOT/stopped" ]] || exit 1
        [[ "${3#=}" == "$(cat "$NTM_NATIVE_ROOT/session")" ]] || exit 1
        ;;
    list-panes)
        [[ "$*" == 'list-panes -s -t =review-owned -F #{window_index}.#{pane_index} #{pane_id}' ]] || exit 2
        if [[ -n "${NTM_NATIVE_PANES_FILE:-}" ]]; then cat "$NTM_NATIVE_PANES_FILE";
        else printf '%s\n' '0.0 %100' '0.1 %101' '0.2 %102'; fi
        ;;
    capture-pane)
        [[ "$*" == 'capture-pane -p -t %101 -S -80' ]] || exit 2
        cat "$NTM_NATIVE_ROOT/pane-output"
        ;;
    kill-session)
        [[ "$3" == '$42' ]] || exit 2
        [[ ! -f "$NTM_NATIVE_ROOT/replaced" ]] || exit 1
        printf '%s' review-owned > "$NTM_NATIVE_ROOT/stopped"
        ;;
    if-shell)
        [[ "$2" == -F && "$3" == -t && "$4" == '$42:' ]] || exit 2
        [[ "${NTM_NATIVE_STOP_REFUSE:-false}" != true ]] || exit 2
        if [[ ! -f "$NTM_NATIVE_ROOT/replaced" && "$5" == *"#{pid},$server_pid}"* &&
              "$5" == *'#{session_id},$42'* && "$5" == *'#{session_name},review-owned'* ]]; then
            printf '%s' review-owned > "$NTM_NATIVE_ROOT/stopped"
        fi
        ;;
    list-sessions)
        if [[ "${3:-}" == '#{pid} #{session_id} #{session_name}' ]]; then
            [[ -f "$NTM_NATIVE_ROOT/stopped" ]] || printf '%s %s %s\n' "$server_pid" '$42' review-owned
        elif [[ -f "$NTM_NATIVE_ROOT/replaced" ]]; then printf '%s\n' '$43';
        elif [[ ! -f "$NTM_NATIVE_ROOT/stopped" ]]; then printf '%s\n' '$42'; fi
        ;;
    send-keys) printf 'fallback submission\n' >> "$NTM_NATIVE_ROOT/fallback" ;;
    *) exit 2 ;;
esac
TMUX_NATIVE
    chmod +x "$fixture_dir/ntm" "$fixture_dir/tmux" || return 1
    printf '%s\n' "$fixture_dir"
}

test_ntm_review_driver_atomic_start_and_reply() {
    local fixture_dir prompt padding result rc=0 worktree token
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" NTM_NATIVE_SEND_REFUSE=false
    local RU_STATE_DIR="$fixture_dir/state" REVIEW_RUN_ID=native-review
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_SEND_REFUSE
    worktree="$fixture_dir/review \"space\""
    mkdir -p "$worktree" || return 1
    mkdir -p "$(get_review_state_dir)" "$(get_worktrees_dir)" || return 1
    jq -n '{repos:{"owner/repo":{session_id:"review-owned"}}}' > "$(get_review_state_file)"
    jq -n --arg path "$worktree" '{"owner/repo":{worktree_path:$path}}' > "$(get_worktrees_dir)/mapping.json"
    printf -v padding '%0262144d' 1
    prompt=$'REVIEW_COMPLETE_BEGIN\n'"$padding"$'\nREVIEW_COMPLETE_END\n\n'
    printf '%s' "$prompt" > "$fixture_dir/expected"
    result=$(ntm_driver_start_session "$worktree" review-owned "$prompt") || rc=$?
    assert_equals 0 "$rc" "Review starts through the actual ready-session and message-file APIs"
    assert_success "Review keeps its established driver result shape and agent pane" \
        jq -e --arg worktree "$worktree" \
        '.session_id == "review-owned" and .pane_id == "0.1" and .pane_uid == "%101" and .state == "generating" and .driver == "ntm" and .worktree == $worktree' \
        "$worktree/.ru/session.state"
    assert_equals "$result" "$(cat "$worktree/.ru/session.state")" "The returned state is the persisted review state"
    head -c "$(wc -c < "$fixture_dir/expected")" "$fixture_dir/delivered" > "$fixture_dir/delivered-prefix"
    assert_success "The large initial instruction, including trailing newlines, arrives intact before its completion contract" \
        cmp -s "$fixture_dir/expected" "$fixture_dir/delivered-prefix"
    assert_contains "$(cat "$fixture_dir/delivered")" 'INTERACTIVE REVIEW COMPLETION:' "The interactive agent receives its final-artifact contract"
    assert_contains "$(cat "$fixture_dir/delivered")" "$(jq -r .completion_token "$worktree/.ru/session.state")" "The delivered contract has the persisted fresh token"
    assert_equals 1 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "The initial review instruction is submitted once"
    assert_contains "$(cat "$fixture_dir/ntm.calls")" '--msg-file=- --panes=%101 --type=claude' "Native delivery targets only the stable pane returned by spawn"
    token=$(jq -r .completion_token "$worktree/.ru/session.state")
    rc=0
    result=$(ntm_driver_send_to_session review-owned "$prompt") || rc=$?
    assert_equals 0 "$rc" "A large follow-up receives native delivery confirmation"
    assert_equals '' "$result" "Review replies preserve the no-output driver interface"
    head -c "$(wc -c < "$fixture_dir/expected")" "$fixture_dir/delivered" > "$fixture_dir/delivered-prefix"
    assert_success "The follow-up retains every byte before its fresh completion contract" cmp -s "$fixture_dir/expected" "$fixture_dir/delivered-prefix"
    assert_not_equals "$token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "The mapped follow-up invalidates the initial completion token"
    assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Each logical review message is submitted once"
    NTM_NATIVE_SEND_REFUSE=true
    rc=0
    ntm_driver_send_to_session review-owned "$prompt" 2> "$fixture_dir/refused.stderr" || rc=$?
    assert_equals 1 "$rc" "A false delivery envelope is returned as failure"
    assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Refusal creates no second submission"
    assert_file_not_exists "$fixture_dir/fallback" "No direct tmux fallback can bypass a refused send"
    assert_file_not_exists "$fixture_dir/stopped" "A refused reply does not stop an existing review session"
    mv "$worktree/.ru/session.state" "$fixture_dir/retained-session.state"
    assert_fails "An absent owned state refuses the reply before native delivery" ntm_driver_send_to_session review-owned "$prompt"
    assert_fails "An unmapped session refuses the reply before native delivery" ntm_driver_send_to_session review-unmapped "$prompt"
    assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Missing ownership never falls back to a raw native send"
}

test_ntm_review_driver_refusal_preserves_session_ownership() {
    local fixture_dir worktree mode rc expected original_path="$PATH"
    local PATH="$original_path" NTM_NATIVE_ROOT NTM_NATIVE_EXISTING NTM_NATIVE_OWNERSHIP_ERROR
    local NTM_NATIVE_SPAWN_EXIT NTM_NATIVE_SEND_EXIT NTM_NATIVE_SEND_REFUSE
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_EXISTING NTM_NATIVE_OWNERSHIP_ERROR
    export NTM_NATIVE_SPAWN_EXIT NTM_NATIVE_SEND_EXIT NTM_NATIVE_SEND_REFUSE
    for mode in existing unknown state-directory spawn send-false send-error; do
        fixture_dir=$(create_native_review_ntm_fixture) || return 1
        PATH="$fixture_dir:$original_path"
        NTM_NATIVE_ROOT="$fixture_dir"
        NTM_NATIVE_EXISTING=false NTM_NATIVE_OWNERSHIP_ERROR=false
        NTM_NATIVE_SPAWN_EXIT=0 NTM_NATIVE_SEND_EXIT=0 NTM_NATIVE_SEND_REFUSE=false
        expected=1
        case "$mode" in
            existing) NTM_NATIVE_EXISTING=true ;;
            unknown) NTM_NATIVE_OWNERSHIP_ERROR=true ;;
            spawn) NTM_NATIVE_SPAWN_EXIT=3; expected=3 ;;
            send-false) NTM_NATIVE_SEND_REFUSE=true ;;
            send-error) NTM_NATIVE_SEND_EXIT=7; expected=7 ;;
        esac
        worktree="$fixture_dir/review"
        mkdir -p "$worktree/.ru" || return 1
        if [[ "$mode" == state-directory ]]; then
            mkdir -p "$worktree/.ru/session.state"
        else
            printf 'prior operator state\n' > "$worktree/.ru/session.state"
        fi
        rc=0
        ntm_driver_start_session "$worktree" review-owned 'Complete bounded review instruction' \
            > "$fixture_dir/result" 2> "$fixture_dir/diagnostics" || rc=$?
        assert_equals "$expected" "$rc" "$mode preserves the actual failure classification"
        assert_equals '' "$(cat "$fixture_dir/result")" "$mode emits no successful driver state"
        assert_file_not_exists "$fixture_dir/fallback" "$mode never bypasses NTM with a fallback submission"
        case "$mode" in
            send-*)
                assert_equals review-owned "$(cat "$fixture_dir/stopped")" "$mode cleans only the session confirmed as newly owned"
                assert_equals 1 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "$mode attempts the full instruction once"
                assert_contains "$(cat "$fixture_dir/diagnostics")" 'controlled native diagnostic' "$mode retains native stderr"
                ;;
            *)
                assert_file_not_exists "$fixture_dir/stopped" "$mode never stops an unconfirmed or pre-existing session"
                assert_not_contains "$(cat "$fixture_dir/ntm.calls")" '--robot-send=' "$mode never dispatches a prompt"
                ;;
        esac
        if [[ "$mode" == existing || "$mode" == unknown ]]; then
            assert_equals 'prior operator state' "$(cat "$worktree/.ru/session.state")" "$mode preserves the prior session artifact"
            assert_not_contains "$(cat "$fixture_dir/ntm.calls")" '--robot-spawn' "$mode never attempts a conflicting spawn"
        fi
    done
}

test_ntm_review_driver_reads_native_activity_and_sessions() {
    local fixture_dir pair result base expression rc
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" NTM_NATIVE_EXISTING=false
    local RU_STATE_DIR="$fixture_dir/state" REVIEW_RUN_ID=native-review
    local NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json" NTM_NATIVE_ACTIVITY_EXIT=0
    local NTM_NATIVE_STATUS_JSON_FILE='' NTM_NATIVE_OWNERSHIP_ERROR=false
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_EXISTING NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_ACTIVITY_EXIT
    export NTM_NATIVE_STATUS_JSON_FILE NTM_NATIVE_OWNERSHIP_ERROR
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    base='{"success":true,"session":"review-owned","agents":[{"pane":"2","agent_type":"codex","state":"GENERATING","velocity":30,"confidence":0.8},{"pane":"1","agent_type":"claude","state":"WAITING","velocity":1.5,"confidence":0.9}]}'
    for pair in GENERATING:generating WAITING:waiting THINKING:thinking STALLED:stalled ERROR:error WAITING_ON_JOB:generating; do
        printf '%s' "$base" | jq --arg state "${pair%%:*}" '.agents[1].state=$state' > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        result=$(ntm_driver_get_session_state review-owned)
        assert_equals "${pair#*:}" "$(printf '%s' "$result" | jq -r .state)" "Native ${pair%%:*} activity reaches the review monitor"
        assert_equals 0.1 "$(printf '%s' "$result" | jq -r .pane_id)" "Activity identifies the Claude pane rather than the user or another agent"
        assert_equals 1.5 "$(printf '%s' "$result" | jq -r .velocity)" "Native per-agent activity measurements are retained"
    done
    for expression in '.success=false' '.session="another-session"' '.dry_run=true' '.blocked=true' '.timed_out=true' '.agents=[]' '.agents[1].capture_provenance="unavailable"' '.agents[1].velocity="invalid"' '.agents += [.agents[1]]'; do
        printf '%s' "$base" | jq "$expression" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        result=$(ntm_driver_get_session_state review-owned)
        assert_equals unknown "$(printf '%s' "$result" | jq -r .state)" "Unconfirmed activity cannot appear idle: $expression"
    done
    printf '%s' "$base" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    NTM_NATIVE_ACTIVITY_EXIT=3
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals unknown "$(printf '%s' "$result" | jq -r .state)" "A native failed query cannot report idle from its stdout"
    NTM_NATIVE_ACTIVITY_EXIT=0
    assert_not_contains "$(cat "$fixture_dir/ntm.calls")" '--robot-activity=0.' "Activity requests name the session, never a pane"
    assert_contains "$(cat "$fixture_dir/tmux.calls")" 'has-session -t =review-owned' "Presence checks use the exact session name"
    result=$(ntm_driver_list_sessions)
    assert_equals $'review-owned\nreview-other' "$result" "Native status headers yield actual session names"
    NTM_NATIVE_STATUS_JSON_FILE="$fixture_dir/status.json"
    printf '%s\n' '{"success":true,"sessions":[]}' > "$NTM_NATIVE_STATUS_JSON_FILE"
    rc=0
    result=$(ntm_driver_list_sessions) || rc=$?
    assert_equals 0 "$rc" "A confirmed empty session list is successful"
    assert_equals '' "$result" "An empty native list emits no names"
    printf '%s\n' '{"success":false,"sessions":[{"name":"unconfirmed"}]}' > "$NTM_NATIVE_STATUS_JSON_FILE"
    assert_fails "A failed status query cannot authorize session names" ntm_driver_list_sessions
    NTM_NATIVE_EXISTING=false
    mv "$fixture_dir/session" "$fixture_dir/retained-session"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals dead "$(printf '%s' "$result" | jq -r .state)" "An absent exact session reports termination"
    NTM_NATIVE_OWNERSHIP_ERROR=true
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals unknown "$(printf '%s' "$result" | jq -r .state)" "An inspection error is not session termination"
}

test_ntm_review_driver_streams_native_state_events() {
    local fixture_dir
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" NTM_NATIVE_EXISTING=false NTM_NATIVE_MAX_CHECKS=0
    local RU_STATE_DIR="$fixture_dir/state" REVIEW_RUN_ID=native-review
    local NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_EXISTING NTM_NATIVE_MAX_CHECKS NTM_NATIVE_ACTIVITY_JSON_FILE
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    NTM_NATIVE_MAX_CHECKS=3
    record_native_review_event() { printf '%s\n' "$1" >> "$NTM_NATIVE_ROOT/events"; }
    assert_success "Native activity reaches the bounded review event stream" ntm_driver_stream_events review-owned record_native_review_event 0
    assert_equals $'state_change\nwaiting\nsession_end' "$(cat "$fixture_dir/events")" "One idle transition is emitted before actual session termination"
    assert_success "Interrupts use NTM's session-scoped robot API" ntm_driver_interrupt_session review-owned
    assert_equals review-owned "$(cat "$fixture_dir/interrupted")" "The requested agent session receives the interrupt"
    assert_file_not_exists "$fixture_dir/fallback" "Events and interrupts do not target the user pane through tmux send-keys"
}

prepare_native_review_completion_fixture() {
    local fixture_dir="$1" worktree="$1/worktree"
    mkdir -p "$worktree" "$(get_review_state_dir)" "$(get_worktrees_dir)" || return 1
    git -C "$worktree" init -q || return 1
    git -C "$worktree" config user.name 'Review Test' || return 1
    git -C "$worktree" config user.email 'review@example.invalid' || return 1
    printf 'original\n' > "$worktree/tracked"
    git -C "$worktree" add tracked && git -C "$worktree" commit -qm initial || return 1
    jq -n '{repos:{"owner/repo":{session_id:"review-owned"}}}' > "$(get_review_state_file)"
    jq -n --arg path "$worktree" '{"owner/repo":{worktree_path:$path}}' > "$(get_worktrees_dir)/mapping.json"
    ntm_driver_start_session "$worktree" review-owned 'Finish the review' > "$fixture_dir/start.json" || return 1
    printf '%s\n' '{"success":true,"session":"review-owned","agents":[{"pane":"1","agent_type":"claude","state":"WAITING","velocity":0,"confidence":1}]}' > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    printf '%s\n' '{"questions":[],"items":[]}' > "$worktree/.ru/review-plan.json"
}

test_ntm_review_interrupt_targets_owned_pane() {
    (
        reset_subshell_counters
        local fixture_dir worktree binding mode token
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local NTM_NATIVE_INTERRUPT_MODE=active
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_INTERRUPT_MODE
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        assert_equals 41001 "$(jq -r .server_pid "$worktree/.ru/session.state")" "Native startup records the server that owns the spawned pane"
        binding=$(ntm_review_question_binding review-owned) || exit 1
        for mode in active idle; do
            NTM_NATIVE_INTERRUPT_MODE="$mode"
            assert_success "$mode interruption confirms only the owned Claude pane" ntm_driver_interrupt_session review-owned
            assert_file_not_exists "$worktree/.ru/session.reply.lock/owner" "$mode interruption releases the shared reply lock"
            assert_equals "$binding" "$(ntm_review_question_binding review-owned)" "$mode interruption preserves the queued question fingerprint"
        done
        assert_equals $'%101\n%101' "$(cat "$fixture_dir/interrupted-panes")" "An unrelated agent pane receives no interrupt"
        assert_contains "$(cat "$fixture_dir/ntm.calls")" '--robot-interrupt=review-owned --panes=%101 --type=claude --timeout=10s' "Native interrupt carries the stable pane, agent type and ready timeout"
        assert_file_not_exists "$fixture_dir/fallback" "Native interruption never falls back to terminal send-keys"
        token=$(jq -r .completion_token "$worktree/.ru/session.state")
        assert_success "Confirmed automatic compaction delivers a fresh owned turn" ntm_driver_compact_session review-owned "$token"
        assert_not_equals "$token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "Compaction rotates the completion token"
        assert_success "The compact turn is confirmed only after native delivery" jq -e '.request_delivered == true' "$worktree/.ru/session.state"
        assert_contains "$(cat "$fixture_dir/delivered")" /compact "The native agent receives the actual compact request"
        assert_contains "$(cat "$fixture_dir/delivered")" 'INTERACTIVE REVIEW COMPLETION:' "Compaction retains the review completion protocol"
        assert_success "Confirmed hard recovery stops the same owned turn" ntm_driver_stop_session review-owned "$(jq -r .completion_token "$worktree/.ru/session.state")"
        assert_file_exists "$fixture_dir/stopped" "Hard recovery stops the original owned session"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Owned native interruption and already-idle confirmation preserve scope"
}

test_ntm_review_interrupt_refuses_unowned_state() {
    local mode
    for mode in missing-state missing-server undelivered replaced-session replaced-pane replaced-server reply-lock; do
        (
            reset_subshell_counters
            local fixture_dir worktree state_file rc=0
            fixture_dir=$(create_native_review_ntm_fixture) || exit 1
            local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
            local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
            local NTM_NATIVE_SERVER_PID=41001 NTM_NATIVE_PANES_FILE=''
            export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_SERVER_PID NTM_NATIVE_PANES_FILE
            worktree="$fixture_dir/worktree" state_file="$fixture_dir/worktree/.ru/session.state"
            prepare_native_review_completion_fixture "$fixture_dir" || exit 1
            case "$mode" in
                missing-state) mv "$state_file" "$fixture_dir/retained-state" ;;
                missing-server) jq 'del(.server_pid)' "$state_file" > "$fixture_dir/changed-state"; mv "$fixture_dir/changed-state" "$state_file" ;;
                undelivered) jq '.request_delivered=false' "$state_file" > "$fixture_dir/changed-state"; mv "$fixture_dir/changed-state" "$state_file" ;;
                replaced-session) printf 'replacement\n' > "$fixture_dir/replaced" ;;
                replaced-pane) NTM_NATIVE_PANES_FILE="$fixture_dir/panes"; printf '%s\n' '0.0 %100' '0.1 %201' > "$NTM_NATIVE_PANES_FILE" ;;
                replaced-server) NTM_NATIVE_SERVER_PID=41002 ;;
                reply-lock) dir_lock_try_acquire "$worktree/.ru/session.reply.lock" || exit 1 ;;
            esac
            ntm_driver_interrupt_session review-owned > "$fixture_dir/result" 2> "$fixture_dir/error" || rc=$?
            assert_not_equals 0 "$rc" "$mode cannot authorize native interruption"
            assert_file_not_exists "$fixture_dir/interrupted" "$mode refuses before provider actuation"
            assert_file_not_exists "$fixture_dir/fallback" "$mode has no broad fallback"
            [[ "$mode" != reply-lock ]] || dir_lock_release "$worktree/.ru/session.reply.lock"
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode native interrupt ownership is enforced"
    done
}

test_ntm_review_interrupt_rejects_unconfirmed_receipts() {
    (
        reset_subshell_counters
        local fixture_dir worktree mutation rc
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local NTM_NATIVE_INTERRUPT_JSON_FILE="$fixture_dir/interrupt.json" NTM_NATIVE_INTERRUPT_EXIT=0
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_INTERRUPT_JSON_FILE NTM_NATIVE_INTERRUPT_EXIT
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        printf '%s\n' '{"success":true,"session":"review-owned","method":"ctrl_c","message_sent":false,"timed_out":false,"failed":[],"interrupted":["1"],"ready_for_input":["1"],"previous_states":{"1":{"state":"active","agent_type":"claude"}}}' > "$fixture_dir/valid-interrupt.json"
        for mutation in '.success=false' '.session="foreign"' '.dry_run=true' '.blocked=true' '.timed_out=true' \
            '.failed=[{pane:"1",reason:"refused"}]' '.interrupted=["2"]' '.ready_for_input=[]' \
            '.previous_states["2"]={state:"active",agent_type:"codex"}' '.method="ctrl_c_then_send"' \
            '.message_sent=true' '.interrupted=[]' '.previous_states["1"].agent_type="user"' \
            '.ready_for_input=["1","1"]'; do
            jq "$mutation" "$fixture_dir/valid-interrupt.json" > "$NTM_NATIVE_INTERRUPT_JSON_FILE"
            rc=0
            ntm_driver_interrupt_session review-owned >/dev/null 2>&1 || rc=$?
            assert_not_equals 0 "$rc" "An unconfirmed receipt is refused: $mutation"
            assert_file_not_exists "$worktree/.ru/session.reply.lock/owner" "Receipt refusal releases the reply lock"
        done
        printf 'not JSON\n' > "$NTM_NATIVE_INTERRUPT_JSON_FILE"
        assert_fails "Malformed native interrupt output is not confirmation" ntm_driver_interrupt_session review-owned
        cat "$fixture_dir/valid-interrupt.json" "$fixture_dir/valid-interrupt.json" > "$NTM_NATIVE_INTERRUPT_JSON_FILE"
        assert_fails "Multiple native envelopes are not confirmation" ntm_driver_interrupt_session review-owned
        cp "$fixture_dir/valid-interrupt.json" "$NTM_NATIVE_INTERRUPT_JSON_FILE"
        NTM_NATIVE_INTERRUPT_EXIT=7
        assert_fails "A successful-looking receipt with failed transport is not confirmation" ntm_driver_interrupt_session review-owned
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native interrupt receipts cannot confirm foreign or uncertain actions"
}

test_ntm_review_interrupt_stall_failure_reaches_tick() {
    (
        reset_subshell_counters
        local fixture_dir worktree rc=0
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local NTM_NATIVE_INTERRUPT_EXIT=7 LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=true REVIEW_INTERRUPTED=false ORCH_INITIALIZED=true
        local -A ORCH_ACTIVE_SESSIONS=([owner/repo]=review-owned) ORCH_SESSION_STATES=([review-owned]=stalled)
        local -A SESSION_STALL_COUNTS=() SESSION_STATE_HISTORY=([review-owned]='stalled,stalled,stalled,stalled')
        local -a ORCH_PENDING_REPOS=() ORCH_EXIT_CODES=()
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_INTERRUPT_EXIT
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        printf '%s\n' '{"success":true,"session":"review-owned","agents":[{"pane":"1","agent_type":"claude","state":"STALLED","velocity":0,"confidence":1},{"pane":"2","agent_type":"codex","state":"GENERATING","velocity":10,"confidence":1}]}' > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        _enable_ntm_driver
        governor_update() { :; }
        can_start_new_session() { return 1; }
        check_review_runtime() { return 0; }
        review_orchestration_record_failure() { ORCH_EXIT_CODES+=("$3"); }
        sleep() {
            case "$*" in
                5|10) printf '%s\n' "$*" >> "$fixture_dir/recovery-sleep" ;;
                *) command sleep "$@" ;;
            esac
        }
        review_orchestration_tick || rc=$?
        assert_equals 3 "$rc" "An unconfirmed native interrupt fails the actual orchestration tick"
        assert_equals 3 "${ORCH_EXIT_CODES[0]:-}" "Recovery failure reaches orchestration results"
        assert_file_not_exists "$fixture_dir/recovery-sleep" "Failed interruption cannot sleep and continue recovery"
        assert_equals review-owned "${ORCH_ACTIVE_SESSIONS[owner/repo]:-}" "Failed recovery retains the session for guarded finalization"
        assert_equals 1 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Failed interruption cannot send a compact request"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native stall recovery propagates confirmed delivery failures"
}

test_ntm_review_interrupt_topology_and_postflight() {
    local mode
    for mode in qualified ambiguous replaced-session replaced-server changed-turn; do
        (
            reset_subshell_counters
            local fixture_dir rc=0
            fixture_dir=$(create_native_review_ntm_fixture) || exit 1
            local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
            local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
            local NTM_NATIVE_PANES_FILE='' NTM_NATIVE_INTERRUPT_KEY=1 NTM_NATIVE_REPLACE_ON_INTERRUPT=false
            local NTM_NATIVE_REPLACE_SERVER_ON_INTERRUPT=false NTM_NATIVE_INTERRUPT_REWRITE_STATE=''
            export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_PANES_FILE NTM_NATIVE_INTERRUPT_KEY
            export NTM_NATIVE_REPLACE_ON_INTERRUPT NTM_NATIVE_REPLACE_SERVER_ON_INTERRUPT NTM_NATIVE_INTERRUPT_REWRITE_STATE
            prepare_native_review_completion_fixture "$fixture_dir" || exit 1
            case "$mode" in
                qualified|ambiguous)
                    NTM_NATIVE_PANES_FILE="$fixture_dir/panes"
                    printf '%s\n' '0.0 %100' '0.1 %101' '2.0 %202' > "$NTM_NATIVE_PANES_FILE"
                    [[ "$mode" != qualified ]] || NTM_NATIVE_INTERRUPT_KEY=0.1
                    ;;
                replaced-session) NTM_NATIVE_REPLACE_ON_INTERRUPT=true ;;
                replaced-server) NTM_NATIVE_REPLACE_SERVER_ON_INTERRUPT=true ;;
                changed-turn) NTM_NATIVE_INTERRUPT_REWRITE_STATE="$fixture_dir/worktree/.ru/session.state" ;;
            esac
            ntm_driver_interrupt_session review-owned >/dev/null 2>&1 || rc=$?
            if [[ "$mode" == qualified ]]; then
                assert_equals 0 "$rc" "A window-qualified receipt maps to the recorded physical pane"
            else
                assert_not_equals 0 "$rc" "$mode cannot confirm the interrupted owned turn"
            fi
            assert_file_not_exists "$fixture_dir/worktree/.ru/session.reply.lock/owner" "$mode releases the reply lock after receipt inspection"
            assert_equals '%101' "$(cat "$fixture_dir/interrupted-panes")" "$mode never broadens the requested pane scope"
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode native interrupt receipt and postflight checks hold"
    done
}

test_ntm_review_interrupt_bounds_identity_and_transport() {
    local mode
    for mode in ownership interrupt; do
        (
            reset_subshell_counters
            local fixture_dir rc=0 pid state
            fixture_dir=$(create_native_review_ntm_fixture) || exit 1
            local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
            local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
            local NTM_NATIVE_BLOCK_OWNERSHIP=false NTM_NATIVE_INTERRUPT_BLOCK=false
            export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_BLOCK_OWNERSHIP NTM_NATIVE_INTERRUPT_BLOCK
            prepare_native_review_completion_fixture "$fixture_dir" || exit 1
            if [[ "$mode" == ownership ]]; then NTM_NATIVE_BLOCK_OWNERSHIP=true; else NTM_NATIVE_INTERRUPT_BLOCK=true; fi
            ntm_driver_interrupt_session review-owned '' 1 >/dev/null 2>&1 || rc=$?
            assert_equals 124 "$rc" "$mode blocking consumes the single host-owned interrupt budget"
            assert_file_exists "$fixture_dir/$mode.pid" "$mode blocking reaches the real endpoint"
            pid=$(cat "$fixture_dir/$mode.pid")
            state=$(ps -o stat= -p "$pid" 2>/dev/null) || state=''
            state="${state//[[:space:]]/}"
            assert_true "[[ -z '$state' || '$state' == Z* ]]" "$mode endpoint is drained before returning"
            assert_file_not_exists "$fixture_dir/late-$mode" "$mode cannot perform its delayed side effect"
            assert_file_not_exists "$fixture_dir/worktree/.ru/session.reply.lock/owner" "$mode timeout releases the reply lock after drain"
            assert_file_not_exists "$fixture_dir/interrupted" "$mode timeout cannot claim completed interruption"
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "$mode native interruption stays bounded and leaves no active owner"
    done
}

test_ntm_review_stall_turn_and_server_races() {
    local mode attempt
    for mode in new-turn new-server busy-lock; do
        for attempt in 1 3 5; do
            (
                reset_subshell_counters
                local fixture_dir rc=0
                fixture_dir=$(create_native_review_ntm_fixture) || exit 1
                local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
                local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
                local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=true REVIEW_INTERRUPTED=false ORCH_INITIALIZED=true
                local ORCH_ITEMS_COMPLETED=0 ORCH_LOCK_FILE='' REVIEW_FINALIZING=false
                local -A ORCH_ACTIVE_SESSIONS=([owner/repo]=review-owned) ORCH_SESSION_STATES=([review-owned]=stalled)
                local -A SESSION_STALL_COUNTS=([review-owned]=$((attempt - 1))) SESSION_STATE_HISTORY=([review-owned]='stalled,stalled,stalled,stalled')
                local -a ORCH_PENDING_REPOS=() ORCH_EXIT_CODES=() ORCH_COMPLETED_REPOS=() ORCH_FAILED_REPOS=() ORCH_DEFERRED_REPOS=()
                export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
                prepare_native_review_completion_fixture "$fixture_dir" || exit 1
                if [[ "$mode" == busy-lock ]]; then
                    dir_lock_try_acquire "$fixture_dir/worktree/.ru/session.reply.lock" || exit 1
                fi
                printf '%s\n' '{"success":true,"session":"review-owned","agents":[{"pane":"1","agent_type":"claude","state":"STALLED","velocity":0,"confidence":1}]}' > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
                _enable_ntm_driver
                governor_update() { :; }
                can_start_new_session() { return 1; }
                check_review_runtime() { return 0; }
                review_orchestration_record_failure() { ORCH_EXIT_CODES+=("$3"); }
                review_save_orchestration_checkpoint() { :; }
                record_review_run() { :; }
                sleep() { case "$*" in 5|10) printf '%s\n' "$*" >> "$fixture_dir/recovery-sleep" ;; *) command sleep "$@" ;; esac; }
                tmux() {
                    local native_rc=0
                    command tmux "$@" || native_rc=$?
                    if [[ "${1:-}" == list-panes && ! -f "$fixture_dir/observation-raced" ]]; then
                        if [[ "$mode" == new-turn ]]; then
                            jq '.completion_token="newly-delivered-turn"' "$fixture_dir/worktree/.ru/session.state" > "$fixture_dir/new-state"
                            mv "$fixture_dir/new-state" "$fixture_dir/worktree/.ru/session.state"
                        elif [[ "$mode" == new-server ]]; then
                            printf '41002\n' > "$fixture_dir/server-pid"
                        fi
                        printf 'raced\n' > "$fixture_dir/observation-raced"
                    fi
                    return "$native_rc"
                }
                review_orchestration_tick || rc=$?
                if [[ "$mode" == new-turn || "$mode" == busy-lock ]]; then
                    assert_equals 0 "$rc" "Recovery attempt $attempt defers the newly delivered turn"
                    assert_equals generating "${ORCH_SESSION_STATES[review-owned]}" "A new turn starts with fresh stall history"
                    assert_equals 0 "${SESSION_STALL_COUNTS[review-owned]}" "A stale recovery does not consume the new turn's attempts"
                    assert_equals 0 "${#ORCH_EXIT_CODES[@]}" "A stale observation does not become a failed review"
                    if [[ "$mode" == busy-lock ]]; then
                        assert_file_exists "$fixture_dir/worktree/.ru/session.reply.lock/owner" "Deferred recovery preserves the live reply owner's lock"
                        dir_lock_release "$fixture_dir/worktree/.ru/session.reply.lock" || exit 1
                    fi
                    printf '%s\n' '{"success":true,"session":"review-owned","agents":[{"pane":"1","agent_type":"claude","state":"GENERATING","velocity":10,"confidence":1}]}' > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
                    ORCH_SESSION_STATES[review-owned]=stalled
                    SESSION_STATE_HISTORY[review-owned]=stalled,stalled,stalled,stalled
                    assert_success "A current generating sample prevents hysteresis from repeating recovery" review_orchestration_tick
                else
                    assert_equals 3 "$rc" "Recovery attempt $attempt refuses a replacement server reusing all numeric IDs"
                    rc=0
                    review_orchestration_finalize 3 || rc=$?
                    assert_equals 3 "$rc" "Detected server replacement remains a failed review through finalization"
                    assert_not_contains "$(cat "$fixture_dir/tmux.calls")" $'\nkill-session -t ' "Finalization never issues an unguarded numeric-ID kill"
                    assert_contains "$(cat "$fixture_dir/tmux.calls")" '#{pid},41001}' "Finalization retains the original server in its atomic guard"
                fi
                assert_file_not_exists "$fixture_dir/interrupted" "$mode attempt $attempt delivers no stale Ctrl+C"
                assert_file_not_exists "$fixture_dir/stopped" "$mode attempt $attempt preserves the new turn or replacement session"
                assert_file_not_exists "$fixture_dir/recovery-sleep" "$mode attempt $attempt never advances through a recovery sleep"
                assert_equals 1 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "$mode attempt $attempt delivers no stale compact request"
                exit "$(get_exit_code)"
            )
            assert_equals 0 "$?" "$mode recovery stage $attempt preserves ownership and turn identity"
        done
    done
}

test_ntm_review_interrupt_coordinator_signal() {
    local fixture_dir coordinator deadline rc elapsed pid state mode
    for mode in interrupt compact; do
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    rc=0
    (
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=true REVIEW_INTERRUPTED=false ORCH_INITIALIZED=true
        local REVIEW_STARTING_SESSION=false REVIEW_TRANSITIONING_SESSION=false REVIEW_FINALIZING=false
        local -A ORCH_ACTIVE_SESSIONS=([owner/repo]=review-owned) ORCH_SESSION_STATES=([review-owned]=stalled)
        local -A SESSION_STALL_COUNTS=() SESSION_STATE_HISTORY=([review-owned]='stalled,stalled,stalled,stalled')
        local -a ORCH_PENDING_REPOS=() ORCH_EXIT_CODES=()
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        printf '%s\n' '{"success":true,"session":"review-owned","agents":[{"pane":"1","agent_type":"claude","state":"STALLED","velocity":0,"confidence":1}]}' > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        if [[ "$mode" == interrupt ]]; then
            export NTM_NATIVE_INTERRUPT_BLOCK=true
        else
            export NTM_NATIVE_COMPACT_BLOCK=true
            SESSION_STALL_COUNTS[review-owned]=2
        fi
        _enable_ntm_driver
        governor_update() { :; }
        can_start_new_session() { return 1; }
        check_review_runtime() { return 0; }
        review_orchestration_record_failure() { ORCH_EXIT_CODES+=("$3"); }
        trap review_handle_interrupt INT TERM
        printf '%s\n' "$BASHPID" > "$fixture_dir/coordinator.pid"
        local tick_rc=0
        review_orchestration_tick || tick_rc=$?
        printf '%s %s\n' "$tick_rc" "$REVIEW_INTERRUPTED" > "$fixture_dir/tick-result"
        date +%s > "$fixture_dir/finished-at"
    ) > "$fixture_dir/coordinator.stdout" 2> "$fixture_dir/coordinator.stderr" &
    coordinator=$!
    deadline=$((SECONDS + 20))
    while [[ ! -f "$fixture_dir/$mode.pid" ]] && (( SECONDS < deadline )); do command sleep 0.02; done
    assert_file_exists "$fixture_dir/$mode.pid" "The real coordinator reaches the blocking $mode endpoint"
    date +%s > "$fixture_dir/signaled-at"
    kill -TERM "$coordinator" 2>/dev/null || true
    wait "$coordinator" || rc=$?
    assert_equals 0 "$rc" "The coordinator returns through its real review handler"
    assert_equals "$coordinator" "$(cat "$fixture_dir/coordinator.pid")" "The signal targets the coordinator rather than its helper"
    assert_equals '5 true' "$(cat "$fixture_dir/tick-result")" "Cancellation reaches the actual tick interruption contract"
    elapsed=$(( $(cat "$fixture_dir/finished-at") - $(cat "$fixture_dir/signaled-at") ))
    assert_true "(( $elapsed <= 5 ))" "Cancellation drains the endpoint before the eight-second delayed actuation"
    pid=$(cat "$fixture_dir/$mode.pid")
    state=$(ps -o stat= -p "$pid" 2>/dev/null) || state=''
    state="${state//[[:space:]]/}"
    assert_true "[[ -z '$state' || '$state' == Z* ]]" "The interrupted native endpoint is no longer live"
    assert_file_not_exists "$fixture_dir/late-$mode" "Coordinator-only TERM prevents the delayed $mode"
    assert_file_not_exists "$fixture_dir/worktree/.ru/session.reply.lock/owner" "Real cancellation releases the reply lock after draining"
    done
}

test_ntm_review_partial_start_server_reuse_is_not_stopped() {
    (
        reset_subshell_counters
        local fixture_dir rc=0
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir"
        local NTM_NATIVE_REPLACE_SERVER_ON_SEND=true NTM_NATIVE_SEND_REFUSE=true
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_REPLACE_SERVER_ON_SEND NTM_NATIVE_SEND_REFUSE
        mkdir -p "$fixture_dir/worktree"
        ntm_driver_start_session "$fixture_dir/worktree" review-owned 'Complete the review' > "$fixture_dir/result" 2> "$fixture_dir/error" || rc=$?
        assert_equals 1 "$rc" "An unconfirmed initial prompt remains a failed launch"
        assert_equals 41001 "${ORCH_NTM_SERVER_PIDS[review-owned]:-}" "A partial launch retains its original server ownership"
        assert_file_not_exists "$fixture_dir/stopped" "Partial-start cleanup preserves a replacement server reusing session IDs"
        assert_contains "$(cat "$fixture_dir/tmux.calls")" '#{pid},41001}' "Partial-start cleanup uses the original server in its atomic guard"
        assert_success "Final cleanup also recognizes the old server is gone" ntm_driver_stop_session review-owned
        assert_file_not_exists "$fixture_dir/stopped" "Repeated cleanup still preserves the replacement"
        ORCH_NTM_SERVER_PIDS=()
        assert_fails "A numeric session ID without its recorded server never authorizes a stop" ntm_driver_stop_session review-owned
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Partial native launch ownership survives server replacement"
}

write_native_review_completion() {
    local worktree="$1" token
    token=$(jq -r .completion_token "$worktree/.ru/session.state") || return 1
    jq -n --arg token "$token" --arg head "$(git -C "$worktree" rev-parse HEAD)" \
        --arg blob "$(git -C "$worktree" hash-object --no-filters "$worktree/.ru/review-plan.json")" \
        '{schema_version:1,session_id:"review-owned",completion_token:$token,candidate_head:$head,plan_blob:$blob}' \
        > "$worktree/.ru/review-complete.json"
}

test_ntm_review_completion_requires_current_exact_artifacts() {
    local fixture_dir worktree result token
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals waiting "$(printf '%s' "$result" | jq -r .state)" "A plan and idle prompt alone are not completion"
    write_native_review_completion "$worktree" || return 1
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals complete "$(printf '%s' "$result" | jq -r .state)" "A live idle owned pane plus its exact receipt can finish without exiting tmux"

    local flag
    cp "$NTM_NATIVE_ACTIVITY_JSON_FILE" "$fixture_dir/confirmed-activity.json"
    for flag in dry_run blocked timed_out; do
        jq --arg flag "$flag" '.[$flag]=true' "$fixture_dir/confirmed-activity.json" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        result=$(ntm_driver_get_session_state review-owned)
        assert_equals unknown "$(printf '%s' "$result" | jq -r .state)" "A $flag observation cannot complete even an otherwise exact receipt"
    done
    cp "$fixture_dir/confirmed-activity.json" "$NTM_NATIVE_ACTIVITY_JSON_FILE"

    token=$(jq -r .completion_token "$worktree/.ru/session.state")
    jq '.completion_token="old-attempt"' "$worktree/.ru/review-complete.json" > "$fixture_dir/old.json"
    cp "$fixture_dir/old.json" "$worktree/.ru/review-complete.json"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals waiting "$(printf '%s' "$result" | jq -r .state)" "An old attempt receipt cannot complete a fresh review"
    write_native_review_completion "$worktree" || return 1
    jq '.agents[0].pane="0.2"' "$NTM_NATIVE_ACTIVITY_JSON_FILE" > "$fixture_dir/other-pane.json"
    cp "$NTM_NATIVE_ACTIVITY_JSON_FILE" "$fixture_dir/owned-pane.json"
    cp "$fixture_dir/other-pane.json" "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals dead "$(printf '%s' "$result" | jq -r .state)" "Another pane cannot supply completion for the recorded agent"
    cp "$fixture_dir/owned-pane.json" "$NTM_NATIVE_ACTIVITY_JSON_FILE"

    printf ' ' >> "$worktree/.ru/review-plan.json"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals error "$(printf '%s' "$result" | jq -r .state)" "Changed artifact bytes invalidate a matching final receipt"
    write_native_review_completion "$worktree" || return 1
    git -C "$worktree" commit --allow-empty -qm 'unexpected later commit' || return 1
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals error "$(printf '%s' "$result" | jq -r .state)" "Changed HEAD cannot reuse a prior completion receipt"

    printf '%s\n' '{"questions":[{"answered":false}]}' > "$worktree/.ru/review-plan.json"
    write_native_review_completion "$worktree" || return 1
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals waiting "$(printf '%s' "$result" | jq -r .state)" "Pending questions remain waiting even with a receipt"
    printf '%s\n' '{"questions":[]}' > "$worktree/.ru/review-plan.json"
    write_native_review_completion "$worktree" || return 1
    jq '.agents[0].state="GENERATING"' "$NTM_NATIVE_ACTIVITY_JSON_FILE" > "$fixture_dir/generating.json"
    cp "$fixture_dir/generating.json" "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals generating "$(printf '%s' "$result" | jq -r .state)" "An actively generating agent never completes from an early receipt"

    assert_success "Follow-up delivery rotates the completion token" ntm_driver_send_to_session review-owned 'Answer: use the focused fix'
    assert_not_equals "$token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "Each new turn has a distinct completion identity"
    cp "$fixture_dir/owned-pane.json" "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals waiting "$(printf '%s' "$result" | jq -r .state)" "A previous turn receipt cannot finish the follow-up"
    assert_contains "$(cat "$fixture_dir/delivered")" 'Answer: use the focused fix' "The answer remains in the single delivered prompt"
    assert_contains "$(cat "$fixture_dir/delivered")" "$(jq -r .completion_token "$worktree/.ru/session.state")" "The follow-up includes the new completion identity"

    local NTM_NATIVE_SEND_REFUSE=true
    export NTM_NATIVE_SEND_REFUSE
    write_native_review_completion "$worktree" || return 1
    assert_fails "An unconfirmed reply remains an execution failure" ntm_driver_send_to_session review-owned 'A refused reply'
    assert_equals false "$(jq -r .request_delivered "$worktree/.ru/session.state")" "Delivery is not recorded after a rejected reply"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals waiting "$(printf '%s' "$result" | jq -r .state)" "A rejected reply cannot reuse a prior completed turn"
}

test_ntm_review_questions_use_owned_live_pane() {
    local fixture_dir worktree output wait_info rc=0
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local REVIEW_NON_INTERACTIVE=true REVIEW_NON_INTERACTIVE_POLICY=fail LOADED_DRIVER=ntm
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    printf 'Should I make the focused fix?\na) Yes\nb) Skip\n' > "$fixture_dir/pane-output"
    printf '%s\n' '{"type":"result","status":"success"}' > "$worktree/.ru/session.log"
    output=$(
        driver_get_session_state() { ntm_driver_get_session_state "$@"; }
        detect_session_state_raw review-owned
    )
    assert_equals waiting "$output" "A previous local stream result cannot complete the interactive NTM request"
    output=$(get_session_recent_output review-owned)
    assert_contains "$output" 'Should I make the focused fix?' "Interactive questions are read even without a stream-json logger"
    wait_info=$(detect_wait_reason review-owned "$output" "$output")
    assert_equals agent_question_text "$(printf '%s' "$wait_info" | jq -r .reason)" "The live question reaches the shared question classifier"
    handle_waiting_session review-owned owner/repo 2> "$fixture_dir/question.stderr" || rc=$?
    assert_equals 3 "$rc" "Non-interactive fail policy handles the native question rather than waiting forever"
    assert_contains "$(cat "$fixture_dir/tmux.calls")" 'capture-pane -p -t %101 -S -80' "Capture targets the stable identity of the originally recorded agent pane"
    assert_not_contains "$(cat "$fixture_dir/ntm.calls")" '--robot-send=review-owned --msg=' "Questions never bypass the message-file API"
    cp "$worktree/.ru/session.state" "$fixture_dir/owned-session.state"
    jq '.session_id="different-review"' "$fixture_dir/owned-session.state" > "$worktree/.ru/session.state"
    assert_fails "A mismatched native session cannot fall back to the old stream log" get_session_recent_output review-owned
    jq '.worktree="/different/worktree"' "$fixture_dir/owned-session.state" > "$worktree/.ru/session.state"
    assert_fails "A mismatched native worktree cannot supply question output" get_session_recent_output review-owned
    mv "$worktree/.ru/session.state" "$fixture_dir/mismatched-session.state"
    assert_fails "Missing native state cannot read a previous local result log" get_session_recent_output review-owned
    ln -s "$fixture_dir/owned-session.state" "$worktree/.ru/session.state"
    assert_fails "A symlinked native state is not owned question evidence" get_session_recent_output review-owned
    mv "$worktree/.ru/session.state" "$fixture_dir/retained-state-link"
    cp "$fixture_dir/owned-session.state" "$worktree/.ru/session.state"
    assert_success "The owned interactive session can be stopped" ntm_driver_stop_session review-owned
    output=$(
        driver_get_session_state() { ntm_driver_get_session_state "$@"; }
        detect_session_state_raw review-owned
    )
    assert_equals lost "$output" "A vanished interactive session is lost even if a draft plan and old result log exist"
}

test_ntm_review_external_confirmation_literal_roundtrip() {
    local fixture_dir worktree question before
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local REVIEW_NON_INTERACTIVE=false LOADED_DRIVER=ntm
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    printf '%s\n' 'Verify the host fingerprint in this terminal.' 'Are you sure you want to continue connecting (yes/no/[fingerprint])?' > "$fixture_dir/pane-output"
    before=$(cat "$worktree/.ru/session.state")
    handle_waiting_session review-owned owner/repo || return 1
    question=$(load_questions_queue | jq -c '.[0]')
    assert_equals external_prompt "$(printf '%s' "$question" | jq -r .reason)" "Live external confirmation enters the normal question queue"
    assert_equals literal "$(printf '%s' "$question" | jq -r .reply_mode)" "Only explicit confirmations offer literal replies"
    assert_equals $'yes\nno' "$(question_get_options_lines "$question")" "Both choices require a human decision"
    assert_contains "$(question_get_prompt "$question")" '(yes/no/[fingerprint])?' "The actual terminal prompt is shown"
    assert_equals %101 "$(printf '%s' "$question" | jq -r .external_binding.pane_uid)" "Queue item binds the stable owned pane"
    assert_equals 1 "$(grep -c -- '--robot-send=' "$fixture_dir/ntm.calls")" "Polling never auto-answers a trust prompt"
    handle_waiting_session review-owned owner/repo || return 1
    assert_equals 1 "$(load_questions_queue | jq length)" "Unchanged prompt is deduplicated across polls"
    send_question_answer "$question" yes || return 1
    assert_equals yes "$(cat "$fixture_dir/delivered")" "Transport receives exactly the literal answer"
    assert_equals "$before" "$(cat "$worktree/.ru/session.state")" "Literal reply preserves completion token and every session-state field"
    assert_equals answered "$(load_questions_queue | jq -r '.[0].status')" "Only confirmed delivery earns answer credit"
    assert_not_contains "$(cat "$fixture_dir/delivered")" 'INTERACTIVE REVIEW COMPLETION' "Terminal answer has no appended agent instructions"
    assert_fails "An already-answered prompt cannot be submitted again" send_question_answer "$question" yes
    assert_equals 2 "$(grep -c -- '--robot-send=' "$fixture_dir/ntm.calls")" "Replay does not invoke transport"
    assert_file_not_exists "$fixture_dir/fallback" "Reply uses the existing owned NTM transport"
}

test_ntm_review_external_confirmation_rejects_unsafe_and_stale_answers() {
    local fixture_dir worktree question answer before rc
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local REVIEW_NON_INTERACTIVE=false LOADED_DRIVER=ntm
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    printf 'Continue connecting (yes/no)?\n' > "$fixture_dir/pane-output"
    handle_waiting_session review-owned owner/repo || return 1
    question=$(load_questions_queue | jq -c '.[0]')
    before=$(cat "$fixture_dir/delivered")
    for answer in $'yes\nno' $'yes\r' $'yes\t' $'yes\033' skip 'Use the minimal fix' 'credential-secret'; do
        assert_fails "Control, multiline, secret, and agent text cannot be terminal replies" send_question_answer "$question" "$answer"
    done
    rc=0
    (
        pick_review_template() { printf 'yes\n'; }
        dashboard_apply_template "[$question]" 0
    ) >/dev/null 2>&1 || rc=$?
    assert_not_equals 0 "$rc" "Even a yes template cannot bypass explicit terminal confirmation"
    assert_equals "$before" "$(cat "$fixture_dir/delivered")" "Rejected text reaches no terminal"
    assert_equals null "$(load_questions_queue | jq -r '.[0].answer')" "Rejected input is not persisted as an answer"

    printf 'user@host:~$ \n' > "$fixture_dir/pane-output"
    assert_fails "A resolved prompt cannot receive input at the subsequent shell" send_question_answer "$question" yes
    assert_equals stale "$(load_questions_queue | jq -r '.[0].status')" "Resolved terminal prompts are retired from the queue"
    assert_fails "Retired prompts do not block the question UI" has_pending_questions
    printf 'Continue connecting (yes/no)?\n' > "$fixture_dir/pane-output"
    handle_waiting_session review-owned owner/repo || return 1
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "A freshly confirmed prompt can reopen after unavailable evidence"
    send_question_answer "$question" skip skipped || return 1
    assert_equals skipped "$(load_questions_queue | jq -r '.[0].status')" "Skip dismisses the reminder without answering the program"
    assert_equals "$before" "$(cat "$fixture_dir/delivered")" "Skip never sends the word skip to a terminal"
}

test_ntm_review_external_confirmation_ownership_and_transport_failures() {
    local fixture_dir worktree question before mode rc
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local REVIEW_NON_INTERACTIVE=false LOADED_DRIVER=ntm NTM_NATIVE_SEND_REFUSE=false
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_SEND_REFUSE
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    printf 'Continue connecting (yes/no)?\n' > "$fixture_dir/pane-output"
    handle_waiting_session review-owned owner/repo || return 1
    question=$(load_questions_queue | jq -c '.[0]')
    before=$(cat "$fixture_dir/delivered")
    cp "$worktree/.ru/session.state" "$fixture_dir/original-state"
    for mode in pane session turn missing stopped; do
        case "$mode" in
            pane) jq '.pane_uid="%999"' "$fixture_dir/original-state" > "$worktree/.ru/session.state" ;;
            session) printf 'replaced\n' > "$fixture_dir/replaced" ;;
            turn) jq '.completion_token="different-turn"' "$fixture_dir/original-state" > "$worktree/.ru/session.state" ;;
            missing) mv "$worktree/.ru/session.state" "$fixture_dir/missing-state" ;;
            stopped) printf 'stopped\n' > "$fixture_dir/stopped" ;;
        esac
        assert_fails "A changed $mode cannot receive an external reply" send_question_answer "$question" yes
        assert_equals "$before" "$(cat "$fixture_dir/delivered")" "$mode refusal occurs before terminal delivery"
        assert_equals stale "$(load_questions_queue | jq -r '.[0].status')" "$mode change retires the stale prompt"
        [[ ! -f "$fixture_dir/replaced" ]] || mv "$fixture_dir/replaced" "$fixture_dir/retained-replacement"
        [[ ! -f "$fixture_dir/stopped" ]] || mv "$fixture_dir/stopped" "$fixture_dir/retained-stopped"
        cp "$fixture_dir/original-state" "$worktree/.ru/session.state"
        handle_waiting_session review-owned owner/repo || return 1
    done
    rc=0
    REVIEW_INTERRUPTED=true send_question_answer "$question" yes >/dev/null 2>&1 || rc=$?
    assert_equals 5 "$rc" "An interrupted review cannot send a terminal answer"
    assert_equals "$before" "$(cat "$fixture_dir/delivered")" "Interruption reaches no transport"
    NTM_NATIVE_SEND_REFUSE=true
    assert_fails "Unconfirmed NTM delivery remains a failure" send_question_answer "$question" yes
    assert_equals pending "$(load_questions_queue | jq -r '.[0].status')" "A transport refusal leaves the question pending"
    assert_equals "$(cat "$fixture_dir/original-state")" "$(cat "$worktree/.ru/session.state")" "Even failed transport cannot rotate or invalidate the agent completion token"
    NTM_NATIVE_SEND_REFUSE=false
    send_question_answer "$question" no || return 1
    assert_equals no "$(cat "$fixture_dir/delivered")" "A confirmed retry sends the chosen literal response"

    write_questions_queue "[$question]" || return 1
    local NTM_NATIVE_REPLACE_ON_SEND=true
    export NTM_NATIVE_REPLACE_ON_SEND
    assert_fails "Replacement during transport cannot earn delivery credit" send_question_answer "$question" yes
    assert_equals stale "$(load_questions_queue | jq -r '.[0].status')" "A replaced session's pending confirmation is retired"
    assert_equals null "$(load_questions_queue | jq -r '.[0].answer')" "A reused session name cannot inherit answer history"
}

test_ntm_review_external_manual_input_privacy_and_retirement() {
    local fixture_dir worktree question prompt queue rc before
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local REVIEW_NON_INTERACTIVE=false LOADED_DRIVER=ntm
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    before=$(cat "$fixture_dir/delivered")
    for prompt in 'Password:' 'Enter OTP:' 'API key:' 'Enter access token (yes/no)?' 'CONFLICT Merge conflict'; do
        printf 'credential-secret-in-history\n%s\n' "$prompt" > "$fixture_dir/pane-output"
        handle_waiting_session review-owned owner/repo || return 1
        queue=$(load_questions_queue)
        question=$(printf '%s' "$queue" | jq -c '.[] | select(.status=="pending")')
        assert_equals terminal "$(printf '%s' "$question" | jq -r .reply_mode)" "$prompt requires direct terminal input"
        assert_contains "$(question_get_prompt "$question")" 'tmux attach-session' "Manual prompt identifies the terminal handoff"
        assert_not_contains "$queue" credential-secret-in-history "Terminal history is not copied into the question store"
        assert_fails "Secret answers are refused before storage" send_question_answer "$question" user-secret-response 2> "$fixture_dir/refused.stderr"
        rc=0
        (
            dashboard_prompt_line() { printf 'entered\n' > "$fixture_dir/secret-entry"; printf 'user-secret-response\n'; }
            dashboard_answer_question "[$question]" 0
        ) >/dev/null 2>> "$fixture_dir/refused.stderr" || rc=$?
        assert_not_equals 0 "$rc" "Dashboard refuses to collect a secret"
        rc=0
        basic_mode_choose_answer "$question" > "$fixture_dir/basic-answer" 2>> "$fixture_dir/refused.stderr" || rc=$?
        assert_not_equals 0 "$rc" "Basic mode refuses to collect a secret"
        assert_empty "$(cat "$fixture_dir/basic-answer")" "Basic mode emits no secret answer"
        assert_file_not_exists "$fixture_dir/secret-entry" "Secret input UI is never opened"
        assert_not_contains "$(cat "$(get_questions_file)")" user-secret-response "Refused secret is not persisted"
        assert_not_contains "$(cat "$fixture_dir/refused.stderr")" user-secret-response "Refused secret is not logged"
        assert_equals "$before" "$(cat "$fixture_dir/delivered")" "No credential or conflict prompt is automatically answered"
    done
    jq '.agents[0].state="GENERATING"' "$NTM_NATIVE_ACTIVITY_JSON_FILE" > "$fixture_dir/resumed-activity"
    cp "$fixture_dir/resumed-activity" "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    assert_equals 0 "$(load_questions_queue | jq '[.[] | select(.status=="pending")] | length')" "Manual resolution and resumed work retire the reminder"
    printf '%s\n' '{"success":true,"session":"review-owned","agents":[{"pane":"1","agent_type":"claude","state":"WAITING","velocity":0,"confidence":1}]}' > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    printf 'Password:\n' > "$fixture_dir/pane-output"
    handle_waiting_session review-owned owner/repo || return 1
    write_native_review_completion "$worktree" || return 1
    assert_equals 0 "$(load_questions_queue | jq '[.[] | select(.status=="pending")] | length')" "A completed review cannot leave an actionable external prompt"
}

test_ntm_review_native_pane_identity_and_topology() {
    local fixture_dir worktree result mode token expected
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local NTM_NATIVE_PANES_FILE="$fixture_dir/panes"
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_PANES_FILE
    printf '%s\n' '0.0 %100' '0.1 %101' > "$NTM_NATIVE_PANES_FILE"
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    write_native_review_completion "$worktree" || return 1
    printf 'Should I proceed?\n' > "$fixture_dir/pane-output"
    cp "$NTM_NATIVE_ACTIVITY_JSON_FILE" "$fixture_dir/owned-activity.json"
    cp "$worktree/.ru/session.state" "$fixture_dir/owned-session.state"
    token=$(jq -r .completion_token "$worktree/.ru/session.state")
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals complete "$(printf '%s' "$result" | jq -r .state)" "Native single-window pane index 1 resolves to the exact owned physical pane"
    assert_equals 0.1 "$(printf '%s' "$result" | jq -r .pane_id)" "Review observations expose the canonical owned physical pane"

    for mode in replaced moved duplicate-address duplicate-id invalid-row ambiguous; do
        cp "$fixture_dir/owned-activity.json" "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        case "$mode" in
            replaced) printf '%s\n' '0.0 %100' '0.1 %999' > "$NTM_NATIVE_PANES_FILE" ;;
            moved)
                printf '%s\n' '0.0 %100' '1.1 %101' > "$NTM_NATIVE_PANES_FILE"
                jq '.agents[0].pane="1.1"' "$fixture_dir/owned-activity.json" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
                ;;
            duplicate-address) printf '%s\n' '0.0 %100' '0.1 %101' '0.1 %999' > "$NTM_NATIVE_PANES_FILE" ;;
            duplicate-id) printf '%s\n' '0.0 %100' '0.1 %101' '0.2 %101' > "$NTM_NATIVE_PANES_FILE" ;;
            invalid-row) printf '%s\n' '0.0 %100' '0.1 %101' 'unconfirmed topology' > "$NTM_NATIVE_PANES_FILE" ;;
            ambiguous) printf '%s\n' '0.0 %100' '0.1 %101' '1.1 %201' > "$NTM_NATIVE_PANES_FILE" ;;
        esac
        expected=unknown
        if [[ "$mode" == replaced || "$mode" == moved ]]; then expected=dead; fi
        result=$(ntm_driver_get_session_state review-owned)
        assert_equals "$expected" "$(printf '%s' "$result" | jq -r .state)" "$mode topology cannot complete from a matching receipt"
        if [[ "$mode" != ambiguous ]]; then
            assert_fails "$mode topology cannot supply an owned question" get_session_recent_output review-owned
            assert_fails "$mode topology cannot receive an owned reply" ntm_driver_send_to_session review-owned 'Proceed'
            assert_equals "$token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "$mode refusal preserves the pending turn before delivery"
        fi
    done
    assert_equals 1 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Refused topology never delivers another message"

    printf '%s\n' '0.0 %100' '0.1 %101' '1.1 %201' > "$NTM_NATIVE_PANES_FILE"
    jq '.agents[0].pane="0.1"' "$fixture_dir/owned-activity.json" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals complete "$(printf '%s' "$result" | jq -r .state)" "An exact multi-window physical selector resolves the owned stable identity"
    jq '.agents[0].pane="1.1"' "$fixture_dir/owned-activity.json" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals dead "$(printf '%s' "$result" | jq -r .state)" "A dotted selector for another stable pane cannot complete the review"

    jq '.pane_id="5.2"' "$fixture_dir/owned-session.state" > "$worktree/.ru/session.state"
    printf '%s\n' '5.0 %100' '5.2 %101' > "$NTM_NATIVE_PANES_FILE"
    jq '.agents[0].pane="2"' "$fixture_dir/owned-activity.json" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals complete "$(printf '%s' "$result" | jq -r .state)" "Single-window normalization uses the actual window index without assuming window zero"
    printf '%s\n' '0.0 %100' '5.2 %101' > "$NTM_NATIVE_PANES_FILE"
    result=$(ntm_driver_get_session_state review-owned)
    assert_equals unknown "$(printf '%s' "$result" | jq -r .state)" "A bare index is invalid across multiple windows even when its suffix is unique"
}

test_ntm_review_replacement_before_capture_is_not_adopted() {
    local fixture_dir worktree rc=0
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" NTM_NATIVE_REPLACE_ON_SPAWN=true
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_REPLACE_ON_SPAWN
    worktree="$fixture_dir/worktree"
    mkdir -p "$worktree"
    ntm_driver_start_session "$worktree" review-owned 'Finish the review' > "$fixture_dir/result" 2> "$fixture_dir/error" || rc=$?
    assert_equals 1 "$rc" "A replaced spawned pane cannot transfer startup ownership"
    assert_file_not_exists "$fixture_dir/delivered" "An unbound replacement receives no initial prompt"
    assert_file_not_exists "$fixture_dir/stopped" "An unbound replacement receives no cleanup"
    assert_not_contains "$(cat "$fixture_dir/tmux.calls")" 'kill-session' "No session is killed before stable ownership is established"
    assert_success "The replacement stays alive after startup refusal" tmux has-session -t =review-owned
    assert_equals '$43' "$(tmux display-message -p -t =review-owned: '#{session_id}')" "The replacement keeps its distinct identity"
}

test_ntm_review_failed_start_preserves_replacement_session() {
    local fixture_dir worktree rc=0
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir"
    local NTM_NATIVE_REPLACE_ON_SEND=true NTM_NATIVE_SEND_REFUSE=true
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_REPLACE_ON_SEND NTM_NATIVE_SEND_REFUSE
    worktree="$fixture_dir/worktree"
    mkdir -p "$worktree"
    ntm_driver_start_session "$worktree" review-owned 'Finish the review' > "$fixture_dir/result" 2> "$fixture_dir/error" || rc=$?
    assert_equals 1 "$rc" "A refused startup delivery remains a failure after session replacement"
    assert_file_not_exists "$fixture_dir/stopped" "Startup cleanup preserves the replacement session"
    assert_contains "$(cat "$fixture_dir/tmux.calls")" 'if-shell -F -t $42:' "Cleanup guards the original server, session name and stable ID"
    assert_not_contains "$(cat "$fixture_dir/tmux.calls")" 'kill-session -t =review-owned' "Cleanup never retargets the reused name"
    assert_success "The replacement remains alive" tmux has-session -t =review-owned
    assert_equals '$43' "$(tmux display-message -p -t =review-owned: '#{session_id}')" "The surviving session has the replacement identity"
}

test_ntm_review_reply_confirmation_keeps_current_token() {
    local fixture_dir worktree rc=0
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local NTM_NATIVE_SEND_REWRITE_STATE=""
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_SEND_REWRITE_STATE
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    NTM_NATIVE_SEND_REWRITE_STATE="$worktree/.ru/session.state"
    ntm_driver_send_to_session review-owned 'A superseded answer' 2> "$fixture_dir/error" || rc=$?
    assert_equals 1 "$rc" "A superseded reply cannot confirm another turn"
    assert_equals replacement-turn "$(jq -r .completion_token "$worktree/.ru/session.state")" "The replacement token is preserved"
    assert_equals false "$(jq -r .request_delivered "$worktree/.ru/session.state")" "A different turn is never marked delivered by the old sender"
    assert_fails "The failed reply releases its lock" test -e "$worktree/.ru/session.reply.lock"
}

test_ntm_review_concurrent_replies_do_not_cross_turns() {
    local fixture_dir worktree token first_pid attempt first_rc=0 second_rc=0
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local NTM_NATIVE_SEND_BLOCK=""
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_SEND_BLOCK
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    NTM_NATIVE_SEND_BLOCK="$fixture_dir/blocked-send"
    ntm_driver_send_to_session review-owned 'First answer' > "$fixture_dir/first.out" 2> "$fixture_dir/first.err" &
    first_pid=$!
    for ((attempt=0; attempt<100; attempt++)); do
        [[ ! -f "$NTM_NATIVE_SEND_BLOCK.ready" ]] || break
        sleep 0.05
    done
    assert_file_exists "$NTM_NATIVE_SEND_BLOCK.ready" "The first native delivery is in flight"
    token=$(jq -r .completion_token "$worktree/.ru/session.state")
    ntm_driver_send_to_session review-owned 'Second answer' 2> "$fixture_dir/second.err" || second_rc=$?
    assert_equals 1 "$second_rc" "A concurrent answer remains pending while the first is delivered"
    assert_equals "$token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "The second caller cannot replace the first turn token"
    assert_equals false "$(jq -r .request_delivered "$worktree/.ru/session.state")" "An in-flight native delivery is not prematurely confirmed"
    printf 'release\n' > "$NTM_NATIVE_SEND_BLOCK.release"
    wait "$first_pid" || first_rc=$?
    assert_equals 0 "$first_rc" "The original native delivery can finish normally"
    assert_equals "$token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "Completion confirms only the original turn"
    assert_equals true "$(jq -r .request_delivered "$worktree/.ru/session.state")" "The confirmed native delivery is persisted"
    assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Only the initial prompt and first answer reach the native tool"
    assert_fails "A successful reply releases its lock" test -e "$worktree/.ru/session.reply.lock"
}

test_ntm_review_bound_reply_recovers_queue_failure_once() {
    (
        reset_subshell_counters
        local fixture_dir worktree question next_question original_token delivered_token saved_mark saved_skip rc=0
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=false
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        driver_send_to_session() { ntm_driver_send_to_session "$@"; }
        printf 'Should I make the focused fix?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
        handle_waiting_session review-owned owner/repo || exit 1
        question=$(jq -c '.questions[0]' "$(get_questions_file)") || exit 1
        original_token=$(jq -r .completion_token "$worktree/.ru/session.state")
        assert_equals "$original_token" "$(jq -r .native_binding.completion_token <<< "$question")" "The queued question retains its observed native turn"
        assert_fails "An old provider identity cannot be ignored" ntm_driver_send_to_session review-owned Yes wrong-old-id "$question"
        assert_fails "A caller cannot change the displayed question while keeping its queue ID" send_question_answer "$(jq -c '.prompt="A different request"' <<< "$question")" Yes
        assert_equals "$original_token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "Identity refusal does not rotate the turn"

        saved_mark=$(declare -f mark_question_answered)
        mark_question_answered() { return 7; }
        send_question_answer "$question" Yes || rc=$?
        assert_equals 7 "$rc" "A failed history write remains visible after actual transport confirmation"
        assert_equals pending "$(jq -r '.questions[0].status' "$(get_questions_file)")" "The queue still needs reconciliation"
        assert_equals true "$(jq -r '.last_reply.confirmed' "$worktree/.ru/session.state")" "A separate receipt preserves confirmed delivery"
        delivered_token=$(jq -r .completion_token "$worktree/.ru/session.state")
        assert_not_equals "$original_token" "$delivered_token" "The one delivered answer creates one new turn"
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Only the initial prompt and actual answer were submitted"
        assert_fails "A retry cannot change the accepted answer" send_question_answer "$question" No
        assert_fails "A retry cannot change answered into skipped" send_question_answer "$question" Yes skipped
        jq '.request_delivered=false' "$worktree/.ru/session.state" > "$fixture_dir/not-confirmed.state"
        mv "$fixture_dir/not-confirmed.state" "$worktree/.ru/session.state"
        assert_fails "A receipt without current delivered state cannot repair history" send_question_answer "$question" Yes
        jq '.request_delivered=true' "$worktree/.ru/session.state" > "$fixture_dir/confirmed.state"
        mv "$fixture_dir/confirmed.state" "$worktree/.ru/session.state"

        printf 'Should I review the next file?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
        handle_waiting_session review-owned owner/repo || exit 1
        next_question=$(jq -c '.questions[1]' "$(get_questions_file)") || exit 1
        assert_contains "$(jq -r .prompt <<< "$next_question")" 'Should I review the next file?' "Reusing the previous Yes answer as an option does not hide a different question"
        assert_fails "A later question cannot overwrite an unreconciled receipt" send_question_answer "$next_question" Yes
        assert_equals "$(jq -r .id <<< "$question")" "$(jq -r '.last_reply.request.question_id' "$worktree/.ru/session.state")" "The original delivery evidence survives a later reply attempt"
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Refused retries and the later question send no extra messages"

        eval "$saved_mark"
        assert_success "An exact confirmed retry repairs the original pending history" send_question_answer "$question" Yes
        assert_equals answered "$(jq -r '.questions[0].status' "$(get_questions_file)")" "Recovered history records the original answer"
        assert_equals Yes "$(jq -r '.questions[0].answer' "$(get_questions_file)")" "Recovered answer bytes match the confirmed delivery"
        assert_equals "$delivered_token" "$(jq -r .completion_token "$worktree/.ru/session.state")" "Receipt reconciliation never creates another turn"
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Receipt reconciliation never resubmits the accepted answer"
        assert_success "The next question proceeds after the original history is recorded" send_question_answer "$next_question" Yes
        assert_equals answered "$(jq -r '.questions[1].status' "$(get_questions_file)")" "The later confirmed response has its own history"
        assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Each distinct accepted reply is delivered once"
        assert_fails "An already answered old queue item cannot be sent again" send_question_answer "$question" Yes

        printf 'Should I postpone the remaining files?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
        handle_waiting_session review-owned owner/repo || exit 1
        next_question=$(jq -c '.questions[2]' "$(get_questions_file)") || exit 1
        saved_skip=$(declare -f mark_question_skipped)
        mark_question_skipped() { return 8; }
        rc=0
        send_question_answer "$next_question" skip skipped || rc=$?
        assert_equals 8 "$rc" "A failed skip-history write also preserves confirmed receipt evidence"
        assert_equals pending "$(jq -r '.questions[2].status' "$(get_questions_file)")" "The confirmed skip still needs history reconciliation"
        eval "$saved_skip"
        assert_success "An exact skipped reply repairs history without delivery" send_question_answer "$next_question" skip skipped
        assert_equals skipped "$(jq -r '.questions[2].status' "$(get_questions_file)")" "Reconciled skips retain their original outcome"
        assert_equals 4 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "A confirmed skip is never submitted twice"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native replies preserve and reconcile exact delivery receipts across history failures"
}

test_ntm_review_bound_reply_refuses_stale_and_uncertain_turns() {
    (
        reset_subshell_counters
        local fixture_dir worktree question current_question state_before
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=false NTM_NATIVE_SEND_REFUSE=false
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_SEND_REFUSE
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        driver_send_to_session() { ntm_driver_send_to_session "$@"; }
        printf 'Should I make the focused fix?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
        handle_waiting_session review-owned owner/repo || exit 1
        question=$(jq -c '.questions[0]' "$(get_questions_file)") || exit 1
        assert_success "Orchestrator control messages remain supported without question context" ntm_driver_send_to_session review-owned /compact
        state_before=$(git hash-object "$worktree/.ru/session.state")
        assert_fails "An unanswered entry from the previous turn is stale" send_question_answer "$question" Yes
        assert_fails "Legacy unbound queue entries cannot become control sends" send_question_answer "$(jq -c 'del(.native_binding)' <<< "$question")" Yes
        assert_equals "$state_before" "$(git hash-object "$worktree/.ru/session.state")" "Refused stale answers preserve the current state bytes"
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Stale queue entries never reach the native transport"

        printf 'Should I inspect the next file?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
        handle_waiting_session review-owned owner/repo || exit 1
        current_question=$(jq -c '.questions[1]' "$(get_questions_file)") || exit 1
        NTM_NATIVE_SEND_REFUSE=true
        assert_fails "A refused native reply remains pending" send_question_answer "$current_question" Yes
        assert_equals pending "$(jq -r '.questions[1].status' "$(get_questions_file)")" "An uncertain delivery is not recorded as answered"
        assert_equals false "$(jq -r '.last_reply.confirmed' "$worktree/.ru/session.state")" "The retained receipt identifies the unconfirmed send"
        assert_equals false "$(jq -r .request_delivered "$worktree/.ru/session.state")" "The uncertain turn cannot authorize another question"
        NTM_NATIVE_SEND_REFUSE=false
        assert_fails "An uncertain exact retry is not blindly delivered again" send_question_answer "$current_question" Yes
        assert_fails "An uncertain turn cannot be bypassed by a control send" ntm_driver_send_to_session review-owned /compact
        assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Transport uncertainty produces no second submission"
        assert_file_not_exists "$fixture_dir/fallback" "No direct terminal fallback bypasses reply binding"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native replies refuse stale identities and preserve uncertain deliveries"
}

test_ntm_review_question_observation_refuses_turn_race() {
    (
        reset_subshell_counters
        local fixture_dir worktree saved_capture
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=true REVIEW_NON_INTERACTIVE_POLICY=skip
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        driver_send_to_session() { ntm_driver_send_to_session "$@"; }
        printf 'Should I make the focused fix?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
        saved_capture=$(declare -f get_session_recent_output)
        get_session_recent_output() {
            ntm_driver_send_to_session "$1" /compact >/dev/null || return 1
            cat "$NTM_NATIVE_ROOT/pane-output"
        }
        assert_success "A question observed across a new native turn is deferred" handle_waiting_session review-owned owner/repo
        assert_file_not_exists "$(get_questions_file)" "A raced observation cannot create an answerable queue entry"
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Only the actual control turn, not a raced automatic skip, was delivered"
        eval "$saved_capture"
        assert_success "A fresh stable observation can be skipped normally" handle_waiting_session review-owned owner/repo
        assert_equals skipped "$(jq -r '.questions[0].status' "$(get_questions_file)")" "The newly bound stable turn is recorded only after delivery"
        assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "The valid observed question receives one answer"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native question observation binds both sides of pane capture to one turn"
}

test_ntm_review_question_echo_and_later_repeated_prompt() {
    (
        reset_subshell_counters
        local fixture_dir worktree
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=true REVIEW_NON_INTERACTIVE_POLICY=skip
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        driver_send_to_session() { ntm_driver_send_to_session "$@"; }
        printf 'Should I make the focused fix?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
        assert_success "The first native question is skipped with confirmation" handle_waiting_session review-owned owner/repo
        assert_success "Unchanged WAITING scrollback is harmless after delivery" handle_waiting_session review-owned owner/repo
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "An unchanged pane never causes a second automatic skip"
        cat "$fixture_dir/delivered" >> "$fixture_dir/pane-output"
        assert_success "An echoed answer and current completion contract are not another question" handle_waiting_session review-owned owner/repo
        assert_equals 1 "$(jq '.questions | length' "$(get_questions_file)")" "Echoed transport instructions do not add queue items"
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Echo-only pane changes do not send another answer"
        printf '\nShould I make the focused fix?\na) Yes\nb) No\n' >> "$fixture_dir/pane-output"
        assert_success "The same prompt after the current turn boundary is a new question" handle_waiting_session review-owned owner/repo
        assert_equals 2 "$(jq '.questions | length' "$(get_questions_file)")" "A genuinely later repeated prompt receives its own queue identity"
        assert_success "Both repeated questions have distinct turns and confirmed skip history" jq -e '
            (.questions | length) == 2 and all(.questions[]; .status == "skipped") and
            .questions[0].id != .questions[1].id and
            .questions[0].native_binding.completion_token != .questions[1].native_binding.completion_token
        ' "$(get_questions_file)"
        assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Each real repeated question is skipped exactly once"
        assert_success "Recorded replies do not prevent orchestrator compaction" ntm_driver_send_to_session review-owned /compact
        assert_success "Old question suppression survives an intervening control turn" handle_waiting_session review-owned owner/repo
        assert_equals 4 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Compaction cannot make the previous question fresh"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native question polling distinguishes old scrollback, outbound echo and later repeated questions"
}

test_ntm_review_native_auto_groups_and_skip_history() {
    (
        reset_subshell_counters
        local fixture_dir worktree question binding observation
        fixture_dir=$(create_native_review_ntm_fixture) || exit 1
        local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
        local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
        local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=true REVIEW_NON_INTERACTIVE_POLICY=auto
        export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE
        worktree="$fixture_dir/worktree"
        prepare_native_review_completion_fixture "$fixture_dir" || exit 1
        driver_send_to_session() { ntm_driver_send_to_session "$@"; }
        question='{"id":"native-direct","reason":"ask_user_question","prompt":"Which path?","options":["short","full"],"recommended":"short"}'
        binding=$(ntm_review_question_binding review-owned) || exit 1
        observation=$(ntm_review_question_observation "$question" "$question") || exit 1
        question=$(jq -c --argjson binding "$binding" --arg observation "$observation" \
            '. + {native_binding:$binding,native_observation:$observation}' <<< "$question") || exit 1
        assert_success "Direct native recommendations survive queue normalization" handle_question_non_interactive "$question" review-owned
        assert_equals short "$(jq -r '.questions[0].answer' "$(get_questions_file)")" "The direct recommended answer is recorded"
        assert_equals short "$(head -n1 "$fixture_dir/delivered")" "The recommended bytes reached the native transport"
        assert_success "A duplicate automatic request is already handled" handle_question_non_interactive "$question" review-owned
        assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Recorded automatic questions are not delivered twice"

        printf '%s\n' '{"type":"tool_use","name":"AskUserQuestion","id":"native-group","input":{"questions":[{"question":"Should I include these changes?","header":"Changes","options":["small","covered"],"multiSelect":true,"recommended":["small","covered"]},{"question":"Should I retain compatibility?","header":"Compatibility","options":["keep","drop"],"recommended":"keep"}]}}' > "$fixture_dir/pane-output"
        assert_success "A complete native grouped recommendation is delivered through the queue" handle_waiting_session review-owned owner/repo
        assert_success "Native grouped history retains every answer and the provider source" jq -e '
            .questions[1] | .status == "answered" and .source_id == "native-group" and
            (.answers | length) == 2 and .answers[0].answer == ["small","covered"] and .answers[1].answer == "keep"
        ' "$(get_questions_file)"
        assert_success "The actual grouped payload contains both labeled answers" jq -e '.answers | length == 2' < <(head -n1 "$fixture_dir/delivered")
        assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "The complete group is one native submission"

        cp "$fixture_dir/delivered" "$fixture_dir/pane-output"
        assert_success "Full compound-answer echo with a current token creates no question" handle_waiting_session review-owned owner/repo
        head -n1 "$fixture_dir/delivered" > "$fixture_dir/pane-output"
        assert_success "Compound-answer echo without its token also creates no question" handle_waiting_session review-owned owner/repo
        assert_equals 2 "$(jq '.questions | length' "$(get_questions_file)")" "Echoed answer JSON cannot impersonate an agent request"
        assert_equals 3 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "No answer echo reaches native delivery again"

        printf '%s\n' '{"type":"tool_use","name":"AskUserQuestion","id":"native-incomplete","input":{"questions":[{"question":"Should I keep this?","options":["yes","no"],"recommended":"yes"},{"question":"Which other option?","options":["first","second"]}]}}' > "$fixture_dir/pane-output"
        assert_success "An incomplete grouped recommendation is skipped as one bound request" handle_waiting_session review-owned owner/repo
        assert_equals skipped "$(jq -r '.questions[2].status' "$(get_questions_file)")" "Automatic fallback skip is recorded in the question queue"
        assert_equals skipped "$(jq -r '.last_reply.request.outcome' "$worktree/.ru/session.state")" "The receipt distinguishes skip from an ordinary answer"
        assert_equals skip "$(head -n1 "$fixture_dir/delivered")" "Only the explicit skip response was submitted"
        assert_equals 4 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Each native automatic response is delivered once"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Native automatic answers and skips retain complete confirmed history"
}

test_ntm_review_question_budget_uses_bound_skip() {
    local mode
    for mode in confirmed refused; do
        (
            reset_subshell_counters
            local fixture_dir worktree
            fixture_dir=$(create_native_review_ntm_fixture) || exit 1
            local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
            local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
            local LOADED_DRIVER=ntm REVIEW_NON_INTERACTIVE=false REVIEW_NON_INTERACTIVE_POLICY=fail REVIEW_DASHBOARD=true
            local NTM_NATIVE_SEND_REFUSE=false ORCH_INITIALIZED=true REVIEW_INTERRUPTED=false
            local -a ORCH_PENDING_REPOS=() ORCH_EXIT_CODES=()
            local -A ORCH_ACTIVE_SESSIONS=([owner/repo]=review-owned) ORCH_SESSION_STATES=() ORCH_QUESTION_COUNTED=()
            export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_SEND_REFUSE
            worktree="$fixture_dir/worktree"
            prepare_native_review_completion_fixture "$fixture_dir" || exit 1
            driver_send_to_session() { ntm_driver_send_to_session "$@"; }
            driver_stop_session() { ntm_driver_stop_session "$@"; }
            review_orchestration_is_done() { return 1; }
            check_review_runtime() { return 0; }
            governor_update() { :; }
            can_start_new_session() { return 1; }
            detect_session_state_raw() { printf 'waiting\n'; }
            apply_state_hysteresis() { printf -v "$4" '%s' waiting; }
            increment_questions_asked() { :; }
            check_cost_budget() { return 1; }
            update_review_state() { :; }
            record_session_outcome() { :; }
            review_orchestration_record_failure() { ORCH_EXIT_CODES+=("$3"); }
            printf 'Should I make the focused fix?\na) Yes\nb) No\n' > "$fixture_dir/pane-output"
            [[ "$mode" != refused ]] || NTM_NATIVE_SEND_REFUSE=true
            assert_success "The orchestration tick handles $mode budget-limited delivery" review_orchestration_tick
            assert_equals false "$REVIEW_NON_INTERACTIVE" "Budget skip does not change the configured interactive mode"
            assert_equals fail "$REVIEW_NON_INTERACTIVE_POLICY" "Budget skip does not change the configured automatic policy"
            assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Budget handling attempts one bound skip"
            if [[ "$mode" == confirmed ]]; then
                assert_equals skipped "$(jq -r '.questions[0].status' "$(get_questions_file)")" "A confirmed budget skip enters queue history"
                assert_success "A second WAITING poll does not repeat the budget skip" review_orchestration_tick
                assert_equals 2 "$(grep -c '^--robot-send=' "$fixture_dir/ntm.calls")" "Budget polls cannot repeatedly send an old question"
                assert_equals 0 "${#ORCH_EXIT_CODES[@]}" "Confirmed budget delivery records no failure"
            else
                assert_equals pending "$(jq -r '.questions[0].status' "$(get_questions_file)")" "Refused budget delivery remains pending"
                assert_equals 1 "${ORCH_EXIT_CODES[0]:-}" "The actual budget-skip delivery failure reaches orchestration results"
                assert_equals 0 "${#ORCH_ACTIVE_SESSIONS[@]}" "Failed budget delivery stops the blocked session"
                assert_file_exists "$fixture_dir/stopped" "Failure handling stops the owned native session"
            fi
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "Question-budget $mode handling uses the confirmed native reply path"
    done
}

test_ntm_review_native_activity_ignores_stale_stream_logs() {
    local fixture_dir worktree output pair
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review LOADED_DRIVER=ntm NTM_NATIVE_ACTIVITY_EXIT=0
    local NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_ACTIVITY_EXIT
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    printf '%s\n' '{"type":"result","status":"success"}' '> stale prompt' > "$worktree/.ru/session.log"
    touch -t 200001010000 "$worktree/.ru/session.log" || return 1
    cp "$NTM_NATIVE_ACTIVITY_JSON_FILE" "$fixture_dir/confirmed-activity.json"
    for pair in GENERATING:generating THINKING:thinking UNKNOWN:unknown; do
        jq --arg state "${pair%%:*}" '.agents[0].state=$state' "$fixture_dir/confirmed-activity.json" > "$NTM_NATIVE_ACTIVITY_JSON_FILE"
        output=$(
            driver_get_session_state() { ntm_driver_get_session_state "$@"; }
            detect_session_state_raw review-owned
        )
        assert_equals "${pair#*:}" "$output" "A stale result, prompt and old timestamp cannot replace native ${pair%%:*} activity"
    done
    NTM_NATIVE_ACTIVITY_EXIT=3
    output=$(
        driver_get_session_state() { ntm_driver_get_session_state "$@"; }
        detect_session_state_raw review-owned
    )
    assert_equals unknown "$output" "A failed native activity query remains unconfirmed instead of recovering from stale output"
    output=$(
        driver_get_session_state() { return 1; }
        detect_session_state_raw review-owned
    )
    assert_equals unknown "$output" "A failed NTM driver call cannot fall back to a previous local completion"
}

test_ntm_review_stream_terminates_on_completion_and_error() {
    local fixture_dir worktree rc=0
    fixture_dir=$(create_native_review_ntm_fixture) || return 1
    local PATH="$fixture_dir:$PATH" NTM_NATIVE_ROOT="$fixture_dir" RU_STATE_DIR="$fixture_dir/state"
    local REVIEW_RUN_ID=native-review NTM_NATIVE_ACTIVITY_JSON_FILE="$fixture_dir/activity.json"
    local NTM_NATIVE_MAX_CHECKS=0 NTM_STREAM_EVENTS="$fixture_dir/complete-events"
    export PATH NTM_NATIVE_ROOT NTM_NATIVE_ACTIVITY_JSON_FILE NTM_NATIVE_MAX_CHECKS
    worktree="$fixture_dir/worktree"
    prepare_native_review_completion_fixture "$fixture_dir" || return 1
    write_native_review_completion "$worktree" || return 1
    # If terminal streaming regresses, stop the fixture after two polls so the
    # test observes the missing event without relying on a wall-clock timeout.
    NTM_NATIVE_MAX_CHECKS=2
    record_review_terminal_event() { printf '%s\n' "$1" >> "$NTM_STREAM_EVENTS"; }
    assert_success "The complete interactive stream returns without waiting for tmux to disappear" \
        ntm_driver_stream_events review-owned record_review_terminal_event 0
    assert_equals $'state_change\ncomplete' "$(cat "$NTM_STREAM_EVENTS")" "Exactly one terminal completion callback follows the state transition"
    assert_equals 1 "$(wc -l < "$fixture_dir/presence.calls" | tr -d ' ')" "Completion stops polling while the session is still present"

    : > "$fixture_dir/presence.calls"
    NTM_STREAM_EVENTS="$fixture_dir/error-events"
    jq '.agents[0].state="ERROR"' "$NTM_NATIVE_ACTIVITY_JSON_FILE" > "$fixture_dir/error.json"
    cp "$fixture_dir/error.json" "$NTM_NATIVE_ACTIVITY_JSON_FILE"
    ntm_driver_stream_events review-owned record_review_terminal_event 0 || rc=$?
    assert_equals 1 "$rc" "An observed agent error makes the stream fail"
    assert_equals $'state_change\nerror' "$(cat "$NTM_STREAM_EVENTS")" "The error callback is delivered once before returning"
    assert_equals 1 "$(wc -l < "$fixture_dir/presence.calls" | tr -d ' ')" "Errors stop polling immediately"
    assert_fails "Missing callbacks fail before polling" ntm_driver_stream_events review-owned missing_review_callback 0
    assert_equals 1 "$(wc -l < "$fixture_dir/presence.calls" | tr -d ' ')" "An invalid callback cannot start another stream"
}

#==============================================================================
# has_uncommitted_changes Tests
#==============================================================================

test_has_uncommitted_changes_clean() {
    log_test_start "has_uncommitted_changes returns 1 for clean repo"

    local repo
    repo=$(create_temp_dir)

    git -C "$repo" init -b main >/dev/null 2>&1
    git -C "$repo" config user.email "test@test.com"
    git -C "$repo" config user.name "Test"
    echo "content" > "$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -m "Initial" >/dev/null 2>&1

    if has_uncommitted_changes "$repo"; then
        fail "Clean repo should return 1 (no changes)"
    else
        pass "Clean repo returns 1"
    fi

    log_test_pass "has_uncommitted_changes returns 1 for clean repo"
}

test_has_uncommitted_changes_dirty() {
    log_test_start "has_uncommitted_changes returns 0 for dirty repo"

    local repo
    repo=$(create_temp_dir)

    git -C "$repo" init -b main >/dev/null 2>&1
    git -C "$repo" config user.email "test@test.com"
    git -C "$repo" config user.name "Test"
    echo "content" > "$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -m "Initial" >/dev/null 2>&1

    # Make it dirty
    echo "more content" >> "$repo/file.txt"

    if has_uncommitted_changes "$repo"; then
        pass "Dirty repo returns 0"
    else
        fail "Dirty repo should return 0 (has changes)"
    fi

    log_test_pass "has_uncommitted_changes returns 0 for dirty repo"
}

test_has_uncommitted_changes_untracked() {
    log_test_start "has_uncommitted_changes returns 0 for untracked files"

    local repo
    repo=$(create_temp_dir)

    git -C "$repo" init -b main >/dev/null 2>&1
    git -C "$repo" config user.email "test@test.com"
    git -C "$repo" config user.name "Test"
    echo "content" > "$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -m "Initial" >/dev/null 2>&1

    # Add untracked file
    echo "new content" > "$repo/newfile.txt"

    if has_uncommitted_changes "$repo"; then
        pass "Repo with untracked files returns 0"
    else
        fail "Repo with untracked files should return 0"
    fi

    log_test_pass "has_uncommitted_changes returns 0 for untracked files"
}

test_has_uncommitted_changes_staged() {
    log_test_start "has_uncommitted_changes returns 0 for staged changes"

    local repo
    repo=$(create_temp_dir)

    git -C "$repo" init -b main >/dev/null 2>&1
    git -C "$repo" config user.email "test@test.com"
    git -C "$repo" config user.name "Test"
    echo "content" > "$repo/file.txt"
    git -C "$repo" add file.txt
    git -C "$repo" commit -m "Initial" >/dev/null 2>&1

    # Stage a change
    echo "staged content" >> "$repo/file.txt"
    git -C "$repo" add file.txt

    if has_uncommitted_changes "$repo"; then
        pass "Repo with staged changes returns 0"
    else
        fail "Repo with staged changes should return 0"
    fi

    log_test_pass "has_uncommitted_changes returns 0 for staged changes"
}

test_has_uncommitted_changes_empty_path() {
    log_test_start "has_uncommitted_changes returns 1 for empty path"

    if has_uncommitted_changes ""; then
        fail "Empty path should return 1"
    else
        pass "Empty path returns 1"
    fi

    log_test_pass "has_uncommitted_changes returns 1 for empty path"
}

#==============================================================================
# is_file_denied Tests
#==============================================================================

test_is_file_denied_env_file() {
    log_test_start "is_file_denied blocks .env files"

    if is_file_denied ".env"; then
        pass ".env is denied"
    else
        fail ".env should be denied"
    fi

    if is_file_denied ".env.local"; then
        pass ".env.local is denied"
    else
        fail ".env.local should be denied"
    fi

    log_test_pass "is_file_denied blocks .env files"
}

test_is_file_denied_keys() {
    log_test_start "is_file_denied blocks key files"

    if is_file_denied "server.pem"; then
        pass ".pem file is denied"
    else
        fail ".pem file should be denied"
    fi

    if is_file_denied "private.key"; then
        pass ".key file is denied"
    else
        fail ".key file should be denied"
    fi

    if is_file_denied "id_rsa"; then
        pass "id_rsa is denied"
    else
        fail "id_rsa should be denied"
    fi

    log_test_pass "is_file_denied blocks key files"
}

test_is_file_denied_credentials() {
    log_test_start "is_file_denied blocks credential files"

    if is_file_denied "credentials.json"; then
        pass "credentials.json is denied"
    else
        fail "credentials.json should be denied"
    fi

    if is_file_denied "secrets.json"; then
        pass "secrets.json is denied"
    else
        fail "secrets.json should be denied"
    fi

    log_test_pass "is_file_denied blocks credential files"
}

test_is_file_denied_node_modules() {
    log_test_start "is_file_denied blocks node_modules"

    if is_file_denied "node_modules"; then
        pass "node_modules is denied"
    else
        fail "node_modules should be denied"
    fi

    if is_file_denied "node_modules/package/index.js"; then
        pass "node_modules/* is denied"
    else
        fail "node_modules/* should be denied"
    fi

    log_test_pass "is_file_denied blocks node_modules"
}

test_is_file_denied_allowed_files() {
    log_test_start "is_file_denied allows normal files"

    if is_file_denied "src/main.py"; then
        fail "src/main.py should be allowed"
    else
        pass "src/main.py is allowed"
    fi

    if is_file_denied "README.md"; then
        fail "README.md should be allowed"
    else
        pass "README.md is allowed"
    fi

    if is_file_denied "package.json"; then
        fail "package.json should be allowed"
    else
        pass "package.json is allowed"
    fi

    log_test_pass "is_file_denied allows normal files"
}

test_is_file_denied_path_normalization() {
    log_test_start "is_file_denied normalizes paths"

    # Should strip leading ./
    if is_file_denied "./.env"; then
        pass "./.env is denied (normalized)"
    else
        fail "./.env should be denied after normalization"
    fi

    log_test_pass "is_file_denied normalizes paths"
}

test_is_file_denied_extra_patterns() {
    log_test_start "is_file_denied respects AGENT_SWEEP_DENYLIST_EXTRA"

    local old_extra="${AGENT_SWEEP_DENYLIST_EXTRA:-}"
    AGENT_SWEEP_DENYLIST_EXTRA="custom_secret.txt *.custom"

    if is_file_denied "custom_secret.txt"; then
        pass "Extra pattern custom_secret.txt is denied"
    else
        fail "Extra pattern custom_secret.txt should be denied"
    fi

    if is_file_denied "file.custom"; then
        pass "Extra glob *.custom is denied"
    else
        fail "Extra glob *.custom should be denied"
    fi

    AGENT_SWEEP_DENYLIST_EXTRA="$old_extra"

    log_test_pass "is_file_denied respects AGENT_SWEEP_DENYLIST_EXTRA"
}

create_ai_work_fixture() {
    local env_root repo_path
    if [[ -n "${1:-}" ]]; then env_root=$(mktemp -d "$1/ai-work.XXXXXX") || return 1;
    else env_root=$(create_test_env) || return 1; fi
    repo_path="$env_root/repo"
    mkdir -p "$repo_path" "$env_root/artifacts" || return 1
    git -C "$repo_path" init -q -b main || return 1
    git -C "$repo_path" config user.name 'Test User' || return 1
    git -C "$repo_path" config user.email test@example.invalid || return 1
    printf 'baseline bytes\n' > "$repo_path/base.txt"
    git -C "$repo_path" add base.txt || return 1
    git -C "$repo_path" commit -qm Baseline || return 1
    printf '%s\n' "$repo_path"
}

test_ai_work_idle_without_commits_fails() {
    local repo_path before before_index result rc=0
    repo_path=$(create_ai_work_fixture)
    before=$(git -C "$repo_path" rev-parse HEAD)
    before_index=$(git hash-object "$repo_path/.git/index")
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "${repo_path%/*}/artifacts") || rc=$?
    assert_equals 1 "$rc" "Idle with no Git work is a typed failure"
    assert_equals failed "$(jq -r '.status' <<< "$result")" "No-work status is never successful"
    assert_equals '[]' "$(jq -c '.commits' <<< "$result")" "No-work result records zero actual commits"
    assert_equals "$before" "$(git -C "$repo_path" rev-parse HEAD)" "Inspection preserves original HEAD"
    assert_equals "$before_index" "$(git hash-object "$repo_path/.git/index")" "Inspection preserves exact original index"
}

test_ai_work_real_commits_have_revision_bound_result() {
    local repo_path before first second result name=$'new\nfile.txt'
    repo_path=$(create_ai_work_fixture)
    before=$(git -C "$repo_path" rev-parse HEAD)
    printf 'actual logical change\n' > "$repo_path/$name"
    git --literal-pathspecs -C "$repo_path" add -- "$name"
    git -C "$repo_path" commit -qm 'Logical change'
    first=$(git -C "$repo_path" rev-parse HEAD)
    printf 'second actual change\n' >> "$repo_path/base.txt"
    git -C "$repo_path" add base.txt
    git -C "$repo_path" commit -qm 'Second logical change'
    second=$(git -C "$repo_path" rev-parse HEAD)
    assert_success "Two real nonempty commits satisfy work validation" capture_ai_session_work "$repo_path" "$before" refs/heads/main "${repo_path%/*}/artifacts"
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "${repo_path%/*}/artifacts")
    assert_equals success "$(jq -r '.status' <<< "$result")" "Result reports verified work success"
    assert_equals "$before" "$(jq -r '.before_head' <<< "$result")" "Result binds actual before revision"
    assert_equals "$second" "$(jq -r '.after_head' <<< "$result")" "Result binds actual after revision"
    assert_equals "$first" "$(jq -r '.commits[0]' <<< "$result")" "Result lists actual first full commit SHA"
    assert_equals "$second" "$(jq -r '.commits[1]' <<< "$result")" "Result lists actual second full commit SHA"
    assert_equals '[]' "$(jq -c '.remaining_paths' <<< "$result")" "Successful actual work is clean"
    assert_equals 'actual logical change' "$(git -C "$repo_path" show "HEAD:$name")" "Unusual filename remains in actual committed content"
}

# Real Git snapshots and commits; no provider response substitutes for content.
test_ai_requested_working_version_allows_partial_staging() {
    local repo_path before artifact requests result rc=0 name=$'nested/literal[*]\n'
    repo_path=$(create_ai_work_fixture) || return 1
    artifact="${repo_path%/*}/artifacts"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    printf 'original staged intermediate\n' > "$repo_path/base.txt"
    git -C "$repo_path" add -- base.txt || return 1
    cp "$repo_path/.git/index" "${repo_path%/*}/original.index.raw" || return 1
    printf 'original complete working version\n' > "$repo_path/base.txt"
    mkdir -p "$repo_path/nested" || return 1
    printf 'literal trailing newline file bytes\n' > "$repo_path/$name"
    requests=$(capture_ai_requested_content "$repo_path" "$before" "$artifact") || return 1
    assert_success "Snapshot preserves the exact original partial index" cmp "${repo_path%/*}/original.index.raw" "$repo_path/.git/index"
    assert_success "Recovery copy retains the exact original index bytes" cmp "${repo_path%/*}/original.index.raw" "$artifact/before.index.raw"
    assert_success "Raw working recovery copy retains requested bytes" cmp "$repo_path/base.txt" "$artifact/before-files/base.txt"
    git --literal-pathspecs -C "$repo_path" add -- base.txt "$name" || return 1
    git -C "$repo_path" commit -qm 'One legitimate complete working-version commit' || return 1
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$artifact" "$requests" preserve "$(cat "$artifact/requested.tree")") || rc=$?
    assert_equals 0 "$rc" "One working-version commit satisfies a partially staged request"
    assert_equals 1 "$(jq '.commits | length' <<< "$result")" "No extra intermediate staged-version commit is required"
    assert_equals true "$(jq -r '.requested_content_verified' <<< "$result")" "Original working versions are actually verified"
    assert_equals '[]' "$(jq -c '.unpreserved_requests' <<< "$result")" "Every original requested version is found"
    assert_equals 'original complete working version' "$(git -C "$repo_path" show HEAD:base.txt)" "Actual candidate contains the requested working version"
    assert_success "Original staged version remains recoverable separately" env GIT_INDEX_FILE="$artifact/before.index.raw" git -C "$repo_path" show :base.txt
    assert_equals 2 "$(jq 'length' <<< "$requests")" "Nested literal path and tracked request are both captured"
    assert_success "Trailing-newline path is represented exactly" jq -e --arg path "$name" 'any(.[]; .path == $path)' <<< "$requests"
}

test_ai_requested_staged_deletion_is_captured_once() {
    local repo_path before artifact requests result rc=0 name=$'staged deletion[*]\n'
    repo_path=$(create_ai_work_fixture) || return 1
    artifact="${repo_path%/*}/artifacts"
    printf 'original staged deletion bytes\n' > "$repo_path/$name"
    git --literal-pathspecs -C "$repo_path" add -- "$name" || return 1
    git -C "$repo_path" commit -qm 'Staged deletion baseline' || return 1
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    mv "$repo_path/$name" "${repo_path%/*}/retained-deleted-file" || return 1
    git --literal-pathspecs -C "$repo_path" add -A -- "$name" || return 1
    cp "$repo_path/.git/index" "${repo_path%/*}/original.index.raw" || return 1
    requests=$(capture_ai_requested_content "$repo_path" "$before" "$artifact") || rc=$?
    assert_equals 0 "$rc" "Duplicated cached and working deletion paths are captured successfully"
    assert_equals 1 "$(jq 'length' <<< "$requests")" "One requested deletion is recorded once"
    assert_success "Literal deleted path and absence are recorded exactly" jq -e --arg path "$name" '.[0].path == $path and .[0].mode == "000000"' <<< "$requests"
    assert_success "Capture preserves the actual staged-deletion index" cmp "${repo_path%/*}/original.index.raw" "$repo_path/.git/index"
    assert_success "Recovery retains the exact original staged index" cmp "${repo_path%/*}/original.index.raw" "$artifact/before.index.raw"
    git -C "$repo_path" commit -qm 'Complete the original staged deletion' || return 1
    rc=0
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$artifact" "$requests" preserve "$(cat "$artifact/requested.tree")") || rc=$?
    assert_equals 0 "$rc" "A real committed staged deletion satisfies requested-work validation"
    assert_equals true "$(jq -r '.requested_content_verified' <<< "$result")" "Absence is verified in the actual final candidate"
    assert_equals 'original staged deletion bytes' "$(cat "${repo_path%/*}/retained-deleted-file")" "Original deleted bytes remain retained outside the fixture"
}

test_ai_requested_content_discard_fails_without_rollback() {
    local repo_path before after artifact requests result rc=0 index_after
    repo_path=$(create_ai_work_fixture) || return 1
    artifact="${repo_path%/*}/artifacts"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    printf 'actual requested content to retain\n' > "$repo_path/base.txt"
    git -C "$repo_path" add -- base.txt || return 1
    requests=$(capture_ai_requested_content "$repo_path" "$before" "$artifact") || return 1
    git -C "$repo_path" show "$before:base.txt" > "$repo_path/base.txt" || return 1
    printf 'useful unrelated provider work\n' > "$repo_path/useful.txt"
    git -C "$repo_path" add -- base.txt useful.txt || return 1
    git -C "$repo_path" commit -qm 'Useful but incomplete requested work' || return 1
    after=$(git -C "$repo_path" rev-parse HEAD) || return 1
    cp "$repo_path/.git/index" "$artifact/provider.index.raw" || return 1
    index_after=$(git hash-object "$repo_path/.git/index") || return 1
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$artifact" "$requests" preserve "$(cat "$artifact/requested.tree")") || rc=$?
    assert_equals 1 "$rc" "Discarding requested bytes fails despite a nonempty clean commit"
    assert_equals failed "$(jq -r '.status' <<< "$result")" "Transport completion cannot substitute for requested content"
    assert_equals 'Original requested content is missing from the final candidate' "$(jq -r '.error' <<< "$result")" "Failure names the observed content loss"
    assert_equals base.txt "$(jq -r '.unpreserved_requests[0].path' <<< "$result")" "Failure identifies the original requested path"
    assert_equals '[]' "$(jq -c '.remaining_paths' <<< "$result")" "Clean final state is recorded honestly"
    assert_equals "$after" "$(jq -r '.commits[0]' <<< "$result")" "Useful actual provider commit remains in the result"
    assert_equals "$after" "$(git -C "$repo_path" rev-parse HEAD)" "Refusal never rolls back useful provider commits"
    assert_equals "$index_after" "$(git hash-object "$repo_path/.git/index")" "Inspection preserves the actual provider index"
    assert_equals 'useful unrelated provider work' "$(git -C "$repo_path" show HEAD:useful.txt)" "Useful new committed content remains intact"
    assert_equals 'actual requested content to retain' "$(cat "$artifact/before-files/base.txt")" "Raw discarded work remains available for recovery"
    assert_equals 'actual requested content to retain' "$(GIT_INDEX_FILE="$artifact/before.index.raw" git -C "$repo_path" show :base.txt)" "Original staged content remains separately recoverable"
}

test_ai_requested_final_rewrite_requires_edit_policy() {
    local repo_path before artifact requests result rc=0 first
    repo_path=$(create_ai_work_fixture) || return 1
    artifact="${repo_path%/*}/artifacts"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    printf 'original requested working bytes\n' > "$repo_path/base.txt"
    requests=$(capture_ai_requested_content "$repo_path" "$before" "$artifact") || return 1
    git -C "$repo_path" add -- base.txt || return 1
    git -C "$repo_path" commit -qm 'Preserve the original requested change' || return 1
    first=$(git -C "$repo_path" rev-parse HEAD) || return 1
    printf 'further useful logical edit\n' > "$repo_path/base.txt"
    git -C "$repo_path" add -- base.txt || return 1
    git -C "$repo_path" commit -qm 'Further logical edit' || return 1
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$artifact" "$requests" preserve "$(cat "$artifact/requested.tree")") || rc=$?
    assert_equals 1 "$rc" "Historical original bytes do not satisfy ai-sync's unchanged final-work requirement"
    assert_equals false "$(jq -r '.requested_content_verified' <<< "$result")" "Preserve policy reports actual final-content failure"
    assert_equals "$first" "$(jq -r '.commits[0]' <<< "$result")" "Actual earlier preservation commit is recorded"
    assert_equals 2 "$(jq '.commits | length' <<< "$result")" "Both real logical commits remain accepted"
    assert_equals 'original requested working bytes' "$(git -C "$repo_path" show "$first:base.txt")" "Original bytes are reachable in actual candidate history"
    assert_equals 'further useful logical edit' "$(git -C "$repo_path" show HEAD:base.txt)" "Useful final changes need not equal the initial snapshot"
    rc=0
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$artifact" "$requests" edit) || rc=$?
    assert_equals 0 "$rc" "An editing workflow can legitimately replace requested content"
    assert_equals edit "$(jq -r '.requested_content_policy' <<< "$result")" "Common result exposes the actual editing policy"
    assert_equals false "$(jq -r '.requested_content_verified' <<< "$result")" "Retained recovery snapshot is not presented as verified preservation"
}

test_ai_requested_deletion_rename_mode_and_symlink() {
    local repo_path before artifact requests result rc=0 name=$'new name[1]\n'
    repo_path=$(create_ai_work_fixture) || return 1
    artifact="${repo_path%/*}/artifacts"
    printf 'deletion baseline bytes\n' > "$repo_path/deleted.txt"
    printf 'rename baseline bytes\n' > "$repo_path/old.txt"
    printf '#!/usr/bin/env bash\nprintf executable\n' > "$repo_path/tool.sh"
    git -C "$repo_path" add -- deleted.txt old.txt tool.sh || return 1
    git -C "$repo_path" commit -qm 'Structural request baseline' || return 1
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    # Move outside the fixture to represent a requested deletion without
    # deleting any file; the original bytes remain separately retained.
    mv "$repo_path/deleted.txt" "${repo_path%/*}/retained-deleted.txt" || return 1
    mv "$repo_path/old.txt" "$repo_path/$name" || return 1
    chmod +x "$repo_path/tool.sh" || return 1
    ln -s missing-target "$repo_path/link" || return 1
    requests=$(capture_ai_requested_content "$repo_path" "$before" "$artifact") || return 1
    git --literal-pathspecs -C "$repo_path" add -A -- deleted.txt old.txt "$name" tool.sh link || return 1
    git -C "$repo_path" commit -qm 'Requested structural changes' || return 1
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$artifact" "$requests" preserve "$(cat "$artifact/requested.tree")") || rc=$?
    assert_equals 0 "$rc" "Original deletion, literal rename, executable mode and symlink are valid requested work"
    assert_equals 5 "$(jq 'length' <<< "$requests")" "Rename captures old-path deletion and new-path content separately"
    assert_success "Requested deletion is represented as absence" jq -e 'any(.[]; .path == "deleted.txt" and .mode == "000000")' <<< "$requests"
    assert_success "Executable bit is part of the exact requested version" jq -e 'any(.[]; .path == "tool.sh" and .mode == "100755")' <<< "$requests"
    assert_success "Symlink target and mode are part of the exact requested version" jq -e 'any(.[]; .path == "link" and .mode == "120000")' <<< "$requests"
    assert_equals 'deletion baseline bytes' "$(cat "${repo_path%/*}/retained-deleted.txt")" "Probe itself preserves deleted fixture bytes"
    assert_equals missing-target "$(git -C "$repo_path" show HEAD:link)" "Actual committed symlink target remains exact"
    assert_equals 'rename baseline bytes' "$(git -C "$repo_path" show "HEAD:$name")" "Actual literal rename content remains exact"
    cp "${repo_path%/*}/retained-deleted.txt" "$repo_path/deleted.txt" || return 1
    chmod -x "$repo_path/tool.sh" || return 1
    git -C "$repo_path" add -- deleted.txt tool.sh || return 1
    git -C "$repo_path" commit -qm 'Provider restores requested deletion and loses executable mode' || return 1
    rc=0
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$artifact" "$requests" preserve "$(cat "$artifact/requested.tree")") || rc=$?
    assert_equals 1 "$rc" "Restored deleted content and lost executable mode fail final preservation"
    assert_equals 2 "$(jq '.unpreserved_requests | length' <<< "$result")" "Failure names exactly the two changed final requests"
    assert_success "Deletion refusal identifies the restored path" jq -e 'any(.unpreserved_requests[]; .path == "deleted.txt")' <<< "$result"
    assert_success "Mode refusal identifies the altered executable" jq -e 'any(.unpreserved_requests[]; .path == "tool.sh")' <<< "$result"
}

# Controlled inspection-error injection changes only the final diff --quiet
# exit. Every repository, commit, index and content observation uses real Git.
test_ai_work_diff_inspection_error_preserves_real_state() {
    local repo_path env_root before after index_before content_before result rc=0
    repo_path=$(create_ai_work_fixture) || return 1
    env_root=${repo_path%/*}
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    printf 'actual nonempty inspection-control bytes\n' >> "$repo_path/base.txt"
    git -C "$repo_path" add base.txt || return 1
    git -C "$repo_path" commit -qm 'Nonempty inspection control' || return 1
    after=$(git -C "$repo_path" rev-parse HEAD) || return 1
    index_before=$(git hash-object "$repo_path/.git/index") || return 1
    content_before=$(git hash-object "$repo_path/base.txt") || return 1
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$env_root/artifacts") || rc=$?
    printf '%s\n' "$result" > "$env_root/inspection-control.json"
    assert_equals 0 "$rc" "Real nonempty committed control satisfies work inspection"
    assert_equals success "$(jq -r '.status' <<< "$result")" "Real diff exit one confirms actual nonempty work"
    assert_equals "$after" "$(jq -r '.commits[0]' <<< "$result")" "Successful control records the actual full candidate SHA"
    assert_equals "$after" "$(git -C "$repo_path" rev-parse HEAD)" "Positive inspection preserves actual HEAD"
    assert_equals "$index_before" "$(git hash-object "$repo_path/.git/index")" "Positive inspection preserves exact index"
    assert_equals "$content_before" "$(git hash-object "$repo_path/base.txt")" "Positive inspection preserves actual content"
    (
        reset_subshell_counters
        git() {
            if [[ "$#" == 6 && "$1" == -C && "$2" == "$repo_path" && "$3" == diff && "$4" == --quiet && "$5" == "$before" && "$6" == "$after" ]]; then
                printf 'Controlled diff --quiet inspection error: exit 128\n' >&2
                return 128
            fi
            command git "$@"
        }
        rc=0
        result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$env_root/artifacts" 2> "$env_root/inspection-error.stderr") || rc=$?
        cat "$env_root/inspection-error.stderr" >&2
        printf '%s\n' "$result" > "$env_root/inspection-error.json"
        assert_equals 1 "$rc" "Controlled diff exit 128 fails work inspection"
        assert_equals failed "$(jq -r '.status' <<< "$result")" "Inspection error cannot masquerade as nonempty work"
        assert_equals 'Git change comparison failed with exit 128' "$(jq -r '.error' <<< "$result")" "Result retains the actual comparison failure exit"
        assert_contains "$(cat "$env_root/inspection-error.stderr")" 'Controlled diff --quiet inspection error: exit 128' "Controlled failure was actually exercised and its diagnostic retained"
        assert_equals "$before" "$(jq -r '.before_head' <<< "$result")" "Inspection refusal retains actual original revision"
        assert_equals "$after" "$(jq -r '.after_head' <<< "$result")" "Inspection refusal retains actual candidate revision"
        assert_equals "$after" "$(jq -r '.commits[0]' <<< "$result")" "Inspection refusal preserves real commit inventory"
        assert_equals '[]' "$(jq -c '.remaining_paths' <<< "$result")" "Inspection refusal retains the actual clean-work observation"
        assert_equals "$after" "$(git -C "$repo_path" rev-parse HEAD)" "Inspection error preserves actual HEAD"
        assert_equals "$index_before" "$(git hash-object "$repo_path/.git/index")" "Inspection error preserves exact index"
        assert_equals "$content_before" "$(git hash-object "$repo_path/base.txt")" "Inspection error preserves actual file bytes"
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Controlled inspection failure and real nonempty work control preserve Git state"
}

test_ai_work_empty_commits_are_incomplete() {
    local repo_path before result rc=0
    repo_path=$(create_ai_work_fixture)
    before=$(git -C "$repo_path" rev-parse HEAD)
    git -C "$repo_path" commit --allow-empty -qm 'Empty completion claim'
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "${repo_path%/*}/artifacts") || rc=$?
    assert_equals 1 "$rc" "An empty commit cannot impersonate requested work"
    assert_equals 1 "$(jq '.commits | length' <<< "$result")" "Result retains the actual empty commit as evidence"
    assert_contains "$(jq -r '.error' <<< "$result")" 'no requested file changes' "Error identifies missing actual work"
}

test_ai_work_remaining_files_are_preserved_and_typed() {
    local repo_path before result rc=0 name=$'remaining\nfile.txt' file_hash index_hash
    repo_path=$(create_ai_work_fixture)
    before=$(git -C "$repo_path" rev-parse HEAD)
    printf 'actual committed change\n' >> "$repo_path/base.txt"
    git -C "$repo_path" add base.txt
    git -C "$repo_path" commit -qm 'Partial work'
    printf 'unfinished operator bytes\n' > "$repo_path/$name"
    file_hash=$(git hash-object "$repo_path/$name")
    index_hash=$(git hash-object "$repo_path/.git/index")
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "${repo_path%/*}/artifacts") || rc=$?
    assert_equals 1 "$rc" "Actual commits with remaining work report incomplete"
    assert_equals "$name" "$(jq -r '.remaining_paths[0]' <<< "$result")" "Structured remaining paths preserve a newline filename"
    assert_equals "$file_hash" "$(git hash-object "$repo_path/$name")" "Incomplete validation preserves remaining bytes"
    assert_equals "$index_hash" "$(git hash-object "$repo_path/.git/index")" "Incomplete validation preserves exact index bytes"
}

test_ai_work_branch_change_cannot_succeed() {
    local repo_path before result rc=0 after
    repo_path=$(create_ai_work_fixture)
    before=$(git -C "$repo_path" rev-parse HEAD)
    git -C "$repo_path" checkout -qb changed
    printf 'actual changed-branch content\n' >> "$repo_path/base.txt"
    git -C "$repo_path" add base.txt
    git -C "$repo_path" commit -qm 'Other branch'
    after=$(git -C "$repo_path" rev-parse HEAD)
    result=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "${repo_path%/*}/artifacts") || rc=$?
    assert_equals 1 "$rc" "Changed branch fails the requested repository identity"
    assert_contains "$(jq -r '.error' <<< "$result")" 'identity' "Identity failure is explicit"
    assert_equals "$after" "$(git -C "$repo_path" rev-parse HEAD)" "Identity refusal retains actual generated work"
    assert_equals "$before" "$(git -C "$repo_path" rev-parse main)" "Original branch is preserved"
}

test_ai_session_result_schema_checks_actual_exit_and_publication() {
    local repo_path before work base malformed expression result
    repo_path=$(create_ai_work_fixture)
    before=$(git -C "$repo_path" rev-parse HEAD)
    printf 'actual result-validation work\n' >> "$repo_path/base.txt"
    git -C "$repo_path" add base.txt
    git -C "$repo_path" commit -qm 'Result-validation work'
    work=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "${repo_path%/*}/artifacts")
    base=$(jq -cen --arg repo "$repo_path" --argjson work "$work" '{schema_version:1,repo:$repo,status:"success",exit_code:0,transport:{status:"idle",exit_code:0},work:$work,publication:{no_push:true,status:"not_requested"}}')
    assert_success "Actual clean committed work yields an accepted common result" validate_ai_session_result "$base" 0 "$repo_path"
    for expression in '.exit_code=1' '.status="idle"' '.work.status="failed"' '.work.commits=[]' '.work.remaining_paths=["unfinished"]' '.publication.no_push=false' '.publication.status="unverified"' '.transport.status="failed"' '.schema_version="1"' '.repo="/wrong/repo"' '.work.requested_content_verified=true' '.work.requested_content_policy="unknown"' '.work.unpreserved_requests=[{"path":"lost"}]'; do
        malformed=$(jq -c "$expression" <<< "$base")
        assert_fails "A changed completion contract is rejected: $expression" validate_ai_session_result "$malformed" 0 "$repo_path"
        assert_success "Unchanged actual-work control remains accepted" validate_ai_session_result "$base" 0 "$repo_path"
    done
    assert_fails "Real nonzero process exit cannot masquerade as successful result" validate_ai_session_result "$base" 1 "$repo_path"
    result=$(printf '%s\n%s\n' "$base" "$base")
    assert_fails "Two JSON objects cannot masquerade as one session result" validate_ai_session_result "$result" 0 "$repo_path"
    result=$(jq -c '.publication={no_push:false,status:"success"}' <<< "$base")
    assert_success "Verified requested publication has a positive schema control" validate_ai_session_result "$result" 0 "$repo_path"
}

create_controlled_ai_bin() {
    local mock_bin="$1"
    mkdir -p "$mock_bin" || return 1
    cp "$SCRIPT_DIR/test_bin/ntm" "$mock_bin/ntm" || return 1
    printf '#!/usr/bin/env bash\nexit 0\n' > "$mock_bin/codex"
    cat > "$mock_bin/tmux" <<'TMUX'
#!/usr/bin/env bash
# Controlled tmux endpoint reports the actual controlled NTM session lifecycle.
set -uo pipefail
[[ "${1:-}" == has-session && "${2:-}" == -t ]] || exit 2
[[ -f "$NTM_MOCK_STATE_FILE" ]] || exit 1
session=$(head -n 1 "$NTM_MOCK_STATE_FILE")
[[ "${3#=}" == "$session" ]] || exit 1
if [[ -f "$NTM_MOCK_STATE_FILE.stopped" ]] && [[ "$(cat "$NTM_MOCK_STATE_FILE.stopped")" == "$session" ]]; then exit 1; fi
exit 0
TMUX
    chmod +x "$mock_bin/ntm" "$mock_bin/codex" "$mock_bin/tmux"
}

test_ai_selected_checkout_drift_prevents_provider() {
    local mode repo_path env_root selection before index_before result rc expected_url selected_path
    local original_path="$PATH" PATH="$PATH"
    local NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO NTM_MOCK_STATE_FILE NTM_MOCK_LAST_PROMPT NTM_MOCK_ARGS_LOG
    export PATH NTM_MOCK_SCENARIO NTM_MOCK_REPO NTM_MOCK_STATE_FILE NTM_MOCK_LAST_PROMPT NTM_MOCK_ARGS_LOG
    for mode in origin branch revision checkout alias git_environment; do
        repo_path=$(create_ai_work_fixture) || return 1
        env_root=${repo_path%/*}
        create_controlled_ai_bin "$env_root/mock-bin" || return 1
        expected_url=https://github.com/selected-owner/repo.git
        git -C "$repo_path" remote add origin "$expected_url" || return 1
        printf 'Retain this requested work\n' > "$repo_path/planned.txt"
        printf 'Commit the requested existing work\n' > "$env_root/prompt.txt"
        selected_path="$repo_path"
        if [[ "$mode" == alias ]]; then
            selected_path="$env_root/selected-alias"
            ln -s "$repo_path" "$selected_path" || return 1
        fi
        selection=$(ai_sync_checkout_selection "$selected_path" "$expected_url" main) || return 1
        assert_success "$mode control starts with a valid selected worktree" ai_sync_selection_matches "$repo_path" "$selection" \
            "$(git -C "$repo_path" rev-parse HEAD)" || return 1
        case "$mode" in
            origin) git -C "$repo_path" remote set-url origin https://github.com/different-owner/other.git || return 1 ;;
            branch) git -C "$repo_path" switch --quiet -c changed || return 1 ;;
            revision) git -C "$repo_path" commit --allow-empty -qm 'Concurrent revision after selection' || return 1 ;;
            checkout)
                mv "$repo_path" "$env_root/original-checkout" || return 1
                git clone -q "$env_root/original-checkout" "$repo_path" || return 1
                git -C "$repo_path" remote set-url origin "$expected_url" || return 1
                cp "$env_root/original-checkout/planned.txt" "$repo_path/planned.txt" || return 1
                ;;
            alias)
                git clone -q "$repo_path" "$env_root/replacement" || return 1
                git -C "$env_root/replacement" remote set-url origin "$expected_url" || return 1
                mv "$selected_path" "$env_root/original-alias" || return 1
                ln -s "$env_root/replacement" "$selected_path" || return 1
                ;;
        esac
        before=$(git -C "$repo_path" rev-parse HEAD) || return 1
        index_before=$(git hash-object "$repo_path/.git/index") || return 1
        PATH="$env_root/mock-bin:$original_path" NTM_MOCK_REPO="$repo_path"
        NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt" NTM_MOCK_ARGS_LOG="$env_root/ntm.args"
        rc=0
        if [[ "$mode" == git_environment ]]; then
            result=$(GIT_DIR="$env_root/unrelated.git" spawn_ai_session "$repo_path" "$env_root/prompt.txt" \
                --agent=codex --timeout=10 --no-push "--checkout-selection=$selection") || rc=$?
        else
            result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" \
                --agent=codex --timeout=10 --no-push "--checkout-selection=$selection") || rc=$?
        fi
        assert_equals 1 "$rc" "$mode drift is rejected before provider startup" || return 1
        assert_success "$mode refusal remains a typed session failure" validate_ai_session_result "$result" "$rc" "$repo_path" || return 1
        assert_file_not_exists "$env_root/ntm.args" "$mode drift never invokes NTM" || return 1
        assert_equals "$before" "$(git -C "$repo_path" rev-parse HEAD)" "$mode refusal preserves the actual current revision" || return 1
        assert_equals "$index_before" "$(git hash-object "$repo_path/.git/index")" "$mode refusal preserves the actual index" || return 1
        assert_equals 'Retain this requested work' "$(cat "$repo_path/planned.txt")" "$mode refusal preserves pending file contents" || return 1
    done
}

test_ai_selected_checkout_unchanged_provider_control() {
    local repo_path env_root selection result rc=0 before
    repo_path=$(create_ai_work_fixture) || return 1
    env_root=${repo_path%/*}
    create_controlled_ai_bin "$env_root/mock-bin" || return 1
    git -C "$repo_path" remote add origin https://github.com/selected-owner/repo.git || return 1
    printf 'Verified selected-checkout content\n' > "$repo_path/planned.txt"
    printf 'Commit existing requested work\n' > "$env_root/prompt.txt"
    selection=$(ai_sync_checkout_selection "$repo_path" selected-owner/repo main) || return 1
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    local PATH="$env_root/mock-bin:$PATH" NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo_path"
    local NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt" NTM_MOCK_ARGS_LOG="$env_root/ntm.args"
    export PATH NTM_MOCK_SCENARIO NTM_MOCK_REPO NTM_MOCK_STATE_FILE NTM_MOCK_LAST_PROMPT NTM_MOCK_ARGS_LOG
    result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" --agent=codex --timeout=10 --no-push \
        --preserve-requested-content "--checkout-selection=$selection") || rc=$?
    assert_equals 0 "$rc" "An unchanged configured selection permits the actual requested session" || return 1
    assert_success "The bound positive control verifies real Git work" validate_ai_session_result "$result" "$rc" "$repo_path" || return 1
    assert_equals 1 "$(git -C "$repo_path" rev-list --count "$before..HEAD")" "Bound work produces one actual requested commit" || return 1
    assert_equals 'Verified selected-checkout content' "$(git -C "$repo_path" show HEAD:planned.txt)" "The requested bytes are retained" || return 1
    assert_file_not_exists "$repo_path/.git/ru-ai-publication.lock/owner" "Completed work releases its publication lock"
}

test_ai_validation_drift_blocks_success_without_publication() {
    local mode repo_path env_root selection result evidence rc before after
    local original_path="$PATH" PATH="$PATH"
    local NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO NTM_MOCK_STATE_FILE NTM_MOCK_LAST_PROMPT NTM_MOCK_ARGS_LOG
    export PATH NTM_MOCK_SCENARIO NTM_MOCK_REPO NTM_MOCK_STATE_FILE NTM_MOCK_LAST_PROMPT NTM_MOCK_ARGS_LOG
    for mode in configured local_only; do
        repo_path=$(create_ai_work_fixture) || return 1
        env_root=${repo_path%/*}
        create_controlled_ai_bin "$env_root/mock-bin" || return 1
        printf 'Preserve useful verified local work\n' > "$repo_path/planned.txt"
        printf 'Commit the requested work\n' > "$env_root/prompt.txt"
        local -a selection_args=()
        local test_command='git remote add origin https://github.com/different-owner/repo.git'
        if [[ "$mode" == configured ]]; then
            git -C "$repo_path" remote add origin https://github.com/selected-owner/repo.git || return 1
            selection=$(ai_sync_checkout_selection "$repo_path" selected-owner/repo main) || return 1
            selection_args=("--checkout-selection=$selection")
            test_command='git remote set-url origin https://github.com/different-owner/repo.git'
        fi
        before=$(git -C "$repo_path" rev-parse HEAD) || return 1
        PATH="$env_root/mock-bin:$original_path" NTM_MOCK_REPO="$repo_path"
        NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt" NTM_MOCK_ARGS_LOG="$env_root/ntm.args"
        rc=0
        result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" --agent=codex --timeout=10 --no-push \
            --preserve-requested-content "--test-command=$test_command" "${selection_args[@]}") || rc=$?
        evidence=$(jq -er '.evidence_dir' <<< "$result") || return 1
        after=$(git -C "$repo_path" rev-parse HEAD) || return 1
        assert_equals 1 "$rc" "$mode origin drift during successful host tests blocks overall success" || return 1
        assert_success "$mode identity failure preserves the typed result" validate_ai_session_result "$result" "$rc" "$repo_path" || return 1
        assert_equals success "$(jq -r '.tests.status' <<< "$result")" "$mode test success does not authorize a changed checkout" || return 1
        assert_equals "$before" "$(jq -r '.head' "$evidence/checkout.json")" "$mode binding records the pre-provider revision" || return 1
        assert_not_equals "$before" "$after" "$mode refusal preserves completed local work" || return 1
        assert_equals 'Preserve useful verified local work' "$(git -C "$repo_path" show HEAD:planned.txt)" "$mode refusal keeps the actual committed content" || return 1
        assert_equals not_requested "$(jq -r '.publication.status' <<< "$result")" "$mode no-push remains explicit" || return 1
        assert_file_not_exists "$evidence/publication-recovery.json" "$mode identity drift does not save a publication authorization" || return 1
        assert_file_not_exists "$repo_path/.git/ru-ai-publication.lock/owner" "$mode refusal releases its own lock" || return 1
    done
}

test_ai_session_delivers_large_artifact_prompt() {
    local repo_path env_root result evidence rc=0 before
    repo_path=$(create_ai_work_fixture) || return 1
    env_root=${repo_path%/*}
    create_controlled_ai_bin "$env_root/mock-bin" || return 1
    printf 'actual work from the complete large instruction\n' > "$repo_path/planned.txt"
    printf 'AI_COMPLETE_BEGIN\n%0262144d\nAI_COMPLETE_END\n\n' 1 > "$env_root/prompt.txt"
    before=$(git -C "$repo_path" rev-parse HEAD)
    local PATH="$env_root/mock-bin:$PATH" NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo_path"
    local NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/delivered"
    local NTM_MOCK_ARGS_LOG="$env_root/ntm.args" AGENT_SWEEP_SECRET_SCAN=warn
    export PATH NTM_MOCK_SCENARIO NTM_MOCK_REPO NTM_MOCK_STATE_FILE NTM_MOCK_LAST_PROMPT NTM_MOCK_ARGS_LOG AGENT_SWEEP_SECRET_SCAN
    result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" --agent=codex --timeout=20 --no-push) || rc=$?
    evidence=$(printf '%s' "$result" | jq -r '.evidence_dir')
    assert_equals 0 "$rc" "AI workflow accepts a prompt beyond the process argument limit"
    assert_success "The real Git result satisfies the common session contract" validate_ai_session_result "$result" "$rc" "$repo_path"
    assert_success "NTM receives the exact retained prompt including host instructions" cmp -s "$evidence/prompt.txt" "$env_root/delivered"
    assert_equals 1 "$(grep -c '^--robot-send=' "$env_root/ntm.args")" "AI workflow dispatches the complete prompt once"
    assert_not_contains "$(cat "$env_root/ntm.args")" 'AI_COMPLETE_BEGIN' "Large prompt text is absent from process arguments"
    assert_equals 1 "$(git -C "$repo_path" rev-list --count "$before..HEAD")" "Completed local work creates one real commit"
    assert_equals 'actual work from the complete large instruction' "$(git -C "$repo_path" show HEAD:planned.txt 2>/dev/null)" "The confirmed commit contains the requested content"
}

test_controlled_ai_transport_and_real_git_work_results() {
    local scenario repo_path env_root mock_bin result rc before after before_index
    for scenario in session_work ok session_dirty session_dead timeout malformed_wait partial_spawn; do
        repo_path=$(create_ai_work_fixture)
        env_root=${repo_path%/*}
        mock_bin="$env_root/mock-bin"
        create_controlled_ai_bin "$mock_bin" || return 1
        printf 'fixture requested work\n' > "$repo_path/planned.txt"
        printf 'Perform the fixture requested work\n' > "$env_root/prompt.txt"
        before=$(git -C "$repo_path" rev-parse HEAD)
        before_index=$(git hash-object "$repo_path/.git/index")
        (
            reset_subshell_counters
            export PATH="$mock_bin:$PATH" NTM_MOCK_SCENARIO="$scenario" NTM_MOCK_REPO="$repo_path"
            export NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt"
            export NTM_MOCK_ARGS_LOG="$env_root/ntm.args" NTM_MOCK_ENV_LOG="$env_root/ntm.env"
            hash -r
            rc=0
            result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" --agent=codex --timeout=5 --no-push) || rc=$?
            assert_success "Controlled external tool chatter leaves one parseable result" jq -e -s 'length == 1 and .[0].schema_version == 1' <<< "$result"
            assert_equals "$rc" "$(jq -r '.exit_code' <<< "$result")" "JSON result retains the actual exit code"
            assert_success "Every finished session result has the common typed contract" validate_ai_session_result "$result" "$rc" "$repo_path"
            assert_contains "$(cat "$env_root/ntm.args")" '--cod=1' "Runtime selects the requested provider"
            assert_contains "$(cat "$env_root/ntm.env")" "project_base=$env_root" "Spawn uses the actual physical repository parent"
            assert_contains "$(cat "$env_root/ntm.env")" 'git_allow_protocol=' "NTM caller receives the transport restriction"
            assert_contains "$(cat "$env_root/ntm.args")" '--pane-env GIT_ALLOW_PROTOCOL=' "Existing tmux-server panes receive the restriction explicitly"
            assert_equals not_requested "$(jq -r '.publication.status' <<< "$result")" "No-push does not invent requested publication"
            assert_file_exists "$(jq -r '.evidence_dir' <<< "$result")/spawn.stdout" "External spawn chatter is retained as an artifact"
            assert_file_exists "$(jq -r '.evidence_dir' <<< "$result")/prompt.txt" "Exact delivered work request is retained"
            after=$(git -C "$repo_path" rev-parse HEAD)
            if [[ "$scenario" == session_work ]]; then
                assert_equals 0 "$rc" "Verified actual commits and clean work report success"
                assert_equals success "$(jq -r '.work.status' <<< "$result")" "Git work success is separate from transport idle"
                assert_not_equals "$before" "$after" "Controlled provider endpoint creates an actual Git commit"
                assert_equals 'fixture requested work' "$(git -C "$repo_path" show HEAD:planned.txt)" "Actual selected content is committed"
                assert_equals confirmed "$(jq -r '.cleanup.status' <<< "$result")" "Successful control requires actual owned session absence"
            else
                assert_not_equals 0 "$rc" "No-work, crash, timeout, partial work and malformed transport are non-success"
                assert_not_equals success "$(jq -r '.status' <<< "$result")" "No failing outcome can report successful work"
                assert_file_exists "$repo_path/planned.txt" "Failure keeps requested fixture content available"
                if [[ "$scenario" == timeout ]]; then
                    assert_equals timeout "$(jq -r '.transport.status' <<< "$result")" "Actual readiness timeout remains a typed transport timeout"
                    assert_equals timeout "$(jq -r '.status' <<< "$result")" "Readiness timeout remains a typed overall timeout"
                fi
                if [[ "$scenario" == partial_spawn ]]; then
                    assert_equals 3 "$(jq -r '.transport.exit_code' <<< "$result")" "Partial spawn retains the controlled endpoint's actual nonzero exit"
                    assert_equals confirmed "$(jq -r '.cleanup.status' <<< "$result")" "Nonzero partial spawn still cleans up its provably owned session"
                    assert_equals "$(jq -r '.session' <<< "$result")" "$(cat "$env_root/ntm.state.stopped")" "Partial-spawn cleanup targets the exact actual unique session"
                    assert_equals "$before" "$after" "Failed partial spawn preserves the real original HEAD"
                    assert_equals "$before_index" "$(git hash-object "$repo_path/.git/index")" "Failed partial spawn preserves the exact real original index"
                    assert_contains "$(cat "$(jq -r '.evidence_dir' <<< "$result")/spawn.stdout")" 'partial session creation failed' "Partial-spawn failure evidence remains available"
                fi
            fi
            exit "$(get_exit_code)"
        )
        assert_equals 0 "$?" "Controlled $scenario endpoint with real Git matches its contract"
    done
}

# NTM and the provider command are controlled endpoints. Publication itself is
# a real Git push to a real bare receiver, including its actual server hook.
assert_ai_host_publication() {
    local mode="$1" repo_path env_root mock_bin before after result rc=0 evidence
    repo_path=$(create_ai_work_fixture) || return 1
    env_root=${repo_path%/*}
    mock_bin="$env_root/mock-bin"
    create_controlled_ai_bin "$mock_bin" || return 1
    git clone -q --bare "$repo_path" "$env_root/receiver.git" || return 1
    git -C "$repo_path" remote add origin "$env_root/receiver.git" || return 1
    cat > "$env_root/receiver.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
set -uo pipefail
git_dir=$(git rev-parse --absolute-git-dir) || exit 1
cat >> "$git_dir/received-updates"
if [[ "${NTM_MOCK_REJECT_PUSH:-false}" == true ]]; then
    printf 'Controlled receiver rejects requested publication\n' >&2
    exit 17
fi
HOOK
    chmod +x "$env_root/receiver.git/hooks/pre-receive" || return 1
    printf 'actual requested publication bytes\n' > "$repo_path/planned.txt"
    printf 'Commit the actual requested fixture work locally\n' > "$env_root/prompt.txt"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    (
        reset_subshell_counters
        export PATH="$mock_bin:$PATH" NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo_path"
        export NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt"
        export NTM_MOCK_ARGS_LOG="$env_root/ntm.args" GIT_TRACE="$env_root/git.trace"
        export AGENT_SWEEP_SECRET_SCAN=block
        if [[ "$mode" == rejected ]]; then export NTM_MOCK_REJECT_PUSH=true; fi
        local -a flags=(--push)
        [[ "$mode" != no-push ]] || flags=(--no-push)
        hash -r
        result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" --agent=codex --timeout=10 "${flags[@]}") || rc=$?
        printf '%s\n' "$result" > "$env_root/result.json"
        printf '%s\n' "$rc" > "$env_root/result.exit"
        after=$(git -C "$repo_path" rev-parse HEAD)
        evidence=$(jq -r '.evidence_dir' <<< "$result")
        assert_success "Actual exit agrees with the common result contract" validate_ai_session_result "$result" "$rc" "$repo_path"
        assert_equals success "$(jq -r '.work.status' <<< "$result")" "Publication outcome does not erase verified local work"
        assert_equals "$after" "$(jq -r '.work.commits[0]' <<< "$result")" "Result names the actual full candidate SHA"
        assert_not_equals "$before" "$after" "Controlled provider endpoint made an actual nonempty commit"
        assert_equals 'actual requested publication bytes' "$(git -C "$repo_path" show HEAD:planned.txt)" "Actual candidate contains requested bytes"
        assert_success "Actual local candidate leaves no remaining staged work" git -C "$repo_path" diff --cached --quiet
        case "$mode" in
            success)
                assert_equals 0 "$rc" "Host-owned real Git publication succeeds"
                assert_equals success "$(jq -r '.publication.status' <<< "$result")" "Publication success has separate verified status"
                assert_equals "$after" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Actual receiver reaches the exact candidate"
                assert_file_exists "$env_root/receiver.git/received-updates" "Actual receiver hook observed publication"
                assert_file_exists "$evidence/publication.stdout" "Host publication output is retained"
                ;;
            rejected)
                assert_not_equals 0 "$rc" "Actual receiver refusal produces a nonzero session result"
                assert_equals failed "$(jq -r '.status' <<< "$result")" "Rejected publication cannot report overall success"
                assert_equals failed "$(jq -r '.publication.status' <<< "$result")" "Actual publication refusal is typed"
                assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Rejected receiver retains its actual original ref"
                assert_contains "$(cat "$evidence/publication.stderr")" 'Controlled receiver rejects' "Actual remote refusal diagnostic is retained"
                assert_file_exists "$env_root/receiver.git/received-updates" "Refusal exercised the real receiver hook"
                ;;
            no-push)
                assert_equals 0 "$rc" "Local verified work succeeds without requested publication"
                assert_equals true "$(jq -r '.publication.no_push' <<< "$result")" "No-push remains explicit in the common result"
                assert_equals not_requested "$(jq -r '.publication.status' <<< "$result")" "No host publication is requested"
                assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "No-push preserves the actual receiver ref"
                assert_file_not_exists "$env_root/receiver.git/received-updates" "No-push never enters the receiver hook"
                assert_not_contains "$(cat "$env_root/git.trace")" ' push ' "No-push causes zero host Git push invocations"
                assert_not_contains "$(cat "$env_root/git.trace")" ' ls-remote ' "No-push causes zero host receiver inspections"
                assert_not_contains "$(cat "$env_root/git.trace")" ' fetch ' "No-push causes zero host Git fetch invocations"
                ;;
        esac
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Actual $mode publication path satisfies its assertions"
}

test_ai_host_publication_success() { assert_ai_host_publication success; }
test_ai_host_publication_rejected() { assert_ai_host_publication rejected; }
test_ai_host_no_push_invokes_no_transport() { assert_ai_host_publication no-push; }

# Real test commands and real local Git receivers exercise the publication gate.
# Only the provider/NTM transport is controlled. An optional caller-owned root
# retains all fixtures without sourcing the stock framework or cleanup traps.
test_ai_project_tests_before_publication() {
    local retained_root="${1:-}" mode publication failed_scenarios=0
    for publication in push no-push; do
        for mode in success failed dirty changed-head changed-branch timeout; do
            (
                reset_subshell_counters
                local repo_path env_root before result rc=0 evidence candidate command test_pid
                local timeout_seconds=12
                repo_path=$(create_ai_work_fixture "$retained_root") || exit 1
                env_root=${repo_path%/*}
                create_controlled_ai_bin "$env_root/mock-bin" || exit 1
                git clone -q --bare "$repo_path" "$env_root/receiver.git" || exit 1
                git -C "$repo_path" remote add origin "$env_root/receiver.git" || exit 1
                cat > "$env_root/receiver.git/hooks/pre-receive" <<'TEST_RECEIVER'
#!/usr/bin/env bash
set -uo pipefail
read -r old new ref || exit 1
printf '%s %s %s\n' "$old" "$new" "$ref" >> "$RU_TEST_GATE_ROOT/received-updates"
if [[ -f "$RU_TEST_GATE_ROOT/test.finished" ]]; then
    printf 'yes\n' > "$RU_TEST_GATE_ROOT/receiver-saw-tests"
else
    printf 'no\n' > "$RU_TEST_GATE_ROOT/receiver-saw-tests"
fi
TEST_RECEIVER
                chmod +x "$env_root/receiver.git/hooks/pre-receive" || exit 1
                cat > "$env_root/project-test.sh" <<'PROJECT_TEST'
#!/usr/bin/env bash
set -uo pipefail
cat "$RU_TEST_GATE_ROOT/expected.stdout"
cat "$RU_TEST_GATE_ROOT/expected.stderr" >&2
printf '%s\n' "$BASHPID" > "$RU_TEST_GATE_ROOT/test.pid"
git rev-parse HEAD > "$RU_TEST_GATE_ROOT/tested.head" || exit 21
[[ -f planned.txt && -f "$RU_TEST_GATE_ROOT/ntm.state.stopped" ]] || exit 22
case "$RU_TEST_GATE_MODE" in
    failed) exit 7 ;;
    dirty) printf 'test left changed bytes\n' >> planned.txt ;;
    changed-head)
        printf 'test committed new bytes\n' >> planned.txt
        git add -- planned.txt && git commit -qm 'Test changed validated candidate' || exit 23
        ;;
    changed-branch) git checkout -qb test-other || exit 24 ;;
    timeout)
        sleep 30 &
        printf '%s\n' "$!" > "$RU_TEST_GATE_ROOT/test-child.pid"
        wait "$!"
        ;;
esac
printf 'test completed\n' > "$RU_TEST_GATE_ROOT/test.finished"
PROJECT_TEST
                printf 'real project-test stdout\n%0500d\nlast stdout line\n' 0 > "$env_root/expected.stdout"
                printf 'real project-test stderr\n%0500d\nlast stderr line\n' 0 > "$env_root/expected.stderr"
                printf 'actual requested bytes for test gate\n' > "$repo_path/planned.txt"
                printf 'Commit the actual requested fixture work locally\n' > "$env_root/prompt.txt"
                before=$(git -C "$repo_path" rev-parse HEAD) || exit 1
                export PATH="$env_root/mock-bin:$PATH" NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo_path"
                export NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt"
                export NTM_MOCK_ARGS_LOG="$env_root/ntm.args" AGENT_SWEEP_SECRET_SCAN=block
                export RU_TEST_GATE_ROOT="$env_root" RU_TEST_GATE_MODE="$mode"
                [[ "$mode" != timeout ]] || timeout_seconds=5
                # Quote the generated path as shell syntax, including spaces.
                printf -v command 'bash %q' "$env_root/project-test.sh"
                hash -r
                result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" --agent=codex \
                    "--timeout=$timeout_seconds" "--$publication" "--test-command=$command" \
                    2> "$env_root/session.stderr") || rc=$?
                cat "$env_root/session.stderr" >&2
                printf '%s\n' "$result" > "$env_root/session.json"
                printf '%s\n' "$rc" > "$env_root/session.exit"
                evidence=$(jq -r '.evidence_dir' <<< "$result")
                candidate=$(jq -r '.work.after_head' <<< "$result")
                assert_equals "$rc" "$(jq -r '.exit_code' <<< "$result")" "$publication/$mode retains actual session exit"
                assert_success "$publication/$mode has a consistent common contract" validate_ai_session_result "$result" "$rc" "$repo_path" "$command"
                assert_file_exists "$env_root/test.pid" "$publication/$mode executes the real test command"
                assert_equals "$candidate" "$(cat "$env_root/tested.head")" "$publication/$mode tests the pre-publication candidate"
                assert_success "$publication/$mode retains complete test stdout beyond the summary limit" cmp "$env_root/expected.stdout" "$evidence/test.stdout"
                assert_success "$publication/$mode retains complete test stderr beyond the summary limit" cmp "$env_root/expected.stderr" "$evidence/test.stderr"
                if [[ "$mode" == success ]]; then
                    assert_equals 0 "$rc" "$publication permits a passing stable real test"
                    assert_equals success "$(jq -r '.tests.status' <<< "$result")" "$publication test success is explicit"
                    assert_equals "$command" "$(jq -r '.tests.command' <<< "$result")" "$publication records the exact configured command"
                    assert_equals "$candidate" "$(jq -r '.tests.verified_head' <<< "$result")" "$publication binds passing tests to the exact candidate"
                    if [[ "$publication" == push ]]; then
                        assert_equals "$candidate" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Receiver gets the actual tested candidate"
                        assert_file_exists "$env_root/received-updates" "Real receiver hook verified test completion before push"
                        assert_equals yes "$(cat "$env_root/receiver-saw-tests")" "Real receiver observes completed tests before receiving candidate"
                    else
                        assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Passing no-push preserves the actual receiver"
                        assert_file_not_exists "$env_root/received-updates" "Passing no-push never enters receiver hook"
                    fi
                else
                    assert_not_equals 0 "$rc" "$publication/$mode blocks session success"
                    assert_not_equals success "$(jq -r '.status' <<< "$result")" "$publication/$mode never reports success"
                    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "$publication/$mode preserves the real receiver"
                    assert_file_not_exists "$env_root/received-updates" "$publication/$mode never attempts publication"
                    case "$mode" in
                        failed) assert_equals 7 "$(jq -r '.tests.exit_code' <<< "$result")" "Actual test exit 7 survives the workflow" ;;
                        dirty)
                            assert_equals false "$(jq -r '.tests.work_unchanged' <<< "$result")" "Dirty test output is detected"
                            assert_contains "$(cat "$repo_path/planned.txt")" 'test left changed bytes' "Dirty test work is preserved"
                            ;;
                        changed-head|changed-branch)
                            assert_equals false "$(jq -r '.tests.work_unchanged' <<< "$result")" "$mode is detected even when Git is clean"
                            ;;
                        timeout)
                            assert_equals timeout "$(jq -r '.status' <<< "$result")" "Test command shares the original operation deadline"
                            assert_equals tests "$(jq -r '.deadline.phase' <<< "$result")" "Deadline retains the test phase"
                            test_pid=$(cat "$env_root/test.pid")
                            assert_success "Expired test process actually stopped" ai_deadline_process_stopped "$test_pid"
                            test_pid=$(cat "$env_root/test-child.pid")
                            assert_success "Expired test child actually stopped" ai_deadline_process_stopped "$test_pid"
                            assert_file_not_exists "$env_root/test.finished" "Delayed test cannot finish after timeout"
                            ;;
                    esac
                fi
                exit "$(get_exit_code)"
            ) || ((failed_scenarios+=1))
        done
    done
    [[ "$failed_scenarios" -eq 0 ]]
}

# Structural controls use actual Git work but deliberately altered reports;
# execution proof belongs to test_ai_project_tests_before_publication above.
test_ai_required_test_result_contract() {
    local retained_root="${1:-}" repo_path env_root before work base tested malformed expression result rc command
    repo_path=$(create_ai_work_fixture "$retained_root") || return 1
    env_root=${repo_path%/*}
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    printf 'actual work for test-result controls\n' >> "$repo_path/base.txt"
    git -C "$repo_path" add -- base.txt && git -C "$repo_path" commit -qm 'Test-result controls' || return 1
    work=$(capture_ai_session_work "$repo_path" "$before" refs/heads/main "$env_root/artifacts") || return 1
    base=$(jq -cn --arg repo "$repo_path" --argjson work "$work" \
        '{schema_version:1,repo:$repo,status:"success",exit_code:0,transport:{status:"idle"},
          work:$work,publication:{no_push:true,status:"not_requested"}}') || return 1
    command='printf configured-test'
    assert_fails "Missing PID cannot prove a test process stopped" ai_deadline_process_stopped ''
    assert_fails "Zero PID cannot prove a test process stopped" ai_deadline_process_stopped 0
    assert_fails "Malformed PID cannot prove a test process stopped" ai_deadline_process_stopped not-a-pid
    assert_success "Legacy session without requested tests remains compatible" validate_ai_session_result "$base" 0 "$repo_path"
    assert_fails "Expected command rejects a success record with no tests" validate_ai_session_result "$base" 0 "$repo_path" "$command"
    tested=$(jq -c --arg command "$command" '.tests={required:true,status:"success",command:$command,
        ran:true,ok:true,exit_code:0,work_unchanged:true,verified_head:.work.after_head}' <<< "$base") || return 1
    for expression in '.tests.required=false' '.tests.required="true"' '.tests.command="wrong command"' \
        '.tests.command="   "' '.tests.ran=false' '.tests.ran="true"' '.tests.ok=false' '.tests.exit_code=7' \
        '.tests.work_unchanged=false' '.tests.verified_head="different-candidate"' \
        'del(.tests.verified_head,.work.after_head)' '.tests.verified_head="" | .work.after_head=""' \
        '.tests.verified_head="invented" | .work.after_head="invented"' '.tests.status="incomplete"' '.tests=null'; do
        malformed=$(jq -c "$expression" <<< "$tested") || return 1
        assert_fails "Expected-command validation rejects $expression" validate_ai_session_result "$malformed" 0 "$repo_path" "$command"
        assert_success "Unaltered required-test contract remains accepted" validate_ai_session_result "$tested" 0 "$repo_path" "$command"
    done
    mkdir "$env_root/retained-gate" || return 1
    result=$(run_test_gate "$repo_path" 'printf stdout; printf stderr >&2; exit 7' 5 "$env_root/retained-gate"); rc=$?
    assert_equals 7 "$rc" "Retained gate preserves actual failing command exit"
    assert_equals true "$(jq -r '.ran' <<< "$result")" "Failing command actually ran"
    assert_equals false "$(jq -r '.ok' <<< "$result")" "Failing command cannot claim ok"
    assert_equals stdout "$(cat "$env_root/retained-gate/test.stdout")" "Failing command retains exact stdout"
    assert_equals stderr "$(cat "$env_root/retained-gate/test.stderr")" "Failing command retains exact stderr"
    printf -v command 'printf unexpected > %q' "$env_root/unexpected-run"
    result=$(run_test_gate "$repo_path" "$command" 5 "$env_root/retained-gate"); rc=$?
    assert_equals 2 "$rc" "Existing artifacts block execution"
    assert_equals false "$(jq -r '.ran' <<< "$result")" "Artifact collision never reports a run"
    assert_equals stdout "$(cat "$env_root/retained-gate/test.stdout")" "Collision preserves prior stdout"
    assert_file_not_exists "$env_root/unexpected-run" "Collision prevents command execution"
    result=$(run_test_gate "$repo_path" "$command" 5 "$env_root/missing-artifact-dir"); rc=$?
    assert_equals 2 "$rc" "Artifact open failure blocks execution"
    assert_equals false "$(jq -r '.ran' <<< "$result")" "Artifact open failure never reports a run"
    assert_file_not_exists "$env_root/unexpected-run" "Artifact open failure prevents command execution"
    result=$(run_test_gate "$repo_path" 'printf legacy-output' 5); rc=$?
    assert_equals 0 "$rc" "Legacy standalone gate still runs a real passing command"
    assert_equals true "$(jq -r '.ran and .ok and (.exit_code == 0)' <<< "$result")" "Legacy standalone gate retains its result contract"
    mkdir "$env_root/metadata-collision" || return 1
    printf 'prior exit receipt\n' > "$env_root/metadata-collision/test.exit_code"
    printf -v command 'printf unexpected > %q' "$env_root/unexpected-run"
    result=$(verify_ai_session_tests "$repo_path" "$command" 5 "$env_root/metadata-collision" "$work"); rc=$?
    assert_equals 2 "$rc" "Existing metadata blocks test verification before command execution"
    assert_equals 'prior exit receipt' "$(cat "$env_root/metadata-collision/test.exit_code")" "Verification preserves prior metadata exactly"
    assert_file_not_exists "$env_root/unexpected-run" "Metadata collision prevents command execution"
    local gate_payload gate_rc shape shape_index=0
    for shape in skipped wrong-command string-boolean malformed multiple nonzero; do
        ((shape_index+=1))
        mkdir "$env_root/gate-shape-$shape_index" || return 1
        gate_payload='{"ran":true,"ok":true,"command":"printf configured-test","exit_code":0}'
        gate_rc=0
        case "$shape" in
            skipped) gate_payload='{"ran":false,"ok":null}' ;;
            wrong-command) gate_payload='{"ran":true,"ok":true,"command":"other-command","exit_code":0}' ;;
            string-boolean) gate_payload='{"ran":"true","ok":true,"command":"printf configured-test","exit_code":0}' ;;
            malformed) gate_payload='not-json' ;;
            multiple) gate_payload+=$'\n'"$gate_payload" ;;
            nonzero) gate_rc=7 ;;
        esac
        # Only the test-gate protocol is controlled here; actual work inspection
        # runs, and the execution-path controls above use the real gate.
        result=$(
            run_test_gate() { printf '%s\n' "$gate_payload"; return "$gate_rc"; }
            verify_ai_session_tests "$repo_path" 'printf configured-test' 5 "$env_root/gate-shape-$shape_index" "$work"
        ); rc=$?
        assert_equals 1 "$rc" "$shape gate report blocks test verification"
        assert_equals failed "$(jq -r '.status' <<< "$result")" "$shape gate report cannot report verified success"
        assert_equals "$gate_rc" "$(jq -r '.exit_code' <<< "$result")" "$shape retains actual gate exit"
    done
}

# Each deadline probe uses real Git work and a real clock. Only the named NTM
# endpoint or actual Git hook is delayed; no fabricated completion envelope is
# used as proof that the work, publication, or owned-session cleanup finished.
ai_deadline_process_stopped() {
    local observed_state
    [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || return 2
    observed_state=$(ps -p "$1" -o stat=) || observed_state=""
    [[ -z "$observed_state" || "$observed_state" == Z* ]]
}

assert_ai_whole_deadline() {
    local stage="$1" delay="$2" expected="$3" repo_path env_root before after result evidence rc=0 started elapsed timeout=5
    [[ "$stage" != publication && "$stage" != inspection ]] || timeout=10
    repo_path=$(create_ai_work_fixture) || return 1
    env_root=${repo_path%/*}
    create_controlled_ai_bin "$env_root/mock-bin" || return 1
    printf 'deadline requested bytes\n' > "$repo_path/planned.txt"
    printf 'Commit the deadline fixture requested bytes\n' > "$env_root/prompt.txt"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    if [[ "$stage" == publication ]]; then
        git clone -q --bare "$repo_path" "$env_root/receiver.git" || return 1
        git -C "$repo_path" remote add origin "$env_root/receiver.git" || return 1
        cat > "$env_root/receiver.git/hooks/pre-receive" <<'RECEIVER'
#!/usr/bin/env bash
set -uo pipefail
git_dir=$(git rev-parse --absolute-git-dir) || exit 1
cat >> "$git_dir/received-updates"
printf 'publication %s %s\n' "$BASHPID" "$NTM_MOCK_DELAY_SECONDS" >> "$NTM_MOCK_DELAY_LOG"
sleep "$NTM_MOCK_DELAY_SECONDS"
RECEIVER
        chmod +x "$env_root/receiver.git/hooks/pre-receive" || return 1
    elif [[ "$stage" == inspection ]]; then
        cat > "$env_root/fsmonitor" <<'FSMONITOR'
#!/usr/bin/env bash
# A real Git fsmonitor hook stalls actual candidate inspection after the commit.
set -uo pipefail
printf 'inspection %s %s\n' "$BASHPID" "$NTM_MOCK_DELAY_SECONDS" >> "$NTM_MOCK_DELAY_LOG"
sleep "$NTM_MOCK_DELAY_SECONDS"
printf 'deadline-fixture-token\0/\0'
FSMONITOR
        chmod +x "$env_root/fsmonitor" || return 1
    fi
    (
        reset_subshell_counters
        export PATH="$env_root/mock-bin:$PATH" NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo_path"
        export NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt"
        export NTM_MOCK_ARGS_LOG="$env_root/ntm.args" NTM_MOCK_DELAY_LOG="$env_root/delay.log"
        export NTM_MOCK_DELAY_STAGE="$stage" NTM_MOCK_DELAY_SECONDS="$delay" AGENT_SWEEP_SECRET_SCAN=block
        if [[ "$stage" == readiness,send,transition && "$expected" == timeout ]]; then
            export NTM_MOCK_TRANSITION_DELAY_SECONDS=4.95
        fi
        [[ "$stage" != inspection ]] || export NTM_MOCK_FSMONITOR_HOOK="$env_root/fsmonitor"
        local -a publication_flags=(--no-push)
        [[ "$stage" != publication ]] || publication_flags=(--push)
        hash -r
        started=$(date +%s)
        result=$(spawn_ai_session "$repo_path" "$env_root/prompt.txt" --agent=codex --timeout="$timeout" "${publication_flags[@]}") || rc=$?
        elapsed=$(($(date +%s) - started))
        printf '%s\n' "$result" > "$env_root/result.json"
        printf '%s\n' "$rc" > "$env_root/result.exit"
        printf '%s\n' "$elapsed" > "$env_root/elapsed.seconds"
        evidence=$(jq -r '.evidence_dir' <<< "$result")
        after=$(git -c core.fsmonitor=false -C "$repo_path" rev-parse HEAD)
        assert_success "Delayed $stage result matches its actual process exit" validate_ai_session_result "$result" "$rc" "$repo_path"
        assert_equals "$before" "$(jq -r '.work.before_head' <<< "$result")" "Deadline result preserves captured original full Git identity"
        assert_equals refs/heads/main "$(jq -r '.work.before_ref' <<< "$result")" "Deadline result preserves the original actual branch"
        assert_file_exists "$evidence/prompt.txt" "Deadline preserves the exact delivered request artifact"
        assert_contains "$(cat "$evidence/prompt.txt")" 'deadline fixture requested bytes' "Preserved request includes the fixture request"
        assert_file_exists "$env_root/delay.log" "Named delay was actually entered"
        if [[ "$expected" == timeout ]]; then
            assert_equals 1 "$rc" "A whole-operation deadline returns nonzero"
            assert_equals timeout "$(jq -r '.status' <<< "$result")" "Deadline keeps typed overall timeout"
            assert_equals timeout "$(jq -r '.transport.status' <<< "$result")" "Deadline keeps typed transport timeout"
            assert_equals 124 "$(jq -r '.transport.exit_code' <<< "$result")" "Deadline retains the actual watchdog exit"
            assert_equals true "$(jq -r '.deadline.expired' <<< "$result")" "One operation deadline is recorded as expired"
            if [[ "$stage" == *,* ]]; then
                assert_equals transition "$(jq -r '.deadline.phase' <<< "$result")" "Aggregate delays exhaust the one budget during transition"
            else
                assert_equals "$stage" "$(jq -r '.deadline.phase' <<< "$result")" "Timeout names the actual interrupted stage"
            fi
            assert_equals failed "$(jq -r '.work.status' <<< "$result")" "Interrupted operation cannot claim completed work"
            assert_equals false "$(jq -r '.work.verified' <<< "$result")" "Interrupted work is explicitly unverified"
            assert_success "Operation deadline plus bounded cleanup and termination grace is honored" test "$elapsed" -le "$((timeout + 4))"
            local recorded_stage process_pid delayed_seconds
            while read -r recorded_stage process_pid delayed_seconds; do
                assert_success "Interrupted owned $recorded_stage process is no longer running" ai_deadline_process_stopped "$process_pid"
            done < "$env_root/delay.log"
            if [[ "$stage" == readiness,send,transition ]]; then
                assert_contains "$(cat "$env_root/delay.log")" 'readiness ' "Shared budget includes the actual readiness delay"
                assert_contains "$(cat "$env_root/delay.log")" 'send ' "Shared budget includes the actual send delay"
                assert_contains "$(cat "$env_root/delay.log")" 'transition ' "A transition delay shorter than five seconds still exhausts the shared five-second budget"
            fi
            if [[ "$stage" == stop ]]; then
                assert_equals timeout "$(jq -r '.cleanup.status' <<< "$result")" "Unfinished bounded cleanup remains uncertain"
                assert_equals 124 "$(jq -r '.cleanup.exit_code' <<< "$result")" "Cleanup retains its independent timeout exit"
                assert_contains "$(jq -r '.error' <<< "$result")" 'cleanup remains uncertain' "Result does not conceal cleanup uncertainty"
                assert_file_not_exists "$env_root/ntm.state.stopped" "Timed-out stop cannot create a false completed stop marker"
            else
                assert_equals confirmed "$(jq -r '.cleanup.status' <<< "$result")" "Only this owned session is stopped and its absence is confirmed"
                assert_equals "$(jq -r '.session' <<< "$result")" "$(cat "$env_root/ntm.state.stopped")" "Cleanup targeted the exact unique owned session"
            fi
            case "$stage" in
                inspection)
                    assert_equals "$after" "$(jq -r '.work.after_head' <<< "$result")" "Interrupted Git inspection keeps captured actual candidate identity"
                    assert_equals "$after" "$(jq -r '.work.commits[0]' <<< "$result")" "Interrupted Git inspection preserves actual captured commit inventory"
                    ;;
                publication)
                    assert_equals uncertain "$(jq -r '.publication.status' <<< "$result")" "An interrupted actual push preserves publication uncertainty"
                    assert_equals success "$(jq -r '.work.observed_status' <<< "$result")" "Prior verified local work observation remains available"
                    assert_equals "$after" "$(jq -r '.work.after_head' <<< "$result")" "Interrupted publication preserves the actual local candidate"
                    assert_file_exists "$env_root/receiver.git/received-updates" "Delayed real receiver hook was actually invoked"
                    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Controlled receiver has not published the interrupted candidate"
                    ;;
            esac
        else
            assert_equals 0 "$rc" "Near-identical bounded $stage control succeeds"
            assert_equals success "$(jq -r '.status' <<< "$result")" "Completed bounded control has actual-work success"
            assert_equals false "$(jq -r '.deadline.expired' <<< "$result")" "Completed control did not exhaust the same budget"
            assert_equals confirmed "$(jq -r '.cleanup.status' <<< "$result")" "Completed control confirms owned session cleanup"
            assert_equals "$after" "$(jq -r '.work.after_head' <<< "$result")" "Completed control binds the real candidate identity"
            if [[ "$stage" == publication ]]; then
                assert_equals success "$(jq -r '.publication.status' <<< "$result")" "Bounded real publication succeeds"
                assert_equals "$after" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Real receiver contains the exact full candidate SHA"
            fi
        fi
        case "$stage" in
            tail|stop|inspection|publication)
                assert_not_equals "$before" "$after" "Late interruption retains the actual created commit"
                assert_equals 'deadline requested bytes' "$(git -c core.fsmonitor=false -C "$repo_path" show HEAD:planned.txt)" "Actual committed requested bytes remain intact"
                ;;
            *)
                if [[ "$expected" == timeout ]]; then
                    assert_equals "$before" "$after" "Early deadline preserves the original actual HEAD"
                    assert_equals 'deadline requested bytes' "$(cat "$repo_path/planned.txt")" "Early deadline preserves requested uncommitted bytes"
                else
                    assert_not_equals "$before" "$after" "Bounded control produces an actual commit"
                fi
                ;;
        esac
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Real Git $stage/$expected deadline discriminators pass"
}

test_ai_whole_deadline_transport_stages() {
    local stage
    for stage in spawn readiness send transition tail; do
        assert_ai_whole_deadline "$stage" 8 timeout
        assert_ai_whole_deadline "$stage" 0.05 success
    done
}

test_ai_whole_deadline_cleanup_uncertainty() {
    assert_ai_whole_deadline stop 8 timeout
    assert_ai_whole_deadline stop 0.05 success
}

test_ai_whole_deadline_real_git_inspection() {
    assert_ai_whole_deadline inspection 20 timeout
    assert_ai_whole_deadline inspection 0.05 success
}

test_ai_whole_deadline_real_host_publication() {
    assert_ai_whole_deadline publication 20 timeout
    assert_ai_whole_deadline publication 0.05 success
}

test_ai_whole_deadline_is_one_shared_budget() {
    assert_ai_whole_deadline readiness,send,transition 0.05 timeout
    assert_ai_whole_deadline readiness,send,transition 0.05 success
}

# Observe real groups at the worker/poll boundary, with caller monitor mode both
# off and on. The sleep wrapper only records its own identity, then execs the
# real sleep; it does not fabricate process identities or completion results.
test_ai_deadline_polling_group_scope() {
    local retained_root="${1:-}" monitor_mode outcome failed_cases=0
    for monitor_mode in off on; do
        for outcome in success exit7 timeout; do
            (
                reset_subshell_counters
                local env_root real_sleep real_ps caller_pid=$BASHPID caller_group
                local unrelated_pid deadline rc=0 worker_pid worker_parent worker_group child_pid child_parent child_group
                local watch_pid watch_parent watch_group poll_pid poll_parent poll_group poll_count=0 wrong_poll_groups=0
                local worker_delay=0.2 worker_exit=0 startup_deadline
                if [[ -n "$retained_root" ]]; then env_root=$(mktemp -d "$retained_root/poll-group.XXXXXX") || exit 1;
                else env_root=$(create_test_env) || exit 1; fi
                real_sleep=$(type -P sleep) || exit 1
                real_ps=$(type -P ps) || exit 1
                mkdir "$env_root/bin" || exit 1
                cat > "$env_root/bin/sleep" <<'POLL_SLEEP'
#!/usr/bin/env bash
set -uo pipefail
set +m
"$RU_GROUP_REAL_PS" -p "$BASHPID" -o pid=,ppid=,pgid= >> "$RU_GROUP_POLL_LOG" || exit 91
exec "$RU_GROUP_REAL_SLEEP" "$@"
POLL_SLEEP
                chmod +x "$env_root/bin/sleep" || exit 1
                cat > "$env_root/unrelated.sh" <<'UNRELATED'
#!/usr/bin/env bash
set -uo pipefail
root=$1
trap 'printf "TERM\n" >> "$root/unrelated.signals"' TERM
trap 'printf "INT\n" >> "$root/unrelated.signals"' INT
printf 'ready\n' > "$root/unrelated.ready"
while [[ ! -f "$root/unrelated.finish" && "$SECONDS" -lt 10 ]]; do "$2" 0.05; done
UNRELATED
                : > "$env_root/caller.signals"
                : > "$env_root/unrelated.signals"
                trap 'printf "TERM\n" >> "$env_root/caller.signals"' TERM
                trap 'printf "INT\n" >> "$env_root/caller.signals"' INT
                trap -p TERM INT > "$env_root/caller-traps.before"
                if [[ "$monitor_mode" == on ]]; then set -m; else set +m; fi
                caller_group=$("$real_ps" -p "$caller_pid" -o pgid=) || exit 1
                caller_group=${caller_group//[[:space:]]/}
                printf '%s %s %s\n' "$caller_pid" "$caller_group" "$monitor_mode" > "$env_root/caller.identity"
                printf '%s %s\n' "$monitor_mode" "$outcome" > "$env_root/scenario"
                bash "$env_root/unrelated.sh" "$env_root" "$real_sleep" &
                unrelated_pid=$!
                startup_deadline=$((SECONDS + 2))
                while [[ ! -f "$env_root/unrelated.ready" && "$SECONDS" -lt "$startup_deadline" ]]; do "$real_sleep" 0.01; done
                assert_file_exists "$env_root/unrelated.ready" "$monitor_mode/$outcome unrelated signal observer started"
                export RU_GROUP_REAL_SLEEP="$real_sleep" RU_GROUP_REAL_PS="$real_ps" RU_GROUP_POLL_LOG="$env_root/polls"
                export PATH="$env_root/bin:$PATH"
                hash -r
                record_group_worker() {
                    local observed_pid=$BASHPID group_pid group_parent group_id observed_child
                    "$real_ps" -p "$observed_pid" -o pid=,ppid=,pgid= > "$env_root/worker.identity" || return 92
                    read -r group_pid group_parent group_id < "$env_root/worker.identity" || return 92
                    "$real_ps" -p "$group_parent" -o pid=,ppid=,pgid= > "$env_root/watchdog.identity" || return 92
                    printf 'actual worker stdout\n'
                    printf 'actual worker stderr\n' >&2
                    "$real_sleep" "$worker_delay" &
                    observed_child=$!
                    printf '%s\n' "$observed_child" > "$env_root/child.pid"
                    "$real_ps" -p "$observed_child" -o pid=,ppid=,pgid= > "$env_root/child.identity" || return 92
                    wait "$observed_child" || return $?
                    printf 'finished\n' > "$env_root/worker.finished"
                    return "$worker_exit"
                }
                deadline=$((SECONDS + 5))
                [[ "$outcome" != exit7 ]] || worker_exit=7
                if [[ "$outcome" == timeout ]]; then deadline=$((SECONDS + 2)); worker_delay=6; fi
                run_inherited_ai_deadline "$deadline" "$env_root/worker.stdout" "$env_root/worker.stderr" record_group_worker \
                    2> "$env_root/watchdog.stderr" || rc=$?
                printf '%s\n' "$rc" > "$env_root/actual.exit"
                read -r worker_pid worker_parent worker_group < "$env_root/worker.identity" || exit 1
                read -r child_pid child_parent child_group < "$env_root/child.identity" || exit 1
                read -r watch_pid watch_parent watch_group < "$env_root/watchdog.identity" || exit 1
                assert_equals "$worker_pid" "$worker_group" "$monitor_mode/$outcome worker owns its actual process group"
                assert_not_equals "$caller_group" "$worker_group" "$monitor_mode/$outcome worker is outside caller group"
                assert_not_equals "$watch_group" "$worker_group" "$monitor_mode/$outcome worker is outside watchdog group"
                assert_equals "$watch_pid" "$worker_parent" "$monitor_mode/$outcome identities describe the actual worker parent"
                assert_equals "$worker_pid" "$child_parent" "$monitor_mode/$outcome child belongs to actual worker"
                assert_equals "$worker_group" "$child_group" "$monitor_mode/$outcome child stays in worker group"
                while read -r poll_pid poll_parent poll_group; do
                    ((poll_count+=1))
                    [[ "$poll_parent" == "$watch_pid" && "$poll_group" == "$watch_group" ]] || ((wrong_poll_groups+=1))
                done < "$env_root/polls"
                assert_not_equals 0 "$poll_count" "$monitor_mode/$outcome real polling commands were observed"
                assert_equals 0 "$wrong_poll_groups" "$monitor_mode/$outcome polling stays in watchdog group"
                assert_not_contains "$(cat "$env_root/watchdog.stderr")" 'child setpgid' "$monitor_mode/$outcome watchdog has no group-creation diagnostic"
                assert_equals 'actual worker stdout' "$(cat "$env_root/worker.stdout")" "$monitor_mode/$outcome preserves actual worker stdout"
                assert_contains "$(cat "$env_root/worker.stderr")" 'actual worker stderr' "$monitor_mode/$outcome preserves actual worker stderr"
                assert_success "$monitor_mode/$outcome caller still exists" kill -0 "$caller_pid"
                assert_success "$monitor_mode/$outcome unrelated process still exists" kill -0 "$unrelated_pid"
                assert_equals '' "$(cat "$env_root/caller.signals" "$env_root/unrelated.signals")" "$monitor_mode/$outcome no caller or unrelated TERM/INT was caught"
                trap -p TERM INT > "$env_root/caller-traps.after"
                assert_success "$monitor_mode/$outcome caller traps preserved" cmp "$env_root/caller-traps.before" "$env_root/caller-traps.after"
                if [[ "$monitor_mode" == on ]]; then assert_contains "$-" m "Caller monitor-on state preserved";
                else assert_not_contains "$-" m "Caller monitor-off state preserved"; fi
                if [[ "$outcome" == timeout ]]; then
                    assert_equals 124 "$rc" "Real worker deadline expires"
                    assert_success "Timed-out real worker stopped" ai_deadline_process_stopped "$worker_pid"
                    assert_success "Timed-out real child stopped" ai_deadline_process_stopped "$child_pid"
                    assert_file_not_exists "$env_root/worker.finished" "Deadline cannot claim completion"
                else
                    assert_equals "$worker_exit" "$rc" "Real $outcome worker exit preserved"
                    assert_file_exists "$env_root/worker.finished" "Bounded $outcome worker actually finished"
                fi
                # End the unrelated observer normally, avoiding a test-issued
                # signal that could be mistaken for a watchdog isolation failure.
                printf 'finish\n' > "$env_root/unrelated.finish"
                wait "$unrelated_pid" || exit 1
                cat "$env_root/watchdog.stderr" >&2
                exit "$(get_exit_code)"
            ) || ((failed_cases+=1))
        done
    done
    [[ "$failed_cases" -eq 0 ]]
}

test_ai_whole_deadline_process_group_ownership() {
    local env_root rc=0 unrelated_pid deadline
    env_root=$(create_test_env) || return 1
    sleep 30 &
    unrelated_pid=$!
    deadline=$((SECONDS + 1))
    run_inherited_ai_deadline "$deadline" "$env_root/worker.stdout" "$env_root/worker.stderr" sleep 8 || rc=$?
    assert_equals 124 "$rc" "Inherited worker is terminated by its own deadline"
    assert_success "Deadline does not signal an unrelated caller-owned process" kill -0 "$unrelated_pid"
    kill -TERM "$unrelated_pid" || true
    wait "$unrelated_pid" || true
    rc=0
    run_inherited_ai_deadline "$SECONDS" "$env_root/expired.stdout" "$env_root/expired.stderr" touch "$env_root/should-not-start" || rc=$?
    assert_equals 124 "$rc" "Already expired operation cannot start a new worker"
    assert_file_not_exists "$env_root/should-not-start" "Expired budget prevents new workflow side effects"
    assert_success "Near-identical owned worker finishes within budget" run_inherited_ai_deadline "$((SECONDS + 3))" "$env_root/control.stdout" "$env_root/control.stderr" sleep 0.05
}

assert_ai_preflight_common_failure() {
    local mode="$1" repo_path env_root prompt expected_repo expected_error expected_agent=codex expected_exit=2
    local before index_before result rc=0 ordinary_path restricted_path tool parser expected_no_push=true expected_publication=not_requested control_timeout=5
    repo_path=$(create_ai_work_fixture) || return 1
    env_root=${repo_path%/*}
    create_controlled_ai_bin "$env_root/mock-bin" || return 1
    prompt="$env_root/"$'request "quote"\n\\file.txt'
    printf 'Perform the requested preflight fixture work\n' > "$prompt"
    printf 'actual preflight control bytes\n' > "$repo_path/planned.txt"
    expected_repo="$repo_path"
    ordinary_path="$env_root/mock-bin:$PATH"
    restricted_path="$env_root/restricted-bin"
    parser=$(command -v jq) || return 1
    local -a request=("$repo_path" "$prompt" --agent=codex --timeout=5 --no-push)
    case "$mode" in
        missing_repo)
            request=(--agent=codex --no-push); expected_repo=""; expected_error='repo_path required' ;;
        absent_repo)
            expected_repo="$env_root/"$'absent "repo"\n\\path'
            request=("$expected_repo" "$prompt" --agent=codex --no-push)
            expected_error="repo not found: $expected_repo" ;;
        missing_prompt)
            request=("$repo_path" --agent=codex --no-push); expected_error='prompt_file required' ;;
        absent_prompt)
            request=("$repo_path" "$env_root/"$'absent "prompt"\n\\file' --agent=codex --no-push)
            expected_error="prompt file not found: ${request[1]}" ;;
        invalid_timeout)
            request=("$repo_path" "$prompt" --agent=codex --timeout=0 --no-push)
            expected_exit=4; expected_error='invalid timeout' ;;
        invalid_timeout_push)
            request=("$repo_path" "$prompt" --agent=codex --push --timeout=0)
            expected_exit=4; expected_error='invalid timeout'; expected_no_push=false; expected_publication=blocked; control_timeout=10
            git clone -q --bare "$repo_path" "$env_root/receiver.git" || return 1
            git -C "$repo_path" remote add origin "$env_root/receiver.git" || return 1
            ;;
        invalid_agent)
            expected_agent=$'unknown "agent"\n\\name'
            request=("$repo_path" "$prompt" "--agent=$expected_agent" --no-push)
            expected_error="unknown agent type: $expected_agent" ;;
        unknown_option)
            request+=( $'--unknown="option"\n\\value' )
            expected_error="Unknown option: ${request[5]}" ;;
        unsupported_name)
            expected_repo="$env_root/repo--unsupported"
            git clone -q "$repo_path" "$expected_repo" || return 1
            request=("$expected_repo" "$prompt" --agent=codex --no-push)
            expected_exit=4; expected_error='unsupported NTM project name' ;;
        missing_jq|missing_tmux|missing_ntm|missing_provider|no_jq_escaped)
            mkdir -p "$restricted_path" || return 1
            for tool in jq mktemp; do
                if [[ "$tool" == jq && ( "$mode" == missing_jq || "$mode" == no_jq_escaped ) ]]; then continue; fi
                ln -s "$(type -P "$tool")" "$restricted_path/$tool" || return 1
            done
            for tool in ntm tmux codex; do
                if [[ "$mode" == missing_ntm && "$tool" == ntm ]] || [[ "$mode" == missing_tmux && "$tool" == tmux ]] || [[ "$mode" == missing_provider && "$tool" == codex ]]; then continue; fi
                ln -s "$env_root/mock-bin/$tool" "$restricted_path/$tool" || return 1
            done
            case "$mode" in
                missing_jq) expected_exit=3; expected_error='missing dependency: jq' ;;
                missing_tmux) expected_exit=3; expected_error='missing dependency: tmux' ;;
                missing_ntm) expected_error='ntm not installed' ;;
                missing_provider) expected_exit=3; expected_error='missing provider: codex' ;;
                no_jq_escaped)
                    expected_repo="$env_root/"$'absent "repo"\n\\path'
                    request=("$expected_repo" "$prompt" --agent=codex --no-push $'--unknown="option"\n\\value')
                    expected_error="Unknown option: ${request[4]}"
                    ;;
            esac
            ;;
    esac
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    index_before=$(git hash-object "$repo_path/.git/index") || return 1
    (
        reset_subshell_counters
        export PATH="$ordinary_path" NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo_path"
        export NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt" NTM_MOCK_ARGS_LOG="$env_root/ntm.args"
        case "$mode" in missing_jq|missing_tmux|missing_ntm|missing_provider|no_jq_escaped) export PATH="$restricted_path" ;; esac
        hash -r
        result=$(spawn_ai_session "${request[@]}" 2> "$env_root/preflight.stderr") || rc=$?
        export PATH="$ordinary_path"
        hash -r
        cat "$env_root/preflight.stderr" >&2
        printf '%s\n' "$result" > "$env_root/preflight.json"
        assert_equals "$expected_exit" "$rc" "Whole-function $mode preserves actual preflight exit"
        assert_success "Whole-function $mode emits one fully typed failure contract" "$parser" -e -s --argjson actual "$rc" --argjson no_push "$expected_no_push" --arg publication "$expected_publication" '
            length == 1 and (.[0] | .schema_version == 1 and .status == "failed" and .exit_code == $actual and
            .transport.status == "failed" and .transport.exit_code == $actual and .work.status == "failed" and .work.verified == false and
            (.work.commits | type == "array" and length == 0) and (.work.remaining_paths | type == "array" and length == 0) and
            .work.remaining_paths_verified == false and .publication.no_push == $no_push and .publication.status == $publication and
            .cleanup.status == "not_started" and .deadline.phase == "preflight" and (.duration_seconds | type == "number"))' <<< "$result"
        assert_equals "$expected_repo" "$("$parser" -r '.repo' <<< "$result")" "Common preflight result preserves escaped actual repo input or physical identity"
        assert_equals "$expected_error" "$("$parser" -r '.error' <<< "$result")" "Common preflight result preserves escaped exact failure reason"
        assert_equals "$expected_agent" "$("$parser" -r '.agent' <<< "$result")" "Common preflight result preserves the actual selected agent"
        assert_equals "$before" "$(git -C "$repo_path" rev-parse HEAD)" "Preflight refusal preserves actual Git HEAD"
        assert_equals "$index_before" "$(git hash-object "$repo_path/.git/index")" "Preflight refusal preserves exact actual Git index"
        assert_file_not_exists "$env_root/ntm.args" "Preflight refusal never invokes the controlled NTM endpoint"
        rc=0
        local -a control_flags=(--no-push)
        [[ "$expected_no_push" != false ]] || control_flags=(--push)
        result=$(spawn_ai_session "$repo_path" "$prompt" --agent=codex --timeout="$control_timeout" "${control_flags[@]}") || rc=$?
        assert_equals 0 "$rc" "Paired full-function valid $mode control succeeds"
        assert_success "Paired valid control retains the actual common result contract" validate_ai_session_result "$result" "$rc" "$repo_path"
        assert_equals 'actual preflight control bytes' "$(git -C "$repo_path" show HEAD:planned.txt)" "Paired control performs real requested Git work"
        assert_equals confirmed "$("$parser" -r '.cleanup.status' <<< "$result")" "Paired control confirms its actual owned session absence"
        if [[ "$expected_no_push" == false ]]; then
            assert_equals success "$("$parser" -r '.publication.status' <<< "$result")" "Valid requested-publication control completes actual host publication"
            assert_equals "$(git -C "$repo_path" rev-parse HEAD)" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Valid control publishes the exact actual candidate to the real receiver"
        fi
        exit "$(get_exit_code)"
    )
    assert_equals 0 "$?" "Whole-function $mode failure and actual Git success control pass"
}

test_ai_preflight_input_failures_common_contract() {
    local mode
    for mode in missing_repo absent_repo missing_prompt absent_prompt invalid_timeout invalid_timeout_push invalid_agent unknown_option unsupported_name; do
        assert_ai_preflight_common_failure "$mode"
    done
}

test_ai_preflight_dependency_failures_common_contract() {
    local mode
    for mode in missing_jq missing_tmux missing_ntm missing_provider; do
        assert_ai_preflight_common_failure "$mode"
    done
}

test_ai_preflight_no_jq_preserves_escaped_repo_and_error() {
    assert_ai_preflight_common_failure no_jq_escaped
}

#==============================================================================
# Run Tests
#==============================================================================

setup_cleanup_trap

# JSON parsing tests
run_test test_json_get_field_string
run_test test_json_get_field_number
run_test test_json_get_field_boolean
run_test test_json_get_field_missing
run_test test_json_get_field_null
run_test test_json_get_field_nested
run_test test_json_get_field_special_chars
run_test test_json_get_field_empty_input
run_test test_json_is_success_true
run_test test_json_is_success_false
run_test test_json_is_success_missing
run_test test_json_escape_quotes
run_test test_json_escape_backslash
run_test test_json_escape_newline
run_test test_json_escape_tab
run_test test_json_escape_combined
run_test test_json_escape_empty

# ntm_check_available tests
run_test test_ntm_check_available_not_installed
run_test test_ntm_check_available_with_mock
run_test test_ntm_check_available_broken
run_test test_sweep_ntm_requires_confirmed_robot_results
run_test test_sweep_ntm_preserves_success_and_process_errors
run_test test_sweep_ntm_prompt_delivery_is_atomic
run_test test_sweep_refused_spawn_never_adopts_existing_session
run_test test_sweep_partial_spawn_cleanup_uses_confirmed_identity
run_test test_sweep_native_rate_limit_recovery
run_test test_sweep_native_rate_limit_failure_boundaries
run_test test_sweep_cooldown_before_prompt_failures
run_test test_sweep_replacement_cannot_receive_work_or_cleanup
run_test test_sweep_worker_registry_survives_parallel_shell_scope
run_test test_sweep_relative_transport_budget
run_test test_sweep_transport_expired_error_classification
run_test test_sweep_host_deadline_transport_stages
run_test test_sweep_host_timeout_preserves_partial_spawn_ownership
run_test test_sweep_host_cancellation_and_cleanup_budgets
run_test test_sweep_host_signal_drains_transport_before_checkpoint
run_test test_ntm_review_driver_atomic_start_and_reply
run_test test_ntm_review_driver_refusal_preserves_session_ownership
run_test test_ntm_review_driver_reads_native_activity_and_sessions
run_test test_ntm_review_driver_streams_native_state_events
run_test test_ntm_review_interrupt_targets_owned_pane
run_test test_ntm_review_interrupt_refuses_unowned_state
run_test test_ntm_review_interrupt_rejects_unconfirmed_receipts
run_test test_ntm_review_interrupt_stall_failure_reaches_tick
run_test test_ntm_review_interrupt_topology_and_postflight
run_test test_ntm_review_interrupt_bounds_identity_and_transport
run_test test_ntm_review_stall_turn_and_server_races
run_test test_ntm_review_interrupt_coordinator_signal
run_test test_ntm_review_partial_start_server_reuse_is_not_stopped
run_test test_ntm_review_completion_requires_current_exact_artifacts
run_test test_ntm_review_questions_use_owned_live_pane
run_test test_ntm_review_external_confirmation_literal_roundtrip
run_test test_ntm_review_external_confirmation_rejects_unsafe_and_stale_answers
run_test test_ntm_review_external_confirmation_ownership_and_transport_failures
run_test test_ntm_review_external_manual_input_privacy_and_retirement
run_test test_ntm_review_native_pane_identity_and_topology
run_test test_ntm_review_replacement_before_capture_is_not_adopted
run_test test_ntm_review_failed_start_preserves_replacement_session
run_test test_ntm_review_reply_confirmation_keeps_current_token
run_test test_ntm_review_concurrent_replies_do_not_cross_turns
run_test test_ntm_review_bound_reply_recovers_queue_failure_once
run_test test_ntm_review_bound_reply_refuses_stale_and_uncertain_turns
run_test test_ntm_review_question_observation_refuses_turn_race
run_test test_ntm_review_question_echo_and_later_repeated_prompt
run_test test_ntm_review_native_auto_groups_and_skip_history
run_test test_ntm_review_question_budget_uses_bound_skip
run_test test_ntm_review_native_activity_ignores_stale_stream_logs
run_test test_ntm_review_stream_terminates_on_completion_and_error

# has_uncommitted_changes tests
run_test test_has_uncommitted_changes_clean
run_test test_has_uncommitted_changes_dirty
run_test test_has_uncommitted_changes_untracked
run_test test_has_uncommitted_changes_staged
run_test test_has_uncommitted_changes_empty_path

# is_file_denied tests
run_test test_is_file_denied_env_file
run_test test_is_file_denied_keys
run_test test_is_file_denied_credentials
run_test test_is_file_denied_node_modules
run_test test_is_file_denied_allowed_files
run_test test_is_file_denied_path_normalization
run_test test_is_file_denied_extra_patterns
run_test test_ai_work_idle_without_commits_fails
run_test test_ai_work_real_commits_have_revision_bound_result
run_test test_ai_requested_working_version_allows_partial_staging
run_test test_ai_requested_staged_deletion_is_captured_once
run_test test_ai_requested_content_discard_fails_without_rollback
run_test test_ai_requested_final_rewrite_requires_edit_policy
run_test test_ai_requested_deletion_rename_mode_and_symlink
run_test test_ai_work_diff_inspection_error_preserves_real_state
run_test test_ai_work_empty_commits_are_incomplete
run_test test_ai_work_remaining_files_are_preserved_and_typed
run_test test_ai_work_branch_change_cannot_succeed
run_test test_ai_session_result_schema_checks_actual_exit_and_publication
run_test test_controlled_ai_transport_and_real_git_work_results
run_test test_ai_selected_checkout_drift_prevents_provider
run_test test_ai_selected_checkout_unchanged_provider_control
run_test test_ai_validation_drift_blocks_success_without_publication
run_test test_ai_session_delivers_large_artifact_prompt
run_test test_ai_host_publication_success
run_test test_ai_host_publication_rejected
run_test test_ai_host_no_push_invokes_no_transport
run_test test_ai_project_tests_before_publication
run_test test_ai_required_test_result_contract
run_test test_ai_whole_deadline_transport_stages
run_test test_ai_whole_deadline_cleanup_uncertainty
run_test test_ai_whole_deadline_real_git_inspection
run_test test_ai_whole_deadline_real_host_publication
run_test test_ai_whole_deadline_is_one_shared_budget
run_test test_ai_whole_deadline_process_group_ownership
run_test test_ai_deadline_polling_group_scope
run_test test_ai_preflight_input_failures_common_contract
run_test test_ai_preflight_dependency_failures_common_contract
run_test test_ai_preflight_no_jq_preserves_escaped_repo_and_error

print_results
exit "$(get_exit_code)"

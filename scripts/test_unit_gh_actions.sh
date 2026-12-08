#!/usr/bin/env bash
#
# Unit tests: gh_actions execution from review plan (bd-vcr9)
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/test_framework.sh"

# Helper functions required by parse_gh_action_target
source_ru_function "_is_valid_var_name"
source_ru_function "_set_out_var"
source_ru_function "ensure_dir"
source_ru_function "get_review_state_dir"
source_ru_function "get_gh_actions_log_file"
source_ru_function "gh_action_identity_filter"
source_ru_function "canonicalize_gh_action"
source_ru_function "review_plan_digest"
source_ru_function "gh_action_receipt_id"
source_ru_function "read_gh_action_ledger"
source_ru_function "get_unresolved_gh_actions"
source_ru_function "append_gh_action_receipt"
source_ru_function "resolve_gh_action_receipt"
source_ru_function "gh_action_already_executed"
source_ru_function "record_gh_action_log"
source_ru_function "parse_gh_action_target"
source_ru_function "execute_gh_action_comment"
source_ru_function "execute_gh_action_close"
source_ru_function "execute_gh_action_label"
source_ru_function "validate_gh_action_arguments"
source_ru_function "execute_gh_actions"

# Mock logging functions used by execute_gh_actions
log_step() { :; }
log_warn() { :; }
log_error() { :; }
log_verbose() { :; }

_write_mock_gh() {
    local bin_dir="$1"
    local mode="${2:-ok}" # ok|fail_close

    mkdir -p "$bin_dir"
    cat > "$bin_dir/gh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail

if [[ -z "${GH_LOG:-}" ]]; then
  echo "GH_LOG not set" >&2
  exit 2
fi

if [[ -n "${GH_INTENT_LOG:-}" ]]; then
  jq -e -s '.[-1] | .status == "applying" and
    (.plan_digest | test("^[0-9a-f]{64}$"))' "$GH_INTENT_LOG" >/dev/null || exit 91
fi

echo "$*" >> "$GH_LOG"

case "${GH_FAIL_MODE:-}" in
  fail_close)
    if [[ "$1 $2" == "issue close" ]]; then
      echo "simulated failure" >&2
      exit 1
    fi
    ;;
esac

if [[ "$*" == *"--body-file -"* ]]; then
  body=$(cat)
  printf 'BODY:%s\n' "$body" >> "$GH_LOG"
fi
if [[ -n "${GH_WAIT_RELEASE_FILE:-}" ]]; then
  for ((attempt=0; attempt<200; attempt++)); do
    [[ -f "$GH_WAIT_RELEASE_FILE" ]] && break
    sleep 0.05
  done
  [[ -f "$GH_WAIT_RELEASE_FILE" ]] || exit 92
fi
[[ "${GH_FAIL_MODE:-}" != effect_then_timeout ]] || exit 124
exit 0
EOF
    chmod +x "$bin_dir/gh"

    case "$mode" in
        ok) export GH_FAIL_MODE="" ;;
        fail_close) export GH_FAIL_MODE="fail_close" ;;
        effect_then_timeout) export GH_FAIL_MODE="effect_then_timeout" ;;
        *) export GH_FAIL_MODE="" ;;
    esac
}

_gh_mutation_count() {
    awk '/^(issue|pr) / { count++ } END { print count+0 }' "$GH_LOG"
}

_run_action_recovery_cli() {
    local env_root="$1"
    shift
    env RU_CONFIG_DIR="$env_root/config/ru" RU_PROJECTS_DIR="$env_root/projects" \
        RU_LOG_DIR="$env_root/state/ru/logs" XDG_CACHE_HOME="$env_root/cache" \
        bash "$(get_project_dir)/ru" "$@"
}

_write_recovery_agent_sentinels() {
    local bin_dir="$1" tool
    for tool in ntm tmux claude; do
        printf '%s\n' '#!/usr/bin/env bash' \
            'printf "UNEXPECTED_AGENT:%s\n" "$0 $*" >> "$GH_LOG"' 'exit 97' > "$bin_dir/$tool"
        chmod +x "$bin_dir/$tool"
    done
}

_write_receipt_mv_failure() {
    local bin_dir="$1"
    export GH_REAL_MV
    GH_REAL_MV=$(type -P mv)
    cat > "$bin_dir/mv" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
source_path=""
for arg; do
  case "$arg" in -f|--) ;; *) source_path="$arg"; break ;; esac
done
if [[ -n "${GH_RECEIPT_FAIL_STATUS:-}" && -f "$source_path" ]] &&
   jq -e -s --arg status "$GH_RECEIPT_FAIL_STATUS" '.[-1].status == $status' "$source_path" >/dev/null 2>&1; then
  exit 73
fi
exec "$GH_REAL_MV" "$@"
EOF
    chmod +x "$bin_dir/mv"
}

test_action_intent_precedes_remote_and_binds_candidate() {
    local env_root old_path="$PATH" digest candidate
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    export GH_INTENT_LOG="$RU_STATE_DIR/review/gh-actions.jsonl"
    mkdir -p "$env_root/repo"
    git -C "$env_root/repo" init -q -b main || return 1
    git -C "$env_root/repo" -c user.name=Receipt -c user.email=receipt@example.invalid \
        commit -q --allow-empty -m Initial || return 1
    candidate=$(git -C "$env_root/repo" rev-parse HEAD)
    printf '%s\n' '{"run_id":"receipt-run","gh_actions":[{"op":"comment","target":"issue#42","body":"Verified fix"}]}' > "$env_root/plan.json"
    digest=$(review_plan_digest "$env_root/plan.json")

    assert_exit_code 0 "Mutation sees a saved intent before the controlled remote call" \
        execute_gh_actions owner/repo "$env_root/plan.json" "" "$env_root/repo"
    assert_equals 1 "$(_gh_mutation_count)" "One comment was submitted"
    assert_equals '["applying","ok"]' "$(jq -sc 'map(.status)' "$GH_INTENT_LOG")" "Confirmed outcome follows persisted intent"
    assert_equals "$digest" "$(jq -sr '.[0].plan_digest' "$GH_INTENT_LOG")" "Intent binds the exact plan"
    assert_equals "$candidate" "$(jq -sr '.[0].candidate_head' "$GH_INTENT_LOG")" "Intent binds the actual candidate HEAD"
    assert_equals receipt-run "$(jq -sr '.[0].run_id' "$GH_INTENT_LOG")" "Intent retains the review run"
    assert_exit_code 0 "Confirmed comment is skipped on replay" execute_gh_actions owner/repo "$env_root/plan.json" "" "$env_root/repo"
    assert_equals 1 "$(_gh_mutation_count)" "Replay does not submit another comment"

    printf '%s\n' '{"run_id":"receipt-run","gh_actions":[{"op":"comment","target":"issue#42","body":"A separate approved update"}]}' > "$env_root/next-plan.json"
    assert_exit_code 0 "A distinct comment payload remains actionable" execute_gh_actions owner/repo "$env_root/next-plan.json" "" "$env_root/repo"
    assert_equals 2 "$(_gh_mutation_count)" "The new payload reaches the controlled endpoint once"
    export PATH="$old_path"
    unset GH_INTENT_LOG
}

test_action_ledger_failure_prevents_remote_mutation() {
    local env_root old_path="$PATH"
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    mkdir -p "$RU_STATE_DIR/review/gh-actions.jsonl"
    create_valid_plan_with_actions "$env_root/plan.json"

    assert_exit_code 1 "A ledger path that is a directory refuses before mutation" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_exit_code 1 "Repeating an unwritable ledger does not report success" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 0 "$(_gh_mutation_count)" "Neither attempt invokes a remote mutation"
    assert_dir_exists "$RU_STATE_DIR/review/gh-actions.jsonl" "The invalid receipt destination is retained"
    export PATH="$old_path"
}

test_action_corrupt_receipts_refuse_replay() {
    local env_root old_path="$PATH" case_id=0 receipt before
    env_root=$(create_test_env)
    export GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    create_valid_plan_with_actions "$env_root/plan.json"

    for receipt in '{"repo":' '{"repo":"owner/repo","status":"ok"}' 'null'; do
        case_id=$((case_id + 1))
        export RU_STATE_DIR="$env_root/state-$case_id"
        mkdir -p "$RU_STATE_DIR/review"
        printf '%s\n' "$receipt" > "$RU_STATE_DIR/review/gh-actions.jsonl"
        before=$(cat "$RU_STATE_DIR/review/gh-actions.jsonl")
        assert_exit_code 1 "Malformed receipt case $case_id blocks the action batch" execute_gh_actions owner/repo "$env_root/plan.json"
        assert_equals "$before" "$(cat "$RU_STATE_DIR/review/gh-actions.jsonl")" "Malformed evidence remains unchanged"
    done
    assert_equals 0 "$(_gh_mutation_count)" "Corrupt state never becomes permission to replay"
    export PATH="$old_path"
}

test_action_remote_timeout_keeps_unknown_outcome() {
    local env_root old_path="$PATH" before
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin" effect_then_timeout
    export PATH="$env_root/bin:$PATH"
    export GH_INTENT_LOG="$RU_STATE_DIR/review/gh-actions.jsonl"
    printf '%s\n' '{"run_id":"first-run","gh_actions":[{"op":"comment","target":"issue#42","body":"Already accepted remotely"}]}' > "$env_root/plan.json"

    assert_exit_code 1 "A client timeout after a remote effect is unsuccessful" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "The first remote call occurred"
    assert_equals '["applying","unknown"]' "$(jq -sc 'map(.status)' "$GH_INTENT_LOG")" "Timeout retains an explicitly unknown outcome"
    before=$(cat "$GH_INTENT_LOG")
    export GH_FAIL_MODE=""
    assert_exit_code 1 "Unknown remote success must not be retried automatically" execute_gh_actions owner/repo "$env_root/plan.json"
    jq '.run_id = "different-run" | .metadata = {notes:"new plan"} |
        .gh_actions[0].notes = "new action annotation" |
        .gh_actions[0].body += "\n"' "$env_root/plan.json" > "$env_root/changed-plan.json"
    assert_exit_code 1 "A new plan or ignored action annotation cannot bypass the same effective payload" execute_gh_actions owner/repo "$env_root/changed-plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "The comment is never duplicated"
    assert_equals "$before" "$(cat "$GH_INTENT_LOG")" "Blocked retries retain the original intent and outcome"
    export PATH="$old_path"
    unset GH_INTENT_LOG GH_FAIL_MODE
}

test_action_receipt_persistence_failure_boundaries() {
    local env_root old_path="$PATH"
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    _write_receipt_mv_failure "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    export GH_INTENT_LOG="$RU_STATE_DIR/review/gh-actions.jsonl"
    printf '%s\n' '{"run_id":"persist-run","gh_actions":[{"op":"comment","target":"issue#42","body":"Durable intent required"}]}' > "$env_root/plan.json"

    export GH_RECEIPT_FAIL_STATUS=applying
    assert_exit_code 1 "Failed atomic intent publication stops before the remote call" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 0 "$(_gh_mutation_count)" "No remote effect without a durable intent"
    assert_file_not_exists "$GH_INTENT_LOG" "A failed first atomic replacement exposes no partial ledger"

    export GH_RECEIPT_FAIL_STATUS=ok
    assert_exit_code 1 "Remote success with failed receipt persistence reports failure" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "The action reached the remote once"
    assert_equals '["applying"]' "$(jq -sc 'map(.status)' "$GH_INTENT_LOG")" "Original intent survives a failed completion replacement"
    unset GH_RECEIPT_FAIL_STATUS
    assert_exit_code 1 "Restoring storage cannot make an ambiguous effect safe to replay" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "No duplicate effect after storage recovers"
    export PATH="$old_path"
    unset GH_INTENT_LOG GH_REAL_MV
}

test_action_equivalent_arguments_keep_unknown_outcome() {
    local env_root old_path="$PATH" idx
    env_root=$(create_test_env)
    export GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin" effect_then_timeout
    export PATH="$env_root/bin:$PATH"
    local -a original=(
        '{"op":"close","target":"issue#42","reason":"not_planned"}'
        '{"op":"label","target":"issue#42","labels":["bug","urgent"]}'
        '{"op":"close","target":"pr#15","reason":"Out of scope"}'
    )
    local -a equivalent=(
        '{"op":"close","target":"issue#42","reason":"not planned","comment":"unused on issues"}'
        '{"op":"label","target":"issue#42","labels":["urgent","bug","bug"],"notes":"reordered"}'
        '{"op":"close","target":"pr#15","comment":"Closing: Out of scope","reason":"unused with comment"}'
    )
    for idx in 0 1 2; do
        export RU_STATE_DIR="$env_root/state-$idx"
        export GH_INTENT_LOG="$RU_STATE_DIR/review/gh-actions.jsonl"
        printf '{"run_id":"original","gh_actions":[%s]}\n' "${original[$idx]}" > "$env_root/plan-$idx.json"
        printf '{"run_id":"changed","gh_actions":[%s]}\n' "${equivalent[$idx]}" > "$env_root/equivalent-$idx.json"
        assert_exit_code 1 "Operation $idx times out after a controlled effect" execute_gh_actions owner/repo "$env_root/plan-$idx.json"
        assert_equals "$((idx + 1))" "$(_gh_mutation_count)" "Original operation reaches the endpoint once"
        assert_exit_code 1 "Equivalent effective arguments cannot bypass operation $idx intent" execute_gh_actions owner/repo "$env_root/equivalent-$idx.json"
        assert_equals "$((idx + 1))" "$(_gh_mutation_count)" "Equivalent payload produces no duplicate remote effect"
    done
    export PATH="$old_path"
    unset GH_INTENT_LOG GH_FAIL_MODE
}

test_action_argument_aliases_rejected_before_claim() {
    local env_root old_path="$PATH" action case_id=0
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    export GH_INTENT_LOG="$RU_STATE_DIR/review/gh-actions.jsonl"
    local -a invalid_actions=(
        '{"op":"label","target":"issue#42","labels":["fixed\n"]}'
        '{"op":"close","target":"pr#15","reason":"Reviewed","comment":5}'
        '{"op":"comment","target":"issue#42","body":"Fixed\u0000"}'
        '{"op":"comment","target":"issue#042","body":"Fixed"}'
        '{"op":"comment","target":"pr#0","body":"Fixed"}'
        '{"op":"comment","target":"issue#42\n","body":"Fixed"}'
        '{"op":"label","target":"issue#42","labels":[5]}'
        '{"op":"close","target":"pr#15","reason":5}'
    )
    for action in "${invalid_actions[@]}"; do
        case_id=$((case_id + 1))
        printf '{"gh_actions":[{"op":"comment","target":"issue#15","body":"Valid earlier action"},%s]}\n' "$action" > "$env_root/invalid-$case_id.json"
        assert_exit_code 1 "Argument alias case $case_id is refused before claim" execute_gh_actions owner/repo "$env_root/invalid-$case_id.json"
    done
    assert_equals 0 "$(_gh_mutation_count)" "Rejected argument aliases invoke no remote calls"
    assert_file_not_exists "$GH_INTENT_LOG" "Local validation refusals do not leave ambiguous intents"
    printf '%s\n' '{"gh_actions":[{"op":"comment","target":"issue#42","body":"First line\nSecond line\n"}]}' > "$env_root/valid.json"
    assert_exit_code 0 "Supported multiline comment text remains actionable" execute_gh_actions owner/repo "$env_root/valid.json"
    assert_equals 1 "$(_gh_mutation_count)" "The supported positive control reaches the endpoint once"
    export PATH="$old_path"
    unset GH_INTENT_LOG
}

test_action_legacy_alias_receipts_block_replay() {
    local env_root old_path="$PATH" idx before
    env_root=$(create_test_env)
    export GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    local -a historical=(
        '{"op":"label","target":"issue#42","labels":["fixed\n"]}'
        '{"op":"close","target":"pr#15","reason":"Reviewed","comment":5}'
        '{"op":"comment","target":"issue#42","body":"Fixed\u0000"}'
    )
    local -a current=(
        '{"op":"label","target":"issue#42","labels":["fixed"]}'
        '{"op":"close","target":"pr#15","reason":"Reviewed","comment":"5"}'
        '{"op":"comment","target":"issue#42","body":"Fixed"}'
    )
    for idx in 0 1 2; do
        export RU_STATE_DIR="$env_root/state-$idx"
        mkdir -p "$RU_STATE_DIR/review"
        jq -nc --arg action "${historical[$idx]}" \
            '{repo:"owner/repo",action:$action,status:"failed",ts:"2026-11-30T12:00:00Z"}' > "$RU_STATE_DIR/review/gh-actions.jsonl"
        before=$(cat "$RU_STATE_DIR/review/gh-actions.jsonl")
        printf '{"gh_actions":[%s]}\n' "${current[$idx]}" > "$env_root/plan-$idx.json"
        assert_exit_code 1 "Historical ambiguous alias $idx blocks the equivalent supported payload" execute_gh_actions owner/repo "$env_root/plan-$idx.json"
        assert_equals "$before" "$(cat "$RU_STATE_DIR/review/gh-actions.jsonl")" "Historical evidence is retained unchanged"
    done
    assert_equals 0 "$(_gh_mutation_count)" "No historical ambiguous effect is replayed"
    export PATH="$old_path"
}

test_action_concurrent_claims_mutate_only_once() {
    local env_root old_path="$PATH" worker_pid attempt worker_rc=0
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    export GH_INTENT_LOG="$RU_STATE_DIR/review/gh-actions.jsonl" GH_WAIT_RELEASE_FILE="$env_root/release"
    printf '%s\n' '{"run_id":"parallel-run","gh_actions":[{"op":"comment","target":"issue#42","body":"Only once"}]}' > "$env_root/plan.json"

    execute_gh_actions owner/repo "$env_root/plan.json" > "$env_root/worker.log" 2>&1 &
    worker_pid=$!
    for ((attempt=0; attempt<100; attempt++)); do
        [[ "$(_gh_mutation_count)" -eq 1 ]] && break
        sleep 0.05
    done
    assert_equals 1 "$(_gh_mutation_count)" "First caller reached the endpoint after claiming the action"
    assert_exit_code 1 "Concurrent caller sees pending intent and refuses another mutation" execute_gh_actions owner/repo "$env_root/plan.json"
    : > "$GH_WAIT_RELEASE_FILE"
    wait "$worker_pid" || worker_rc=$?
    assert_equals 0 "$worker_rc" "Original caller records its successful completion"
    assert_exit_code 0 "Completed concurrent attempt is safe to inspect again" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "Concurrency and replay together still submit one comment"
    assert_equals 1 "$(jq -s '[.[] | select(.status == "applying")] | length' "$GH_INTENT_LOG")" "Exactly one durable claim was admitted"
    export PATH="$old_path"
    unset GH_INTENT_LOG GH_WAIT_RELEASE_FILE
}

test_action_recovery_cli_applied_deduplicates() {
    local env_root old_path="$PATH" receipt_id before calls code=0
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin" effect_then_timeout
    _write_recovery_agent_sentinels "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    printf '%s\n' '{"run_id":"recovery-run","gh_actions":[{"op":"comment","target":"issue#42","body":"Verified fix"}]}' > "$env_root/plan.json"
    assert_exit_code 1 "Timeout leaves an uncertain mutation" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "Only the original attempt contacted the endpoint"
    before=$(jq -cs . "$(get_gh_actions_log_file)")
    calls=$(cat "$GH_LOG")

    _run_action_recovery_cli "$env_root" --json review --actions > "$env_root/inspect.json" 2> "$env_root/inspect.err" || code=$?
    assert_equals 0 "$code" "Native inspection works without authenticating or starting a session"
    assert_equals 1 "$(jq -r '.data.unresolved_count' "$env_root/inspect.json")" "JSON inspection lists the outstanding attempt"
    assert_equals unknown "$(jq -r '.data.actions[0].status' "$env_root/inspect.json")" "Inspection preserves the uncertain status"
    assert_equals 'Verified fix' "$(jq -r '.data.actions[0].action.body' "$env_root/inspect.json")" "Inspection exposes the exact payload"
    receipt_id=$(jq -r '.data.actions[0].receipt_id' "$env_root/inspect.json")
    assert_equals "$receipt_id" "$(get_unresolved_gh_actions | jq -r '.[0].receipt_id')" "Receipt ID is stable across repeated inspection"

    code=0
    _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=applied \
        --evidence='Verified expected comment at issue#42 comment 123' --json > "$env_root/resolve.json" 2> "$env_root/resolve.err" || code=$?
    assert_equals 0 "$code" "Native CLI records an operator-confirmed successful action"
    assert_equals resolved_applied "$(jq -r '.data.resolution.status' "$env_root/resolve.json")" "Resolution JSON reports the retained terminal state"
    assert_equals "$receipt_id" "$(jq -r '.data.resolution.resolves' "$env_root/resolve.json")" "Resolution binds the exact inspected receipt"
    assert_equals 'Verified expected comment at issue#42 comment 123' "$(jq -r '.data.resolution.evidence' "$env_root/resolve.json")" "Operator evidence is retained verbatim"
    assert_equals "$before" "$(jq -cs '.[0:2]' "$(get_gh_actions_log_file)")" "Reconciliation preserves the original audit records"
    assert_equals "$calls" "$(cat "$GH_LOG")" "Inspection and resolution call neither GitHub nor agent tools"
    assert_equals 0 "$(get_unresolved_gh_actions | jq length)" "Confirmed outcome leaves no unresolved action"
    assert_exit_code 0 "Normal execution skips the confirmed successful payload" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "Applied resolution prevents a duplicate mutation"
    export PATH="$old_path"
}

test_action_recovery_not_applied_allows_one_new_attempt() {
    local env_root old_path="$PATH" original_id latest_id before code=0
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin" fail_close
    export PATH="$env_root/bin:$PATH"
    printf '%s\n' '{"run_id":"retry-run","gh_actions":[{"op":"close","target":"issue#42","reason":"completed"}]}' > "$env_root/plan.json"
    assert_exit_code 1 "Failed close remains unresolved" execute_gh_actions owner/repo "$env_root/plan.json"
    original_id=$(get_unresolved_gh_actions | jq -r '.[0].receipt_id')
    assert_exit_code 0 "Separate-value CLI options record a verified absent operation" \
        _run_action_recovery_cli "$env_root" --resolve-action "$original_id" --outcome not-applied --evidence 'Verified request failed before reaching the remote' review --json
    assert_equals 1 "$(_gh_mutation_count)" "Resolution alone never retries the remote command"
    assert_exit_code 1 "A normal retry is allowed and can independently fail" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 2 "$(_gh_mutation_count)" "Only one new attempt is submitted after explicit reconciliation"
    latest_id=$(get_unresolved_gh_actions | jq -r '.[0].receipt_id')
    assert_not_equals "$original_id" "$latest_id" "Repeated payload and plan still produce a distinct exact receipt ID"
    before=$(cat "$(get_gh_actions_log_file)")
    assert_exit_code 4 "A stale ID cannot approve a newer uncertain attempt" \
        _run_action_recovery_cli "$env_root" review --resolve-action="$original_id" --outcome=applied --evidence='Old observation' --json
    assert_equals "$before" "$(cat "$(get_gh_actions_log_file)")" "Stale resolution leaves all receipts unchanged"
    assert_exit_code 1 "A second retry remains blocked until the latest attempt is resolved" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 2 "$(_gh_mutation_count)" "Stale IDs do not bypass duplicate protection"
    _run_action_recovery_cli "$env_root" review --resolve-action="$latest_id" --outcome=not-applied \
        --evidence='Verified second request also failed before reaching the remote' > "$env_root/resolution.out" 2> "$env_root/resolution.err" || code=$?
    assert_equals 0 "$code" "The current unresolved attempt can be resolved independently"
    assert_equals '' "$(cat "$env_root/resolution.out")" "Human mode keeps structured stdout empty"
    export GH_FAIL_MODE=""
    assert_exit_code 0 "Ordinary execution can complete the newly authorized attempt" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_exit_code 0 "Confirmed retry is subsequently skipped" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 3 "$(_gh_mutation_count)" "Completion is submitted once after each explicit not-applied resolution"
    export PATH="$old_path"
}

test_action_recovery_cli_refuses_conflicts_and_live_review() {
    local env_root old_path="$PATH" receipt_id digest before option code=0
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin"
    _write_recovery_agent_sentinels "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    digest=$(printf '%064d' 0)
    record_gh_action_log owner/repo '{"op":"comment","target":"issue#42","body":"Pending"}' applying '' "$digest" '' original || return 1
    receipt_id=$(get_unresolved_gh_actions | jq -r '.[0].receipt_id')
    before=$(cat "$(get_gh_actions_log_file)")
    for option in --apply --push --resume --status --analytics --dashboard --dry-run --repos=owner; do
        assert_exit_code 4 "Inspection rejects conflicting option $option" \
            _run_action_recovery_cli "$env_root" review --actions "$option" --json
    done
    assert_exit_code 4 "Reconciliation requires a verified outcome and evidence" \
        _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=applied --json
    assert_exit_code 4 "Resolution refuses conflicting repeated outcomes" \
        _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=applied --outcome=not-applied --evidence=verified --json
    assert_exit_code 4 "Resolution refuses unknown receipt IDs" \
        _run_action_recovery_cli "$env_root" review --resolve-action="9-${receipt_id#*-}" --outcome=applied --evidence=verified --json
    assert_exit_code 4 "Receipt resolution cannot be combined with apply" \
        _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=applied --evidence=verified --apply --json
    assert_exit_code 4 "Whitespace is not sufficient operator evidence" \
        _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=applied --evidence='   ' --json
    assert_exit_code 4 "Recovery flags are rejected on unrelated commands" _run_action_recovery_cli "$env_root" sync --actions --json
    assert_equals "$before" "$(cat "$(get_gh_actions_log_file)")" "Invalid requests do not alter receipt evidence"

    mkdir -p "$RU_STATE_DIR/review.lock.d"
    printf '%s\n' "$$" > "$RU_STATE_DIR/review.lock.d/owner"
    jq -nc --argjson pid "$$" '{pid:$pid,run_id:"active",mode:"apply",started_at:"now"}' > "$RU_STATE_DIR/review.lock.info"
    assert_exit_code 1 "A live review prevents resolution of a possibly running mutation" \
        _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=not-applied --evidence=verified --json
    _run_action_recovery_cli "$env_root" review --actions > "$env_root/human.out" 2> "$env_root/human.err" || code=$?
    assert_equals 0 "$code" "Read-only inspection remains available during an active review"
    assert_equals '' "$(cat "$env_root/human.out")" "Human inspection leaves stdout empty"
    assert_file_contains "$env_root/human.err" "$receipt_id" "Human inspection prints the exact unresolved receipt ID"
    assert_equals "$before" "$(cat "$(get_gh_actions_log_file)")" "A live review preserves the unresolved receipt unchanged"
    assert_equals '' "$(cat "$GH_LOG")" "Recovery refusals never call GitHub or start agents"
    export PATH="$old_path"
}

test_action_recovery_validates_resolution_history() {
    local env_root old_path="$PATH" receipt_id baseline filter ledger
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin" effect_then_timeout
    export PATH="$env_root/bin:$PATH"
    printf '%s\n' '{"run_id":"validation-run","gh_actions":[{"op":"comment","target":"issue#42","body":"Verified fix"}]}' > "$env_root/plan.json"
    execute_gh_actions owner/repo "$env_root/plan.json" >/dev/null 2>&1 || true
    receipt_id=$(get_unresolved_gh_actions | jq -r '.[0].receipt_id')
    resolve_gh_action_receipt "$receipt_id" applied 'Verified exact comment' >/dev/null || return 1
    ledger=$(get_gh_actions_log_file)
    baseline=$(jq -cs . "$ledger")
    for filter in \
        '.[-1].evidence = ""' \
        '.[-1].resolves = (.[-1].resolves | sub(".$"; "x"))' \
        '.[-1].resolves |= (.[0:-1] + (if endswith("0") then "1" else "0" end))' \
        '.[-1].resolves_position = 1' \
        '.[-1].run_id = "unrelated-run"' \
        '.[-1].status = "retry_allowed"' \
        '. + [.[-1]]'; do
        run_with_input "$baseline" jq -c "$filter | .[]" > "$ledger" || return 1
        assert_exit_code 3 "Malformed or repeated resolution is rejected by native inspection" _run_action_recovery_cli "$env_root" review --actions --json
        assert_exit_code 1 "Malformed resolution cannot authorize a remote replay" execute_gh_actions owner/repo "$env_root/plan.json"
    done
    assert_equals 1 "$(_gh_mutation_count)" "No corrupt resolution adds another remote mutation"
    run_with_input "$baseline" jq -c '.[]' > "$ledger"
    assert_exit_code 0 "Untampered resolution history remains readable" read_gh_action_ledger
    assert_exit_code 0 "Untampered applied resolution suppresses the duplicate" execute_gh_actions owner/repo "$env_root/plan.json"
    export PATH="$old_path"
}

test_action_recovery_atomic_failure_keeps_unresolved() {
    local env_root old_path="$PATH" receipt_id before
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru" GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"
    _write_mock_gh "$env_root/bin" effect_then_timeout
    _write_receipt_mv_failure "$env_root/bin"
    export PATH="$env_root/bin:$PATH"
    printf '%s\n' '{"run_id":"recovery-write-run","gh_actions":[{"op":"comment","target":"issue#42","body":"Verified fix"}]}' > "$env_root/plan.json"
    execute_gh_actions owner/repo "$env_root/plan.json" >/dev/null 2>&1 || true
    receipt_id=$(get_unresolved_gh_actions | jq -r '.[0].receipt_id')
    before=$(cat "$(get_gh_actions_log_file)")
    export GH_RECEIPT_FAIL_STATUS=resolved_not_applied
    assert_exit_code 3 "Native recovery reports a failed atomic publication" \
        _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=not-applied --evidence=verified --json
    assert_equals "$before" "$(cat "$(get_gh_actions_log_file)")" "Failed reconciliation retains the original unresolved evidence"
    assert_exit_code 1 "Failed reconciliation cannot permit replay" execute_gh_actions owner/repo "$env_root/plan.json"
    assert_equals 1 "$(_gh_mutation_count)" "Receipt publication failure does not submit another mutation"
    assert_file_not_exists "$RU_STATE_DIR/review.lock.info" "Failed reconciliation releases the review lock"
    assert_exit_code 0 "Failed reconciliation releases the ledger lock" test ! -d "$(get_gh_actions_log_file).lock.d"
    export PATH="$old_path"
    unset GH_RECEIPT_FAIL_STATUS GH_REAL_MV
}

test_action_recovery_without_github_or_agent_binaries() {
    local env_root old_path="$PATH" digest tool bin receipt_id inspect_code=0 resolve_code=0
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"
    digest=$(printf '%064d' 0)
    record_gh_action_log owner/repo '{"op":"comment","target":"issue#42","body":"Pending"}' applying '' "$digest" '' offline-run || return 1
    mkdir -p "$env_root/minimal-bin"
    # Expose native shell/JSON/filesystem tools only. gh, git, ntm, tmux,
    # claude and all test mutation fixtures are absent from this PATH.
    for tool in awk basename bash cat chmod cut date dirname env grep head id jq \
        kill ln mkdir mktemp mv printf pwd rm rmdir sed sha256sum shasum sleep sort tr uname uniq wc; do
        bin=$(type -P "$tool" 2>/dev/null || true)
        [[ -z "$bin" ]] || ln -s "$bin" "$env_root/minimal-bin/$tool"
    done
    export PATH="$env_root/minimal-bin"
    assert_exit_code 1 "GitHub CLI is absent from the recovery environment" command -v gh
    assert_exit_code 1 "NTM is absent from the recovery environment" command -v ntm
    assert_exit_code 1 "tmux is absent from the recovery environment" command -v tmux
    assert_exit_code 1 "Claude is absent from the recovery environment" command -v claude
    _run_action_recovery_cli "$env_root" review --actions --json > "$env_root/offline-inspect.json" 2> "$env_root/offline-inspect.err" || inspect_code=$?
    receipt_id=$(jq -r '.data.actions[0].receipt_id' "$env_root/offline-inspect.json")
    _run_action_recovery_cli "$env_root" review --resolve-action="$receipt_id" --outcome=applied \
        --evidence='Verified the completed operation independently' --json > "$env_root/offline-resolve.json" 2> "$env_root/offline-resolve.err" || resolve_code=$?
    export PATH="$old_path"
    assert_equals 0 "$inspect_code" "Native inspection succeeds with no GitHub or agent binaries"
    assert_equals 0 "$resolve_code" "Native reconciliation succeeds with no GitHub or agent binaries"
    assert_equals resolved_applied "$(jq -r '.data.resolution.status' "$env_root/offline-resolve.json")" "Dependency-free recovery records the verified outcome"
}

test_execute_gh_actions_happy_path_and_idempotent() {
    local test_name="execute_gh_actions: executes actions and is idempotent"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)

    # Ensure state is isolated to this test env (avoid inheriting RU_STATE_DIR from outer environment)
    export RU_STATE_DIR="$env_root/state/ru"

    export GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"

    local bin_dir="$env_root/bin"
    _write_mock_gh "$bin_dir" "ok"

    local old_path="$PATH"
    export PATH="$bin_dir:$PATH"

    local plan_file="$env_root/review-plan.json"
    cat > "$plan_file" <<'EOF'
{
  "schema_version": 1,
  "repo": "owner/repo",
  "items": [],
  "gh_actions": [
    {"op":"comment","target":"issue#42","body":"Hello\nWorld|X"},
    {"op":"close","target":"issue#42","reason":"completed"},
    {"op":"label","target":"issue#42","labels":["fixed-in-main","needs-review"]},
    {"op":"comment","target":"pr#15","body":"Thanks!"}
  ]
}
EOF

    assert_exit_code 0 "execute_gh_actions should succeed" execute_gh_actions "owner/repo" "$plan_file"

    assert_file_contains "$GH_LOG" "issue comment 42 -R owner/repo --body-file -" "issue comment should run"
    assert_file_contains "$GH_LOG" "BODY:Hello" "multiline body should be piped"
    assert_file_contains "$GH_LOG" "World|X" "body content should be preserved"
    assert_file_contains "$GH_LOG" "issue close 42 -R owner/repo --reason completed" "issue close should run"
    assert_file_contains "$GH_LOG" "issue edit 42 -R owner/repo --add-label fixed-in-main,needs-review" "labels should run"
    assert_file_contains "$GH_LOG" "pr comment 15 -R owner/repo --body-file -" "pr comment should run"
    assert_file_contains "$GH_LOG" "BODY:Thanks!" "pr comment body should be piped"

    local before_lines after_lines
    before_lines=$(wc -l < "$GH_LOG" | tr -d ' ')
    assert_exit_code 0 "second run should still succeed" execute_gh_actions "owner/repo" "$plan_file"
    after_lines=$(wc -l < "$GH_LOG" | tr -d ' ')
    assert_equals "$before_lines" "$after_lines" "second run should not re-execute gh commands"

    export PATH="$old_path"
    log_test_pass "$test_name"
}

test_execute_gh_actions_continues_on_failure() {
    local test_name="execute_gh_actions: continues after a failing action"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)

    export RU_STATE_DIR="$env_root/state/ru"

    export GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"

    local bin_dir="$env_root/bin"
    _write_mock_gh "$bin_dir" "fail_close"

    local old_path="$PATH"
    export PATH="$bin_dir:$PATH"

    local plan_file="$env_root/review-plan.json"
    cat > "$plan_file" <<'EOF'
{
  "schema_version": 1,
  "repo": "owner/repo",
  "items": [],
  "gh_actions": [
    {"op":"comment","target":"issue#42","body":"First"},
    {"op":"close","target":"issue#42","reason":"completed"},
    {"op":"label","target":"issue#42","labels":["fixed-in-main"]},
    {"op":"comment","target":"pr#15","body":"Last"}
  ]
}
EOF

    assert_exit_code 1 "should return non-zero when any action fails" execute_gh_actions "owner/repo" "$plan_file"

    assert_file_contains "$GH_LOG" "issue comment 42 -R owner/repo --body-file -" "comment should run"
    assert_file_contains "$GH_LOG" "issue close 42 -R owner/repo --reason completed" "close attempted"
    assert_file_contains "$GH_LOG" "issue edit 42 -R owner/repo --add-label fixed-in-main" "label should still run"
    assert_file_contains "$GH_LOG" "pr comment 15 -R owner/repo --body-file -" "pr comment should still run"

    export PATH="$old_path"
    log_test_pass "$test_name"
}

test_close_reason_native_arguments() {
    local env_root old_path="$PATH" reason before
    env_root=$(create_test_env)
    export GH_LOG="$env_root/close-arguments.jsonl"
    mkdir -p "$env_root/bin"
    cat > "$env_root/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -uo pipefail
jq -nc --args '$ARGS.positional' -- "$@" >> "$GH_LOG"
EOF
    chmod +x "$env_root/bin/gh"
    export PATH="$env_root/bin:$PATH"
    for reason in completed not_planned 'not planned'; do
        assert_exit_code 0 "Supported close reason $reason executes" execute_gh_action_close owner/repo issue 42 "$reason"
    done
    assert_equals 3 "$(jq -s 'length' "$GH_LOG")" "All supported reasons reach the controlled CLI"
    assert_equals '["issue","close","42","-R","owner/repo","--reason","completed"]' "$(jq -sc '.[0]' "$GH_LOG")" "Completed remains a single native argument"
    assert_equals '["issue","close","42","-R","owner/repo","--reason","not planned"]' "$(jq -sc '.[1]' "$GH_LOG")" "Plan state reason becomes one spaced native argument"
    assert_equals '["issue","close","42","-R","owner/repo","--reason","not planned"]' "$(jq -sc '.[2]' "$GH_LOG")" "Native CLI spelling is preserved"
    export RU_STATE_DIR="$env_root/state/ru"
    cat > "$env_root/pr-plan.json" <<'PLAN'
{"gh_actions":[{"op":"close","target":"pr#15","reason":"Outside contribution declined: adds an unwanted dependency"},{"op":"label","target":"pr#15","labels":["reviewed","closed"]}]}
PLAN
    assert_exit_code 1 "PR close remains supported while issue-only label policy refuses" execute_gh_actions owner/repo "$env_root/pr-plan.json"
    assert_equals '["pr","close","15","-R","owner/repo","--comment","Closing: Outside contribution declined: adds an unwanted dependency"]' "$(jq -sc '.[3]' "$GH_LOG")" "PR reason remains one descriptive comment argument"
    assert_equals 4 "$(jq -s 'length' "$GH_LOG")" "Unsupported PR labels invoke no controlled mutation"
    before=$(cat "$GH_LOG")
    assert_exit_code 4 "Unsupported reason refuses before invoking gh" execute_gh_action_close owner/repo issue 42 invented_reason
    assert_equals "$before" "$(cat "$GH_LOG")" "Invalid close reason invokes no controlled endpoint"
    export PATH="$old_path"
}

test_execute_gh_actions_runs_commands() {
    local test_name="execute_gh_actions: runs commands from plan"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    export GH_LOG="$env_root/gh.log"
    : > "$GH_LOG"

    local bin_dir="$env_root/bin"
    _write_mock_gh "$bin_dir" "ok"

    local old_path="$PATH"
    export PATH="$bin_dir:$PATH"

    local plan_file="$env_root/plan.json"
    create_valid_plan_with_actions "$plan_file"

    # Run actions
    assert_exit_code 0 "execute_gh_actions should succeed" execute_gh_actions "owner/repo" "$plan_file"

    # Verify log file
    local log_file="$RU_STATE_DIR/review/gh-actions.jsonl"
    assert_file_exists "$log_file" "Actions log should be created"

    # Check for success entries
    if grep -q '"status":"ok"' "$log_file"; then
        pass "Log contains success status"
    else
        fail "Log missing success status"
    fi

    # Verify idempotence
    assert_exit_code 0 "second run should still succeed" execute_gh_actions "owner/repo" "$plan_file"
    if grep -q '"status":"skipped"' "$log_file"; then
        pass "Log contains skipped status on second run"
    else
        fail "Log missing skipped status"
    fi

    export PATH="$old_path"
    cleanup_temp_dirs
}

test_execute_gh_actions_handles_errors() {
    local test_name="execute_gh_actions: handles errors gracefully"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    local plan_file="$env_root/plan.json"
    create_valid_plan_with_actions "$plan_file"

    # Mock gh failure
    gh() { return 1; }
    export -f gh

    assert_exit_code 1 "should return non-zero when any action fails" execute_gh_actions "owner/repo" "$plan_file"

    cleanup_temp_dirs
}

create_valid_plan_with_actions() {
    local plan_file="$1"
    cat > "$plan_file" <<'EOF'
{
  "schema_version": 1,
  "repo": "owner/repo",
  "items": [],
  "gh_actions": [
    {"op":"comment","target":"issue#42","body":"Hello"},
    {"op":"close","target":"issue#42","reason":"completed"},
    {"op":"label","target":"issue#42","labels":["fixed-in-main","needs-review"]},
    {"op":"comment","target":"pr#15","body":"Thanks!"}
  ]
}
EOF
}

#==============================================================================
# Tests: parse_gh_action_target
#==============================================================================

test_parse_gh_action_target_issue() {
    local test_name="parse_gh_action_target: parses issue#N"
    log_test_start "$test_name"

    local target_type="" number=""
    if parse_gh_action_target "issue#42" target_type number; then
        assert_equals "issue" "$target_type" "Type should be 'issue'"
        assert_equals "42" "$number" "Number should be 42"
    else
        fail "Should successfully parse issue#42"
    fi

    log_test_pass "$test_name"
}

test_parse_gh_action_target_pr() {
    local test_name="parse_gh_action_target: parses pr#N"
    log_test_start "$test_name"

    local target_type="" number=""
    if parse_gh_action_target "pr#7" target_type number; then
        assert_equals "pr" "$target_type" "Type should be 'pr'"
        assert_equals "7" "$number" "Number should be 7"
    else
        fail "Should successfully parse pr#7"
    fi

    log_test_pass "$test_name"
}

test_parse_gh_action_target_large_number() {
    local test_name="parse_gh_action_target: handles large numbers"
    log_test_start "$test_name"

    local target_type="" number=""
    if parse_gh_action_target "issue#12345" target_type number; then
        assert_equals "12345" "$number" "Should handle large numbers"
    else
        fail "Should handle large issue numbers"
    fi

    log_test_pass "$test_name"
}

test_parse_gh_action_target_invalid_format() {
    local test_name="parse_gh_action_target: rejects invalid format"
    log_test_start "$test_name"

    local target_type="" number=""
    if parse_gh_action_target "invalid" target_type number; then
        fail "Should reject invalid format"
    else
        pass "Invalid format correctly rejected"
    fi

    log_test_pass "$test_name"
}

test_parse_gh_action_target_invalid_type() {
    local test_name="parse_gh_action_target: rejects invalid type"
    log_test_start "$test_name"

    local target_type="" number=""
    if parse_gh_action_target "bug#42" target_type number; then
        fail "Should reject invalid type (bug)"
    else
        pass "Invalid type correctly rejected"
    fi

    log_test_pass "$test_name"
}

test_parse_gh_action_target_non_numeric() {
    local test_name="parse_gh_action_target: rejects non-numeric"
    log_test_start "$test_name"

    local target_type="" number=""
    if parse_gh_action_target "issue#abc" target_type number; then
        fail "Should reject non-numeric"
    else
        pass "Non-numeric correctly rejected"
    fi

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: record_gh_action_log
#==============================================================================

test_record_gh_action_log_creates_file() {
    local test_name="record_gh_action_log: creates log file"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    record_gh_action_log "owner/repo" '{"op":"comment"}' "ok" "Success"

    local log_file
    log_file=$(get_gh_actions_log_file)
    assert_file_exists "$log_file" "Log file should be created"

    log_test_pass "$test_name"
}

test_record_gh_action_log_jsonl_format() {
    local test_name="record_gh_action_log: writes valid JSONL"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    record_gh_action_log "owner/repo" '{"op":"comment"}' "ok" "Done"

    local log_file
    log_file=$(get_gh_actions_log_file)

    local parsed
    parsed=$(jq -r '.repo' "$log_file" 2>/dev/null)
    assert_equals "owner/repo" "$parsed" "Should be valid JSONL with repo field"

    log_test_pass "$test_name"
}

test_record_gh_action_log_appends() {
    local test_name="record_gh_action_log: appends to existing file"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    record_gh_action_log "repo1" '{"op":"comment"}' "ok" ""
    record_gh_action_log "repo2" '{"op":"close"}' "failed" "Error"

    local log_file
    log_file=$(get_gh_actions_log_file)

    local line_count
    line_count=$(wc -l < "$log_file" | tr -d ' ')
    assert_equals "2" "$line_count" "Should have 2 lines"

    log_test_pass "$test_name"
}

test_record_gh_action_log_has_timestamp() {
    local test_name="record_gh_action_log: includes timestamp"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    record_gh_action_log "owner/repo" '{"op":"label"}' "ok" ""

    local log_file
    log_file=$(get_gh_actions_log_file)

    local ts
    ts=$(jq -r '.ts' "$log_file")
    if [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]]; then
        pass "Timestamp has ISO8601 format"
    else
        fail "Timestamp format invalid: $ts"
    fi

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: gh_action_already_executed
#==============================================================================

test_gh_action_already_executed_no_log() {
    local test_name="gh_action_already_executed: returns false when no log"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"
    mkdir -p "$RU_STATE_DIR/review"

    if gh_action_already_executed "owner/repo" '{"op":"comment"}'; then
        fail "Should return false when no log file"
    else
        pass "Correctly returns false when no log file"
    fi

    log_test_pass "$test_name"
}

test_gh_action_already_executed_not_found() {
    local test_name="gh_action_already_executed: returns false for new action"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    record_gh_action_log "owner/repo" '{"op":"close"}' "ok" ""

    if gh_action_already_executed "owner/repo" '{"op":"comment"}'; then
        fail "Should return false for action not in log"
    else
        pass "Correctly returns false for new action"
    fi

    log_test_pass "$test_name"
}

test_gh_action_already_executed_found() {
    local test_name="gh_action_already_executed: returns true for executed action"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    local action='{"op":"comment","target":"issue#42"}'
    record_gh_action_log "owner/repo" "$action" "ok" ""

    if gh_action_already_executed "owner/repo" "$action"; then
        pass "Correctly found executed action"
    else
        fail "Should find previously executed action"
    fi

    log_test_pass "$test_name"
}

test_gh_action_already_executed_different_repo() {
    local test_name="gh_action_already_executed: distinguishes repos"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    local action='{"op":"comment"}'
    record_gh_action_log "owner/repo1" "$action" "ok" ""

    if gh_action_already_executed "owner/repo2" "$action"; then
        fail "Should not find action from different repo"
    else
        pass "Correctly distinguishes repos"
    fi

    log_test_pass "$test_name"
}

test_gh_action_already_executed_unconfirmed_failure() {
    local test_name="gh_action_already_executed: reports an unconfirmed failure"
    log_test_start "$test_name"

    local env_root
    env_root=$(create_test_env)
    export RU_STATE_DIR="$env_root/state/ru"

    local action='{"op":"comment"}'
    record_gh_action_log "owner/repo" "$action" "failed" "Error"

    assert_exit_code 2 "A historical failed action has an unresolved remote outcome" \
        gh_action_already_executed "owner/repo" "$action"

    log_test_pass "$test_name"
}

#==============================================================================
# Tests: canonicalize_gh_action
#==============================================================================

test_canonicalize_gh_action_sorts_keys() {
    local test_name="canonicalize_gh_action: sorts JSON keys"
    log_test_start "$test_name"

    local input='{"target":"issue#42","op":"comment","body":"test"}'
    local expected='{"body":"test","op":"comment","target":"issue#42"}'

    local result
    result=$(canonicalize_gh_action "$input")
    assert_equals "$expected" "$result" "Keys should be sorted"

    log_test_pass "$test_name"
}

test_canonicalize_gh_action_compact() {
    local test_name="canonicalize_gh_action: returns compact JSON"
    log_test_start "$test_name"

    local input='{
        "op": "close",
        "target": "pr#7"
    }'

    local result
    result=$(canonicalize_gh_action "$input")

    local line_count
    line_count=$(echo "$result" | wc -l | tr -d ' ')
    assert_equals "1" "$line_count" "Output should be single line"

    log_test_pass "$test_name"
}

#==============================================================================
# Run All Tests
#==============================================================================

# execute_gh_actions tests
run_test test_execute_gh_actions_happy_path_and_idempotent
run_test test_execute_gh_actions_continues_on_failure
run_test test_close_reason_native_arguments
run_test test_execute_gh_actions_runs_commands
run_test test_action_intent_precedes_remote_and_binds_candidate
run_test test_action_ledger_failure_prevents_remote_mutation
run_test test_action_corrupt_receipts_refuse_replay
run_test test_action_remote_timeout_keeps_unknown_outcome
run_test test_action_receipt_persistence_failure_boundaries
run_test test_action_equivalent_arguments_keep_unknown_outcome
run_test test_action_argument_aliases_rejected_before_claim
run_test test_action_legacy_alias_receipts_block_replay
run_test test_action_concurrent_claims_mutate_only_once
run_test test_action_recovery_cli_applied_deduplicates
run_test test_action_recovery_not_applied_allows_one_new_attempt
run_test test_action_recovery_cli_refuses_conflicts_and_live_review
run_test test_action_recovery_validates_resolution_history
run_test test_action_recovery_atomic_failure_keeps_unresolved
run_test test_action_recovery_without_github_or_agent_binaries
run_test test_execute_gh_actions_handles_errors

# parse_gh_action_target tests
run_test test_parse_gh_action_target_issue
run_test test_parse_gh_action_target_pr
run_test test_parse_gh_action_target_large_number
run_test test_parse_gh_action_target_invalid_format
run_test test_parse_gh_action_target_invalid_type
run_test test_parse_gh_action_target_non_numeric

# record_gh_action_log tests
run_test test_record_gh_action_log_creates_file
run_test test_record_gh_action_log_jsonl_format
run_test test_record_gh_action_log_appends
run_test test_record_gh_action_log_has_timestamp

# gh_action_already_executed tests
run_test test_gh_action_already_executed_no_log
run_test test_gh_action_already_executed_not_found
run_test test_gh_action_already_executed_found
run_test test_gh_action_already_executed_different_repo
run_test test_gh_action_already_executed_unconfirmed_failure

# canonicalize_gh_action tests
run_test test_canonicalize_gh_action_sorts_keys
run_test test_canonicalize_gh_action_compact

print_results
exit "$(get_exit_code)"

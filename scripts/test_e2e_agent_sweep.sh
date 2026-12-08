#!/usr/bin/env bash
#
# E2E Test: ru agent-sweep workflow
#
# Coverage:
# - dry-run listing of dirty repos
# - json dry-run output
# - single repo success with ntm/tmux mocks
# - --with-release: the published tag holds the planned version files and changelog
# - preflight rebase detection
# - --repos glob vs plain-text selection, -j forms, --show-denylist, --debug/-d
# - ai-sync: a leading --dry-run stays a dry run; --include/--exclude globs
#
# shellcheck disable=SC1091  # Sourced files checked separately
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Test framework (test_e2e_framework.sh sources test_framework.sh internally)
source "$SCRIPT_DIR/test_e2e_framework.sh"

create_dirty_repo() {
    local name="$1"
    local repo_dir="$RU_PROJECTS_DIR/$name"
    local remote_dir="$E2E_TEMP_DIR/remotes/$name.git"

    # Create bare remote first
    mkdir -p "$remote_dir"
    git -C "$remote_dir" init --bare >/dev/null 2>&1

    # Create the working repo
    mkdir -p "$repo_dir"
    git -C "$repo_dir" init >/dev/null 2>&1
    git -C "$repo_dir" config user.email "test@test.com"
    git -C "$repo_dir" config user.name "Test User"

    echo "initial" > "$repo_dir/README.md"
    git -C "$repo_dir" add README.md >/dev/null 2>&1
    git -C "$repo_dir" commit -m "init" >/dev/null 2>&1

    # Keep configured identity realistic while transporting only to local Git.
    local repo_id="$name"
    [[ "$repo_id" == */* ]] || repo_id="example/$repo_id"
    git -C "$repo_dir" config "url.$remote_dir.insteadOf" "https://github.com/$repo_id.git"
    git -C "$repo_dir" remote add origin "https://github.com/$repo_id.git" >/dev/null 2>&1
    git -C "$repo_dir" push -u origin main >/dev/null 2>&1 || \
        git -C "$repo_dir" push -u origin master >/dev/null 2>&1

    # Create dirty file (must match mock tmux plan output: modified.txt)
    echo "dirty" > "$repo_dir/modified.txt"

    echo "$repo_dir"
}

test_agent_sweep_attach_on_fail_recovers_current_pane() {
    local test_name="agent-sweep: attach-on-fail retains the current invocation's failed agent"
    log_test_start "$test_name"
    if ! command -v python3 >/dev/null 2>&1; then
        skip_test "Interactive agent-sweep recovery requires python3 for its PTY"
        return 0
    fi
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local repo_dir checkpoint head first current output rc=0
    repo_dir=$(create_dirty_repo testrepo)
    e2e_add_repo example/testrepo
    head=$(git -C "$repo_dir" rev-parse HEAD)
    checkpoint="$XDG_STATE_HOME/ru/agent-sweep/state.json"
    export NTM_MOCK_SCENARIO=agent_error

    output=$("$E2E_RU_SCRIPT" agent-sweep --json --attach-on-fail 2>"$E2E_TEMP_DIR/structured.stderr") || rc=$?
    assert_equals 1 "$rc" "retention preserves workflow failure status"
    assert_equals 1 "$(printf '%s' "$output" | jq -s 'length')" "structured stdout has one document"
    assert_equals 1 "$(printf '%s' "$output" | jq -r '._meta.exit_code')" "structured status records the failure"
    first=$(cat "$NTM_MOCK_STATE_FILE")
    assert_true "tmux has-session -t '=$first'" "the failed session is live after the CLI exits"
    assert_contains "$(cat "$E2E_TEMP_DIR/structured.stderr")" "Retained failed session $first." "automation receives an attach instruction on stderr"
    assert_file_not_exists "$NTM_MOCK_STATE_FILE.attached" "structured output never attaches a terminal"
    assert_file_exists "$checkpoint" "a failed diagnostic session keeps the resume checkpoint"

    # Use a PTY so the normal CLI takes the interactive branch on Linux and
    # macOS. The fixture tmux records the pane selected by the server guard.
    rc=0
    python3 - "$E2E_RU_SCRIPT" >"$E2E_TEMP_DIR/interactive.log" <<'PY' || rc=$?
import os
import pty
import subprocess
import sys

master, slave = pty.openpty()
env = dict(os.environ, TERM="xterm")
env.pop("TMUX", None)
proc = subprocess.Popen([sys.argv[1], "agent-sweep", "--resume", "--attach-on-fail"],
                        stdin=slave, stdout=slave, stderr=slave, env=env)
os.close(slave)
while True:
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    sys.stdout.buffer.write(chunk)
os.close(master)
sys.exit(proc.wait())
PY
    assert_equals 1 "$rc" "interactive resume returns its original failure status"
    current=$(cat "$NTM_MOCK_STATE_FILE")
    assert_true "[[ '$current' != '$first' ]]" "resume creates a distinct owned session"
    assert_equals "$current" "$(cat "$NTM_MOCK_STATE_FILE.attached" 2>/dev/null)" "interactive resume opens only its new failed pane"
    assert_true "tmux has-session -t '=$first'" "diagnosing the retry leaves the previous session intact"
    assert_equals "$head" "$(git -C "$repo_dir" rev-parse HEAD)" "failed planning and attachment preserve HEAD"
    assert_equals dirty "$(cat "$repo_dir/modified.txt")" "the original dirty work remains"
    unset NTM_MOCK_SCENARIO
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_dry_run_lists_repo() {
    local test_name="agent-sweep: dry-run lists dirty repo"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    create_dirty_repo "testrepo" >/dev/null
    e2e_add_repo "example/testrepo"

    e2e_assert_ru_exit 0 "agent-sweep --dry-run" "dry-run exits 0"
    e2e_assert_ru_stderr_contains "agent-sweep --dry-run" "testrepo" "dry-run lists repo"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_requires_complete_discovery() {
    local test_name="agent-sweep: discovery preserves pending work when configuration or checkout inspection fails"
    log_test_start "$test_name"
    e2e_setup
    e2e_init_ru
    stub_agent_tools
    local repo_dir state_dir list_dir output rc mode
    repo_dir=$(create_dirty_repo testrepo)
    state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    list_dir="$RU_CONFIG_DIR/repos.d"
    # CRLF, padding, and untracked-display preferences are all common in imported fleets.
    printf '  example/testrepo  \r\n' > "$list_dir/public.txt"
    git -C "$repo_dir" config status.showUntrackedFiles no
    rc=0
    output=$("$E2E_RU_SCRIPT" agent-sweep --dry-run --json 2>"$E2E_TEMP_DIR/preview.stderr") || rc=$?
    assert_equals 0 "$rc" "padded CRLF list can be previewed"
    assert_equals '["example/testrepo"]' "$(printf '%s' "$output" | jq -c .data.repos)" "preview lists the normalized dirty checkout exactly once"

    mkdir -p "$state_dir"
    printf 'pending checkpoint\n' > "$state_dir/state.json"
    printf 'existing journal\n' > "$state_dir/results.ndjson"
    for mode in broken_list invalid_spec unreadable_checkout; do
        case "$mode" in
            broken_list) ln -s "$E2E_TEMP_DIR/missing-list" "$list_dir/other.txt" ;;
            invalid_spec)
                mv "$list_dir/other.txt" "$E2E_TEMP_DIR/held-list-link"
                printf 'example/other as ../outside\n' > "$list_dir/other.txt" ;;
            unreadable_checkout)
                printf 'example/other\n' > "$list_dir/other.txt"
                mkdir "$RU_PROJECTS_DIR/other" ;;
        esac
        rc=0
        "$E2E_RU_SCRIPT" agent-sweep --restart >"$E2E_TEMP_DIR/output" 2>"$E2E_TEMP_DIR/diagnostic" || rc=$?
        if [[ "$mode" == invalid_spec ]]; then
            assert_equals 4 "$rc" "invalid spec refuses restart"
        else
            assert_equals 3 "$rc" "$mode refuses restart"
        fi
        assert_equals 'pending checkpoint' "$(cat "$state_dir/state.json")" "$mode leaves original checkpoint in place"
        assert_equals 'existing journal' "$(cat "$state_dir/results.ndjson")" "$mode leaves original journal in place"
        assert_true "[[ ! -s \"$E2E_TEMP_DIR/agent_calls.log\" ]]" "$mode stops before accessing agent tools"
    done
    rc=0
    output=$("$E2E_RU_SCRIPT" agent-sweep --dry-run --repos=testrepo --json 2>"$E2E_TEMP_DIR/filtered.stderr") || rc=$?
    assert_equals 0 "$rc" "selected preview is independent of unrelated checkout condition"
    assert_equals '["example/testrepo"]' "$(printf '%s' "$output" | jq -c .data.repos)" "filter precedes checkout inspection"
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_delivers_large_context_once_per_phase() {
    local test_name="agent-sweep: large project context arrives in one complete instruction"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local repo_dir before context padding output rc=0
    repo_dir=$(create_dirty_repo testrepo)
    before=$(git -C "$repo_dir" rev-parse HEAD)
    e2e_add_repo example/testrepo
    printf '\n.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
    printf -v padding '%012000d' 1
    context=$'RU_LONG_CONTEXT_BEGIN\nFollow the repository rules for café / λ.\n'"$padding"$'\nRU_LONG_CONTEXT_END'
    jq -n --arg context "$context" '{agent_sweep:{extra_context:$context}}' > "$repo_dir/.ru-agent.json"
    export NTM_MOCK_REQUIRE_COMPLETE_PROMPT=true
    export NTM_MOCK_PROMPT_LOG="$E2E_TEMP_DIR/prompts.ndjson"
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/ntm.args"
    output=$("$E2E_RU_SCRIPT" agent-sweep --json 2> "$E2E_TEMP_DIR/sweep.stderr") || rc=$?
    assert_equals 0 "$rc" "Complete large instructions finish the real Git workflow"
    assert_equals 1 "$(git -C "$repo_dir" rev-list --count "$before..HEAD")" "One intended commit is created"
    assert_equals dirty "$(git -C "$repo_dir" show HEAD:modified.txt 2>/dev/null)" "The commit contains the requested bytes"
    assert_equals 2 "$(grep -c '^--robot-send=' "$NTM_MOCK_ARGS_LOG")" "Understanding and commit planning each submit once"
    assert_success "Each submission contains all of its project context" jq -es --arg context "$context" \
        'length == 2 and all(.[]; .prompt | endswith($context))' "$NTM_MOCK_PROMPT_LOG"
    assert_equals 1 "$(printf '%s' "$output" | jq -r '.data.summary.succeeded')" "The completed workflow reports success"
    assert_equals '' "$(git -C "$repo_dir" status --porcelain)" "No partial instruction leaves unfinished Git work"
    unset NTM_MOCK_REQUIRE_COMPLETE_PROMPT NTM_MOCK_PROMPT_LOG NTM_MOCK_ARGS_LOG
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_rejects_unconfirmed_robot_operations() {
    local test_name="agent-sweep: exit-zero robot failures cannot authorize a stale pane plan"
    log_test_start "$test_name"
    local scenario repo_dir remote_dir state_dir before_head before_refs ref receipt session rc run_id output
    for scenario in spawn_protocol_false send_protocol_malformed wait_protocol_empty wait_protocol_false stale_commit_reply; do
        e2e_setup
        e2e_create_mock_ntm "$scenario"
        e2e_init_ru
        repo_dir=$(create_dirty_repo testrepo)
        remote_dir="$E2E_TEMP_DIR/remotes/testrepo.git"
        state_dir="$XDG_STATE_HOME/ru/agent-sweep"
        before_head=$(git -C "$repo_dir" rev-parse HEAD)
        before_refs=$(git -C "$remote_dir" for-each-ref --format='%(refname) %(objectname)')
        ref=$(git -C "$repo_dir" symbolic-ref HEAD)
        e2e_add_repo example/testrepo

        # The pane deliberately retains a valid publishable plan even when
        # the transport fails. A false success would mutate real Git refs.
        export NTM_PROTOCOL_TMUX="$E2E_PROJECT_DIR/scripts/test_bin/tmux"
        cat > "$E2E_MOCK_BIN/tmux" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == capture-pane ]]; then
    printf '%s\n' \
        'RU_UNDERSTANDING_JSON_BEGIN' \
        '{"summary":"Controlled stale pane output","conventions":[],"risks":[],"notes":[]}' \
        'RU_UNDERSTANDING_JSON_END' \
        'RU_COMMIT_PLAN_JSON_BEGIN' \
        '{"commits":[{"files":["modified.txt"],"message":"fix: publish controlled fixture work"}],"push":true,"excluded_files":[]}' \
        'RU_COMMIT_PLAN_JSON_END'
    # Even an acknowledged delivery and idle transition are insufficient if
    # the only available answer belongs to another attempt. Fresh recovery
    # output appears below the stale plan and uses the actual delivered ID.
    reply_id=$(sed -n 's/^RU_SWEEP_REPLY_ID=//p' "$NTM_MOCK_LAST_PROMPT" 2>/dev/null)
    if [[ -n "$reply_id" && "$NTM_MOCK_SCENARIO" == ok ]]; then
        printf '%s\n' "RU_COMMIT_PLAN_JSON_BEGIN $reply_id" \
            '{"commits":[{"files":["modified.txt"],"message":"fix: current response"}],"push":true,"excluded_files":[]}' \
            "RU_COMMIT_PLAN_JSON_END $reply_id"
    fi
else
    exec "$NTM_PROTOCOL_TMUX" "$@"
fi
MOCK
        chmod +x "$E2E_MOCK_BIN/tmux"
        export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/robot.calls"
        rc=0
        "$E2E_RU_SCRIPT" agent-sweep --json > "$E2E_TEMP_DIR/failed.json" 2> "$E2E_TEMP_DIR/failed.stderr" || rc=$?
        assert_equals 1 "$rc" "$scenario fails despite transport exit zero"
        assert_equals "$before_head" "$(git -C "$repo_dir" rev-parse HEAD)" "$scenario creates no commit"
        assert_equals "$before_refs" "$(git -C "$remote_dir" for-each-ref --format='%(refname) %(objectname)')" \
            "$scenario publishes no receiver refs"
        assert_equals dirty "$(cat "$repo_dir/modified.txt")" "$scenario preserves the requested dirty bytes"
        assert_equals '' "$(git -C "$repo_dir" diff --cached --name-only)" "$scenario leaves the index unchanged"
        assert_equals 0 "$(jq -s '[.[] | select(.type == "summary" and .status == "success")] | length' "$state_dir/results.ndjson")" \
            "$scenario records no successful repository outcome"
        assert_equals interrupted "$(jq -r .status "$state_dir/state.json")" "$scenario retains a resumable checkpoint"
        run_id=$(jq -r .run_id "$state_dir/state.json")
        receipt=$(find "$state_dir/runs" -name workflow.json -type f)
        assert_equals pending "$(jq -r .phase "$receipt")" "$scenario never authorizes commit execution"
        session=$(cat "$NTM_MOCK_STATE_FILE")
        assert_equals "$session" "$(cat "$NTM_MOCK_STATE_FILE.stopped")" "$scenario cleans up its owned session"
        assert_true "! grep '^kill ' \"$NTM_MOCK_ARGS_LOG\" | grep -vF -- \"kill $session -f\"" \
            "$scenario never targets another session for cleanup"

        # Recovery changes only the endpoint's responses. The saved run and
        # exact same plan must now commit and publish once, proving the
        # failed cases were blocked by protocol evidence, not an invalid plan.
        export NTM_MOCK_SCENARIO=ok
        rc=0
        output=$("$E2E_RU_SCRIPT" agent-sweep --resume --json 2> "$E2E_TEMP_DIR/retry.stderr") || rc=$?
        assert_equals 0 "$rc" "$scenario resumes when robot operations are confirmed"
        assert_equals "$run_id" "$(printf '%s' "$output" | jq -r .data.run_id)" "$scenario resumes the original run"
        assert_equals 1 "$(git -C "$repo_dir" rev-list --count "$before_head..HEAD")" "$scenario creates exactly one intended commit"
        assert_equals "$(git -C "$repo_dir" rev-parse HEAD)" "$(git -C "$remote_dir" rev-parse "$ref")" \
            "$scenario publishes the confirmed commit after recovery"
        assert_true "[[ ! -f \"$state_dir/state.json\" ]]" "$scenario retires its checkpoint only after success"
        unset NTM_MOCK_ARGS_LOG NTM_PROTOCOL_TMUX
        e2e_cleanup
    done
    log_test_pass "$test_name"
}

test_agent_sweep_native_rate_limit_recovery() {
    local test_name="agent-sweep: native provider cooldown retains one planning turn and its deadline"
    log_test_start "$test_name"
    local mode scenario repo_dir before state_dir output rc expected
    for mode in recover generic_error wrong_pane deadline; do
        scenario=rate_limit_recover
        case "$mode" in
            generic_error) scenario=agent_error_native ;;
            wrong_pane) scenario=rate_limit_wrong_pane ;;
        esac
        e2e_setup
        e2e_create_mock_ntm "$scenario"
        e2e_init_ru
        repo_dir=$(create_dirty_repo testrepo)
        before=$(git -C "$repo_dir" rev-parse HEAD)
        e2e_add_repo example/testrepo
        state_dir="$XDG_STATE_HOME/ru/agent-sweep"
        export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/robot.calls"
        local -a args=(agent-sweep --json)
        [[ "$mode" != deadline ]] || args+=(--phase2-timeout=5)
        rc=0
        output=$("$E2E_RU_SCRIPT" "${args[@]}" 2> "$E2E_TEMP_DIR/sweep.stderr") || rc=$?
        assert_equals 2 "$(grep -c '^--robot-send=' "$NTM_MOCK_ARGS_LOG")" "$mode submits understanding and commit planning exactly once each"
        assert_contains "$(cat "$NTM_MOCK_ARGS_LOG")" '--condition=rate_limited' "$mode checks the native provider condition"
        if [[ "$mode" == recover ]]; then
            assert_equals 0 "$rc" "A native-confirmed provider cooldown completes the real Git workflow"
            assert_equals 1 "$(git -C "$repo_dir" rev-list --count "$before..HEAD")" "Recovered planning creates exactly one intended commit"
            assert_equals dirty "$(git -C "$repo_dir" show HEAD:modified.txt)" "Recovered planning commits the requested bytes"
            assert_equals '' "$(git -C "$repo_dir" status --porcelain)" "Recovery leaves the intended work complete"
            assert_equals 1 "$(printf '%s' "$output" | jq -r .data.summary.succeeded)" "The summary reports the completed workflow"
            assert_contains "$(cat "$NTM_MOCK_ARGS_LOG")" '--condition=rate_limit_lifted' "Provider clearance is confirmed before accepting completion"
            assert_true "[[ ! -f \"$state_dir/state.json\" ]]" "A completed workflow retires its checkpoint"
        else
            expected=AGENT_ERROR
            [[ "$mode" != deadline ]] || expected=TIMEOUT
            assert_equals 1 "$rc" "$mode remains a failed sweep"
            assert_equals "$before" "$(git -C "$repo_dir" rev-parse HEAD)" "$mode creates no commit"
            assert_equals dirty "$(cat "$repo_dir/modified.txt")" "$mode preserves the requested dirty bytes"
            assert_equals interrupted "$(jq -r .status "$state_dir/state.json")" "$mode retains a resumable checkpoint"
            assert_success "$mode reports the actual phase failure kind" jq -es --arg expected "$expected" \
                'any(.[]; .action == "phase2" and .message == $expected)' "$state_dir/results.ndjson"
            assert_not_contains "$(cat "$NTM_MOCK_ARGS_LOG")" '--condition=rate_limit_lifted' "$mode cannot start a recovery wait"
            if [[ "$mode" != deadline ]]; then
                assert_file_not_exists "$state_dir/backoff.state" "$mode never publishes an unconfirmed cooldown"
            fi
        fi
        unset NTM_MOCK_ARGS_LOG
        e2e_cleanup
    done
    log_test_pass "$test_name"
}

test_agent_sweep_serial_cooldown_interrupt() {
    local test_name="agent-sweep: TERM interrupts a serial provider cooldown"
    log_test_start "$test_name"
    local stage
    for stage in cooldown publishing; do
    e2e_setup
    e2e_create_mock_ntm rate_limit_recover
    e2e_init_ru
    local repo_dir before state_dir sweep_pid ready=false i rc=0 interrupted_at elapsed
    repo_dir=$(create_dirty_repo testrepo)
    before=$(git -C "$repo_dir" rev-parse HEAD)
    e2e_add_repo example/testrepo
    state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/robot.calls"
    if [[ "$stage" == publishing ]]; then
        export BACKOFF_TEST_MV
        BACKOFF_TEST_MV=$(command -v mv)
        export BACKOFF_TEST_STATE="$state_dir/backoff.state" BACKOFF_TEST_ROOT="$E2E_TEMP_DIR"
        cat > "$E2E_MOCK_BIN/mv" <<'BACKOFF_MV'
#!/usr/bin/env bash
"$BACKOFF_TEST_MV" "$@" || exit $?
if [[ "${!#}" == "$BACKOFF_TEST_STATE" ]]; then
    : > "$BACKOFF_TEST_ROOT/publishing"
    limit=$((SECONDS + 10))
    while [[ ! -f "$BACKOFF_TEST_ROOT/release-publication" && $SECONDS -lt $limit ]]; do sleep 0.05; done
fi
BACKOFF_MV
        chmod +x "$E2E_MOCK_BIN/mv"
    fi
    # The short phase deadline also bounds the failing control: deferring
    # TERM through the whole cooldown must fail the responsiveness assertion.
    "$E2E_RU_SCRIPT" agent-sweep --phase2-timeout=12 > "$E2E_TEMP_DIR/sweep.stdout" 2> "$E2E_TEMP_DIR/sweep.stderr" &
    sweep_pid=$!
    for ((i=0; i<200; i++)); do
        if [[ -s "$state_dir/backoff.state" &&
              ( "$stage" != publishing || -f "$E2E_TEMP_DIR/publishing" ) ]]; then
            ready=true
            break
        fi
        kill -0 "$sweep_pid" 2>/dev/null || break
        sleep 0.05
    done
    assert_equals true "$ready" "The serial workflow reaches its confirmed provider cooldown"
    interrupted_at=$(date +%s)
    kill -TERM "$sweep_pid" 2>/dev/null || true
    [[ "$stage" != publishing ]] || : > "$E2E_TEMP_DIR/release-publication"
    wait "$sweep_pid" || rc=$?
    elapsed=$(( $(date +%s) - interrupted_at ))
    assert_equals 5 "$rc" "TERM to the ru PID returns the interrupt status"
    assert_true "[[ $elapsed -lt 5 ]]" "Serial cancellation does not wait through the provider cooldown"
    assert_equals "$before" "$(git -C "$repo_dir" rev-parse HEAD)" "Cancellation creates no commit"
    assert_equals dirty "$(cat "$repo_dir/modified.txt")" "Cancellation retains the requested work"
    assert_equals 2 "$(grep -c '^--robot-send=' "$NTM_MOCK_ARGS_LOG")" "Cancellation sends no additional planning prompt"
    assert_not_contains "$(cat "$NTM_MOCK_ARGS_LOG")" '--condition=rate_limit_lifted' "Cancellation starts no provider recovery wait"
    assert_equals interrupted "$(jq -r .status "$state_dir/state.json")" "The interrupted serial run remains resumable"
    assert_true "[[ ! -d \"$state_dir/instance.lock\" ]]" "The serial interrupt releases the instance lock after cleanup"
    assert_true "[[ ! -d \"$state_dir/locks/backoff.lock\" ]]" "$stage cancellation releases the owned provider cooldown lock"
    unset NTM_MOCK_ARGS_LOG BACKOFF_TEST_MV BACKOFF_TEST_STATE BACKOFF_TEST_ROOT
    e2e_cleanup
    done
    log_test_pass "$test_name"
}

test_agent_sweep_failed_commit_receipt_is_never_replayed() {
    local test_name="agent-sweep: interrupted receipt writes fence clean and dirty commit retries"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local repo_dir state_dir receipt head_before head_after rc
    repo_dir=$(create_dirty_repo testrepo)
    head_before=$(git -C "$repo_dir" rev-parse HEAD)
    e2e_add_repo example/testrepo
    state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    # Fail one type of atomic rename, leaving all other storage working.
    export RECEIPT_REAL_MV RECEIPT_BLOCK_PHASE
    RECEIPT_REAL_MV=$(command -v mv)
    printf '%s\n' \
        '#!/usr/bin/env bash' \
        'if [[ "${!#}" == */workflow.json && "$#" -ge 2 ]]; then' \
        '    source_index=$(( $# - 1 ))' \
        '    if jq -e --arg phase "$RECEIPT_BLOCK_PHASE" '\''.phase == $phase'\'' "${!source_index}" >/dev/null 2>&1; then' \
        '        exit 1' \
        '    fi' \
        'fi' \
        'exec "$RECEIPT_REAL_MV" "$@"' > "$E2E_MOCK_BIN/mv"
    chmod +x "$E2E_MOCK_BIN/mv"
    RECEIPT_BLOCK_PHASE=commit_applying
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep >/dev/null 2>"$E2E_TEMP_DIR/before.stderr" || rc=$?
    assert_equals 1 "$rc" "failed intent persistence stops the workflow"
    assert_equals "$head_before" "$(git -C "$repo_dir" rev-parse HEAD)" "the executor cannot commit before a durable intent"
    RECEIPT_BLOCK_PHASE=commit_done
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/after.stderr" || rc=$?
    assert_equals 1 "$rc" "a failed success receipt retains the checkpoint"
    receipt=$(find "$state_dir/runs" -name workflow.json -type f)
    assert_equals commit_applying "$(jq -r .phase "$receipt")" "the last durable record is the applying intent"
    head_after=$(git -C "$repo_dir" rev-parse HEAD)
    assert_equals "$head_before" "$(git -C "$repo_dir" rev-parse HEAD^)" "exactly one commit executed"
    assert_equals '' "$(git -C "$repo_dir" status --porcelain)" "the successful but unconfirmed commit left a clean checkout"
    RECEIPT_BLOCK_PHASE=none
    local condition
    for condition in clean dirty; do
        if [[ "$condition" == dirty ]]; then
            printf 'independent work\n' > "$repo_dir/modified.txt"
            git -C "$repo_dir" add modified.txt
        fi
        export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/retry-$condition.calls"
        rc=0
        "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/retry-$condition.stderr" || rc=$?
        assert_equals 1 "$rc" "ambiguous intent blocks a $condition retry"
        assert_equals "$head_after" "$(git -C "$repo_dir" rev-parse HEAD)" "no commit replayed with a $condition checkout"
        assert_true "! grep -Eq -- '(--robot-(spawn|send|interrupt)|(^|[[:space:]])kill([[:space:]]|$))' \"$NTM_MOCK_ARGS_LOG\" 2>/dev/null" \
            "no agent work replayed with a $condition checkout"
    done
    assert_equals 'independent work' "$(git -C "$repo_dir" show :modified.txt)" "unrelated staged changes survive refusal"
    unset NTM_MOCK_ARGS_LOG
    e2e_cleanup
    unset RECEIPT_REAL_MV RECEIPT_BLOCK_PHASE
    log_test_pass "$test_name"
}

test_agent_sweep_resumes_confirmed_commit_publication() {
    local test_name="agent-sweep: resume publishes confirmed commits once across all receivers"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local repo_dir first second state_dir receipt base head ref rc output calls
    repo_dir=$(create_dirty_repo testrepo)
    first="$E2E_TEMP_DIR/remotes/testrepo.git"
    second="$E2E_TEMP_DIR/remotes/second.git"
    git clone --bare --quiet "$first" "$second" || return 1
    git -C "$repo_dir" remote set-url --add --push origin "$first"
    git -C "$repo_dir" remote set-url --add --push origin "$second"
    base=$(git -C "$repo_dir" rev-parse HEAD)
    ref=$(git -C "$repo_dir" symbolic-ref HEAD)
    state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    e2e_add_repo example/testrepo
    printf '\n.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
    printf '%s\n' '{"agent_sweep":{
        "pre_hook":"printf \"pre\\n\" >> .git/workflow-hooks",
        "post_hook":"printf \"post\\n\" >> .git/workflow-hooks"
    }}' > "$repo_dir/.ru-agent.json"
    printf '%s\n' '#!/bin/sh' 'printf "commit\n" >> .git/commit-hooks' > "$repo_dir/.git/hooks/pre-commit"
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$2" >> .git/push-hooks' > "$repo_dir/.git/hooks/pre-push"
    printf '#!/bin/sh\ntest -f "%s/allow-publication"\n' "$E2E_TEMP_DIR" > "$second/hooks/pre-receive"
    chmod +x "$repo_dir/.git/hooks/pre-commit" "$repo_dir/.git/hooks/pre-push" "$second/hooks/pre-receive"

    # Keep the normal fresh-response protocol, requesting publication in the
    # same real commit plan used by the other end-to-end workflow fixtures.
    export SWEEP_PUBLISH_TMUX="$E2E_PROJECT_DIR/scripts/test_bin/tmux"
    cat > "$E2E_MOCK_BIN/tmux" <<'MOCK'
#!/usr/bin/env bash
set -o pipefail
if [[ "${1:-}" == capture-pane ]]; then
    "$SWEEP_PUBLISH_TMUX" "$@" | sed 's/"push": false/"push": true/'
else
    exec "$SWEEP_PUBLISH_TMUX" "$@"
fi
MOCK
    chmod +x "$E2E_MOCK_BIN/tmux"
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --json > "$E2E_TEMP_DIR/initial.json" 2> "$E2E_TEMP_DIR/initial.stderr" || rc=$?
    assert_equals 1 "$rc" "a rejected receiver fails the original run"
    head=$(git -C "$repo_dir" rev-parse HEAD)
    receipt=$(find "$state_dir/runs" -name workflow.json -type f)
    assert_equals "$base" "$(git -C "$repo_dir" rev-parse HEAD^)" "exactly one local work commit exists"
    assert_equals "$head" "$(git -C "$first" rev-parse "$ref")" "the first receiver confirms the intended commit"
    assert_equals "$base" "$(git -C "$second" rev-parse "$ref")" "the rejected receiver retains its original history"
    assert_equals commit_publishing "$(jq -r .phase "$receipt")" "local completion is durable before any receiver changes"
    assert_equals "$head" "$(jq -r .commit_head "$receipt")" "the receipt binds the confirmed local commit"

    # Recovery must not need ntm or tmux. Any attempted planning call fails
    # and is recorded, independently of the real Git publication checks.
    export SWEEP_RETRY_AGENT_CALLS="$E2E_TEMP_DIR/retry-agent.calls"
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$*" >> "$SWEEP_RETRY_AGENT_CALLS"' 'exit 127' > "$E2E_MOCK_BIN/ntm"
    cp "$E2E_MOCK_BIN/ntm" "$E2E_MOCK_BIN/tmux"
    chmod +x "$E2E_MOCK_BIN/ntm" "$E2E_MOCK_BIN/tmux"
    calls=$(cat "$repo_dir/.git/push-hooks")
    printf 'peer staging\n' > "$repo_dir/modified.txt"
    git -C "$repo_dir" add modified.txt
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2> "$E2E_TEMP_DIR/dirty.stderr" || rc=$?
    assert_equals 1 "$rc" "peer staging prevents publication recovery"
    assert_equals 'peer staging' "$(git -C "$repo_dir" show :modified.txt)" "refusal preserves the peer index"
    assert_equals "$calls" "$(cat "$repo_dir/.git/push-hooks")" "dirty recovery starts no push"
    git -C "$repo_dir" show "$head:modified.txt" > "$repo_dir/modified.txt"
    git -C "$repo_dir" add modified.txt
    git -C "$repo_dir" remote set-url --push origin "$E2E_TEMP_DIR/changed.git" "$second"
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2> "$E2E_TEMP_DIR/destination.stderr" || rc=$?
    assert_equals 1 "$rc" "changed receiver configuration prevents recovery"
    assert_equals "$calls" "$(cat "$repo_dir/.git/push-hooks")" "retargeted recovery starts no push"
    git -C "$repo_dir" remote set-url --push origin "$second" "$E2E_TEMP_DIR/changed.git"

    # Simulate losing the terminal receipt after the remaining push succeeds.
    # Another retry must observe both remote refs, without repeating hooks.
    : > "$E2E_TEMP_DIR/allow-publication"
    export SWEEP_PUBLICATION_MV SWEEP_BLOCK_COMMIT_DONE=true
    SWEEP_PUBLICATION_MV=$(command -v mv)
    cat > "$E2E_MOCK_BIN/mv" <<'MOCK'
#!/usr/bin/env bash
if [[ "${SWEEP_BLOCK_COMMIT_DONE:-false}" == true && "${!#}" == */workflow.json && "$#" -ge 2 ]]; then
    source_index=$(( $# - 1 ))
    if jq -e '.phase == "commit_done"' "${!source_index}" >/dev/null 2>&1; then exit 1; fi
fi
exec "$SWEEP_PUBLICATION_MV" "$@"
MOCK
    chmod +x "$E2E_MOCK_BIN/mv"
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2> "$E2E_TEMP_DIR/receipt.stderr" || rc=$?
    assert_equals 1 "$rc" "lost completion receipt leaves recovery pending"
    assert_equals "$head" "$(git -C "$second" rev-parse "$ref")" "the remaining receiver has the original confirmed commit"
    assert_equals commit_publishing "$(jq -r .phase "$receipt")" "failed receipt update retains the recoverable boundary"
    assert_equals 1 "$(grep -Fxc "$first" "$repo_dir/.git/push-hooks")" "the already published receiver has one push-hook call"
    assert_equals 2 "$(grep -Fxc "$second" "$repo_dir/.git/push-hooks")" "only the rejected receiver gets one additional attempt"
    export SWEEP_BLOCK_COMMIT_DONE=false
    calls=$(cat "$repo_dir/.git/push-hooks")
    rc=0
    output=$("$E2E_RU_SCRIPT" agent-sweep --resume --json 2> "$E2E_TEMP_DIR/recovered.stderr") || rc=$?
    assert_equals 0 "$rc" "confirmed publication can finish without any agent tools"
    assert_equals "$calls" "$(cat "$repo_dir/.git/push-hooks")" "receipt repair performs no duplicate push"
    assert_equals commit "$(cat "$repo_dir/.git/commit-hooks")" "commit hooks execute exactly once"
    assert_equals $'pre\npost' "$(cat "$repo_dir/.git/workflow-hooks")" "workflow hooks each execute once around recovery"
    assert_equals "$head" "$(git -C "$repo_dir" rev-parse HEAD)" "recovery creates no replacement commit"
    assert_equals 1 "$(printf '%s' "$output" | jq -r .data.summary.succeeded)" "the final summary reports completion"
    assert_true "[[ ! -f \"$state_dir/state.json\" ]]" "successful recovery retires the checkpoint"
    assert_true "[[ ! -s \"$SWEEP_RETRY_AGENT_CALLS\" ]]" "recovery starts no agent operation"
    unset SWEEP_PUBLISH_TMUX SWEEP_RETRY_AGENT_CALLS SWEEP_PUBLICATION_MV SWEEP_BLOCK_COMMIT_DONE
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_failed_hooks_are_never_replayed() {
    local test_name="agent-sweep: ambiguous hook side effects run once"
    log_test_start "$test_name"
    local hook repo_dir count_file receipt rc
    for hook in pre_hook post_hook; do
        e2e_setup
        e2e_create_mock_ntm
        e2e_init_ru
        repo_dir=$(create_dirty_repo testrepo)
        e2e_add_repo example/testrepo
        count_file="$E2E_TEMP_DIR/$hook.calls"
        printf '\n.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
        jq -n --arg hook "$hook" --arg cmd "echo called >> '$count_file' && false" \
            '{agent_sweep:{($hook):$cmd}}' > "$repo_dir/.ru-agent.json"
        rc=0
        "$E2E_RU_SCRIPT" agent-sweep >/dev/null 2>"$E2E_TEMP_DIR/$hook.stderr" || rc=$?
        assert_equals 1 "$rc" "$hook failed after an observable side effect"
        receipt=$(find "$XDG_STATE_HOME/ru/agent-sweep/runs" -name workflow.json -type f)
        assert_equals "${hook}_applying" "$(jq -r .phase "$receipt")" "the interrupted $hook has no success receipt"
        rc=0
        "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/$hook-retry.stderr" || rc=$?
        assert_equals 1 "$rc" "ambiguous $hook requires manual recovery"
        assert_equals called "$(cat "$count_file")" "the $hook side effect ran exactly once"
        e2e_cleanup
    done
    log_test_pass "$test_name"
}

test_agent_sweep_json_dry_run() {
    local test_name="agent-sweep: json dry-run output"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    create_dirty_repo "testrepo" >/dev/null
    e2e_add_repo "example/testrepo"

    e2e_assert_ru_json "agent-sweep --dry-run --json" ".data.mode" "dry-run" "json mode is dry-run"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_single_repo_success() {
    local test_name="agent-sweep: single repo succeeds with mocks"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    create_dirty_repo "testrepo" >/dev/null
    e2e_add_repo "example/testrepo"

    e2e_assert_ru_exit 0 "agent-sweep" "agent-sweep exits 0 with mock ntm"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_preflight_rebase_in_progress() {
    local test_name="agent-sweep: preflight detects rebase in progress"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    local repo_dir
    repo_dir=$(create_dirty_repo "testrepo")
    e2e_add_repo "example/testrepo"

    mkdir -p "$repo_dir/.git/rebase-apply"

    e2e_assert_ru_exit 2 "agent-sweep --json" "preflight failure returns exit 2"

    local preflight_file="$XDG_STATE_HOME/ru/agent-sweep/preflight_results.ndjson"
    assert_true "[[ -f \"$preflight_file\" ]]" "preflight results file exists"
    assert_true "grep -q 'rebase_in_progress' \"$preflight_file\"" "rebase_in_progress recorded"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_json_run_is_one_object() {
    local test_name="agent-sweep: a real --json run prints exactly one JSON result"
    log_test_start "$test_name"

    # ntm prints "Killed session ..." on stdout when ru removes a finished
    # session (the mock prints "killed"); that used to corrupt the result,
    # so a successful sweep reported invalid_structured_output and exit 3.
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    create_dirty_repo "testrepo" >/dev/null
    e2e_add_repo "example/testrepo"

    local out exit_code=0
    out=$("$E2E_RU_SCRIPT" agent-sweep --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "real --json sweep exits 0"
    if printf '%s\n' "$out" | jq -se 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; then
        pass "stdout is exactly one JSON object"
    else
        fail "stdout is exactly one JSON object" "Got: $(printf '%s' "$out" | head -c 300)"
    fi
    assert_equals "1" "$(printf '%s\n' "$out" | jq -r '.data.summary.succeeded // empty' 2>/dev/null)" "the summary reports the successful repo"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_with_release_publishes_versioned_tag() {
    local test_name="agent-sweep --with-release: the published tag carries the planned version files and changelog"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm release_planning_timeout
    e2e_init_ru
    # tag-only never needs GitHub; any gh call fails the run loudly.
    printf '#!/usr/bin/env bash\necho "gh $*" >> "%s/gh_calls.log"\nexit 1\n' "$E2E_TEMP_DIR" > "$E2E_MOCK_BIN/gh"
    chmod +x "$E2E_MOCK_BIN/gh"
    mkdir -p "$XDG_CONFIG_HOME/ru/agent-sweep.d"
    printf 'AGENT_SWEEP_RELEASE_STRATEGY=tag-only\n' > "$XDG_CONFIG_HOME/ru/agent-sweep.d/testrepo.conf"

    local repo_dir remote_dir
    repo_dir=$(create_dirty_repo "testrepo")
    remote_dir="$E2E_TEMP_DIR/remotes/testrepo.git"
    printf '.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
    printf 'printf "pre\\n" >> .git/hook-calls\n. "$RU_SWEEP_HOOK_SELECTOR"\n' > "$repo_dir/.git/recovery-wrapper.sh"
    printf 'printf "helper\\n" >> .git/hook-calls\n' > "$repo_dir/.git/recovery-helper.sh"
    printf '%s\n' '{"agent_sweep":{
        "pre_hook":"true && . .git/recovery-wrapper.sh",
        "post_hook":". \"$RU_SWEEP_HOOK_SELECTOR\"; printf \"post\\n\" >> .git/hook-calls",
        "hook_inputs":[".git/recovery-wrapper.sh",".git/recovery-helper.sh"],
        "hook_env":["RU_SWEEP_HOOK_SELECTOR"]
    }}' > "$repo_dir/.ru-agent.json"
    export RU_SWEEP_HOOK_SELECTOR=.git/recovery-helper.sh
    printf '1.0.0\n' > "$repo_dir/VERSION"
    printf '# Changelog\n\n## v1.0.0\n\n- First\n' > "$repo_dir/CHANGELOG.md"
    printf 'test:\n\ttest "$$(cat VERSION)" = 1.1.0\n' > "$repo_dir/Makefile"
    git -C "$repo_dir" add VERSION CHANGELOG.md Makefile
    git -C "$repo_dir" commit --quiet -m "Version 1.0.0"
    git -C "$repo_dir" push --quiet origin HEAD 2>/dev/null
    e2e_add_repo "example/testrepo"

    local out exit_code=0 base committed updates
    local state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    base=$(git -C "$repo_dir" rev-parse HEAD)
    printf '#!/bin/sh\ncat >> "%s/received"\n' "$E2E_TEMP_DIR" > "$remote_dir/hooks/post-receive"
    chmod +x "$remote_dir/hooks/post-receive"
    "$E2E_RU_SCRIPT" agent-sweep --with-release --json >/dev/null 2>"$E2E_TEMP_DIR/timeout.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "release planning timeout leaves an unfinished run"
    assert_true "grep -q 'Phase 3 timed out' \"$E2E_TEMP_DIR/timeout.stderr\"" "timeout occurred during release planning"
    assert_true "! grep -q '^RU_SWEEP_RESUME_CONTEXT_JSON_BEGIN$' \"$NTM_MOCK_LAST_PROMPT\"" \
        "the original session does not need recovery context"
    committed=$(git -C "$repo_dir" rev-parse HEAD)
    assert_equals "$base" "$(git -C "$repo_dir" rev-parse HEAD^)" "exactly one work commit precedes timeout"
    assert_equals dirty "$(git -C "$repo_dir" show HEAD:modified.txt)" "commit contains the requested file"
    cp "$state_dir/state.json" "$E2E_TEMP_DIR/interrupted.json"
    export NTM_MOCK_SCENARIO=stale_release_reply
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/stale-release.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "A successful wait with a prior release answer keeps release planning pending"
    assert_equals "$committed" "$(git -C "$repo_dir" rev-parse HEAD)" "Stale release planning produces no release commit"
    assert_equals "" "$(git -C "$remote_dir" tag --list)" "No stale tag is published"
    assert_equals "$base" "$(git -C "$remote_dir" rev-parse HEAD)" "The receiver branch is untouched"
    assert_equals commit_done "$(jq -r .phase "$(find "$state_dir/runs" -name workflow.json -type f)")" "The confirmed commit receipt survives"
    export NTM_MOCK_SCENARIO=ok_with_release

    local receipt saved_receipt hooks_before receiver_before dependency_change
    receipt=$(find "$state_dir/runs" -name workflow.json -type f)
    saved_receipt=$(cat "$receipt")
    hooks_before=$(cat "$repo_dir/.git/hook-calls")
    receiver_before=$(git -C "$remote_dir" rev-parse HEAD)
    cp "$repo_dir/.git/recovery-helper.sh" "$E2E_TEMP_DIR/original-helper.sh"
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/hook-refusal-ntm.log"
    for dependency_change in file environment; do
        if [[ "$dependency_change" == file ]]; then
            printf 'printf "changed helper\\n" >> .git/hook-calls\n' > "$repo_dir/.git/recovery-helper.sh"
        else
            export RU_SWEEP_HOOK_SELECTOR=.git/different-helper.sh
        fi
        exit_code=0
        "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/hook-$dependency_change.stderr" || exit_code=$?
        assert_equals 1 "$exit_code" "$dependency_change dependency changes block release recovery"
        assert_equals "$committed" "$(git -C "$repo_dir" rev-parse HEAD)" "$dependency_change refusal preserves the confirmed commit"
        assert_equals "$receiver_before" "$(git -C "$remote_dir" rev-parse HEAD)" "$dependency_change refusal preserves the receiver"
        assert_equals "$saved_receipt" "$(cat "$receipt")" "$dependency_change refusal preserves the workflow receipt"
        assert_equals "$hooks_before" "$(cat "$repo_dir/.git/hook-calls")" "$dependency_change refusal does not replay a hook"
        assert_true "! grep -Eq 'robot-(spawn|send)=' \"$NTM_MOCK_ARGS_LOG\" 2>/dev/null" "$dependency_change refusal happens before agent work"
        assert_equals "" "$(git -C "$repo_dir" status --porcelain)" "$dependency_change refusal leaves the index and working files clean"
        cp "$E2E_TEMP_DIR/original-helper.sh" "$repo_dir/.git/recovery-helper.sh"
        export RU_SWEEP_HOOK_SELECTOR=.git/recovery-helper.sh
    done

    printf 'keep this staged\n' > "$repo_dir/unrelated"
    git -C "$repo_dir" add unrelated
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/staged.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "unrelated staging blocks release recovery"
    assert_equals 'keep this staged' "$(git -C "$repo_dir" show :unrelated)" "staged content survives"
    git -C "$repo_dir" restore --staged -- unrelated
    mv "$repo_dir/unrelated" "$E2E_TEMP_DIR/preserved"
    git -C "$repo_dir" remote set-url --push origin "$E2E_TEMP_DIR/other.git"
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/receiver.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "a changed receiver blocks continuation"
    assert_equals "$committed" "$(git -C "$repo_dir" rev-parse HEAD)" "refusal preserves the confirmed commit"
    git -C "$repo_dir" config --unset remote.origin.pushurl
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/release-resume-ntm.log"
    exit_code=0
    out=$("$E2E_RU_SCRIPT" agent-sweep --resume --json 2>"$E2E_TEMP_DIR/release.stderr") || exit_code=$?
    assert_equals "0" "$exit_code" "agent-sweep --resume completes the release"
    local resume_context
    resume_context=$(awk '/^RU_SWEEP_RESUME_CONTEXT_JSON_BEGIN$/ {copy=1; next}
        /^RU_SWEEP_RESUME_CONTEXT_JSON_END$/ {copy=0} copy' "$NTM_MOCK_LAST_PROMPT")
    receipt=$(find "$state_dir/runs" -name workflow.json -type f)
    assert_equals "$base" "$(printf '%s' "$resume_context" | jq -r .pre_run_head)" \
        "the fresh session receives the original pre-run HEAD"
    assert_equals "$base" "$(printf '%s' "$resume_context" | jq -r .pre_commit_head)" \
        "the fresh session receives the start of the committed work"
    assert_equals "$committed" "$(printf '%s' "$resume_context" | jq -r .confirmed_head)" \
        "the fresh session receives the confirmed commit HEAD"
    assert_equals "$(git -C "$repo_dir" rev-parse "$committed^{tree}")" \
        "$(printf '%s' "$resume_context" | jq -r .confirmed_tree)" "the context names the confirmed tree"
    assert_equals example/testrepo "$(printf '%s' "$resume_context" | jq -r .repo)" \
        "the context identifies the full repository specification"
    assert_equals "$(git -C "$repo_dir" symbolic-ref HEAD)" "$(printf '%s' "$resume_context" | jq -r .head_ref)" \
        "the context names the full branch ref"
    assert_equals "$receipt" "$(printf '%s' "$resume_context" | jq -r .workflow_receipt)" \
        "the fresh session can read the exact recorded commit plan"
    assert_equals modified.txt "$(jq -r '.commit_plan | fromjson | .commits[0].files[0]' "$receipt")" \
        "the referenced receipt retains the completed commit plan"
    assert_true "grep -q 'read-only' \"$NTM_MOCK_LAST_PROMPT\" && grep -q 'AGENTS.md' \"$NTM_MOCK_LAST_PROMPT\"" \
        "the fresh session receives project orientation with a read-only boundary"
    assert_true "grep -q 'Do not rerun' \"$NTM_MOCK_LAST_PROMPT\"" \
        "the continuation prompt prohibits repeating completed side effects"
    assert_equals 1 "$(grep -c '^--robot-send=' "$NTM_MOCK_ARGS_LOG")" \
        "recovery sends only the release planning prompt"
    assert_equals "$committed" "$(git -C "$repo_dir" rev-parse 'v1.1.0^')" "release directly follows the original work commit"
    assert_equals "1.1.0" "$(git -C "$repo_dir" show v1.1.0:VERSION 2>/dev/null)" "The tag's VERSION is the planned release"
    assert_equals "## v1.1.0" "$(git -C "$repo_dir" show v1.1.0:CHANGELOG.md 2>/dev/null | grep -m1 '^## ')" "The tag's changelog leads with the planned entry"
    assert_equals "dirty" "$(git -C "$repo_dir" show v1.1.0:modified.txt 2>/dev/null)" "The swept commit is part of the release"
    assert_equals "$(git -C "$repo_dir" rev-parse v1.1.0 2>/dev/null)" "$(git -C "$remote_dir" rev-parse --verify --quiet refs/tags/v1.1.0)" "The receiver has the annotated tag"
    assert_equals "$(git -C "$repo_dir" rev-parse 'v1.1.0^{commit}' 2>/dev/null)" "$(git -C "$remote_dir" rev-parse --verify --quiet HEAD)" "The receiver's branch is the release commit"
    assert_true "[[ ! -s \"$E2E_TEMP_DIR/gh_calls.log\" ]]" "tag-only never calls gh"
    assert_equals "1" "$(printf '%s\n' "$out" | jq -r '.data.summary.succeeded // empty' 2>/dev/null)" "The summary reports the released repo"
    assert_equals 1 "$(grep -c '^pre$' "$repo_dir/.git/hook-calls")" "restoring dependencies does not repeat the confirmed pre-hook"
    assert_equals 1 "$(grep -c '^post$' "$repo_dir/.git/hook-calls")" "the post-hook runs once after the resumed release"
    assert_equals 2 "$(grep -c '^helper$' "$repo_dir/.git/hook-calls")" "both hooks receive the bound selector and helper"

    # Restore the interrupted checkpoint and suppress the terminal success,
    # simulating interruption between workflow completion and journal append.
    updates=$(cat "$E2E_TEMP_DIR/received")
    cp "$E2E_TEMP_DIR/interrupted.json" "$state_dir/state.json"
    jq -c 'select(.type != "summary" or .status != "success")' "$state_dir/results.ndjson" > "$E2E_TEMP_DIR/lost-summary"
    cp "$E2E_TEMP_DIR/lost-summary" "$state_dir/results.ndjson"
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/repair-ntm.log"
    exit_code=0
    out=$("$E2E_RU_SCRIPT" agent-sweep --resume --json 2>"$E2E_TEMP_DIR/repaired.stderr") || exit_code=$?
    assert_equals 0 "$exit_code" "durable completion restores a missing summary"
    assert_equals 1 "$(printf '%s' "$out" | jq -r '.data.summary.succeeded')" "repair reports the completed target"
    assert_true "! grep -Eq 'spawn|send' \"$NTM_MOCK_ARGS_LOG\" 2>/dev/null" "repair never starts or prompts an agent"
    assert_equals "$updates" "$(cat "$E2E_TEMP_DIR/received")" "journal repair leaves receiver updates unchanged"
    unset NTM_MOCK_ARGS_LOG RU_SWEEP_HOOK_SELECTOR

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_fresh_execution_retains_original_binding() {
    local test_name="agent-sweep: fresh release and post-hook execution retain the original policy and receiver"
    log_test_start "$test_name"

    local change repo_dir remote_dir other_remote base committed receipt exit_code out
    local -a args=()
    for change in receiver policy post_hook; do
        e2e_setup
        e2e_create_mock_ntm ok_with_release
        e2e_init_ru
        mkdir -p "$XDG_CONFIG_HOME/ru/agent-sweep.d"
        printf 'AGENT_SWEEP_RELEASE_STRATEGY=tag-only\n' > "$XDG_CONFIG_HOME/ru/agent-sweep.d/testrepo.conf"
        repo_dir=$(create_dirty_repo testrepo)
        remote_dir="$E2E_TEMP_DIR/remotes/testrepo.git"
        other_remote="$E2E_TEMP_DIR/remotes/other.git"
        printf '1.0.0\n' > "$repo_dir/VERSION"
        printf '# Changelog\n\n## v1.0.0\n\n- First\n' > "$repo_dir/CHANGELOG.md"
        printf 'test:\n\ttest "$$(cat VERSION)" = 1.1.0\n' > "$repo_dir/Makefile"
        git -C "$repo_dir" add VERSION CHANGELOG.md Makefile
        git -C "$repo_dir" commit --quiet -m 'Version 1.0.0'
        git -C "$repo_dir" push --quiet origin HEAD 2>/dev/null
        git clone --quiet --bare "$remote_dir" "$other_remote"
        base=$(git -C "$repo_dir" rev-parse HEAD)
        printf '.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
        printf '%s\n' '{"agent_sweep":{"post_hook":"bash .git/post-hook.sh"}}' > "$repo_dir/.ru-agent.json"
        printf 'printf "original\\n" > .git/post-hook-ran\n' > "$repo_dir/.git/post-hook.sh"
        printf 'printf "changed\\n" > .git/post-hook-ran\n' > "$repo_dir/.git/changed-post-hook.sh"
        cp "$repo_dir/.git/post-hook.sh" "$E2E_TEMP_DIR/original-post-hook.sh"
        e2e_add_repo example/testrepo
        args=()
        export NTM_MOCK_REPO="$repo_dir"
        if [[ "$change" == post_hook ]]; then
            # A real Git hook changes the later post-hook after the work commit.
            printf '#!/bin/sh\ncp .git/changed-post-hook.sh .git/post-hook.sh\n' > "$repo_dir/.git/hooks/post-commit"
            chmod +x "$repo_dir/.git/hooks/post-commit"
        else
            args=(--with-release)
            export NTM_MOCK_PHASE3_MUTATION="$change" NTM_MOCK_PHASE3_RECEIVER="$other_remote"
        fi

        exit_code=0
        "$E2E_RU_SCRIPT" agent-sweep "${args[@]}" --json >"$E2E_TEMP_DIR/refused.json" 2>"$E2E_TEMP_DIR/refused.stderr" || exit_code=$?
        assert_equals 1 "$exit_code" "$change cannot authorize the next fresh workflow phase"
        committed=$(git -C "$repo_dir" rev-parse HEAD)
        assert_equals "$base" "$(git -C "$repo_dir" rev-parse HEAD^)" "$change preserves exactly the confirmed work commit"
        assert_equals dirty "$(git -C "$repo_dir" show HEAD:modified.txt)" "$change preserves the requested work"
        receipt=$(find "$XDG_STATE_HOME/ru/agent-sweep/runs" -name workflow.json -type f)
        assert_equals commit_done "$(jq -r .phase "$receipt")" "$change remains recoverable at the confirmed commit"
        assert_equals "$base" "$(git -C "$remote_dir" rev-parse HEAD)" "$change leaves the original receiver unchanged"
        assert_equals "$base" "$(git -C "$other_remote" rev-parse HEAD)" "$change leaves the alternate receiver unchanged"
        assert_true "! git -C \"$repo_dir\" rev-parse --verify --quiet refs/tags/v1.1.0" "$change creates no release tag"
        assert_equals 1.0.0 "$(cat "$repo_dir/VERSION")" "$change does not edit release files"
        assert_equals "" "$(git -C "$repo_dir" status --porcelain)" "$change leaves the index and worktree clean"
        assert_true "[[ ! -e \"$repo_dir/.git/post-hook-ran\" ]]" "$change does not run the changed post-hook"
        if [[ "$change" != post_hook ]]; then
            assert_equals "$change" "$(cat "$NTM_MOCK_STATE_FILE.phase3-mutation")" "$change happened during real phase-3 prompt delivery"
        fi

        cp "$E2E_TEMP_DIR/original-post-hook.sh" "$repo_dir/.git/post-hook.sh"
        if [[ "$change" == receiver ]]; then
            git -C "$repo_dir" config --unset remote.origin.pushurl
        fi
        unset NTM_MOCK_PHASE3_MUTATION NTM_MOCK_PHASE3_RECEIVER
        exit_code=0
        out=$("$E2E_RU_SCRIPT" agent-sweep --resume --json 2>"$E2E_TEMP_DIR/resumed.stderr") || exit_code=$?
        assert_equals 0 "$exit_code" "$change resumes after restoring the original binding"
        assert_equals 1 "$(printf '%s' "$out" | jq -r .data.summary.succeeded)" "$change reports the completed original workflow"
        assert_equals original "$(cat "$repo_dir/.git/post-hook-ran")" "$change runs only the restored post-hook"
        if [[ "$change" == post_hook ]]; then
            assert_equals "$committed" "$(git -C "$repo_dir" rev-parse HEAD)" "post-hook recovery does not repeat a commit"
        else
            assert_equals "$committed" "$(git -C "$repo_dir" rev-parse 'v1.1.0^')" "$change releases exactly the confirmed work"
            assert_equals "$(git -C "$repo_dir" rev-parse HEAD)" "$(git -C "$remote_dir" rev-parse HEAD)" "$change publishes to the restored original receiver"
            assert_equals "$base" "$(git -C "$other_remote" rev-parse HEAD)" "$change never publishes to the alternate receiver"
        fi
        unset NTM_MOCK_REPO
        e2e_cleanup
    done
    log_test_pass "$test_name"
}

# The README's documented agent-sweep flags, run through the full CLI. Globs
# are passed as quoted arguments, never word-split by this shell.
test_agent_sweep_repos_glob_selects_matching() {
    local test_name="agent-sweep: --repos glob selects only matching repos"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    create_dirty_repo "demo-app" >/dev/null
    create_dirty_repo "other" >/dev/null
    e2e_add_repo "example/demo-app"
    e2e_add_repo "example/other"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" agent-sweep --dry-run '--repos=demo*' 2>&1) || exit_code=$?
    assert_equals "0" "$exit_code" "glob dry-run exits 0"
    assert_contains "$output" "demo-app" "glob demo* selects demo-app"
    assert_not_contains "$output" "- other" "glob demo* leaves other out"

    exit_code=0
    output=$("$E2E_RU_SCRIPT" agent-sweep --dry-run --repos=other 2>&1) || exit_code=$?
    assert_contains "$output" "other" "plain text still selects by substring"
    assert_not_contains "$output" "demo-app" "plain text other leaves demo-app out"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_parallel_flags_reach_sweep() {
    local test_name="agent-sweep: -j4 and -j 3 set the sweep's parallelism"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    create_dirty_repo "testrepo" >/dev/null
    e2e_add_repo "example/testrepo"

    e2e_assert_ru_stderr_contains "agent-sweep --dry-run -j4" "up to 4 agents in parallel" "-j4 reaches agent-sweep"
    e2e_assert_ru_stderr_contains "agent-sweep --dry-run -j 3" "up to 3 agents in parallel" "-j 3 reaches agent-sweep"
    e2e_assert_ru_stderr_contains "-j2 agent-sweep --dry-run" "up to 2 agents in parallel" "-j2 before the command reaches agent-sweep"
    e2e_assert_ru_stderr_contains "agent-sweep --dry-run" "up to 1 agents in parallel" "default is one agent"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_show_denylist() {
    local test_name="agent-sweep: --show-denylist lists patterns without expanding them"
    log_test_start "$test_name"

    e2e_setup
    e2e_init_ru

    # A file that the extra pattern would expand to if it were globbed
    touch "$E2E_TEMP_DIR/leak.custom"

    local output exit_code=0
    output=$(cd "$E2E_TEMP_DIR" && AGENT_SWEEP_DENYLIST_EXTRA='*.custom internal_docs/*' \
        "$E2E_RU_SCRIPT" agent-sweep --show-denylist 2>/dev/null) || exit_code=$?

    assert_equals "0" "$exit_code" "--show-denylist exits 0"
    assert_contains "$output" ".env" "default patterns are listed"
    assert_contains "$output" "*.pem" "default glob patterns are listed verbatim"
    assert_contains "$output" "*.custom" "extra pattern is listed verbatim"
    assert_contains "$output" "internal_docs/*" "second extra pattern is listed"
    assert_not_contains "$output" "leak.custom" "extra pattern is not expanded against files"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_debug_flag() {
    local test_name="agent-sweep: --debug and -d enable debug output"
    log_test_start "$test_name"

    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    create_dirty_repo "testrepo" >/dev/null
    e2e_add_repo "example/testrepo"

    e2e_assert_ru_exit 0 "agent-sweep --debug --dry-run" "--debug is accepted"
    e2e_assert_ru_stderr_contains "agent-sweep --debug --dry-run" "[DEBUG]" "--debug prints debug lines"
    e2e_assert_ru_stderr_contains "agent-sweep -d --dry-run" "[DEBUG]" "-d prints debug lines"

    e2e_cleanup
    log_test_pass "$test_name"
}

# ai-sync uses the same dirty-repo selection. Agent and multiplexer tools are
# replaced by stubs that record any call, so a regression that ignores
# --dry-run cannot start a real AI session from this test.
stub_agent_tools() {
    local tool
    for tool in claude codex gemini ntm tmux; do
        printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/agent_calls.log"\nexit 1\n' \
            "$tool" "$E2E_TEMP_DIR" > "$E2E_MOCK_BIN/$tool"
        chmod +x "$E2E_MOCK_BIN/$tool"
    done
}

test_ai_sync_leading_dry_run_is_a_dry_run() {
    local test_name="ai-sync: --dry-run before the command is still a dry run"
    log_test_start "$test_name"

    e2e_setup
    e2e_init_ru
    stub_agent_tools

    local repo_dir head_before
    repo_dir=$(create_dirty_repo "testrepo")
    e2e_add_repo "example/testrepo"
    head_before=$(git -C "$repo_dir" rev-parse HEAD)

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" --dry-run ai-sync 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "ru --dry-run ai-sync exits 0"
    assert_contains "$output" "Dry run - would process" "ru --dry-run ai-sync only previews"
    assert_not_contains "$output" "Processing:" "no repository is processed"
    assert_equals "$head_before" "$(git -C "$repo_dir" rev-parse HEAD)" "repository HEAD is unchanged"
    assert_true "[[ ! -s \"$E2E_TEMP_DIR/agent_calls.log\" ]]" "no agent or tmux tool was called"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_ai_sync_include_exclude_globs() {
    local test_name="ai-sync: --include/--exclude globs match repo names"
    log_test_start "$test_name"

    e2e_setup
    e2e_init_ru
    stub_agent_tools

    create_dirty_repo "demo-app" >/dev/null
    create_dirty_repo "other" >/dev/null
    e2e_add_repo "example/demo-app"
    e2e_add_repo "example/other"

    local output
    output=$("$E2E_RU_SCRIPT" ai-sync --dry-run '--exclude=demo*' 2>&1)
    assert_contains "$output" "other" "--exclude=demo* keeps other"
    assert_not_contains "$output" "demo-app" "--exclude=demo* drops demo-app"

    output=$("$E2E_RU_SCRIPT" ai-sync --dry-run '--include=demo*' 2>&1)
    assert_contains "$output" "demo-app" "--include=demo* keeps demo-app"
    assert_not_contains "$output" "  other" "--include=demo* drops other"

    output=$("$E2E_RU_SCRIPT" ai-sync --dry-run --include=other 2>&1)
    assert_contains "$output" "other" "plain --include still matches by substring"
    assert_not_contains "$output" "demo-app" "plain --include=other drops demo-app"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_show_denylist_json_and_space_repos() {
    local test_name="agent-sweep: --show-denylist --json emits schema envelope and --repos space form works"
    log_test_start "$test_name"

    e2e_setup
    e2e_init_ru
    create_dirty_repo "demo-one" >/dev/null
    create_dirty_repo "other-two" >/dev/null
    e2e_add_repo "example/demo-one"
    e2e_add_repo "example/other-two"

    local out exit_code=0
    out=$("$E2E_RU_SCRIPT" agent-sweep --show-denylist --json 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "ru agent-sweep --show-denylist --json exits 0"
    assert_equals "1" "$(printf '%s\n' "$out" | jq -s 'length' 2>/dev/null)" "show-denylist --json emits one JSON document"
    assert_equals "denylist 0" "$(printf '%s\n' "$out" | jq -r '"\(.data.mode) \(._meta.exit_code)"' 2>/dev/null)" \
        "show-denylist --json carries mode=denylist and exit_code=0"
    assert_equals "true" "$(printf '%s\n' "$out" | jq -r '(.data.patterns | index("*.pem")) != null' 2>/dev/null)" \
        "show-denylist --json includes default *.pem pattern"

    local lead_out=""
    exit_code=0
    lead_out=$("$E2E_RU_SCRIPT" --show-denylist agent-sweep 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "ru --show-denylist agent-sweep exits 0"
    assert_contains "$lead_out" "*.pem" "leading --show-denylist lists *.pem"

    local eq_out space_out
    exit_code=0
    eq_out=$("$E2E_RU_SCRIPT" agent-sweep --dry-run --json '--repos=demo*' 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "agent-sweep --repos=demo* exits 0"
    exit_code=0
    space_out=$("$E2E_RU_SCRIPT" agent-sweep --dry-run --json --repos 'demo*' 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "agent-sweep --repos demo* space form exits 0"
    assert_equals "$(printf '%s\n' "$eq_out" | jq -c '.data')" "$(printf '%s\n' "$space_out" | jq -c '.data')" \
        "agent-sweep --repos space form selects identical repos as equals form"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_resume_retries_only_failed_targets() {
    local test_name="agent-sweep: resume retries failures from the original work set"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru

    local done_repo retry_repo unexpected_repo
    done_repo=$(create_dirty_repo 'done')
    retry_repo=$(create_dirty_repo retry)
    e2e_add_repo example/done
    e2e_add_repo example/retry
    # A preflight failure is retryable before any hook has been attempted.
    git -C "$retry_repo" config user.name ""

    local output exit_code=0 state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    output=$("$E2E_RU_SCRIPT" agent-sweep --execution-mode=apply --secret-scan=warn --json 2>"$E2E_TEMP_DIR/first.stderr") || exit_code=$?
    assert_equals 2 "$exit_code" "the failed preflight returns a partial failure"
    assert_equals interrupted "$(jq -r .status "$state_dir/state.json")" "normal failure leaves a resumable checkpoint"
    assert_equals '["example/done"]' "$(jq -c .repos_completed "$state_dir/state.json")" "only the successful target is complete"
    local run_id done_head journal_before journal_lines
    run_id=$(jq -r .run_id "$state_dir/state.json")
    done_head=$(git -C "$done_repo" rev-parse HEAD)
    journal_before=$(cat "$state_dir/results.ndjson")
    journal_lines=$(wc -l < "$state_dir/results.ndjson")

    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume --execution-mode=plan >/dev/null 2>"$E2E_TEMP_DIR/mismatch.stderr" || exit_code=$?
    assert_equals 4 "$exit_code" "resume rejects a changed execution policy"
    assert_equals "$journal_before" "$(cat "$state_dir/results.ndjson")" "a rejected resume leaves the journal unchanged"

    # Completed entries still belong to the original scope. Turning one into
    # an alias of the pending checkout must be caught before any agent call.
    mv "$done_repo" "$E2E_TEMP_DIR/completed-checkout"
    ln -s "$retry_repo" "$done_repo"
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/resume-alias-agent-calls.log"
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/resume-alias.stderr" || exit_code=$?
    assert_equals 4 "$exit_code" "resume checks completed targets for newly ambiguous aliases"
    assert_true "grep -q 'same checkout' \"$E2E_TEMP_DIR/resume-alias.stderr\"" "resume identifies the original scope collision"
    assert_true "[[ ! -s \"$NTM_MOCK_ARGS_LOG\" ]]" "resume rejects the alias before checking or starting NTM"
    assert_equals "$journal_before" "$(cat "$state_dir/results.ndjson")" "scope rejection preserves all previous outcomes"
    unset NTM_MOCK_ARGS_LOG
    mv "$done_repo" "$E2E_TEMP_DIR/completed-alias"
    mv "$E2E_TEMP_DIR/completed-checkout" "$done_repo"

    # Replacing a completed checkout must not inherit its success, and a
    # preflight failure has no per-workflow receipt to protect its retry.
    local target original held before_state replacement_head
    before_state=$(cat "$state_dir/state.json")
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/replacement-agent-calls"
    for target in "done" retry; do
        original="$RU_PROJECTS_DIR/$target"
        held="$E2E_TEMP_DIR/held-$target"
        mv "$original" "$held"
        git clone --quiet --no-hardlinks "$held" "$original" || return 1
        git -C "$original" remote set-url origin "https://github.com/example/$target.git"
        git -C "$original" config "url.$E2E_TEMP_DIR/remotes/$target.git.insteadOf" "https://github.com/example/$target.git"
        git -C "$original" config user.name "Replacement Owner"
        git -C "$original" config user.email replacement@example.test
        printf '%s\n' "separate working copy" > "$original/modified.txt"
        replacement_head=$(git -C "$original" rev-parse HEAD)
        exit_code=0
        "$E2E_RU_SCRIPT" agent-sweep --resume --dry-run > /dev/null 2>"$E2E_TEMP_DIR/$target-preview.stderr" || exit_code=$?
        assert_equals 4 "$exit_code" "$target same-origin replacement is rejected during preview"
        exit_code=0
        "$E2E_RU_SCRIPT" agent-sweep --resume > /dev/null 2>"$E2E_TEMP_DIR/$target-resume.stderr" || exit_code=$?
        assert_equals 4 "$exit_code" "$target same-origin replacement cannot inherit the checkpoint"
        assert_contains "$(cat "$E2E_TEMP_DIR/$target-resume.stderr")" "checkout changed for example/$target" "refusal identifies the replaced checkout"
        assert_equals "$replacement_head" "$(git -C "$original" rev-parse HEAD)" "replacement HEAD is unchanged"
        assert_equals "separate working copy" "$(cat "$original/modified.txt")" "replacement work remains intact"
        assert_equals "$before_state" "$(cat "$state_dir/state.json")" "replacement leaves the checkpoint unmodified"
        assert_equals "$journal_before" "$(cat "$state_dir/results.ndjson")" "replacement leaves the journal unmodified"
        assert_true "[[ ! -s \"$NTM_MOCK_ARGS_LOG\" ]]" "no agent starts in either checkout"
        mv "$original" "$E2E_TEMP_DIR/replacement-$target"
        mv "$held" "$original"
    done
    unset NTM_MOCK_ARGS_LOG

    # The live config now names a different dirty repo. Resume must use the
    # original saved targets and restore apply/warn without requiring flags.
    unexpected_repo=$(create_dirty_repo unexpected)
    printf 'example/unexpected\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    git -C "$retry_repo" config user.name "Test User"
    exit_code=0
    output=$("$E2E_RU_SCRIPT" agent-sweep --resume --json 2>"$E2E_TEMP_DIR/resume.stderr") || exit_code=$?
    assert_equals 0 "$exit_code" "the failed target succeeds on resume"
    assert_equals "$run_id" "$(printf '%s\n' "$output" | jq -r .data.run_id)" "resume keeps the run identity"
    assert_equals "$done_head" "$(git -C "$done_repo" rev-parse HEAD)" "the successful repository is not committed again"
    assert_equals dirty "$(git -C "$retry_repo" show HEAD:modified.txt 2>/dev/null)" "the original failed target is committed"
    assert_equals 1 "$(git -C "$unexpected_repo" rev-list --count HEAD)" "newly configured work is outside the resumed scope"
    assert_equals "$journal_before" "$(head -n "$journal_lines" "$state_dir/results.ndjson")" "all prior journal bytes survive the retry"
    assert_equals 1 "$(jq -s '[.[] | select(.type == "header")] | length' "$state_dir/results.ndjson")" "resume does not create a second header"
    assert_equals 3 "$(jq -s '[.[] | select(.type == "summary")] | length' "$state_dir/results.ndjson")" "both attempts remain in history"
    assert_equals '2 2 0' "$(printf '%s\n' "$output" | jq -r '.data.summary | "\(.total) \(.succeeded) \(.failed)"')" "summary uses each target's latest result"
    assert_true "[[ ! -f \"$state_dir/state.json\" ]]" "checkpoint is removed only after all targets succeed"

    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_rechecks_checkout_after_planning() {
    local test_name="agent-sweep: a copied checkout cannot inherit a live commit plan"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local repo_dir before state_dir rc=0
    repo_dir=$(create_dirty_repo testrepo)
    before=$(git -C "$repo_dir" rev-parse HEAD)
    state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    e2e_add_repo example/testrepo
    export SWEEP_TEST_CHECKOUT="$repo_dir" SWEEP_TEST_HELD="$E2E_TEMP_DIR/original"
    export SWEEP_TEST_TMUX="$E2E_PROJECT_DIR/scripts/test_bin/tmux"
    cat > "$E2E_MOCK_BIN/tmux" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == capture-pane && ! -e "$SWEEP_TEST_HELD" ]] &&
   grep -q '^RU_SWEEP_REPLY_ID=' "$NTM_MOCK_LAST_PROMPT" 2>/dev/null; then
    # Copy the .git directory too: HEAD, branch, remote and backup ref all
    # still match, but this worktree and its index belong to a different copy.
    mv "$SWEEP_TEST_CHECKOUT" "$SWEEP_TEST_HELD" || exit 1
    cp -R "$SWEEP_TEST_HELD" "$SWEEP_TEST_CHECKOUT" || exit 1
    printf 'replacement bytes\n' > "$SWEEP_TEST_CHECKOUT/modified.txt"
fi
exec "$SWEEP_TEST_TMUX" "$@"
MOCK
    chmod +x "$E2E_MOCK_BIN/tmux"
    "$E2E_RU_SCRIPT" agent-sweep > /dev/null 2>"$E2E_TEMP_DIR/swapped.stderr" || rc=$?
    assert_equals 1 "$rc" "a replacement between planning and application fails the workflow"
    assert_contains "$(cat "$E2E_TEMP_DIR/swapped.stderr")" "checkout changed for example/testrepo" "refusal identifies the replacement"
    assert_equals "$before" "$(git -C "$repo_dir" rev-parse HEAD)" "the copied checkout receives no commit"
    assert_equals "$before" "$(git -C "$SWEEP_TEST_HELD" rev-parse HEAD)" "the original checkout receives no commit"
    assert_equals 'replacement bytes' "$(cat "$repo_dir/modified.txt")" "the replacement keeps its own work"
    assert_equals dirty "$(cat "$SWEEP_TEST_HELD/modified.txt")" "the original keeps its approved work"
    assert_equals interrupted "$(jq -r .status "$state_dir/state.json")" "the original checkpoint remains resumable"

    mv "$repo_dir" "$E2E_TEMP_DIR/rejected-copy"
    mv "$SWEEP_TEST_HELD" "$repo_dir"
    cp "$SWEEP_TEST_TMUX" "$E2E_MOCK_BIN/tmux"
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/restored.stderr" || rc=$?
    assert_equals 0 "$rc" "the restored original can resume"
    assert_equals dirty "$(git -C "$repo_dir" show HEAD:modified.txt 2>/dev/null)" "only the original work is committed"
    unset SWEEP_TEST_CHECKOUT SWEEP_TEST_HELD SWEEP_TEST_TMUX
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_skipped_target_remains_pending() {
    local test_name="agent-sweep: skipped work retains its checkpoint until successful retry"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local repo_dir
    repo_dir=$(create_dirty_repo testrepo)
    e2e_add_repo example/testrepo
    printf '\n.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
    printf '{"agent_sweep":{"enabled":false}}\n' > "$repo_dir/.ru-agent.json"
    local state_dir="$XDG_STATE_HOME/ru/agent-sweep" exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep >/dev/null 2>"$E2E_TEMP_DIR/skipped.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "a skipped-only run cannot report complete success"
    assert_equals '[]' "$(jq -c .repos_completed "$state_dir/state.json")" "skips never become durable successes"
    assert_equals interrupted "$(jq -r .status "$state_dir/state.json")" "the skipped target retains its checkpoint"
    # Older checkpoints had no directory identities. Preserve their existing
    # workflow-receipt recovery when the previously disabled repo is enabled.
    jq 'del(.options.checkout_ids)' "$state_dir/state.json" > "$E2E_TEMP_DIR/legacy-state.json" || return 1
    mv "$E2E_TEMP_DIR/legacy-state.json" "$state_dir/state.json"
    printf '{"agent_sweep":{"enabled":true}}\n' > "$repo_dir/.ru-agent.json"
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/retry.stderr" || exit_code=$?
    assert_equals 0 "$exit_code" "enabling the pending target permits retry"
    assert_true "[[ ! -f \"$state_dir/state.json\" ]]" "successful retry finishes the run"
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_clean_pending_requires_recovery() {
    local test_name="agent-sweep: clean pending work is preserved without replaying commits"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local repo_dir
    repo_dir=$(create_dirty_repo testrepo)
    e2e_add_repo example/testrepo
    printf '\n.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
    printf '{"agent_sweep":{"post_hook":"false"}}\n' > "$repo_dir/.ru-agent.json"
    local state_dir="$XDG_STATE_HOME/ru/agent-sweep" exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep >/dev/null 2>"$E2E_TEMP_DIR/posthook.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "failure after commit keeps the run unfinished"
    local run_id committed_head
    run_id=$(jq -r .run_id "$state_dir/state.json")
    committed_head=$(git -C "$repo_dir" rev-parse HEAD)
    assert_equals '' "$(git -C "$repo_dir" status --porcelain)" "the pending repository is clean after its commit"
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/clean-resume.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "resume refuses ambiguous clean work instead of dropping it"
    assert_equals "$committed_head" "$(git -C "$repo_dir" rev-parse HEAD)" "resume does not duplicate the existing commit"
    assert_equals "$run_id" "$(jq -r .run_id "$state_dir/state.json")" "the pending checkpoint remains available"
    assert_true "grep -q 'post_hook_applying' \"$E2E_TEMP_DIR/clean-resume.stderr\"" "the diagnostic identifies the ambiguous hook"
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --restart >/dev/null 2>"$E2E_TEMP_DIR/restart.stderr" || exit_code=$?
    assert_equals 0 "$exit_code" "explicit restart retires an old run even when no dirty work remains"
    assert_true "[[ ! -f \"$state_dir/state.json\" ]]" "restart clears the old active checkpoint"
    assert_equals "$run_id" "$(jq -r .run_id "$state_dir/runs/$run_id/state.json")" "restart archives the old checkpoint for inspection"
    assert_true "[[ -s \"$state_dir/runs/$run_id/results.ndjson\" ]]" "restart preserves the old journal"
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_preview_needs_no_agent_tools() {
    local test_name="agent-sweep: leading dry-run never calls agent tools"
    log_test_start "$test_name"
    e2e_setup
    e2e_init_ru
    stub_agent_tools
    local repo_dir head_before output exit_code=0
    repo_dir=$(create_dirty_repo testrepo)
    e2e_add_repo example/testrepo
    head_before=$(git -C "$repo_dir" rev-parse HEAD)
    output=$("$E2E_RU_SCRIPT" --dry-run agent-sweep --json 2>"$E2E_TEMP_DIR/preview.stderr") || exit_code=$?
    assert_equals 0 "$exit_code" "leading dry-run works without usable NTM or tmux"
    assert_equals dry-run "$(printf '%s\n' "$output" | jq -r .data.mode)" "the full CLI reports preview mode"
    assert_true "[[ ! -s \"$E2E_TEMP_DIR/agent_calls.log\" ]]" "preview never invokes agent tools"
    assert_equals "$head_before" "$(git -C "$repo_dir" rev-parse HEAD)" "preview preserves HEAD"
    assert_true "[[ ! -f \"$XDG_STATE_HOME/ru/agent-sweep/state.json\" ]]" "preview creates no run checkpoint"
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep >/dev/null 2>"$E2E_TEMP_DIR/execution.stderr" || exit_code=$?
    assert_equals 3 "$exit_code" "actual execution still refuses unavailable NTM"
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_interrupt_drains_parallel_hooks() {
    local test_name="agent-sweep: interrupt drains active workers before releasing the lock"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    local name repo_dir
    for name in active-a active-b pending; do
        repo_dir=$(create_dirty_repo "$name")
        e2e_add_repo "example/$name"
        printf '\n.ru-agent.json\n' >> "$repo_dir/.git/info/exclude"
        jq -cn --arg hook "bash $E2E_TEMP_DIR/hold-hook.sh" '{agent_sweep:{pre_hook:$hook}}' > "$repo_dir/.ru-agent.json"
    done
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$PWD" >> "%s/started"\nlimit=$((SECONDS + 15))\nwhile [[ ! -f "%s/release-hooks" && $SECONDS -lt $limit ]]; do sleep 0.05; done\nprintf "%%s\\n" "$PWD" >> "%s/finished"\n' \
        "$E2E_TEMP_DIR" "$E2E_TEMP_DIR" "$E2E_TEMP_DIR" > "$E2E_TEMP_DIR/hold-hook.sh"
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/ntm-calls.log"
    "$E2E_RU_SCRIPT" agent-sweep -j2 --keep-sessions >"$E2E_TEMP_DIR/interrupt.stdout" 2>"$E2E_TEMP_DIR/interrupt.stderr" &
    local sweep_pid=$! ready=false i
    for ((i=0; i<200; i++)); do
        if [[ -f "$E2E_TEMP_DIR/started" ]] && [[ $(wc -l < "$E2E_TEMP_DIR/started") -ge 2 ]]; then
            ready=true
            break
        fi
        kill -0 "$sweep_pid" 2>/dev/null || break
        sleep 0.05
    done
    assert_equals true "$ready" "two real worker hooks reached the controlled barrier"
    kill -TERM "$sweep_pid" 2>/dev/null || true
    sleep 0.1
    local state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    assert_true "kill -0 $sweep_pid 2>/dev/null" "the interrupted parent waits for in-flight hooks"
    assert_true "[[ -d \"$state_dir/instance.lock\" ]]" "the instance lock remains held during worker drain"
    touch "$E2E_TEMP_DIR/release-hooks"
    local exit_code=0
    wait "$sweep_pid" || exit_code=$?
    assert_equals 5 "$exit_code" "the drained interrupt returns exit 5"
    assert_equals 2 "$(wc -l < "$E2E_TEMP_DIR/finished")" "both external hook processes finish before exit"
    assert_equals 2 "$(wc -l < "$E2E_TEMP_DIR/started")" "cancellation does not dequeue the third repository"
    assert_equals interrupted "$(jq -r .status "$state_dir/state.json")" "interrupt retains the checkpoint"
    assert_equals 3 "$(jq '.repos | length' "$state_dir/state.json")" "checkpoint retains the original complete work set"
    assert_true "[[ ! -d \"$state_dir/instance.lock\" ]]" "the lock is released after workers finish"
    assert_true "! grep -qE '(^spawn|--robot-spawn|--robot-send)' \"$NTM_MOCK_ARGS_LOG\"" "cancelled hooks never proceed into new agent phases"
    unset NTM_MOCK_ARGS_LOG
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_parallel_checkout_identities() {
    local test_name="agent-sweep: parallel sessions and artifacts identify the actual checkout"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    "$E2E_RU_SCRIPT" config --set LAYOUT=owner-repo >/dev/null 2>&1
    local spec repo_dir
    local -a specs=(alice/shared bob/shared alice/demo-one alice/demo_one)
    for spec in "${specs[@]}"; do
        repo_dir=$(create_dirty_repo "$spec")
        git -C "$repo_dir" commit --quiet --allow-empty -m "fixture $spec"
        git -C "$repo_dir" push --quiet origin HEAD 2>/dev/null
        e2e_add_repo "$spec"
    done
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/ntm-calls.log"
    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" agent-sweep -j2 --json 2>"$E2E_TEMP_DIR/identity.stderr") || exit_code=$?
    assert_equals 0 "$exit_code" "all independent checkouts succeed in parallel"
    assert_equals 4 "$(printf '%s\n' "$output" | jq '.data.repos | map(.session) | unique | length')" "equal and punctuation-normalized names have distinct sessions"
    assert_equals 4 "$(sed -n 's/^--robot-spawn=\([^ ]*\).*/\1/p' "$NTM_MOCK_ARGS_LOG" | sort -u | wc -l | tr -d ' ')" "NTM receives four distinct spawn identities"
    local run_dir before_file after_file artifact_dir session
    run_dir=$(printf '%s\n' "$output" | jq -r .data.artifacts_dir)
    assert_equals 4 "$(find "$run_dir" -type f -name git_before.txt | wc -l | tr -d ' ')" "each checkout has its own initial evidence"
    for spec in "${specs[@]}"; do
        repo_dir="$RU_PROJECTS_DIR/$spec"
        before_file=$(find "$run_dir" -type f -name git_before.txt -exec grep -l -F "fixture $spec" {} +)
        assert_true "[[ -f \"$before_file\" ]]" "$spec retains its own Git history"
        artifact_dir="${before_file%/git_before.txt}"
        after_file="$artifact_dir/git_after.txt"
        assert_true "grep -q '$(git -C "$repo_dir" rev-parse HEAD)' \"$after_file\"" "$spec final evidence matches its own HEAD"
        assert_equals modified.txt "$(jq -r '.commits[0].files[0]' "$artifact_dir/commit_plan.json")" "$spec has its own saved plan"
        session=$(printf '%s\n' "$output" | jq -r --arg spec "$spec" '.data.repos[] | select(.name == $spec) | .session')
        assert_equals "$session" "$(jq -r .session "$artifact_dir/spawn.json")" "$spec artifacts identify its own session"
        assert_equals dirty "$(git -C "$repo_dir" show HEAD:modified.txt)" "$spec commits only its own requested file"
    done
    unset NTM_MOCK_ARGS_LOG
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_refuses_inherited_git_routing() {
    local test_name="agent-sweep: Git routing overrides cannot redirect a new or pending sweep"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm spawn_fail
    e2e_init_ru

    local repo_dir twin="$E2E_TEMP_DIR/unselected" initial_head twin_refs rc=0 output
    local state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    repo_dir=$(create_dirty_repo testrepo)
    e2e_add_repo example/testrepo
    git clone --quiet "$E2E_TEMP_DIR/remotes/testrepo.git" "$twin"
    git -C "$twin" config user.email test@test.com
    git -C "$twin" config user.name "Test User"
    initial_head=$(git -C "$repo_dir" rev-parse HEAD)
    twin_refs=$(git -C "$twin" for-each-ref)
    export NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/redirected-fresh.calls"
    output=$(GIT_DIR="$twin/.git" "$E2E_RU_SCRIPT" agent-sweep 2>&1) || rc=$?
    assert_equals 4 "$rc" "A different repository's Git directory is refused before discovery"
    assert_contains "$output" "Git routing" "The error identifies the environment conflict"
    assert_equals "$twin_refs" "$(git -C "$twin" for-each-ref)" "No backup ref is created in the unselected checkout"
    assert_equals "$initial_head" "$(git -C "$repo_dir" rev-parse HEAD)" "The selected checkout remains at its original HEAD"
    assert_true "[[ ! -e \"$state_dir/state.json\" && ! -e \"$state_dir/results.ndjson\" ]]" "The redirected attempt creates no sweep state"
    assert_true "[[ ! -s \"$NTM_MOCK_ARGS_LOG\" ]]" "No agent receives the redirected checkout"

    # Establish a genuine pending run, then preserve its evidence and target
    # while an inherited namespace would redirect the receiver's refs.
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --restart >"$E2E_TEMP_DIR/pending.log" 2>&1 || rc=$?
    assert_equals 1 "$rc" "The controlled spawn failure leaves a pending checkout"
    cp "$state_dir/state.json" "$E2E_TEMP_DIR/checkpoint"
    cp "$state_dir/results.ndjson" "$E2E_TEMP_DIR/results"
    export NTM_MOCK_SCENARIO=ok NTM_MOCK_ARGS_LOG="$E2E_TEMP_DIR/redirected-resume.calls"
    rc=0
    output=$(GIT_NAMESPACE=sweep-test "$E2E_RU_SCRIPT" agent-sweep --resume 2>&1) || rc=$?
    assert_equals 4 "$rc" "A redirected ref namespace is refused on resume"
    assert_contains "$output" "Git routing" "Resume reports the same environment conflict"
    assert_true "cmp -s \"$state_dir/state.json\" \"$E2E_TEMP_DIR/checkpoint\"" "Resume leaves the pending checkpoint byte-for-byte intact"
    assert_true "cmp -s \"$state_dir/results.ndjson\" \"$E2E_TEMP_DIR/results\"" "Resume leaves the results journal intact"
    assert_true "[[ ! -s \"$NTM_MOCK_ARGS_LOG\" ]]" "Resume does not start an agent under the override"
    assert_equals "$initial_head" "$(git -C "$repo_dir" rev-parse HEAD)" "The pending checkout remains at its original HEAD"
    assert_equals dirty "$(cat "$repo_dir/modified.txt")" "The requested working bytes survive"
    rc=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >"$E2E_TEMP_DIR/resumed.log" 2>&1 || rc=$?
    assert_equals 0 "$rc" "The same checkpoint resumes when routing is restored"
    assert_equals "$initial_head" "$(git -C "$repo_dir" rev-parse HEAD^)" "Recovery creates exactly one work commit"
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_refuses_ambiguous_checkout_scope() {
    local test_name="agent-sweep: aliases, shared indices, and child directories cannot expand scope"
    log_test_start "$test_name"
    local mode
    for mode in flat symlink shared-gitdir nested; do
        e2e_setup
        e2e_init_ru
        stub_agent_tools
        local repo_dir
        repo_dir=$(create_dirty_repo real)
        git -C "$repo_dir" add modified.txt
        local head_before index_before diagnostic='same checkout'
        head_before=$(git -C "$repo_dir" rev-parse HEAD)
        index_before=$(git -C "$repo_dir" ls-files --stage)
        case "$mode" in
            flat)
                printf 'alice/real\nbob/real\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
                ;;
            symlink)
                ln -s "$repo_dir" "$RU_PROJECTS_DIR/alias"
                printf 'alice/real\nbob/alias\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
                ;;
            shared-gitdir)
                mkdir "$RU_PROJECTS_DIR/alias"
                printf 'gitdir: %s/.git\n' "$repo_dir" > "$RU_PROJECTS_DIR/alias/.git"
                printf 'initial\n' > "$RU_PROJECTS_DIR/alias/README.md"
                printf 'different working bytes\n' > "$RU_PROJECTS_DIR/alias/modified.txt"
                printf 'alice/real\nbob/alias\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
                ;;
            nested)
                mkdir "$repo_dir/child"
                printf 'nested changes\n' > "$repo_dir/child/changed.txt"
                printf 'alice/child in real\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
                diagnostic='worktree root'
                ;;
        esac
        local output exit_code=0
        output=$("$E2E_RU_SCRIPT" agent-sweep -j2 2>&1) || exit_code=$?
        assert_equals 4 "$exit_code" "$mode scope is refused before execution"
        assert_contains "$output" "$diagnostic" "$mode refusal explains the conflicting checkout"
        assert_true "[[ ! -s \"$E2E_TEMP_DIR/agent_calls.log\" ]]" "$mode refusal occurs before any agent tool is called"
        assert_equals "$head_before" "$(git -C "$repo_dir" rev-parse HEAD)" "$mode refusal preserves HEAD"
        assert_equals "$index_before" "$(git -C "$repo_dir" ls-files --stage)" "$mode refusal preserves the staged index"
        assert_true "[[ ! -f \"$XDG_STATE_HOME/ru/agent-sweep/results.ndjson\" ]]" "$mode refusal does not initialize a new journal"
        e2e_cleanup
    done
    log_test_pass "$test_name"
}

test_agent_sweep_linked_worktree_anchors() {
    local test_name="agent-sweep: linked worktrees keep independent sessions and backup anchors"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm
    e2e_init_ru
    "$E2E_RU_SCRIPT" config --set LAYOUT=flat >/dev/null 2>&1
    local source_repo first="$RU_PROJECTS_DIR/alice/shared" second="$RU_PROJECTS_DIR/bob/shared"
    source_repo=$(create_dirty_repo source)
    git -C "$source_repo" add modified.txt
    git -C "$source_repo" commit --quiet -m 'Linked worktree fixture base'
    git -C "$source_repo" push --quiet origin HEAD 2>/dev/null
    local source_branch
    source_branch=$(git -C "$source_repo" symbolic-ref --short HEAD)
    mkdir -p "${first%/*}" "${second%/*}"
    git -C "$source_repo" worktree add --quiet -b first-work "$first" HEAD
    git -C "$source_repo" worktree add --quiet -b second-work "$second" HEAD
    git -C "$first" branch --set-upstream-to="origin/$source_branch" >/dev/null
    git -C "$second" commit --quiet --allow-empty -m 'Second worktree baseline'
    git -C "$second" push --quiet -u origin HEAD 2>/dev/null
    local first_head second_head
    first_head=$(git -C "$first" rev-parse HEAD)
    second_head=$(git -C "$second" rev-parse HEAD)
    printf 'first worktree change\n' > "$first/modified.txt"
    printf 'second worktree change\n' > "$second/modified.txt"
    # Load both intended checkouts directly; add coalesces a repeated origin.
    printf '%s\n' 'example/source@first-work in alice as shared' \
        'example/source@second-work in bob as shared' > "$RU_CONFIG_DIR/repos.d/public.txt"
    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" agent-sweep -j2 --json 2>"$E2E_TEMP_DIR/worktrees.stderr") || exit_code=$?
    assert_equals 0 "$exit_code" "distinct linked worktree indices are allowed"
    assert_equals 2 "$(printf '%s\n' "$output" | jq '.data.repos | map(.session) | unique | length')" "linked worktrees receive distinct sessions"
    local run_id anchors
    run_id=$(printf '%s\n' "$output" | jq -r .data.run_id)
    anchors=$(git -C "$source_repo" for-each-ref --format='%(objectname)' "refs/agent-sweep/pre-run-$run_id-*")
    assert_equals 2 "$(printf '%s\n' "$anchors" | wc -l | tr -d ' ')" "the shared ref store retains two separate anchors"
    assert_contains "$anchors" "$first_head" "the first worktree keeps its initial HEAD"
    assert_contains "$anchors" "$second_head" "the second worktree keeps its distinct initial HEAD"
    assert_equals 'first worktree change' "$(git -C "$first" show HEAD:modified.txt)" "first worktree commits its own bytes"
    assert_equals 'second worktree change' "$(git -C "$second" show HEAD:modified.txt)" "second worktree commits its own bytes"
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_sweep_retry_preserves_initial_anchor() {
    local test_name="agent-sweep: retry preserves the initial checkout anchor and evidence"
    log_test_start "$test_name"
    e2e_setup
    e2e_create_mock_ntm spawn_fail
    e2e_init_ru
    local repo_dir initial_head
    repo_dir=$(create_dirty_repo testrepo)
    initial_head=$(git -C "$repo_dir" rev-parse HEAD)
    e2e_add_repo example/testrepo
    local state_dir="$XDG_STATE_HOME/ru/agent-sweep" exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep >/dev/null 2>"$E2E_TEMP_DIR/initial.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "the first spawn failure leaves work pending"
    local run_id before_file before_bytes anchor
    run_id=$(jq -r .run_id "$state_dir/state.json")
    before_file=$(find "$state_dir/runs/$run_id" -type f -name git_before.txt)
    before_bytes=$(cat "$before_file")
    anchor=$(git -C "$repo_dir" for-each-ref --format='%(refname)' "refs/agent-sweep/pre-run-$run_id-*")
    assert_equals "$initial_head" "$(git -C "$repo_dir" rev-parse "$anchor")" "the first attempt records the original HEAD"
    printf 'intervening manual work\n' > "$repo_dir/manual.txt"
    git -C "$repo_dir" add manual.txt
    git -C "$repo_dir" commit --quiet -m 'Intervening fixture work'
    export NTM_MOCK_SCENARIO=ok
    exit_code=0
    "$E2E_RU_SCRIPT" agent-sweep --resume >/dev/null 2>"$E2E_TEMP_DIR/retry.stderr" || exit_code=$?
    assert_equals 1 "$exit_code" "resume refuses intervening manual commits"
    assert_equals "$initial_head" "$(git -C "$repo_dir" rev-parse "$anchor")" "retry does not advance the backup anchor"
    assert_equals "$before_bytes" "$(cat "$before_file")" "retry does not overwrite original Git evidence"
    assert_equals 'Intervening fixture work' "$(git -C "$repo_dir" log -1 --format=%s)" "manual commit stays at HEAD"
    assert_equals dirty "$(cat "$repo_dir/modified.txt")" "the pending change survives refusal"
    assert_true "[[ -f \"$state_dir/state.json\" ]]" "refusal preserves the checkpoint"
    e2e_cleanup
    log_test_pass "$test_name"
}

test_agent_workflows_require_configured_checkout() {
    local test_name="AI workflows: configured origin and branch bind the selected checkout"
    log_test_start "$test_name"
    local command_name mode repo_dir initial_head initial_index output rc expected
    for command_name in agent-sweep ai-sync; do
        for mode in wrong-origin missing-origin wrong-pin; do
            e2e_setup
            e2e_init_ru
            stub_agent_tools
            repo_dir=$(create_dirty_repo testrepo)
            git -C "$repo_dir" add modified.txt
            initial_head=$(git -C "$repo_dir" rev-parse HEAD)
            initial_index=$(git -C "$repo_dir" ls-files --stage)
            e2e_add_repo example/testrepo
            case "$mode" in
                wrong-origin) git -C "$repo_dir" remote set-url origin https://github.com/unselected/testrepo.git ;;
                missing-origin) git -C "$repo_dir" config --unset remote.origin.url ;;
                wrong-pin)
                    git -C "$repo_dir" branch requested
                    printf '%s\n' example/testrepo@requested > "$RU_CONFIG_DIR/repos.d/public.txt"
                    ;;
            esac
            rc=0
            output=$("$E2E_RU_SCRIPT" "$command_name" --json 2> "$E2E_TEMP_DIR/refused.stderr") || rc=$?
            expected=4
            [[ "$command_name" != ai-sync ]] || expected=3
            assert_equals "$expected" "$rc" "$command_name refuses $mode before execution"
            assert_equals "$initial_head" "$(git -C "$repo_dir" rev-parse HEAD)" "$command_name $mode preserves HEAD"
            assert_equals "$initial_index" "$(git -C "$repo_dir" ls-files --stage)" "$command_name $mode preserves staged work"
            assert_equals dirty "$(cat "$repo_dir/modified.txt")" "$command_name $mode preserves working bytes"
            assert_true "[[ ! -s \"$E2E_TEMP_DIR/agent_calls.log\" ]]" "$command_name $mode starts no provider"
            assert_true "[[ ! -f \"$XDG_STATE_HOME/ru/agent-sweep/state.json\" ]]" "$command_name $mode does not create a successful checkpoint"
            assert_equals "$expected" "$(printf '%s\n' "$output" | jq -r '._meta.exit_code')" "$command_name $mode machine output records refusal"
            git -C "$repo_dir" config remote.origin.url https://github.com/example/testrepo.git
            if [[ "$mode" == wrong-pin ]]; then git -C "$repo_dir" checkout --quiet requested; fi
            rc=0
            output=$("$E2E_RU_SCRIPT" "$command_name" --dry-run --json 2> "$E2E_TEMP_DIR/accepted.stderr") || rc=$?
            assert_equals 0 "$rc" "$command_name accepts $mode after correcting identity"
            assert_contains "$output" testrepo "$command_name preserves discoverable work after correction"
            e2e_cleanup
        done
    done
    log_test_pass "$test_name"
}

# Run tests
setup_cleanup_trap
run_test test_agent_workflows_require_configured_checkout
run_test test_agent_sweep_dry_run_lists_repo
run_test test_agent_sweep_attach_on_fail_recovers_current_pane
run_test test_agent_sweep_requires_complete_discovery
run_test test_agent_sweep_delivers_large_context_once_per_phase
run_test test_agent_sweep_rejects_unconfirmed_robot_operations
run_test test_agent_sweep_native_rate_limit_recovery
run_test test_agent_sweep_serial_cooldown_interrupt
run_test test_agent_sweep_failed_commit_receipt_is_never_replayed
run_test test_agent_sweep_resumes_confirmed_commit_publication
run_test test_agent_sweep_failed_hooks_are_never_replayed
run_test test_agent_sweep_json_dry_run
run_test test_agent_sweep_single_repo_success
run_test test_preflight_rebase_in_progress
run_test test_agent_sweep_json_run_is_one_object
run_test test_agent_sweep_with_release_publishes_versioned_tag
run_test test_agent_sweep_fresh_execution_retains_original_binding
run_test test_agent_sweep_repos_glob_selects_matching
run_test test_agent_sweep_parallel_flags_reach_sweep
run_test test_agent_sweep_show_denylist
run_test test_agent_sweep_debug_flag
run_test test_ai_sync_leading_dry_run_is_a_dry_run
run_test test_ai_sync_include_exclude_globs
run_test test_agent_sweep_show_denylist_json_and_space_repos
run_test test_agent_sweep_resume_retries_only_failed_targets
run_test test_agent_sweep_rechecks_checkout_after_planning
run_test test_agent_sweep_skipped_target_remains_pending
run_test test_agent_sweep_clean_pending_requires_recovery
run_test test_agent_sweep_preview_needs_no_agent_tools
run_test test_agent_sweep_interrupt_drains_parallel_hooks
run_test test_agent_sweep_parallel_checkout_identities
run_test test_agent_sweep_refuses_inherited_git_routing
run_test test_agent_sweep_refuses_ambiguous_checkout_scope
run_test test_agent_sweep_linked_worktree_anchors
run_test test_agent_sweep_retry_preserves_initial_anchor
print_results
exit "$(get_exit_code)"

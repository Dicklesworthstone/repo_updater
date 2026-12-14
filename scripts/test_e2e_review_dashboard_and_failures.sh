#!/usr/bin/env bash
#
# E2E Verification Suite: Review Failures, Checkpoints, Dashboard Wiring,
# Local Driver Direct Logging, and Portable Stat/Date Capabilities (bd-tr5y.9 / bd-tr5y.10)
#
# shellcheck disable=SC2034  # Variables used by sourced framework/functions
# shellcheck disable=SC2317  # Test functions invoked indirectly via run_test

set -uo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/test_e2e_framework.sh"
source_ru_function "local_driver_publish_turn"
source_ru_function "local_driver_publish_exit"

require_review_tools() {
    if ! command -v git &>/dev/null || ! command -v jq &>/dev/null || ! command -v python3 &>/dev/null; then
        skip_test "git, jq, and python3 are required"
        return 1
    fi
    return 0
}

create_local_git_repo_with_origin() {
    local repo_name="$1"
    local repo_path="$RU_PROJECTS_DIR/$repo_name"
    local bare_path="$E2E_TEMP_DIR/remotes/${repo_name}.git"

    mkdir -p "$bare_path" "$repo_path"
    git init --bare "$bare_path" >/dev/null 2>&1
    git -C "$repo_path" init >/dev/null 2>&1
    git -C "$repo_path" symbolic-ref HEAD refs/heads/main >/dev/null 2>&1 || true
    git -C "$repo_path" config user.email "test@example.com"
    git -C "$repo_path" config user.name "Test Author"

    printf "hello %s\n" "$repo_name" > "$repo_path/README.md"
    git -C "$repo_path" add README.md >/dev/null 2>&1
    git -C "$repo_path" commit -m "initial commit" >/dev/null 2>&1
    git -C "$repo_path" remote add origin "$bare_path" >/dev/null 2>&1
    git -C "$repo_path" push -u origin main >/dev/null 2>&1
}

create_tracking_mock_tmux() {
    local spawn_log="$1"
    export TRACKING_TMUX_STARTS="$spawn_log"
    local mock_bin="$E2E_TEMP_DIR/mock_bin"
    mkdir -p "$mock_bin"
    local shb="#""!/usr/bin/env bash"
    printf "%s\n" \
        "$shb" \
        "cmd=\"\${1:-}\"; shift || true" \
        "case \"\$cmd\" in" \
        "  new-session)" \
        '    runner="${!#}"; runner="${runner#bash }"' \
        "    sid=\"\"" \
        "    while [[ \$# -gt 0 ]]; do" \
        "      if [[ \"\$1\" == \"-s\" ]]; then sid=\"\${2:-}\"; shift 2; continue; fi" \
        "      shift" \
        "    done" \
        "    printf \"%s\\n\" \"\$sid\" >> \"$spawn_log\"" \
        '    n=$(wc -l < "$TRACKING_TMUX_STARTS"); uid="$((41 + n))"; pane="$((42 + n))"' \
        '    printf '\''%s|$%s|%%%s\n'\'' "$sid" "$uid" "$pane" > "$TRACKING_TMUX_STARTS.$sid.identity"' \
        '    printf "%s\n" "${runner%/*}/ready" > "$TRACKING_TMUX_STARTS.$sid"' \
        '    if [[ -f "$TRACKING_TMUX_STARTS.fail-after-start" ]]; then mkdir "${runner%/*}/state"; fi' \
        '    if [[ -f "$TRACKING_TMUX_STARTS.signal-during-start" ]]; then kill -TERM "$PPID"; fi' \
        '    printf '\''$%s|%%%s\n'\'' "$uid" "$pane"; exit 0 ;;' \
        "  has-session) exit 0 ;;" \
        "  list-panes) echo \"1\"; exit 0 ;;" \
        '  display-message)' \
        '    while IFS= read -r sid; do' \
        '      IFS="|" read -r name uid pane < "$TRACKING_TMUX_STARTS.$sid.identity"' \
        '      if [[ "${3:-}" == "$uid" && "${4:-}" == "#{session_id}|#{session_name}" ]]; then printf '\''%s|%s\n'\'' "$uid" "$name"; exit 0; fi' \
        '      if [[ "${3:-}" == "$pane" ]]; then printf '\''%s|%s|%s|0\n'\'' "$uid" "$name" "$pane"; exit 0; fi' \
        '    done < "$TRACKING_TMUX_STARTS"; exit 1 ;;' \
        '  list-sessions)' \
        '    if [[ -f "$TRACKING_TMUX_STARTS.block-stop" ]]; then' \
        '      while IFS= read -r sid; do' \
        '        IFS="|" read -r name uid pane < "$TRACKING_TMUX_STARTS.$sid.identity"' \
        '        case "${2:-}" in' \
        '          "#{session_id} #{session_name}") printf '\''%s %s\n'\'' "$uid" "$name" ;;' \
        '          "#{session_id}") printf '\''%s\n'\'' "$uid" ;;' \
        '          *) printf '\''%s\n'\'' "$name" ;;' \
        '        esac' \
        '      done < "$TRACKING_TMUX_STARTS"' \
        '    fi; exit 0 ;;' \
        '  kill-session)' \
        '    printf '\''%s\n'\'' "${2:-}" >> "$TRACKING_TMUX_STARTS.stops"' \
        '    [[ ! -f "$TRACKING_TMUX_STARTS.block-stop" ]]; exit $? ;;' \
        "  send-keys) exit 0 ;;" \
        "  -V) echo \"tmux 3.4\"; exit 0 ;;" \
        "  *) exit 0 ;;" \
        "esac" > "$mock_bin/tmux"
    chmod +x "$mock_bin/tmux"
    export PATH="$mock_bin:$PATH"
}

setup_review_env() {
    local count="$1"
    e2e_setup
    export RU_STATE_DIR="$E2E_TEMP_DIR/state/ru"
    export PROJECTS_DIR="$RU_PROJECTS_DIR"
    export LAYOUT="flat"
    export RU_REVIEW_POLL_INTERVAL=1

    e2e_init_ru
    mkdir -p "$RU_CONFIG_DIR/repos.d"
    local list_file="$RU_CONFIG_DIR/repos.d/public.txt"
    local idx=0
    while (( idx < count )); do
        create_local_git_repo_with_origin "repo${idx}"
        printf "owner/repo%d\n" "$idx" >> "$list_file"
        idx=$((idx + 1))
    done

    local gql=""
    gql=$(e2e_graphql_response_with_items "$count")
    e2e_create_mock_gh 0 "$gql"
    e2e_create_mock_ntm "ok"
}

wait_for_path() {
    local path="$1" timeout="${2:-15}" start now
    start=$(date +%s)
    while [[ ! -f "$path" ]]; do
        now=$(date +%s)
        if [[ $((now - start)) -ge "$timeout" ]]; then
            return 1
        fi
        sleep 0.2
    done
    return 0
}

wait_for_mapping_repos() {
    local file="$1" count="${2:-1}" timeout="${3:-15}" start now
    start=$(date +%s)
    local jq_check="type == \"object\" and length >= \$count and all(.[]; (.worktree_path | type == \"string\" and length > 0))"
    while ! jq -e --argjson count "$count" "$jq_check" "$file" >/dev/null 2>&1; do
        now=$(date +%s)
        if [[ $((now - start)) -ge "$timeout" ]]; then
            return 1
        fi
        sleep 0.2
    done
    return 0
}

wait_for_mock_local_start() {
    local sid="$1" starts="${TRACKING_TMUX_STARTS:-}"
    [[ -n "$starts" && "$starts" == "$E2E_TEMP_DIR/"* ]] || return 0
    wait_for_path "$starts.$sid" 25 && wait_for_path "$(cat "$starts.$sid")" 15
}

write_valid_plan_for_repo() {
    local run_id="$1" repo_id="$2"
    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    local wt_path=""
    wt_path=$(jq -r --arg repo "$repo_id" ".[\$repo].worktree_path // empty" "$mapping_file" 2>/dev/null)
    [[ -n "$wt_path" ]] || return 1
    wait_for_mock_local_start "ru-review-${run_id}-${repo_id//\//-}" || return 1
    mkdir -p "$wt_path/.ru"
    local mapping_obj=""
    mapping_obj=$(jq --arg repo "$repo_id" ".[\$repo]" "$mapping_file")
    jq -n --arg run "$run_id" --arg repo "$repo_id" --arg path "$wt_path" --argjson mapping "$mapping_obj" \
        "{schema_version:1,run_id:\$run,repo:\$repo,worktree_path:\$path,
          items:[{type:\"issue\",number:42,title:\"Test issue\",priority:\"high\",decision:\"fix\",risk_level:\"low\"},
                 {type:\"pr\",number:7,title:\"Test PR\",priority:\"low\",decision:\"skip\",risk_level:\"low\"}],
          git:{branch:\$mapping.branch,base_ref:\$mapping.base_ref,base_sha:\$mapping.base_sha,commits:[]},metadata:{started_at:\"2026-10-13T10:00:00Z\",completed_at:\"2026-10-13T10:01:00Z\",model:\"controlled\",driver:\"local\"}}" \
        > "$wt_path/.ru/review-plan.json"
}

write_pipe_event() {
    local run_id="$1" repo_id="$2" payload="$3"
    local sid="ru-review-${run_id}-${repo_id//\//-}"
    wait_for_mock_local_start "$sid" || return 1
    mkdir -p "$RU_STATE_DIR/pipes"
    printf "%s\n" "$payload" > "$RU_STATE_DIR/pipes/${sid}.pipe.log"
    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    if [[ -f "$mapping_file" ]]; then
        local wt_path=""
        wt_path=$(jq -r --arg repo "$repo_id" ".[\$repo].worktree_path // empty" "$mapping_file" 2>/dev/null || echo "")
        if [[ -n "$wt_path" && -d "$wt_path" ]]; then
            mkdir -p "$wt_path/.ru"
            printf "%s\n" "$payload" | tee "$wt_path/.ru/session.log" >/dev/null
            if printf '%s\n' "$payload" | jq -e '.type == "result"' >/dev/null; then
                local provider_rc=0 attempt phase=complete
                printf '%s\n' "$payload" | jq -e '.is_error == true or .status == "error"' >/dev/null && provider_rc=1
                [[ "$provider_rc" -eq 0 ]] || phase=generating
                attempt=$(jq -r .attempt_dir "$wt_path/.ru/session.state") || return 1
                local_driver_publish_turn "$attempt" 1 "$phase" "" &&
                    local_driver_publish_exit "$attempt" "$provider_rc" || return 1
                printf '%s\n' "$provider_rc" > "$wt_path/.ru/session.exit.tmp" &&
                    mv "$wt_path/.ru/session.exit.tmp" "$wt_path/.ru/session.exit"
            elif printf '%s\n' "$payload" | head -1 | jq -e '.name == "AskUserQuestion"' >/dev/null; then
                # The print-mode host publishes a typed waiting receipt only
                # after a successful provider turn has yielded a question.
                local attempt event
                attempt=$(jq -r .attempt_dir "$wt_path/.ru/session.state")
                event=$(printf '%s\n' "$payload" | head -1 |
                    jq -c --arg id "local-${attempt##*/}-1" '.id=$id')
                jq -n --arg attempt_id "${attempt##*/}" --argjson event "$event" \
                    '{attempt_id:$attempt_id,turn:1,state:"waiting",provider_session_id:"11111111-1111-4111-8111-111111111111",question_event:$event}' \
                    > "$attempt/current.tmp" && mv "$attempt/current.tmp" "$attempt/current.json"
            fi
        fi
    fi
}

wait_pid() {
    local pid="$1" timeout="${2:-25}" start now
    start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        now=$(date +%s)
        if [[ $((now - start)) -ge "$timeout" ]]; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 0.2
    done
    wait "$pid"
    return $?
}

#------------------------------------------------------------------------------
# Test 1: Session error preserves non-zero exit, checkpoint, and digest isolation
#------------------------------------------------------------------------------
test_ntm_review_final_plan_handoff() {
    require_review_tools || return 0
    local scenario
    for scenario in complete partial replaced renamed stop-failed spawn-partial spawn-partial-stop-failed; do
        setup_review_env 1
        local NTM_BASE_MOCK="$E2E_PROJECT_DIR/scripts/test_bin/ntm" NTM_HANDOFF_SCENARIO="$scenario"
        export NTM_BASE_MOCK NTM_HANDOFF_SCENARIO
        cat > "$E2E_MOCK_BIN/ntm" <<'NTM'
#!/usr/bin/env bash
case "$1" in
    --robot-spawn=*)
        output=$("$NTM_BASE_MOCK" "$@") || exit $?
        if [[ "$NTM_HANDOFF_SCENARIO" == spawn-partial* ]]; then
            printf '%s\n' "$output" | jq '.success=false | .agents |= map(. + {pane_id:"%101",ready:false})'
            exit 3
        fi
        printf '%s\n' "$output" | jq '.agents |= map(. + {pane_id:"%101"})'
        ;;
    --robot-send=*)
        [[ " $* " == *' --panes=%101 '* ]] || exit 2
        exec "$NTM_BASE_MOCK" "$@"
        ;;
    --robot-activity=*)
        # Return a live, idle Claude pane on every poll. No stream result is
        # emitted by this interactive driver.
        pane=1
        if [[ -f "$NTM_MOCK_STATE_FILE.final" && "$NTM_HANDOFF_SCENARIO" == replaced ]]; then pane=2; fi
        if [[ -f "$NTM_MOCK_STATE_FILE.stale" ]]; then
            if [[ -f "$NTM_MOCK_STATE_FILE.first-stale" ]]; then touch "$NTM_MOCK_STATE_FILE.observed-stale"; fi
            touch "$NTM_MOCK_STATE_FILE.first-stale"
        fi
        if [[ -f "$NTM_MOCK_STATE_FILE.question" ]]; then
            if [[ -f "$NTM_MOCK_STATE_FILE.first-question" ]]; then touch "$NTM_MOCK_STATE_FILE.observed-question"; fi
            touch "$NTM_MOCK_STATE_FILE.first-question"
        fi
        jq -cn --arg sid "${1#*=}" --arg pane "$pane" \
            '{success:true,session:$sid,agents:[{pane:$pane,agent_type:"claude",state:"WAITING",velocity:0,confidence:1}]}'
        ;;
    *) exec "$NTM_BASE_MOCK" "$@" ;;
esac
NTM
        cat > "$E2E_MOCK_BIN/tmux" <<'TMUX'
#!/usr/bin/env bash
case "$1" in
    has-session) [[ -f "$NTM_MOCK_STATE_FILE" && ! -f "$NTM_MOCK_STATE_FILE.stopped" && "${3#=}" == "$(cat "$NTM_MOCK_STATE_FILE")" ]] ;;
    display-message)
        if [[ "$4" == %101 && "$5" == '#{session_id} #{session_name} #{window_index}.#{pane_index} #{pane_id} #{pid}' ]]; then
            printf '$42 %s 0.1 %%101 41001\n' "$(cat "$NTM_MOCK_STATE_FILE")"
            exit 0
        elif [[ "$4" == %101 && "$5" == '#{session_id} #{session_name} #{window_index}.#{pane_index} #{pane_id}' ]]; then
            printf '$42 %s 0.1 %%101\n' "$(cat "$NTM_MOCK_STATE_FILE")"
            exit 0
        fi
        if [[ "$NTM_HANDOFF_SCENARIO" == renamed && -f "$NTM_MOCK_STATE_FILE.final" ]]; then echo '$43'; else echo '$42'; fi ;;
    list-panes)
        [[ "$*" == "list-panes -s -t =$(cat "$NTM_MOCK_STATE_FILE") -F #{window_index}.#{pane_index} #{pane_id}" ]] || exit 2
        if [[ "$NTM_HANDOFF_SCENARIO" == replaced && -f "$NTM_MOCK_STATE_FILE.final" ]]; then
            printf '%s\n' '0.0 %100' '0.2 %102'
        else
            printf '%s\n' '0.0 %100' '0.1 %101'
        fi ;;
    capture-pane)
        [[ "$*" == 'capture-pane -p -t %101 -S -80' ]] || exit 2
        printf 'Review in progress.\n' ;;
    kill-session)
        [[ "$3" == '$42' ]] || exit 2
        [[ "$NTM_HANDOFF_SCENARIO" != *stop-failed ]] || exit 2
        printf '%s\n' "${3#=}" > "$NTM_MOCK_STATE_FILE.stopped" ;;
    if-shell)
        [[ "$2" == -F && "$3" == -t && "$4" == '$42:' ]] || exit 2
        [[ "$NTM_HANDOFF_SCENARIO" != *stop-failed ]] || exit 2
        [[ "$NTM_HANDOFF_SCENARIO" != renamed || ! -f "$NTM_MOCK_STATE_FILE.final" ]] || exit 1
        [[ "$5" == *'#{pid},41001}'* && "$5" == *'#{session_id},$42}'* &&
           "$5" == *"#{session_name},$(cat "$NTM_MOCK_STATE_FILE")}"* ]] || exit 2
        printf '%s\n' '$42' > "$NTM_MOCK_STATE_FILE.stopped" ;;
    list-sessions)
        if [[ "$3" == '#{pid} #{session_id} #{session_name}' ]]; then
            id='$42'
            [[ "$NTM_HANDOFF_SCENARIO" != renamed || ! -f "$NTM_MOCK_STATE_FILE.final" ]] || id='$43'
            [[ -f "$NTM_MOCK_STATE_FILE.stopped" ]] || printf '41001 %s %s\n' "$id" "$(cat "$NTM_MOCK_STATE_FILE")"
        else echo '$42'; fi ;;
    *) exit 2 ;;
esac
TMUX
        local output="$E2E_LOG_DIR/result" err="$E2E_LOG_DIR/err"
        "$E2E_RU_SCRIPT" review --mode=ntm --parallel=1 --plan --json --non-interactive > "$output" 2> "$err" &
        local pid=$! rc=0
        if [[ "$scenario" == spawn-partial* ]]; then
            wait_pid "$pid" 20 || rc=$?
            assert_file_not_exists "$NTM_MOCK_LAST_PROMPT" "An unready native agent receives no review work"
            assert_equals owner/repo0 "$(jq -r '.pending_repos[0]' "$RU_STATE_DIR/review/review-checkpoint.json")" "Partially created native work remains resumable"
            if [[ "$scenario" == spawn-partial ]]; then
                assert_equals 1 "$rc" "An unready native launch fails after confirmed cleanup"
                assert_equals '$42' "$(cat "$NTM_MOCK_STATE_FILE.stopped")" "A failed native launch stops only the captured stable session"
                assert_dir_not_exists "$RU_STATE_DIR/review.lock.d" "Confirmed partial-launch shutdown releases the lock"
            else
                assert_equals 3 "$rc" "An unconfirmed partial native shutdown is a system failure"
                assert_file_not_exists "$NTM_MOCK_STATE_FILE.stopped" "The fixture leaves the original unready agent running"
                assert_file_contains "$RU_STATE_DIR/review.lock.d/shutdown-pending/sessions" '|$42' "A failed native launch retains its stable ownership for recovery"
            fi
            e2e_cleanup
            continue
        fi
        if ! wait_for_path "$NTM_MOCK_LAST_PROMPT" 25; then
            cat "$err" >&2
            assert_equals delivered missing "NTM received the review instructions"
            wait_pid "$pid" 1 || true
            e2e_cleanup
            return 1
        fi
        local run_id attempt mapping wt plan
        run_id=$(jq -r .run_id "$RU_STATE_DIR/review.lock.info")
        mapping="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
        wt=$(jq -r '.["owner/repo0"].worktree_path' "$mapping")
        plan="$wt/.ru/review-plan.json"
        attempt=$(sed -n 's/.*metadata.review_attempt set to "\([^"]*\)".*/\1/p' "$NTM_MOCK_LAST_PROMPT")
        assert_not_empty "$attempt" "The delivered prompt identifies this attempt"
        write_valid_plan_for_repo "$run_id" owner/repo0
        jq '.metadata += {driver:"ntm",review_attempt:"previous"}' "$plan" > "$plan.next" && mv "$plan.next" "$plan"
        printf '%s\n' '{"type":"result","status":"success"}' > "$wt/.ru/session.log"
        touch "$NTM_MOCK_STATE_FILE.stale"
        assert_success "An idle agent is polled with a stale plan present" wait_for_path "$NTM_MOCK_STATE_FILE.observed-stale" 45
        if [[ "$scenario" == complete ]]; then
            jq --arg attempt "$attempt" '.metadata.review_attempt=$attempt |
                .questions=[{id:"handoff",prompt:"Continue?",answered:false}]' "$plan" > "$plan.next" && mv "$plan.next" "$plan"
            touch "$NTM_MOCK_STATE_FILE.question"
            assert_success "An outstanding question keeps the current review live" wait_for_path "$NTM_MOCK_STATE_FILE.observed-question" 45
            assert_file_not_exists "$NTM_MOCK_STATE_FILE.stopped" "The agent can receive the maintainer answer"
        fi
        touch "$NTM_MOCK_STATE_FILE.final"
        if [[ "$scenario" != replaced && "$scenario" != renamed ]]; then
            jq --arg attempt "$attempt" --arg mode "$scenario" \
                '.metadata.review_attempt=$attempt |
                 if has("questions") then .questions[0] += {answered:true,answer:"yes",answered_at:"2026-10-13T10:01:00Z"} else . end |
                 if $mode == "partial" then .items |= .[:1] else . end' \
                "$plan" > "$plan.next" && mv "$plan.next" "$plan"
            local token plan_blob candidate_head owned_session
            token=$(jq -r .completion_token "$wt/.ru/session.state")
            owned_session=$(jq -r .session_id "$wt/.ru/session.state")
            plan_blob=$(git -C "$wt" hash-object --no-filters "$plan")
            candidate_head=$(git -C "$wt" rev-parse HEAD)
            jq -cn --arg sid "$owned_session" --arg token "$token" --arg blob "$plan_blob" --arg head "$candidate_head" \
                '{schema_version:1,session_id:$sid,completion_token:$token,plan_blob:$blob,candidate_head:$head}' \
                > "$wt/.ru/review-complete.json"
        fi
        wait_pid "$pid" 20 || rc=$?
        if [[ "$scenario" == complete ]]; then
            assert_equals 0 "$rc" "A current completed review exits successfully while the agent is at its prompt"
            assert_equals completed "$(jq -r '.data.repos["owner/repo0"].status' "$output")" "The validated repository completes"
        else
            local expected_rc=1
            [[ "$scenario" != stop-failed ]] || expected_rc=3
            assert_equals "$expected_rc" "$rc" "$scenario cannot complete the review"
            assert_equals owner/repo0 "$(jq -r '.pending_repos[0]' "$RU_STATE_DIR/review/review-checkpoint.json")" "$scenario remains resumable"
        fi
        if [[ "$scenario" == stop-failed ]]; then
            assert_file_exists "$RU_STATE_DIR/review.lock.d/shutdown-pending/sessions" "Unconfirmed completion shutdown retains the owned session"
            assert_file_contains "$RU_STATE_DIR/review.lock.d/shutdown-pending/sessions" '|$42' "Shutdown recovery binds the original stable session identity"
        fi
        if [[ "$scenario" == complete || "$scenario" == partial ]]; then
            assert_file_exists "$NTM_MOCK_STATE_FILE.stopped" "The owned idle session is stopped"
        else
            assert_file_not_exists "$NTM_MOCK_STATE_FILE.stopped" "$scenario preserves the surviving session"
        fi
        e2e_cleanup
    done
}

test_session_failure_preserves_nonzero_exit_checkpoint_and_digest_isolation() {
    local test_name="e2e: session failure preserves exit code, checkpoint, and digest isolation"
    log_test_start "$test_name"
    require_review_tools || { log_test_pass "$test_name"; return 0; }

    setup_review_env 2
    local spawn_log="$E2E_TEMP_DIR/spawns.log"
    create_tracking_mock_tmux "$spawn_log"

    local out_file="$E2E_LOG_DIR/fail_run.stdout"
    local err_file="$E2E_LOG_DIR/fail_run.stderr"
    "$E2E_RU_SCRIPT" review --mode=local --parallel=1 --plan --json --non-interactive >"$out_file" 2>"$err_file" &
    local pid=$!

    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_path "$info_file" 15 || true
    local run_id=""
    run_id=$(jq -r ".run_id // empty" "$info_file" 2>/dev/null)
    assert_not_empty "$run_id" "captured run_id"

    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping_repos "$mapping_file" 2 15 || true

    write_valid_plan_for_repo "$run_id" "owner/repo0"
    local wt0="" wt1=""
    wt0=$(jq -r ".[\"owner/repo0\"].worktree_path" "$mapping_file")
    wt1=$(jq -r ".[\"owner/repo1\"].worktree_path" "$mapping_file")
    mkdir -p "$wt0/.ru" "$wt1/.ru"
    printf "# Digest for repo0\n" > "$wt0/.ru/repo-digest.md"
    printf "# Untrusted digest for failed repo1\n" > "$wt1/.ru/repo-digest.md"

    write_pipe_event "$run_id" "owner/repo0" "{\"type\":\"result\",\"status\":\"success\"}"
    write_pipe_event "$run_id" "owner/repo1" "{\"type\":\"result\",\"status\":\"error\",\"is_error\":true}"

    local rc=0
    wait_pid "$pid" 25 || rc=$?
    assert_equals "1" "$rc" "partial session failure exits 1 (not 0)"

    local st="" d_rc="" m_rc="" r0_st="" r1_st=""
    st=$(jq -r ".data.status" "$out_file" 2>/dev/null)
    d_rc=$(jq -r ".data.exit_code" "$out_file" 2>/dev/null)
    m_rc=$(jq -r "._meta.exit_code" "$out_file" 2>/dev/null)
    r0_st=$(jq -r ".data.repos[\"owner/repo0\"].status" "$out_file" 2>/dev/null)
    r1_st=$(jq -r ".data.repos[\"owner/repo1\"].status" "$out_file" 2>/dev/null)

    assert_equals "failed" "$st" "completion JSON status is failed"
    assert_equals "1" "$d_rc" "completion JSON exit_code is 1"
    assert_equals "1" "$m_rc" "envelope metadata exit_code is 1"
    assert_equals "completed" "$r0_st" "repo0 recorded completed"
    assert_equals "error" "$r1_st" "repo1 recorded error"

    local ckpt="$RU_STATE_DIR/review/review-checkpoint.json"
    assert_file_exists "$ckpt" "checkpoint preserved after failure"
    local c_done="" c_pend=""
    c_done=$(jq -r ".completed_repos | join(\",\")" "$ckpt" 2>/dev/null)
    c_pend=$(jq -r ".pending_repos | join(\",\")" "$ckpt" 2>/dev/null)
    assert_equals "owner/repo0" "$c_done" "checkpoint records completed repo0"
    assert_equals "owner/repo1" "$c_pend" "checkpoint keeps failed repo1 pending"

    assert_file_exists "$RU_STATE_DIR/repo-digests/owner_repo0.md" "digest updated for completed repo0"
    assert_file_not_exists "$RU_STATE_DIR/repo-digests/owner_repo1.md" "digest NOT updated for failed repo1"

    e2e_cleanup
    log_test_pass "$test_name"
}

#------------------------------------------------------------------------------
# Test 2: Missing plan fails and --resume skips completed repo and retries failed repo
#------------------------------------------------------------------------------
test_runtime_limit_stops_last_active_repo() {
    log_test_start "e2e: deadline stops an active review after its queue empties"
    require_review_tools || return 0
    setup_review_env 1
    local spawn="$E2E_TEMP_DIR/started" clock_bin="$E2E_TEMP_DIR/clock" rc=0
    create_tracking_mock_tmux "$spawn"
    mkdir -p "$clock_bin"
    # Advance only ru's budget clock, after the actual session launch.
    cat > "$clock_bin/date" <<'CLOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == +%s ]]; then
    if [[ -s "$REVIEW_TEST_STARTED" ]]; then echo 1700000060; else echo 1700000000; fi
else
    exec "$REVIEW_TEST_DATE" "$@"
fi
CLOCK
    chmod +x "$clock_bin/date"
    local output="$E2E_LOG_DIR/deadline.json" checkpoint="$RU_STATE_DIR/review/review-checkpoint.json"
    REVIEW_TEST_STARTED="$spawn" REVIEW_TEST_DATE="$(command -v date)" PATH="$clock_bin:$PATH" \
        "$E2E_RU_SCRIPT" review --mode=local --plan --parallel=1 --max-runtime=1 --non-interactive --json \
        > "$output" 2> "$E2E_LOG_DIR/deadline.stderr" &
    local pid=$!
    wait_pid "$pid" 30 || rc=$?
    assert_equals 5 "$rc" "Run exits interrupted at its runtime limit"
    assert_equals 'interrupted' "$(jq -r '.data.status' "$output")" "Machine output reports the interruption"
    assert_equals 'pending' "$(jq -r '.data.repos["owner/repo0"].status' "$output")" "Stopped review is no longer running"
    assert_file_exists "$spawn.stops" "Driver was told to stop"
    assert_not_empty "$(cat "$spawn")" "A real review session dispatch reached tmux"
    assert_equals '$42' "$(cat "$spawn.stops")" "Stopped exactly the dispatched stable session ID"
    assert_equals '["owner/repo0"]' "$(jq -c '.pending_repos' "$checkpoint")" "Resume retains the active repository"
    assert_equals '[]' "$(jq -c '.completed_repos' "$checkpoint")" "Unfinished review earns no completion"
    e2e_cleanup
}

test_signal_during_launch_registers_then_stops_session() {
    require_review_tools || return 0
    local scenario
    for scenario in success artifact-failure; do
        log_test_start "e2e: cancellation during $scenario launch cannot orphan the new agent"
        setup_review_env 2
        local spawn="$E2E_TEMP_DIR/started" rc=0
        create_tracking_mock_tmux "$spawn"
        : > "$spawn.signal-during-start"
        [[ "$scenario" != artifact-failure ]] || : > "$spawn.fail-after-start"
        "$E2E_RU_SCRIPT" review --mode=local --plan --parallel=2 --non-interactive --json \
            > "$E2E_LOG_DIR/launch-signal.json" 2> "$E2E_LOG_DIR/launch-signal.stderr" &
        local pid=$!
        wait_pid "$pid" 30 || rc=$?
        assert_equals 5 "$rc" "Launch interruption returns interrupted exit status"
        assert_success "Launch interruption is truthful in machine output" \
            jq -e '.data.status == "interrupted" and ._meta.exit_code == 5' "$E2E_LOG_DIR/launch-signal.json"
        assert_equals 1 "$(wc -l < "$spawn" | tr -d ' ')" "No second repository starts after cancellation"
        assert_equals '$42' "$(cat "$spawn.stops")" "The partially launched stable session is stopped"
        assert_success "Both repositories remain pending after cancelled launch" \
            jq -e '.completed_repos == [] and (.pending_repos | sort) == ["owner/repo0","owner/repo1"]' \
            "$RU_STATE_DIR/review/review-checkpoint.json"
        assert_dir_not_exists "$RU_STATE_DIR/review.lock.d" "Confirmed launch shutdown releases the lock"
        e2e_cleanup
    done
}

test_failed_signal_shutdown_blocks_resume_until_session_absent() {
    require_review_tools || return 0
    log_test_start "e2e: failed shutdown retains ownership until the old agent is absent"
    setup_review_env 1
    local spawn="$E2E_TEMP_DIR/started" rc=0 sid
    create_tracking_mock_tmux "$spawn"
    : > "$spawn.block-stop"
    "$E2E_RU_SCRIPT" review --mode=local --plan --parallel=1 --non-interactive --json \
        > "$E2E_LOG_DIR/blocked-signal.json" 2> "$E2E_LOG_DIR/blocked-signal.stderr" &
    local pid=$!
    wait_for_path "$spawn" 20 || true
    sid=$(cat "$spawn")
    wait_for_mock_local_start "$sid" || true
    sleep 0.2
    kill -TERM "$pid"
    wait_pid "$pid" 25 || rc=$?
    assert_equals 5 "$rc" "Failed stop is still an interrupted invocation"
    assert_dir_exists "$RU_STATE_DIR/review.lock.d" "The live agent retains the global lock"
    assert_file_exists "$RU_STATE_DIR/review.lock.d/shutdown-pending/sessions" "Unconfirmed ownership survives coordinator exit"
    assert_success "Active work stays pending in the recovery checkpoint" \
        jq -e '.completed_repos == [] and .pending_repos == ["owner/repo0"]' \
        "$RU_STATE_DIR/review/review-checkpoint.json"

    rc=0
    "$E2E_RU_SCRIPT" review --resume --dry-run --non-interactive --json \
        > "$E2E_LOG_DIR/blocked-resume.json" 2> "$E2E_LOG_DIR/blocked-resume.stderr" || rc=$?
    assert_equals 1 "$rc" "A stale coordinator PID does not authorize overlap with its live agent"
    assert_file_contains "$E2E_LOG_DIR/blocked-resume.stderr" 'still running' "Resume explains the unresolved session"
    assert_equals 1 "$(wc -l < "$spawn" | tr -d ' ')" "Blocked resume starts no replacement agent"

    # The next list-sessions call observes absence; no production agent is killed.
    mv "$spawn.block-stop" "$spawn.stop-confirmed"
    rc=0
    "$E2E_RU_SCRIPT" review --resume --dry-run --non-interactive --json \
        > "$E2E_LOG_DIR/cleared-resume.json" 2> "$E2E_LOG_DIR/cleared-resume.stderr" || rc=$?
    assert_equals 0 "$rc" "Confirmed absence permits safe stale-lock recovery"
    assert_dir_not_exists "$RU_STATE_DIR/review.lock.d" "Recovered preview releases its own lock"
    assert_file_exists "$RU_STATE_DIR/review/review-checkpoint.json" "Preview preserves resumable work"
    e2e_cleanup
}

test_local_review_retries_require_fresh_provider_results() {
    require_review_tools || return 0
    setup_review_env 1
    export LOCAL_REVIEW_FIXTURE="$E2E_TEMP_DIR/local-provider"
    mkdir -p "$LOCAL_REVIEW_FIXTURE"
    cat > "$E2E_MOCK_BIN/tmux" <<'TMUX'
#!/usr/bin/env bash
case "$1" in
    new-session)
        shift
        while (( $# > 1 )); do
            case "$1" in
                -s) sid="$2"; shift 2 ;;
                -c) wt="$2"; shift 2 ;;
                -d|-P) shift ;;
                -F) shift 2 ;;
                *) exit 2 ;;
            esac
        done
        ( cd "$wt" && exec bash -c "$1" ) </dev/null >/dev/null 2>&1 &
        printf '%s\n' "$!" > "$LOCAL_REVIEW_FIXTURE/$sid.pid"
        printf '%s\n' "$sid" > "$LOCAL_REVIEW_FIXTURE/session"
        printf '$42|%%43\n' ;;
    display-message)
        if [[ "$5" == '#{session_id}|#{session_name}' ]]; then
            printf '$42|%s\n' "$(cat "$LOCAL_REVIEW_FIXTURE/session")"
        else
            printf '$42|%s|%%43|0\n' "$(cat "$LOCAL_REVIEW_FIXTURE/session")"
        fi ;;
    has-session)
        pid_file="$LOCAL_REVIEW_FIXTURE/${3#=}.pid"
        [[ -f "$pid_file" ]] && kill -0 "$(cat "$pid_file")" 2>/dev/null ;;
    list-sessions|kill-session) exit 0 ;;
    -V) echo "tmux 3.4" ;;
    *) exit 2 ;;
esac
TMUX
    cat > "$E2E_MOCK_BIN/claude" <<'CLAUDE'
#!/usr/bin/env bash
set -eu
[[ "$#" -eq 4 || ( "$#" -eq 6 && "$LOCAL_REVIEW_MODE" == question_success ) ]] || exit 2
[[ "$1" == -p && "$2" == --output-format && "$3" == stream-json && "$4" == --verbose ]] || exit 2
jq -nc --arg mode "$LOCAL_REVIEW_MODE" --args '{mode:$mode,args:$ARGS.positional}' -- "$@" >> "$LOCAL_REVIEW_FIXTURE/argv.jsonl"
cat > "$LOCAL_REVIEW_FIXTURE/last-prompt"
if [[ "$LOCAL_REVIEW_MODE" == question_success ]]; then
    provider_id=11111111-1111-4111-8111-111111111111
    if [[ "$#" -eq 4 ]]; then
        question_file=$(sed -n 's/^Request path: //p' "$LOCAL_REVIEW_FIXTURE/last-prompt" | tail -1)
        [[ -n "$question_file" ]] || exit 75
        attempt_dir="${question_file%/*}"
        jq -n --arg attempt_id "${attempt_dir##*/}" \
            '{schema_version:1,attempt_id:$attempt_id,turn:1,question:"Should I fix the parser?",
              options:[{label:"Fix",description:"Repair the parser"},{label:"Skip",description:"Leave unchanged"}],recommended:"Fix"}' \
            > "$question_file.tmp"
        mv "$question_file.tmp" "$question_file"
        jq -nc --arg sid "$provider_id" '{type:"result",subtype:"success",is_error:false,session_id:$sid}'
        exit 0
    fi
    [[ "$5" == --resume && "$6" == "$provider_id" ]] || exit 76
    [[ "$(head -1 "$LOCAL_REVIEW_FIXTURE/last-prompt")" == Fix ]] || exit 77
fi
if [[ "$LOCAL_REVIEW_MODE" == empty ]]; then
    echo 'New attempt produced no plan'
    printf '%s\n' '{"type":"result","status":"success"}'
    exit 0
fi
mapping=$(dirname "$PWD")/mapping.json
run_id=$(basename "$(dirname "$mapping")")
jq -n --arg run "$run_id" --arg path "$PWD" --arg mode "$LOCAL_REVIEW_MODE" --slurpfile m "$mapping" '
    $m[0]["owner/repo0"] as $repo |
    {schema_version:1,run_id:$run,repo:"owner/repo0",worktree_path:$path,
     items:[{type:"issue",number:42,title:"Test issue",priority:"high",decision:"fix",risk_level:"low"},
            {type:"pr",number:7,title:"Test PR",priority:"low",decision:"skip",risk_level:"low"}],
     git:{branch:$repo.branch,base_ref:$repo.base_ref,base_sha:$repo.base_sha,commits:[]},
     metadata:{started_at:"2026-10-13T10:00:00Z",completed_at:"2026-10-13T10:01:00Z",model:"controlled",driver:"local"}} |
    if $mode == "partial" then .items |= .[:1]
    elif $mode == "substituted" then .items[1].type = "issue"
    elif $mode == "unanswered" then
        .questions=[{id:"q1",prompt:"Should I fix the parser?",answered:false}]
    elif $mode == "question_success" then
        .questions=[{id:"q1",prompt:"Should I fix the parser?",answered:true,answer:"Fix",answered_at:"2026-10-13T10:01:00Z"}]
    else . end
' > .ru/review-plan.json
if [[ "$LOCAL_REVIEW_MODE" == question_success ]]; then
    jq -nc --arg sid "$provider_id" '{type:"result",subtype:"success",is_error:false,session_id:$sid}'
else
    printf '%s\n' '{"type":"result","status":"success"}'
fi
[[ "$LOCAL_REVIEW_MODE" != fail ]] || exit 17
CLAUDE
    chmod +x "$E2E_MOCK_BIN/tmux" "$E2E_MOCK_BIN/claude"

    local mode rc run_id="" wt="" checkpoint="$RU_STATE_DIR/review/review-checkpoint.json"
    local -a args=(review --mode=local --parallel=1 --plan --json --non-interactive)
    for mode in fail empty partial substituted unanswered success; do
        rc=0
        LOCAL_REVIEW_MODE="$mode" "$E2E_RU_SCRIPT" "${args[@]}" > "$E2E_LOG_DIR/$mode.out" 2> "$E2E_LOG_DIR/$mode.err" &
        wait_pid "$!" 45 || rc=$?
        case "$mode" in
            fail)
                assert_equals 1 "$rc" "A provider exit of 17 defeats its own success event and valid plan"
                if [[ ! -f "$checkpoint" ]]; then
                    assert_file_exists "$checkpoint" "Failed provider must leave the repository resumable"
                    e2e_cleanup
                    return 1
                fi
                run_id=$(jq -r .run_id "$checkpoint")
                wt=$(jq -r '.["owner/repo0"].worktree_path' "$RU_STATE_DIR/worktrees/$run_id/mapping.json")
                assert_equals 17 "$(cat "$wt/.ru/session.exit")" "The real direct-log runner records the provider exit"
                assert_file_exists "$wt/.ru/review-plan.json" "A failed provider can leave a valid-looking plan behind"
                args+=(--resume)
                ;;
            empty)
                assert_equals 1 "$rc" "A resumed provider exiting zero without writing a new plan cannot complete"
                assert_equals no_plan "$(jq -r '.repos["owner/repo0"].outcome' "$RU_STATE_DIR/review/review-state.json")" "The retry cannot reuse the failed provider's plan"
                assert_equals $'New attempt produced no plan\n{"type":"result","status":"success"}' "$(cat "$wt/.ru/session.log")" "Only the retry's output and successful terminal event appear in the current log"
                assert_success "The earlier provider plan is preserved for inspection" bash -c '[[ -n "$(find "$1" -name review-plan.json.previous -print -quit)" ]]' _ "$wt/.ru"
                ;;
            partial|substituted|unanswered)
                local expected_outcome=item_mismatch
                [[ "$mode" != unanswered ]] || expected_outcome=unanswered_questions
                assert_equals 1 "$rc" "A fresh $mode plan cannot complete the assigned review"
                assert_equals "$expected_outcome" "$(jq -r '.data.repos["owner/repo0"].outcome' "$E2E_LOG_DIR/$mode.out")" "Report preserves the final-plan rejection reason"
                assert_equals '[0,0,0]' "$(jq -c '.data.summary | [.repos_reviewed,.items_processed,.items_fixed]' "$E2E_LOG_DIR/$mode.out")" "Rejected plans earn no repository, item or decision credit"
                assert_equals '["owner/repo0"]' "$(jq -c '.pending_repos' "$checkpoint")" "Incomplete assignment remains resumable"
                ;;
            success)
                assert_equals 0 "$rc" "A subsequent retry with a fresh plan and successful provider exit completes"
                assert_equals completed "$(jq -r '.data.repos["owner/repo0"].status' "$E2E_LOG_DIR/$mode.out")" "The recovered repository is marked complete"
                assert_equals '[1,2,1,1]' "$(jq -c '.data.summary | [.repos_reviewed,.items_processed,.items_fixed,.items_skipped]' "$E2E_LOG_DIR/$mode.out")" "Only the final complete review contributes counts"
                assert_file_not_exists "$checkpoint" "Recovery clears the checkpoint"
                ;;
        esac
    done
    local remote_before
    remote_before=$(git --git-dir="$E2E_TEMP_DIR/remotes/repo0.git" show-ref)
    rc=0
    LOCAL_REVIEW_MODE=question_success "$E2E_RU_SCRIPT" review --mode=local --parallel=1 --plan --json \
        --non-interactive --auto-answer=auto --skip-days=0 > "$E2E_LOG_DIR/question.out" 2> "$E2E_LOG_DIR/question.err" &
    wait_pid "$!" 45 || rc=$?
    assert_equals 0 "$rc" "A real runner question, recommended answer and exact resume complete the CLI review"
    assert_equals completed "$(jq -r '.data.repos["owner/repo0"].status' "$E2E_LOG_DIR/question.out")" "Answered review is marked complete"
    assert_equals '[1,2,1,1]' "$(jq -c '.data.summary | [.repos_reviewed,.items_processed,.items_fixed,.items_skipped]' "$E2E_LOG_DIR/question.out")" "Question handoff preserves complete assignment credit"
    assert_success "The CLI starts one initial call and one exact-ID resume" jq -es '
        [.[] | select(.mode == "question_success") | .args] ==
        [["-p","--output-format","stream-json","--verbose"],
         ["-p","--output-format","stream-json","--verbose","--resume","11111111-1111-4111-8111-111111111111"]]
    ' "$LOCAL_REVIEW_FIXTURE/argv.jsonl"
    run_id=$(jq -r '.data.run_id' "$E2E_LOG_DIR/question.out")
    wt=$(jq -r '.["owner/repo0"].worktree_path' "$RU_STATE_DIR/worktrees/$run_id/mapping.json")
    assert_success "The final plan records the acknowledged answer" jq -e '.questions[0] | .answered == true and .answer == "Fix"' "$wt/.ru/review-plan.json"
    assert_equals 0 "$(cat "$wt/.ru/session.exit")" "The full CLI observes a successful final provider exit"
    assert_file_not_exists "$checkpoint" "Question-driven completion clears the checkpoint"
    assert_equals "$remote_before" "$(git --git-dir="$E2E_TEMP_DIR/remotes/repo0.git" show-ref)" "Planning and resumption do not publish remote changes"
    e2e_cleanup
}

test_no_plan_fails_and_resume_skips_completed_repo() {
    local test_name="e2e: no_plan fails cleanly and --resume skips completed repo"
    log_test_start "$test_name"
    require_review_tools || { log_test_pass "$test_name"; return 0; }

    setup_review_env 2
    local spawn_log1="$E2E_TEMP_DIR/spawns_pass1.log"
    create_tracking_mock_tmux "$spawn_log1"

    "$E2E_RU_SCRIPT" review --mode=local --parallel=1 --plan --json --non-interactive >"$E2E_LOG_DIR/p1.stdout" 2>"$E2E_LOG_DIR/p1.stderr" &
    local pid1=$!
    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_path "$info_file" 15 || true
    local run_id=""
    run_id=$(jq -r ".run_id // empty" "$info_file" 2>/dev/null)
    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping_repos "$mapping_file" 2 15 || true

    write_valid_plan_for_repo "$run_id" "owner/repo0"
    write_pipe_event "$run_id" "owner/repo0" "{\"type\":\"result\",\"status\":\"success\"}"
    write_pipe_event "$run_id" "owner/repo1" "{\"type\":\"result\",\"status\":\"success\"}"

    local rc1=0
    wait_pid "$pid1" 25 || rc1=$?
    assert_equals "1" "$rc1" "missing review-plan.json causes exit 1"

    local state_file="$RU_STATE_DIR/review/review-state.json"
    local r1_out="" r1_st=""
    r1_out=$(jq -r ".repos[\"owner/repo1\"].outcome" "$state_file" 2>/dev/null)
    r1_st=$(jq -r ".repos[\"owner/repo1\"].status" "$state_file" 2>/dev/null)
    assert_equals "no_plan" "$r1_out" "repo1 outcome recorded as no_plan"
    assert_equals "error" "$r1_st" "repo1 status recorded as error"

    local ckpt="$RU_STATE_DIR/review/review-checkpoint.json"
    assert_file_exists "$ckpt" "checkpoint retained after no_plan failure"
    local c_done="" c_pend=""
    c_done=$(jq -r ".completed_repos | join(\",\")" "$ckpt" 2>/dev/null)
    c_pend=$(jq -r ".pending_repos | join(\",\")" "$ckpt" 2>/dev/null)
    assert_equals "owner/repo0" "$c_done" "checkpoint retains completed repo0"
    assert_equals "owner/repo1" "$c_pend" "checkpoint retains failed repo1 in pending"

    local repo1_gql="" resume_gql=""
    repo1_gql=$(e2e_graphql_repo_with_items "owner/repo1")
    resume_gql="{\"data\":{\"repo0\":${repo1_gql}}}"
    e2e_create_mock_gh 0 "$resume_gql"
    local spawn_log2="$E2E_TEMP_DIR/spawns_pass2.log"
    create_tracking_mock_tmux "$spawn_log2"
    "$E2E_RU_SCRIPT" review --mode=local --parallel=1 --plan --resume --json --non-interactive >"$E2E_LOG_DIR/p2.stdout" 2>"$E2E_LOG_DIR/p2.stderr" &
    local pid2=$!
    wait_for_path "$info_file" 15 || true
    wait_for_mapping_repos "$mapping_file" 1 15 || true

    write_valid_plan_for_repo "$run_id" "owner/repo1"
    write_pipe_event "$run_id" "owner/repo1" "{\"type\":\"result\",\"status\":\"success\"}"

    local rc2=0
    wait_pid "$pid2" 25 || rc2=$?
    assert_equals "0" "$rc2" "resumed run completes cleanly with exit 0"
    local st2=""
    st2=$(jq -r ".data.status" "$E2E_LOG_DIR/p2.stdout" 2>/dev/null)
    assert_equals "complete" "$st2" "resumed completion status is complete"
    assert_file_not_exists "$ckpt" "checkpoint cleared ONLY after resumed run succeeds"

    local repo0_spawns=0 repo1_spawns=0
    repo0_spawns=$(grep -c "owner-repo0" "$spawn_log2" 2>/dev/null || true)
    repo1_spawns=$(grep -c "owner-repo1" "$spawn_log2" 2>/dev/null || true)
    assert_equals "0" "$repo0_spawns" "resume skipped already-completed owner/repo0"
    assert_equals "1" "$repo1_spawns" "resume retried failed owner/repo1 exactly once"

    e2e_cleanup
    log_test_pass "$test_name"
}

# A resume selection is an admission limit, not permission to forget the rest
# of the saved run. Exercise the complete CLI, checkpoint writer and scheduler.
test_scoped_resume_retains_unselected_repositories() {
    require_review_tools || return 0
    local selection
    for selection in pattern budget; do
        setup_review_env 2
        local run_id="resume-selection-$selection"
        local checkpoint="$RU_STATE_DIR/review/review-checkpoint.json"
        mkdir -p "${checkpoint%/*}"
        jq -n --arg run "$run_id" '{version:1,run_id:$run,mode:"plan",config_hash:"",
            repos_total:3,repos_completed:1,repos_pending:2,questions_pending:0,
            completed_repos:["owner/completed"],pending_repos:["owner/repo0","owner/repo1"]}' > "$checkpoint"

        local -a selection_args=()
        if [[ "$selection" == pattern ]]; then
            selection_args=(--repos=owner/repo0)
            e2e_create_mock_gh 0 "{\"data\":{\"repo0\":$(e2e_graphql_repo_with_items owner/repo0)}}"
        else
            selection_args=(--max-repos=1)
        fi
        local first_starts="$E2E_TEMP_DIR/scoped-starts" first_out="$E2E_LOG_DIR/scoped.json"
        create_tracking_mock_tmux "$first_starts"
        "$E2E_RU_SCRIPT" review --resume --mode=local --parallel=1 --plan --json --non-interactive \
            "${selection_args[@]}" > "$first_out" 2> "$E2E_LOG_DIR/scoped.stderr" &
        local first_pid=$!
        local mapping="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
        wait_for_mapping_repos "$mapping" 1 15 || true
        write_valid_plan_for_repo "$run_id" owner/repo0
        write_pipe_event "$run_id" owner/repo0 '{"type":"result","status":"success"}'
        local first_rc=0
        wait_pid "$first_pid" 25 || first_rc=$?

        assert_equals 5 "$first_rc" "$selection resume reports unfinished saved work"
        assert_file_exists "$checkpoint" "$selection resume preserves its checkpoint"
        assert_success "$selection retains exactly the unselected repository" jq -e \
            '.pending_repos == ["owner/repo1"] and .completed_repos == ["owner/completed","owner/repo0"] and
             .repos_total == 3 and .repos_completed == 2 and .repos_pending == 1' "$checkpoint"
        assert_equals 5 "$(jq -r '._meta.exit_code' "$first_out")" "$selection JSON agrees with the resumable exit"
        assert_equals 1 "$(wc -l < "$first_starts" | tr -d ' ')" "$selection starts only its selected repository"
        if [[ ! -f "$checkpoint" ]]; then
            e2e_cleanup
            continue
        fi

        # Keep the same run, then consume the retained repository without
        # replaying either the prior completion or this batch's completed repo.
        e2e_create_mock_gh 0 "{\"data\":{\"repo0\":$(e2e_graphql_repo_with_items owner/repo1)}}"
        local second_starts="$E2E_TEMP_DIR/remaining-starts" second_out="$E2E_LOG_DIR/remaining.json"
        create_tracking_mock_tmux "$second_starts"
        "$E2E_RU_SCRIPT" review --resume --mode=local --parallel=1 --plan --json --non-interactive \
            > "$second_out" 2> "$E2E_LOG_DIR/remaining.stderr" &
        local second_pid=$!
        wait_for_mapping_repos "$mapping" 2 15 || true
        write_valid_plan_for_repo "$run_id" owner/repo1
        write_pipe_event "$run_id" owner/repo1 '{"type":"result","status":"success"}'
        local second_rc=0
        wait_pid "$second_pid" 25 || second_rc=$?
        assert_equals 0 "$second_rc" "$selection remaining work resumes successfully"
        assert_file_not_exists "$checkpoint" "$selection checkpoint clears after all saved work finishes"
        assert_equals "ru-review-$run_id-owner-repo1" "$(cat "$second_starts")" "$selection resume launches only the remaining repository"
        e2e_cleanup
    done
}

test_empty_resume_selection_preserves_checkpoint() {
    require_review_tools || return 0
    local selection
    for selection in pattern priority removed; do
        setup_review_env 2
        local checkpoint="$RU_STATE_DIR/review/review-checkpoint.json"
        mkdir -p "${checkpoint%/*}"
        jq -n --arg run "resume-empty-$selection" '{version:1,run_id:$run,mode:"plan",config_hash:"",
            repos_total:3,repos_completed:1,repos_pending:2,questions_pending:0,
            completed_repos:["owner/completed"],pending_repos:["owner/repo0","owner/repo1"]}' > "$checkpoint"
        cp "$checkpoint" "$E2E_TEMP_DIR/checkpoint-before.json"
        local starts="$E2E_TEMP_DIR/empty-starts" out="$E2E_LOG_DIR/empty.json"
        create_tracking_mock_tmux "$starts"
        local -a selection_args=()
        case "$selection" in
            pattern) selection_args=(--repos=owner/not-configured) ;;
            priority) selection_args=(--priority=critical) ;;
            removed) : > "$RU_CONFIG_DIR/repos.d/public.txt" ;;
        esac
        local rc=0
        "$E2E_RU_SCRIPT" review --resume --mode=local --plan --json --non-interactive \
            "${selection_args[@]}" > "$out" 2> "$E2E_LOG_DIR/empty.stderr" || rc=$?
        assert_equals 5 "$rc" "$selection empty selection cannot complete unprocessed saved work"
        assert_success "$selection leaves the saved checkpoint byte-for-byte intact" cmp -s \
            "$E2E_TEMP_DIR/checkpoint-before.json" "$checkpoint"
        assert_equals 5 "$(jq -r '._meta.exit_code' "$out")" "$selection empty selection reports its resumable status in JSON"
        assert_file_not_exists "$starts" "$selection empty selection starts no agents"
        e2e_cleanup
    done

    # A complete, unfiltered query proving that the pending repo now has no
    # open items may finish the run; mere exclusion by a selector may not.
    setup_review_env 1
    local checkpoint="$RU_STATE_DIR/review/review-checkpoint.json"
    mkdir -p "${checkpoint%/*}"
    jq -n '{version:1,run_id:"resume-empty-verified",mode:"plan",config_hash:"",
        repos_total:1,repos_completed:0,repos_pending:1,questions_pending:0,
        completed_repos:[],pending_repos:["owner/repo0"]}' > "$checkpoint"
    e2e_create_mock_gh 0 "{\"data\":{\"repo0\":$(e2e_graphql_repo_empty owner/repo0)}}"
    create_tracking_mock_tmux "$E2E_TEMP_DIR/verified-empty-starts"
    local rc=0
    "$E2E_RU_SCRIPT" review --resume --mode=local --plan --json --non-interactive \
        > "$E2E_LOG_DIR/verified-empty.json" 2> "$E2E_LOG_DIR/verified-empty.stderr" || rc=$?
    assert_equals 0 "$rc" "Verified empty backlog completes the saved run"
    assert_file_not_exists "$checkpoint" "Verified empty backlog may clear its checkpoint"
    e2e_cleanup
}

#------------------------------------------------------------------------------
# Test 3: Local driver direct logging (no FIFO deadlock) + non-zero exit tracking
#------------------------------------------------------------------------------
test_local_driver_direct_log_no_fifo_deadlock_and_nonzero_exit() {
    local test_name="e2e: local driver avoids FIFO deadlock and tracks non-zero exit"
    log_test_start "$test_name"
    if ! command -v jq &>/dev/null; then
        skip_test "jq required"
        return 0
    fi

    e2e_setup
    local wt_ok="$E2E_TEMP_DIR/wt_ok"
    local wt_fail="$E2E_TEMP_DIR/wt_fail"
    local fake_bin="$E2E_TEMP_DIR/fake_claude_bin"
    mkdir -p "$wt_ok" "$wt_fail" "$fake_bin"

    local shb="#""!/usr/bin/env bash"
    printf "%s\n" \
        "$shb" \
        'prompt=$(cat)' \
        "if [[ \"\$prompt\" == *\"FAIL_17\"* ]]; then" \
        "  echo \"provider fatal error\"" \
        "  exit 17" \
        "fi" \
        "python3 -c \"print(\\\"x\\\" * 131072)\"" \
        "printf \"{\\\"type\\\":\\\"result\\\",\\\"status\\\":\\\"success\\\"}\\n\"" \
        "exit 0" > "$fake_bin/claude"
    chmod +x "$fake_bin/claude"

    local sid_ok="ru-local-ok-$$"
    local sid_fail="ru-local-fail-$$"

    local driver_out="" sub_rc=0
    driver_out=$(
        export PATH="$fake_bin:$PATH"
        source_ru_function "ensure_dir"
        source_ru_function "json_escape"
        source_ru_function "local_driver_start_session"
        source_ru_function "local_driver_get_session_state"
        source_ru_function "local_driver_exit_receipt"
        source_ru_function "local_driver_stop_session"
        source_ru_function "local_driver_session_record"
        source_ru_function "local_driver_owned_pane"
        source_ru_function "local_driver_question_prompt"
        source_ru_function "local_driver_publish_turn"
        source_ru_function "local_driver_publish_exit"
        source_ru_function "local_driver_run_turns"
        log_error() { echo "ERR: $*" >&2; }
        get_worktree_for_session() {
            case "$1" in
                "$sid_ok") echo "$wt_ok" ;;
                "$sid_fail") echo "$wt_fail" ;;
            esac
        }

        local_driver_start_session "$wt_ok" "$sid_ok" "BIG_OK" >/dev/null || exit 11
        local_driver_start_session "$wt_fail" "$sid_fail" "FAIL_17" >/dev/null || exit 12

        local start_t now_t
        start_t=$(date +%s)
        while [[ ! -f "$wt_ok/.ru/session.exit" || ! -f "$wt_fail/.ru/session.exit" ]]; do
            now_t=$(date +%s)
            if [[ $((now_t - start_t)) -ge 12 ]]; then
                local_driver_stop_session "$sid_ok"
                local_driver_stop_session "$sid_fail"
                exit 13
            fi
            sleep 0.2
        done

        local st_ok="" st_fail="" s1="" s2="" e2=""
        st_ok=$(local_driver_get_session_state "$sid_ok")
        st_fail=$(local_driver_get_session_state "$sid_fail")
        local_driver_stop_session "$sid_ok"
        local_driver_stop_session "$sid_fail"
        s1=$(echo "$st_ok" | jq -r ".state")
        s2=$(echo "$st_fail" | jq -r ".state")
        e2=$(echo "$st_fail" | jq -r ".exit_code")
        printf "%s|%s|%s\n" "$s1" "$s2" "$e2"
    ) || sub_rc=$?

    assert_equals "0" "$sub_rc" "local driver sessions completed without FIFO deadlock"
    assert_equals "complete|error|17" "$driver_out" "local driver distinguishes exit 0 (complete) vs exit 17 (error)"
    assert_file_not_exists "$wt_ok/.ru/events.pipe" "no unread events.pipe FIFO created"
    local log_bytes=0
    [[ ! -f "$wt_ok/.ru/session.log" ]] || log_bytes=$(wc -c < "$wt_ok/.ru/session.log")
    assert_success "session.log captured more than 128 KiB directly" test "$log_bytes" -gt 131072

    e2e_cleanup
    log_test_pass "$test_name"
}

#------------------------------------------------------------------------------
# Test 4: Non-interactive --auto-answer=fail fails closed with exit 3 + checkpoint
#------------------------------------------------------------------------------
test_non_interactive_auto_answer_fail_blocks_cleanly() {
    local test_name="e2e: non-interactive --auto-answer=fail exits 3 and retains checkpoint"
    log_test_start "$test_name"
    require_review_tools || { log_test_pass "$test_name"; return 0; }

    setup_review_env 1
    local spawn_log="$E2E_TEMP_DIR/spawns.log"
    create_tracking_mock_tmux "$spawn_log"

    local out_file="$E2E_LOG_DIR/ni_fail.stdout"
    local err_file="$E2E_LOG_DIR/ni_fail.stderr"
    "$E2E_RU_SCRIPT" review --mode=local --parallel=1 --plan --non-interactive --auto-answer=fail --json >"$out_file" 2>"$err_file" &
    local pid=$!

    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_path "$info_file" 15 || true
    local run_id=""
    run_id=$(jq -r ".run_id // empty" "$info_file" 2>/dev/null)
    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping_repos "$mapping_file" 1 15 || true

    local q_line=""
    q_line=$(printf "%b" "{\"type\":\"tool_use\",\"id\":\"toolu_ni_1\",\"name\":\"AskUserQuestion\",\"input\":{\"questions\":[{\"question\":\"Proceed with refactor?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}}\nclaude>")
    write_pipe_event "$run_id" "owner/repo0" "$q_line"

    local rc=0
    wait_pid "$pid" 25 || rc=$?
    assert_equals "3" "$rc" "non-interactive --auto-answer=fail exits 3 (blocking failure)"
    local st=""
    st=$(jq -r ".data.status" "$out_file" 2>/dev/null)
    assert_equals "failed" "$st" "completion status is failed"
    assert_file_exists "$RU_STATE_DIR/review/review-checkpoint.json" "checkpoint preserved when non-interactive fails"

    e2e_cleanup
    log_test_pass "$test_name"
}

#------------------------------------------------------------------------------
# Test 5: Dashboard refuses non-TTY, --non-interactive, and --dry-run fast
#------------------------------------------------------------------------------
test_dashboard_non_tty_and_conflicting_flag_refusals() {
    local test_name="e2e: dashboard refuses non-TTY, --non-interactive, and --dry-run"
    log_test_start "$test_name"
    require_review_tools || { log_test_pass "$test_name"; return 0; }

    setup_review_env 1

    local rc=0 out="" reason="" meta_rc=""
    out=$(timeout 10 "$E2E_RU_SCRIPT" --json review --dashboard < /dev/null 2>/dev/null) || rc=$?
    assert_equals "3" "$rc" "ru review --dashboard without TTY exits 3 immediately"
    reason=$(printf "%s\n" "$out" | jq -r ".data.error.reason" 2>/dev/null)
    meta_rc=$(printf "%s\n" "$out" | jq -r "._meta.exit_code" 2>/dev/null)
    assert_equals "tty_required" "$reason" "non-TTY refusal reason is tty_required"
    assert_equals "3" "$meta_rc" "non-TTY refusal envelope exit_code is 3"

    rc=0
    local human_err=""
    human_err=$(timeout 10 "$E2E_RU_SCRIPT" review --dashboard < /dev/null 2>&1) || rc=$?
    assert_equals "3" "$rc" "human ru review --dashboard without TTY exits 3"
    assert_contains "$human_err" "interactive terminal" "human non-TTY refusal prints diagnostic to stderr"

    rc=0
    out=$(timeout 10 "$E2E_RU_SCRIPT" --json review --dashboard --non-interactive < /dev/null 2>/dev/null) || rc=$?
    assert_equals "4" "$rc" "ru review --dashboard --non-interactive exits 4"
    reason=$(printf "%s\n" "$out" | jq -r ".data.error.reason" 2>/dev/null)
    assert_equals "conflicting_options" "$reason" "--dashboard --non-interactive emits conflicting_options"

    rc=0
    out=$(timeout 10 "$E2E_RU_SCRIPT" --json review --dashboard --dry-run < /dev/null 2>/dev/null) || rc=$?
    assert_equals "4" "$rc" "ru review --dashboard --dry-run exits 4"
    reason=$(printf "%s\n" "$out" | jq -r ".data.error.reason" 2>/dev/null)
    assert_equals "conflicting_options" "$reason" "--dashboard --dry-run emits conflicting_options"

    e2e_cleanup
    log_test_pass "$test_name"
}

#------------------------------------------------------------------------------
# Test 6a: Live dashboard in real PTY wires pause/resume to real scheduler
#------------------------------------------------------------------------------
test_dashboard_pty_pause_resume_controls_scheduler() {
    local test_name="e2e: dashboard PTY p/r genuinely pauses and resumes scheduler admission"
    log_test_start "$test_name"
    require_review_tools || { log_test_pass "$test_name"; return 0; }

    setup_review_env 2
    local spawn_log="$E2E_TEMP_DIR/dash_spawns.log"
    create_tracking_mock_tmux "$spawn_log"

    local pty_driver="$E2E_TEMP_DIR/pty_pause_resume.py"
    cat << 'PYEND' > "$pty_driver"
import json, os, pty, select, subprocess, sys, time

ru_script, state_dir, spawn_log, transcript_path = sys.argv[1:5]
master_fd, slave_fd = pty.openpty()
env = os.environ.copy()
env["TERM"] = "xterm-256color"
env["RU_REVIEW_POLL_INTERVAL"] = "1"
env["RU_STATE_DIR"] = state_dir

proc = subprocess.Popen(
    [ru_script, "review", "--dashboard", "--mode=local", "--parallel=1", "--plan"],
    stdin=slave_fd, stdout=slave_fd, stderr=slave_fd, env=env, close_fds=True,
)
os.close(slave_fd)

buf = bytearray()
def drain(seconds=0.3):
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([master_fd], [], [], 0.05)
        if r:
            try:
                chunk = os.read(master_fd, 4096)
                if not chunk:
                    break
                buf.extend(chunk)
            except OSError:
                break

def wait_file(path, timeout=15):
    deadline = time.time() + timeout
    while time.time() < deadline:
        drain(0.1)
        if os.path.exists(path):
            return True
    return False

def wait_cond(fn, timeout=15):
    deadline = time.time() + timeout
    while time.time() < deadline:
        drain(0.15)
        if fn():
            return True
    return False

def write_plan_and_complete(run_id, mapping_path, repo_id):
    with open(mapping_path) as f:
        mapping = json.load(f)[repo_id]
    wt = mapping["worktree_path"]
    assert wait_file(os.path.join(wt, ".ru", "session.state")), "local review session did not start"
    os.makedirs(os.path.join(wt, ".ru"), exist_ok=True)
    plan = {
        "schema_version": 1,
        "run_id": run_id,
        "repo": repo_id,
        "worktree_path": wt,
        "items": [{"type": "issue", "number": 42, "title": "Test issue", "priority": "high", "decision": "fix", "risk_level": "low"},
                  {"type": "pr", "number": 7, "title": "Test PR", "priority": "low", "decision": "skip", "risk_level": "low"}],
        "git": {"branch": mapping["branch"], "base_ref": mapping["base_ref"], "base_sha": mapping["base_sha"], "commits": []},
        "metadata": {"started_at": "2026-10-13T10:00:00Z", "completed_at": "2026-10-13T10:01:00Z", "model": "controlled", "driver": "local"},
    }
    with open(os.path.join(wt, ".ru", "review-plan.json"), "w") as f:
        json.dump(plan, f)
    pipes_dir = os.path.join(state_dir, "pipes")
    os.makedirs(pipes_dir, exist_ok=True)
    sid = f"ru-review-{run_id}-{repo_id.replace('/', '-')}"
    with open(os.path.join(pipes_dir, f"{sid}.pipe.log"), "w") as f:
        f.write('{"type":"result","status":"success"}\n')
    with open(os.path.join(wt, ".ru", "session.log"), "w") as f:
        f.write('{"type":"result","status":"success"}\n')
    with open(os.path.join(wt, ".ru", "session.state")) as f:
        session = json.load(f)
    current = {"attempt_id": session["attempt_id"], "turn": 1, "state": "complete"}
    for name, payload in [("current.json", current), ("exit.json", dict(current, exit_code=0))]:
        path = os.path.join(session["attempt_dir"], name)
        with open(path + ".tmp", "w") as f:
            json.dump(payload, f)
        os.replace(path + ".tmp", path)
    exit_path = os.path.join(wt, ".ru", "session.exit")
    with open(exit_path + ".tmp", "w") as f:
        f.write('0\n')
    os.replace(exit_path + ".tmp", exit_path)

def spawn_count(substr):
    if not os.path.exists(spawn_log):
        return 0
    with open(spawn_log) as f:
        return sum(1 for line in f if substr in line)

def repo_status(repo_id):
    sf = os.path.join(state_dir, "review", "review-state.json")
    if not os.path.exists(sf):
        return ""
    try:
        with open(sf) as f:
            return json.load(f).get("repos", {}).get(repo_id, {}).get("status", "")
    except Exception:
        return ""

try:
  info_file = os.path.join(state_dir, "review.lock.info")
  assert wait_file(info_file, 15), "lock info not created"
  with open(info_file) as f:
      run_id = json.load(f)["run_id"]
  mapping_path = os.path.join(state_dir, "worktrees", run_id, "mapping.json")
  assert wait_file(mapping_path, 15), "mapping.json not created"
  assert wait_cond(lambda: spawn_count("owner-repo0") >= 1, 15), "repo0 never started"

  # Pause scheduler via PTY 'p'
  os.write(master_fd, b"p")
  pause_file = os.path.join(state_dir, "review", "review.paused")
  assert wait_cond(lambda: os.path.exists(pause_file) and b"[PAUSED]" in buf, 10), "dashboard pause did not activate"

  # Complete repo0 while paused; repo1 MUST NOT be admitted
  write_plan_and_complete(run_id, mapping_path, "owner/repo0")
  assert wait_cond(lambda: repo_status("owner/repo0") == "completed", 15), "repo0 did not complete"
  drain(2.2)
  spawns_while_paused = spawn_count("owner-repo1")
  assert spawns_while_paused == 0, f"repo1 admitted while paused (spawns={spawns_while_paused})"

  # Resume scheduler via PTY 'r'; repo1 MUST now be admitted
  os.write(master_fd, b"r")
  assert wait_cond(lambda: (not os.path.exists(pause_file)) and spawn_count("owner-repo1") == 1, 15), "resume did not admit repo1"

  # Complete repo1 and quit via PTY 'q'
  write_plan_and_complete(run_id, mapping_path, "owner/repo1")
  assert wait_cond(lambda: repo_status("owner/repo1") == "completed", 15), "repo1 did not complete"
  os.write(master_fd, b"q")
  drain(0.5)
  rc = proc.wait(timeout=15)
  print(f"PTY_EXIT={rc}")
  sys.exit(rc)
finally:
  if proc.poll() is None:
      proc.terminate()
      try:
          proc.wait(timeout=5)
      except subprocess.TimeoutExpired:
          proc.kill()
  try:
      os.close(master_fd)
  except OSError:
      pass
  with open(transcript_path, "wb") as f:
      f.write(buf)
PYEND

    local pty_transcript="$E2E_LOG_DIR/pty_pause_resume.txt"
    local pty_rc=0
    python3 "$pty_driver" "$E2E_RU_SCRIPT" "$RU_STATE_DIR" "$spawn_log" "$pty_transcript" >"$E2E_LOG_DIR/pty_pr.stdout" 2>"$E2E_LOG_DIR/pty_pr.stderr" || pty_rc=$?
    if [[ "$pty_rc" -ne 0 ]]; then cat "$E2E_LOG_DIR/pty_pr.stderr" >&2 || true; fi
    assert_equals "0" "$pty_rc" "live dashboard PTY pause/resume/complete/quit exits 0"
    assert_file_not_exists "$RU_STATE_DIR/review/review-checkpoint.json" "checkpoint cleared after all repos completed in dashboard"
    assert_file_not_exists "$RU_STATE_DIR/review/review.paused" "pause state cleaned up on dashboard exit"

    e2e_cleanup
    log_test_pass "$test_name"
}

#------------------------------------------------------------------------------
# Test 6b: Dashboard apply ('a') and bulk apply ('b') route through shared engine
#------------------------------------------------------------------------------
test_dashboard_pty_apply_and_bulk_apply_use_shared_engine() {
    local test_name="e2e: dashboard a/b actions route through shared apply_review_plan_for_repo"
    log_test_start "$test_name"
    require_review_tools || { log_test_pass "$test_name"; return 0; }

    setup_review_env 1
    mkdir -p "$RU_CONFIG_DIR/review-policies.d"
    printf 'REVIEW_ALLOW_PUSH="true"\nREVIEW_REQUIRE_APPROVAL="true"\n' | tee "$RU_CONFIG_DIR/review-policies.d/_default" >/dev/null
    local repo_path="$RU_PROJECTS_DIR/repo0"
    local bare_path="$E2E_TEMP_DIR/remotes/repo0.git"
    local spawn_log="$E2E_TEMP_DIR/apply_spawns.log"
    create_tracking_mock_tmux "$spawn_log"

    # Add an executable shell test suite that initially FAILS (planted negative gate)
    mkdir -p "$repo_path/scripts"
    local shb="#""!/usr/bin/env bash"
    printf "%s\nexit 1\n" "$shb" > "$repo_path/scripts/run_all_tests.sh"
    chmod +x "$repo_path/scripts/run_all_tests.sh"
    git -C "$repo_path" add scripts/run_all_tests.sh >/dev/null 2>&1
    git -C "$repo_path" commit -m "add test suite" >/dev/null 2>&1
    git -C "$repo_path" push origin main >/dev/null 2>&1
    local base_head=""
    base_head=$(git -C "$repo_path" rev-parse HEAD)

    # Run a real plan pass to create anchored worktree and mapping.json
    "$E2E_RU_SCRIPT" review --mode=local --parallel=1 --plan --non-interactive >"$E2E_LOG_DIR/prep.stdout" 2>"$E2E_LOG_DIR/prep.stderr" &
    local prep_pid=$!
    local info_file="$RU_STATE_DIR/review.lock.info"
    wait_for_path "$info_file" 15 || true
    local run_id=""
    run_id=$(jq -r ".run_id // empty" "$info_file" 2>/dev/null)
    local mapping_file="$RU_STATE_DIR/worktrees/$run_id/mapping.json"
    wait_for_mapping_repos "$mapping_file" 1 15 || true
    local wt_path=""
    wt_path=$(jq -r ".[\"owner/repo0\"].worktree_path" "$mapping_file")

    # Create a real commit in the worktree (still failing tests!) and bind plan to it
    wait_for_mock_local_start "ru-review-${run_id}-owner-repo0" || return 1
    printf "candidate fix\n" > "$wt_path/fix.txt"
    git -C "$wt_path" add fix.txt >/dev/null 2>&1
    git -C "$wt_path" commit -m "candidate fix" >/dev/null 2>&1
    local cand_sha1=""
    cand_sha1=$(git -C "$wt_path" rev-parse HEAD)
    local mapping_obj=""
    mapping_obj=$(jq ".[\"owner/repo0\"]" "$mapping_file")
    mkdir -p "$wt_path/.ru"
    jq -n --arg run "$run_id" --arg path "$wt_path" --arg sha "$cand_sha1" --argjson mapping "$mapping_obj" \
        "{schema_version:1,run_id:\$run,repo:\"owner/repo0\",worktree_path:\$path,
          items:[{type:\"issue\",number:42,title:\"Test issue\",priority:\"high\",decision:\"fix\",risk_level:\"low\"},
                 {type:\"pr\",number:7,title:\"Test PR\",priority:\"low\",decision:\"skip\",risk_level:\"low\"}],
          git:{branch:\$mapping.branch,base_ref:\$mapping.base_ref,base_sha:\$mapping.base_sha,commits:[{sha:\$sha,message:\"candidate fix\",files:[\"fix.txt\"]}]},metadata:{started_at:\"2026-10-13T10:00:00Z\",completed_at:\"2026-10-13T10:01:00Z\",model:\"controlled\",driver:\"local\"}}" \
        > "$wt_path/.ru/review-plan.json"
    write_pipe_event "$run_id" "owner/repo0" "{\"type\":\"result\",\"status\":\"success\"}"
    local prep_rc=0
    wait_pid "$prep_pid" 25 || prep_rc=$?
    assert_equals "0" "$prep_rc" "preparation plan run succeeded"

    # Helper PTY driver for --apply --dashboard --push
    local pty_apply="$E2E_TEMP_DIR/pty_apply.py"
    cat << 'PYEND' > "$pty_apply"
import glob, json, os, pty, select, subprocess, sys, time

ru_script, state_dir, action_key, approval_reply, expected_status, out_log = sys.argv[1:7]
master_fd, slave_fd = pty.openpty()
env = os.environ.copy()
env["TERM"] = "xterm-256color"
env["RU_STATE_DIR"] = state_dir
# Exclude gum from PATH so gum_confirm uses its built-in ANSI [y/N] TTY prompt
no_gum_bin = os.path.join(os.path.dirname(out_log), "no_gum_bin")
os.makedirs(no_gum_bin, exist_ok=True)
for d in env.get("PATH", "").split(":"):
    if not d or not os.path.isdir(d):
        continue
    for entry in os.listdir(d):
        if entry == "gum":
            continue
        dst = os.path.join(no_gum_bin, entry)
        if not os.path.lexists(dst):
            try:
                os.symlink(os.path.join(d, entry), dst)
            except OSError:
                pass
env["PATH"] = no_gum_bin

proc = subprocess.Popen(
    [ru_script, "review", "--apply", "--dashboard", "--push", *sys.argv[7:]],
    stdin=slave_fd, stdout=slave_fd, stderr=slave_fd, env=env, close_fds=True,
)
os.close(slave_fd)

buf = bytearray()
def wait_for(needle, timeout=15, start=0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        r, _, _ = select.select([master_fd], [], [], 0.1)
        if r:
            try:
                chunk = os.read(master_fd, 4096)
                if not chunk:
                    break
                buf.extend(chunk)
            except OSError:
                break
        if buf.find(needle.encode(), start) != -1:
            return True
    return False

try:
  assert wait_for("SUMMARY", 15), "dashboard did not render SUMMARY"
  mapping_files = glob.glob(os.path.join(state_dir, "worktrees", "*", "mapping.json"))
  assert len(mapping_files) == 1, "fixture must select one exact review run"
  with open(mapping_files[0], encoding="utf-8") as f:
      mapping = json.load(f)["owner/repo0"]
  worktree = mapping["worktree_path"]
  candidate = subprocess.check_output(["git", "-C", worktree, "rev-parse", "HEAD"], text=True).strip()
  approval_file = os.path.join(worktree, ".ru", "review-approval.json")
  prior_approval = None
  if os.path.exists(approval_file):
      with open(approval_file, "rb") as f:
          prior_approval = f.read()
  # Ordinary apply cases first inspect the completed candidate using the real
  # f key. Selection exclusions and the multi-repository picker stay separate.
  if action_key in ("a", "b") and approval_reply != "excluded":
      preview_start = len(buf)
      os.write(master_fd, b"f")
      assert wait_for("Press any key to return", 15, start=preview_start), "full patch browser did not open"
      preview_view = bytes(buf[preview_start:])
      assert ("Base: " + mapping["base_sha"]).encode() in preview_view, "patch browser omitted original base"
      assert ("Candidate: " + candidate).encode() in preview_view, "patch browser omitted exact candidate"
      assert b"+candidate fix" in preview_view, "patch browser omitted actual committed source"
      if action_key == "b":
          assert b"-exit 1" in preview_view and b"+exit 0" in preview_view, "patch browser omitted a later candidate commit"
      if prior_approval is None:
          assert not os.path.exists(approval_file), "viewing a patch incorrectly granted approval"
      else:
          with open(approval_file, "rb") as f:
              assert f.read() == prior_approval, "viewing a patch changed the prior approval"
      resume_offset = len(buf)
      os.write(master_fd, b" ")
      assert wait_for("SUMMARY", 15, start=resume_offset), "patch browser did not return to a fresh dashboard"
  preview_end = len(buf)
  os.write(master_fd, action_key.encode())
  if action_key == "f":
      assert wait_for("Choose [1-3]"), "expected repository picker for two saved plans"
      os.write(master_fd, b"1\n")
      assert wait_for("Press any key to return", start=preview_end), "patch view did not open"
      selected_preview = bytes(buf[preview_end:])
      assert b"+candidate fix" in selected_preview, "selected linked worktree's patch is missing"
      assert ("Base: " + mapping["base_sha"]).encode() in selected_preview, "selected preview omitted original base"
      assert ("Candidate: " + candidate).encode() in selected_preview, "selected preview omitted exact candidate"
      assert b"Approve this plan" not in buf, "inspection must not grant or request approval"
      resume_offset = len(buf)
      os.write(master_fd, b"x")
      assert wait_for("SUMMARY", start=resume_offset), "dashboard did not resume after inspection"
      os.write(master_fd, b"q")
      sys.exit(proc.wait(timeout=15))
  if approval_reply == "excluded":
      assert wait_for(expected_status), f"expected selection result {expected_status!r}"
      assert b"Approve this plan" not in buf, "out-of-scope repository prompted for approval"
      os.write(master_fd, b"q")
      sys.exit(proc.wait(timeout=15))
  assert wait_for("Approve this plan", 15, start=preview_end), "shared ensure_review_approval prompt did not appear"
  approval_view = bytes(buf[preview_end:]).split(b"Approve this plan", 1)[0]
  assert b"+candidate fix" in approval_view, "approval prompt omitted the actual source patch"
  assert ("Base: " + mapping["base_sha"]).encode() in approval_view, "approval omitted its immutable base"
  assert ("Candidate: " + candidate).encode() in approval_view, "approval omitted its exact candidate"
  if action_key == "b":
      assert b"-exit 1" in approval_view and b"+exit 0" in approval_view, "approval omitted later commit hunks"
  os.write(master_fd, (approval_reply + "\n").encode())
  assert wait_for(expected_status, 20), f"expected status {expected_status!r} did not appear"
  os.write(master_fd, b"q")
  rc = proc.wait(timeout=15)
  sys.exit(rc)
finally:
  if proc.poll() is None:
      proc.terminate()
      try:
          proc.wait(timeout=5)
      except subprocess.TimeoutExpired:
          proc.kill()
  try:
      os.close(master_fd)
  except OSError:
      pass
  with open(out_log, "wb") as f:
      f.write(buf)
PYEND

    # Even with zero pending questions the operator can inspect a completed
    # candidate among multiple mapped plans without applying it. The second
    # mapping points to an unavailable checkout with a retained plan artifact.
    local stale_path="$E2E_TEMP_DIR/old-checkout" inspect_rc=0
    mkdir -p "$stale_path/.ru"
    cp "$wt_path/.ru/review-plan.json" "$stale_path/.ru/"
    cp "$mapping_file" "$E2E_TEMP_DIR/original-mapping.json"
    jq --arg path "$stale_path" '.["owner/zzz-old"] = {worktree_path:$path}' "$mapping_file" > "$mapping_file.tmp"
    mv "$mapping_file.tmp" "$mapping_file"
    python3 "$pty_apply" "$E2E_RU_SCRIPT" "$RU_STATE_DIR" f "" "" "$E2E_LOG_DIR/inspect.txt" || inspect_rc=$?
    mv "$E2E_TEMP_DIR/original-mapping.json" "$mapping_file"
    assert_equals 0 "$inspect_rc" "dashboard inspects the selected plan with no pending questions"
    assert_file_not_exists "$wt_path/.ru/review-approval.json" "read-only inspection creates no approval receipt"
    assert_equals "$base_head" "$(git -C "$bare_path" rev-parse refs/heads/main)" "read-only inspection leaves the receiver unchanged"

    local excluded_rc=0
    python3 "$pty_apply" "$E2E_RU_SCRIPT" "$RU_STATE_DIR" a excluded "no completed review plans ready" \
        "$E2E_LOG_DIR/apply_excluded.txt" --repos 'other/*' || excluded_rc=$?
    assert_equals "0" "$excluded_rc" "dashboard single apply honors --repos"
    excluded_rc=0
    python3 "$pty_apply" "$E2E_RU_SCRIPT" "$RU_STATE_DIR" b excluded "no safe candidates eligible" \
        "$E2E_LOG_DIR/bulk_excluded.txt" 'other/*' || excluded_rc=$?
    assert_equals "0" "$excluded_rc" "dashboard bulk apply honors positional selectors"
    assert_file_not_exists "$wt_path/.ru/review-approval.json" "excluded repository was never approved"
    assert_equals "$base_head" "$(git -C "$bare_path" rev-parse refs/heads/main)" "out-of-scope dashboard actions leave the receiver unchanged"

    # Case 1 (Planted Negative): 'a' + default-No approval -> exit 2, zero mutation
    local rc_no=0
    python3 "$pty_apply" "$E2E_RU_SCRIPT" "$RU_STATE_DIR" "a" "" "Apply failed" "$E2E_LOG_DIR/apply_no.txt" 2>"$E2E_LOG_DIR/apply_no.err" || rc_no=$?
    if [[ "$rc_no" -ne 2 ]]; then cat "$E2E_LOG_DIR/apply_no.err" >&2 || true; fi
    assert_equals "2" "$rc_no" "dashboard 'a' with default-No approval exits 2"
    assert_equals "$base_head" "$(git -C "$repo_path" rev-parse HEAD)" "declined approval preserves local main"
    assert_equals "$base_head" "$(git -C "$bare_path" rev-parse refs/heads/main)" "declined approval preserves origin main"

    # Case 2 (Planted Negative): 'a' + 'y' approval with failing quality gate -> exit 2, zero mutation
    local rc_gate=0
    python3 "$pty_apply" "$E2E_RU_SCRIPT" "$RU_STATE_DIR" "a" "y" "Apply failed" "$E2E_LOG_DIR/apply_gate.txt" 2>"$E2E_LOG_DIR/apply_gate.err" || rc_gate=$?
    if [[ "$rc_gate" -ne 2 ]]; then cat "$E2E_LOG_DIR/apply_gate.err" >&2 || true; fi
    assert_equals "2" "$rc_gate" "dashboard 'a' with failing quality gate exits 2"
    assert_equals "$base_head" "$(git -C "$repo_path" rev-parse HEAD)" "failing quality gate preserves local main"
    assert_equals "$base_head" "$(git -C "$bare_path" rev-parse refs/heads/main)" "failing quality gate preserves origin main"

    # Case 3 (Positive): Fix test suite in worktree commit, re-bind plan, run 'b' (bulk apply safe) + 'y' -> exit 0 + pushed!
    printf "%s\nexit 0\n" "$shb" > "$wt_path/scripts/run_all_tests.sh"
    chmod +x "$wt_path/scripts/run_all_tests.sh"
    git -C "$wt_path" add scripts/run_all_tests.sh >/dev/null 2>&1
    git -C "$wt_path" commit -m "fix tests" >/dev/null 2>&1
    local cand_sha2=""
    cand_sha2=$(git -C "$wt_path" rev-parse HEAD)
    jq -n --arg run "$run_id" --arg path "$wt_path" --arg sha1 "$cand_sha1" --arg sha2 "$cand_sha2" --argjson mapping "$mapping_obj" \
        "{schema_version:1,run_id:\$run,repo:\"owner/repo0\",worktree_path:\$path,items:[{type:\"issue\",number:1,title:\"Issue 1\",priority:\"high\",decision:\"fix\",risk_level:\"low\"}],git:{branch:\$mapping.branch,base_ref:\$mapping.base_ref,base_sha:\$mapping.base_sha,commits:[{sha:\$sha1,message:\"candidate fix\",files:[\"fix.txt\"]},{sha:\$sha2,message:\"fix tests\",files:[\"scripts/run_all_tests.sh\"]}]},metadata:{started_at:\"2026-10-13T10:00:00Z\",completed_at:\"2026-10-13T10:01:00Z\",model:\"controlled\",driver:\"local\"}}" \
        > "$wt_path/.ru/review-plan.json"

    local rc_ok=0
    python3 "$pty_apply" "$E2E_RU_SCRIPT" "$RU_STATE_DIR" "b" "y" "Bulk apply safe: 1 applied, 0 pending, 0 failed" "$E2E_LOG_DIR/apply_ok.txt" --repos 'owner/r*' 2>"$E2E_LOG_DIR/apply_ok.err" || rc_ok=$?
    if [[ "$rc_ok" -ne 0 ]]; then cat "$E2E_LOG_DIR/apply_ok.err" >&2 || true; fi
    assert_equals "0" "$rc_ok" "dashboard 'b' bulk apply safe with passing gate and approval exits 0"
    assert_equals "$cand_sha2" "$(git -C "$repo_path" rev-parse HEAD)" "approved passing bulk apply fast-forwards local main"
    assert_equals "$cand_sha2" "$(git -C "$bare_path" rev-parse refs/heads/main)" "approved passing bulk apply pushes to bare origin"

    e2e_cleanup
    log_test_pass "$test_name"
}

#------------------------------------------------------------------------------
# Test 7: Capability-based stat & date across uutils, BSD, and GNU shims
#------------------------------------------------------------------------------
test_portable_stat_and_date_capability_detection() {
    local test_name="e2e: portable stat/date capability checks across uutils, BSD, and GNU"
    log_test_start "$test_name"
    require_review_tools || { log_test_pass "$test_name"; return 0; }

    e2e_setup
    local wt_root="$E2E_TEMP_DIR/state/ru/worktrees"
    mkdir -p "$wt_root/run-2026-01" "$wt_root/run-2026-02" "$wt_root/run-2026-03-unmapped"
    printf "{}\n" > "$wt_root/run-2026-01/mapping.json"
    printf "{}\n" > "$wt_root/run-2026-02/mapping.json"
    local sample_file="$E2E_TEMP_DIR/sample.bin"
    printf "1234567890" > "$sample_file"

    local shb="#""!/usr/bin/env bash"

    # 7a: uutils shim (NO 'GNU' in --version, supports -c and -d)
    local uutils_bin="$E2E_TEMP_DIR/uutils_bin"
    mkdir -p "$uutils_bin"
    printf "%s\n" \
        "$shb" \
        "if [[ \"\${1:-}\" == \"--version\" ]]; then echo \"stat (uutils coreutils) 0.0.27\"; exit 0; fi" \
        "if [[ \"\${1:-}\" == \"-c\" && \"\${2:-}\" == \"%s\" ]]; then echo \"10\"; exit 0; fi" \
        "if [[ \"\${1:-}\" == \"-c\" && \"\${2:-}\" == \"%Y\" ]]; then" \
        "  case \"\${3:-}\" in" \
        "    *run-2026-01*) echo \"1700000100\" ;;" \
        "    *run-2026-02*) echo \"1700000200\" ;;" \
        "    *run-2026-03-unmapped*) echo \"1799999999\" ;;" \
        "    *) echo \"1700000050\" ;;" \
        "  esac; exit 0; fi" \
        "exit 1" > "$uutils_bin/stat"
    printf "%s\n" \
        "$shb" \
        "if [[ \"\${1:-}\" == \"--version\" ]]; then echo \"date (uutils coreutils) 0.0.27\"; exit 0; fi" \
        "if [[ \"\$*\" == *\"-d\"* ]]; then echo \"2026-12-01T00:00:00Z\"; exit 0; fi" \
        "exit 1" > "$uutils_bin/date"
    chmod +x "$uutils_bin/stat" "$uutils_bin/date"

    # 7b: BSD shim (-c and -d fail, -f and -v succeed, equal mtimes to verify tie-breaking)
    local bsd_bin="$E2E_TEMP_DIR/bsd_bin"
    mkdir -p "$bsd_bin"
    printf "%s\n" \
        "$shb" \
        "if [[ \"\${1:-}\" == \"-c\" ]]; then echo \"stat: illegal option -- c\" >&2; exit 1; fi" \
        "if [[ \"\${1:-}\" == \"-f\" && \"\${2:-}\" == \"%z\" ]]; then echo \"10\"; exit 0; fi" \
        "if [[ \"\${1:-}\" == \"-f\" && \"\${2:-}\" == \"%m\" ]]; then" \
        "  case \"\${3:-}\" in" \
        "    *run-2026-01*) echo \"1700000500\" ;;" \
        "    *run-2026-02*) echo \"1700000500\" ;;" \
        "    *run-2026-03-unmapped*) echo \"1799999999\" ;;" \
        "    *) echo \"1700000050\" ;;" \
        "  esac; exit 0; fi" \
        "exit 1" > "$bsd_bin/stat"
    printf "%s\n" \
        "$shb" \
        "if [[ \"\$*\" == *\"-d\"* ]]; then echo \"date: illegal option -- d\" >&2; exit 1; fi" \
        "if [[ \"\$*\" == *\"-v\"* ]]; then echo \"2026-12-02T00:00:00Z\"; exit 0; fi" \
        "exit 1" > "$bsd_bin/date"
    chmod +x "$bsd_bin/stat" "$bsd_bin/date"

    local u_res="" b_res=""
    u_res=$(
        export PATH="$uutils_bin:$PATH"
        export RU_STATE_DIR="$E2E_TEMP_DIR/state/ru"
        export REVIEW_RESUME="false"
        source_ru_function "get_file_size_bytes"
        source_ru_function "get_file_mtime_epoch"
        source_ru_function "date_add_days"
        source_ru_function "resolve_review_apply_run_id"
        log_error() { :; }
        local sz="" mt="" dt="" rid=""
        sz=$(get_file_size_bytes "$sample_file")
        mt=$(get_file_mtime_epoch "$sample_file")
        dt=$(date_add_days 7)
        rid=$(resolve_review_apply_run_id)
        printf "%s|%s|%s|%s\n" "$sz" "$mt" "$dt" "$rid"
    )
    assert_equals "10|1700000050|2026-12-01T00:00:00Z|run-2026-02" "$u_res" \
        "uutils coreutils capability detection works without GNU version string and prefers mapped run"

    b_res=$(
        export PATH="$bsd_bin:$PATH"
        export RU_STATE_DIR="$E2E_TEMP_DIR/state/ru"
        export REVIEW_RESUME="false"
        source_ru_function "get_file_size_bytes"
        source_ru_function "get_file_mtime_epoch"
        source_ru_function "date_add_days"
        source_ru_function "resolve_review_apply_run_id"
        log_error() { :; }
        local sz="" mt="" dt="" rid=""
        sz=$(get_file_size_bytes "$sample_file")
        mt=$(get_file_mtime_epoch "$sample_file")
        dt=$(date_add_days 7)
        rid=$(resolve_review_apply_run_id)
        printf "%s|%s|%s|%s\n" "$sz" "$mt" "$dt" "$rid"
    )
    assert_equals "10|1700000050|2026-12-02T00:00:00Z|run-2026-02" "$b_res" \
        "BSD stat/date fallback works, ignores newer unmapped dir, and breaks exact mtime ties deterministically"

    e2e_cleanup
    log_test_pass "$test_name"
}

create_interactive_review_fixture() {
    local bin="$E2E_TEMP_DIR/mock_bin"
    mkdir -p "$bin" "$NATIVE_REVIEW_ROOT"
    cat > "$bin/ntm" <<'NTM_REVIEW'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$NATIVE_REVIEW_ROOT/calls"
case "${1:-}" in
    --robot-status) printf '%s\n' '{"success":true,"sessions":[]}' ;;
    --robot-spawn=*)
        session=${1#--robot-spawn=}
        for argument in "$@"; do
            case "$argument" in --spawn-dir=*) printf '%s' "${argument#--spawn-dir=}" > "$NATIVE_REVIEW_ROOT/worktree" ;; esac
        done
        printf '%s' "$session" > "$NATIVE_REVIEW_ROOT/session"
        jq -n --arg session "$session" '{success:true,session:$session,agents:[{pane:"0.0",pane_id:"%100",type:"user",ready:true},{pane:"0.1",pane_id:"%101",type:"claude",ready:true}]}'
        ;;
    --robot-send=*)
        [[ "$#" -eq 4 && "$2" == --msg-file=- && "$3" == --panes=%101 && "$4" == --type=claude ]] || exit 4
        cat > "$NATIVE_REVIEW_ROOT/prompt"
        session=${1#--robot-send=}
        worktree=$(cat "$NATIVE_REVIEW_ROOT/worktree")
        mapping_file="$(dirname "$worktree")/mapping.json"
        mapping=$(jq -c --arg path "$worktree" '.[] | select(.worktree_path == $path)' "$mapping_file")
        attempt=$(sed -n 's/.*metadata.review_attempt set to "\([^"]*\)".*/\1/p' "$NATIVE_REVIEW_ROOT/prompt")
        [[ -n "$attempt" ]] || exit 2
        printf 'native review candidate %s\n' "$attempt" > "$worktree/fix.txt"
        git -C "$worktree" add fix.txt && git -C "$worktree" commit -qm 'native review fix' || exit 1
        head=$(git -C "$worktree" rev-parse HEAD)
        base=$(printf '%s\n' "$mapping" | jq -r .base_sha)
        commits=$(git -C "$worktree" rev-list --reverse --topo-order "$base..$head" |
            jq -Rsc 'split("\n") | map(select(length > 0) | {sha:.,subject:"native review fix"})')
        jq -n --argjson mapping "$mapping" --argjson commits "$commits" --arg mode "$NATIVE_REVIEW_MODE" --arg attempt "$attempt" '{
            schema_version:1,run_id:$mapping.run_id,
            repo:(if $mode == "bad-identity" then "other/repo" else $mapping.repo end),
            worktree_path:$mapping.worktree_path,
            items:[{type:"issue",number:42,title:"Issue 42",priority:"high",decision:"fix"},
                   {type:"pr",number:7,title:"PR 7",priority:"high",decision:"fix"}],
            questions:[],git:{branch:$mapping.branch,base_ref:$mapping.base_ref,base_sha:$mapping.base_sha,commits:$commits},
            metadata:{started_at:"2026-11-30T10:00:00Z",completed_at:"2026-11-30T10:01:00Z",model:"controlled",driver:"ntm",review_attempt:$attempt}
        }' > "$worktree/.ru/review-plan.json"
        printf '# Verified native review digest\n' > "$worktree/.ru/repo-digest.md"
        if [[ "$NATIVE_REVIEW_MODE" != question ]]; then
            token=$(jq -r '.completion_token // "baseline-has-no-token"' "$worktree/.ru/session.state")
            blob=$(git -C "$worktree" hash-object --no-filters "$worktree/.ru/review-plan.json")
            jq -n --arg session "$session" --arg token "$token" --arg head "$head" --arg blob "$blob" \
                '{schema_version:1,session_id:$session,completion_token:$token,candidate_head:$head,plan_blob:$blob}' \
                > "$worktree/.ru/review-complete.json"
        fi
        jq -n --arg session "$session" '{success:true,session:$session,targets:["0.1"],successful:["0.1"],failed:[]}'
        ;;
    --robot-activity=*)
        session=${1#--robot-activity=}
        printf 'poll\n' >> "$NATIVE_REVIEW_ROOT/polls"
        state=WAITING
        # Bound the pre-fix deadlock without synthesizing completion for it.
        if [[ "$(wc -l < "$NATIVE_REVIEW_ROOT/polls")" -gt 5 ]]; then state=ERROR; fi
        jq -n --arg session "$session" --arg state "$state" \
            '{success:true,session:$session,agents:[{pane:"1",agent_type:"claude",state:$state,velocity:0,confidence:1}]}'
        ;;
    --robot-health=*) printf '%s\n' '{"success":true,"alerts":[]}' ;;
    *) exit 4 ;;
esac
NTM_REVIEW
    cat > "$bin/tmux" <<'TMUX_REVIEW'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$NATIVE_REVIEW_ROOT/tmux-calls"
case "${1:-}" in
    has-session)
        [[ -f "$NATIVE_REVIEW_ROOT/session" && ! -f "$NATIVE_REVIEW_ROOT/stopped" ]] || exit 1
        [[ "${3#=}" == "$(cat "$NATIVE_REVIEW_ROOT/session")" ]] || exit 1
        ;;
    display-message)
        if [[ "$4" == %101 && "$5" == '#{session_id} #{session_name} #{window_index}.#{pane_index} #{pane_id} #{pid}' ]]; then
            printf '$42 %s 0.1 %%101 41001\n' "$(cat "$NATIVE_REVIEW_ROOT/session")"
        elif [[ "$4" == %101 && "$5" == '#{session_id} #{session_name} #{window_index}.#{pane_index} #{pane_id}' ]]; then
            printf '$42 %s 0.1 %%101\n' "$(cat "$NATIVE_REVIEW_ROOT/session")"
        elif [[ "$4" == "=$(cat "$NATIVE_REVIEW_ROOT/session"):" && "$5" == '#{session_id}' ]]; then
            printf '$42\n'
        else exit 2; fi
        ;;
    capture-pane)
        [[ "$*" == 'capture-pane -p -t %101 -S -80' ]] || exit 2
        if [[ "$NATIVE_REVIEW_MODE" == question ]]; then
            printf 'Should I make the focused fix?\na) Yes\nb) Skip\n'
        else printf 'Review completed.\n'; fi
        ;;
    kill-session|if-shell)
        if [[ "$1" == if-shell ]]; then
            [[ "$#" -eq 6 && "$2" == -F && "$3" == -t && "$4" == '$42:' &&
               "$5" == *'#{pid},41001}'* && "$5" == *'#{session_id},$42}'* &&
               "$5" == *"#{session_name},$(cat "$NATIVE_REVIEW_ROOT/session")}"* ]] || exit 2
        else
            [[ "$#" -eq 3 && "$2" == -t && "$3" == '$42' ]] || exit 2
        fi
        if [[ "$NATIVE_REVIEW_MODE" == stop-mutation ]]; then
            worktree=$(cat "$NATIVE_REVIEW_ROOT/worktree")
            jq '.items[0].notes="Edited while the completed session was stopping"' \
                "$worktree/.ru/review-plan.json" > "$worktree/.ru/late-plan.json"
            mv "$worktree/.ru/late-plan.json" "$worktree/.ru/review-plan.json"
        fi
        printf 'stopped\n' > "$NATIVE_REVIEW_ROOT/stopped"
        ;;
    list-panes)
        [[ "$*" == "list-panes -s -t =$(cat "$NATIVE_REVIEW_ROOT/session") -F #{window_index}.#{pane_index} #{pane_id}" ]] || exit 2
        printf '%s\n' '0.0 %100' '0.1 %101'
        ;;
    list-sessions) exit 0 ;;
    -V) printf 'tmux 3.4\n' ;;
    *) exit 2 ;;
esac
TMUX_REVIEW
    chmod +x "$bin/ntm" "$bin/tmux"
}

test_native_interactive_review_completion_and_questions() {
    log_test_start "e2e: native interactive review completion, identity, stop race and questions"
    require_review_tools || return 0
    local mode rc expected worktree run_id
    local NATIVE_REVIEW_ROOT NATIVE_REVIEW_MODE
    export NATIVE_REVIEW_ROOT NATIVE_REVIEW_MODE
    for mode in complete bad-identity stop-mutation question; do
        setup_review_env 1
        NATIVE_REVIEW_ROOT="$E2E_TEMP_DIR/native-review" NATIVE_REVIEW_MODE="$mode"
        create_interactive_review_fixture
        local out="$E2E_LOG_DIR/native.stdout" err="$E2E_LOG_DIR/native.stderr"
        rc=0 expected=1
        case "$mode" in complete) expected=0 ;; question) expected=3 ;; esac
        "$E2E_RU_SCRIPT" review --mode=ntm --parallel=1 --plan --json --non-interactive --auto-answer=fail > "$out" 2> "$err" || rc=$?
        assert_equals "$expected" "$rc" "$mode has the actual expected CLI exit code"
        assert_success "$mode emits one structured completion result" jq -e -s 'length == 1 and (.[0] | .data.repos | type == "object")' "$out"
        assert_file_exists "$NATIVE_REVIEW_ROOT/stopped" "$mode stops the owned interactive session"
        local expected_stop='if-shell -F -t $42: #{&&:#{==:#{pid},41001},#{&&:#{==:#{session_id},$42},#{==:#{session_name},'
        expected_stop+="$(cat "$NATIVE_REVIEW_ROOT/session")}}} kill-session -t '\$42'"
        assert_file_contains "$NATIVE_REVIEW_ROOT/tmux-calls" "$expected_stop" "$mode stops only the original server, session name and stable ID"
        worktree=$(cat "$NATIVE_REVIEW_ROOT/worktree")
        run_id=$(jq -r .run_id "$worktree/.ru/review-plan.json")
        assert_equals 2 "$(git -C "$worktree" rev-list --count HEAD)" "$mode preserves the real candidate commit in its isolated worktree"
        assert_equals 1 "$(git -C "$RU_PROJECTS_DIR/repo0" rev-list --count HEAD)" "$mode never applies the candidate to main during planning"
        assert_equals 1 "$(git --git-dir="$E2E_TEMP_DIR/remotes/repo0.git" rev-list --count main)" "$mode never publishes while planning"
        assert_equals 1 "$(grep -c '^--robot-send=' "$NATIVE_REVIEW_ROOT/calls")" "$mode sends exactly one complete initial prompt"
        if [[ "$mode" == complete ]]; then
            assert_equals completed "$(jq -r '.data.repos["owner/repo0"].status' "$out")" "Idle native completion passes the existing plan and Git identity validators"
            assert_file_not_exists "$RU_STATE_DIR/review/review-checkpoint.json" "Successful native completion clears the checkpoint"
            assert_file_exists "$RU_STATE_DIR/repo-digests/owner_repo0.md" "Only validated completion updates the digest cache"
            assert_contains "$(cat "$NATIVE_REVIEW_ROOT/prompt")" 'INTERACTIVE REVIEW COMPLETION:' "The actual CLI delivers the completion protocol to the agent"
        else
            assert_file_exists "$RU_STATE_DIR/review/review-checkpoint.json" "$mode retains unfinished work for recovery"
            assert_success "$mode is never checkpointed as completed" jq -e '.completed_repos == [] and .pending_repos == ["owner/repo0"]' \
                "$RU_STATE_DIR/review/review-checkpoint.json"
            assert_file_not_exists "$RU_STATE_DIR/repo-digests/owner_repo0.md" "$mode cannot update the digest cache"
        fi
        if [[ "$mode" == stop-mutation ]]; then
            assert_contains "$(cat "$err")" 'invalid_completion' "Plan edits during shutdown are rechecked before success"
            assert_contains "$(cat "$worktree/.ru/review-plan.json")" 'Edited while' "The racing edit remains available for inspection"
        fi
        if [[ "$mode" == question ]]; then
            assert_contains "$(cat "$err")" 'Question requires human input' "The captured native question follows the shared non-interactive policy"
        fi
        e2e_cleanup
    done
}

test_review_history_cli_discovery_failure_and_resume() {
    log_test_start "e2e: successful history drives discovery and pending checkpoints remain resumable"
    require_review_tools || return 0
    setup_review_env 1
    local NATIVE_REVIEW_ROOT="$E2E_TEMP_DIR/history-first" NATIVE_REVIEW_MODE=complete
    export NATIVE_REVIEW_ROOT NATIVE_REVIEW_MODE
    create_interactive_review_fixture
    local out="$E2E_LOG_DIR/history.stdout" err="$E2E_LOG_DIR/history.stderr" rc=0
    history_cli() { "$E2E_RU_SCRIPT" review "$@" > "$out" 2> "$err"; }
    "$E2E_RU_SCRIPT" review --mode=ntm --parallel=1 --plan --json --non-interactive > "$out" 2> "$err" || rc=$?
    assert_equals 0 "$rc" "The real CLI completes the controlled provider plan"
    local state_file="$RU_STATE_DIR/review/review-state.json" first_run history before_summary
    first_run=$(jq -r '.repos["owner/repo0"].last_review_run_id' "$state_file")
    assert_success "Completion persists both host source revisions and neutral proposals" jq -e '
        (.items | length) == 2 and
        .items["owner/repo0#issue-42"].source_updated_at == "2026-01-02T00:00:00Z" and
        .items["owner/repo0#pr-7"].source_updated_at == "2026-01-03T00:00:00Z" and
        all(.items[]; .outcome == "reviewed" and .proposed_decision == "fix")
    ' "$state_file"
    history=$(jq -cS .items "$state_file")
    before_summary=$(jq -cS '.repos["owner/repo0"] | {last_review,last_review_run_id,issues_reviewed,prs_reviewed}' "$state_file")
    assert_success "Unchanged discovery succeeds" history_cli --dry-run --json --non-interactive
    assert_equals 0 "$(jq '.data.summary.items_found' "$out")" "A subsequent CLI discovery skips both unchanged items"

    local gql changed_gql
    gql=$(e2e_graphql_response_with_items 1)
    changed_gql=$(printf '%s\n' "$gql" | jq '.data.repo0.issues.nodes[0].updatedAt = "2026-01-04T00:00:00Z"')
    e2e_create_mock_gh 0 "$changed_gql"
    assert_success "Changed source discovery succeeds" history_cli --dry-run --priority=normal --json --non-interactive
    assert_equals 1 "$(jq '.data.summary.items_found' "$out")" "A changed issue is eligible at its full normal priority"
    assert_equals 42 "$(jq '.data.items[0].number' "$out")" "Only the changed GitHub item returns"
    assert_success "Zero is a valid force-review option" history_cli --dry-run --skip-days=0 --json --non-interactive
    assert_equals 2 "$(jq '.data.summary.items_found' "$out")" "Forced discovery includes all matching items"
    e2e_create_mock_gh 0 "$gql"
    assert_success "Decimal skip-days accepts a leading zero" history_cli --dry-run --skip-days=08 --json --non-interactive
    assert_equals 0 "$(jq '.data.summary.items_found' "$out")" "Leading-zero days use decimal arithmetic"

    # Fail only the new successful receipt replacement. Pending/error state
    # and the checkpoint remain writable, exposing the real caller behavior.
    local HISTORY_REAL_MV HISTORY_FAIL_COMPLETION=true HISTORY_FIRST_RUN="$first_run"
    HISTORY_REAL_MV=$(type -P mv)
    export HISTORY_REAL_MV HISTORY_FAIL_COMPLETION HISTORY_FIRST_RUN
    cat > "$E2E_TEMP_DIR/mock_bin/mv" <<'HISTORY_MV'
#!/usr/bin/env bash
set -uo pipefail
if [[ "${HISTORY_FAIL_COMPLETION:-false}" == true && "${!#}" == "$RU_STATE_DIR/review/review-state.json" ]] &&
   jq -e --arg first "$HISTORY_FIRST_RUN" '.repos["owner/repo0"].status == "completed" and .repos["owner/repo0"].last_review_run_id != $first' "$1" >/dev/null 2>&1; then
    exit 1
fi
exec "$HISTORY_REAL_MV" "$@"
HISTORY_MV
    chmod +x "$E2E_TEMP_DIR/mock_bin/mv"
    NATIVE_REVIEW_ROOT="$E2E_TEMP_DIR/history-failed"
    create_interactive_review_fixture
    rc=0
    "$E2E_RU_SCRIPT" review --mode=ntm --parallel=1 --plan --skip-days=0 --json --non-interactive > "$out" 2> "$err" || rc=$?
    assert_equals 1 "$rc" "Successful provider output cannot hide failed history persistence"
    assert_contains "$(cat "$err")" history_failed "The CLI explains its persistence failure"
    assert_equals "$history" "$(jq -cS .items "$state_file")" "Failed replacement preserves every earlier item receipt"
    assert_equals "$before_summary" "$(jq -cS '.repos["owner/repo0"] | {last_review,last_review_run_id,issues_reviewed,prs_reviewed}' "$state_file")" "Initialization and failure preserve the previous successful repository summary"
    local checkpoint="$RU_STATE_DIR/review/review-checkpoint.json" pending_run
    assert_success "Failed persistence keeps this repository pending" jq -e '.completed_repos == [] and .pending_repos == ["owner/repo0"]' "$checkpoint"
    pending_run=$(jq -r .run_id "$checkpoint")
    cp "$checkpoint" "$E2E_TEMP_DIR/pending-checkpoint.json"
    assert_success "Failed attempts remain discoverable" history_cli --dry-run --json --non-interactive
    assert_equals 2 "$(jq '.data.summary.items_found' "$out")" "Earlier receipts cannot hide a newer failed attempt"

    HISTORY_FAIL_COMPLETION=false
    NATIVE_REVIEW_ROOT="$E2E_TEMP_DIR/history-resumed"
    create_interactive_review_fixture
    rc=0
    "$E2E_RU_SCRIPT" review --resume --mode=ntm --parallel=1 --plan --json --non-interactive > "$out" 2> "$err" || rc=$?
    assert_equals 0 "$rc" "The pending failed attempt resumes successfully"
    assert_file_not_exists "$checkpoint" "Successful resumed completion clears its checkpoint"
    assert_equals 1 "$(jq --arg run "$pending_run" '.runs[$run].reviews | length' "$state_file")" "Resume records one valid completion for its saved run"

    # Simulate the interruption window after a completion receipt is durable
    # but before its pending checkpoint is replaced. A new validated attempt
    # must be allowed, even with the same run ID and unchanged recent history.
    cp "$E2E_TEMP_DIR/pending-checkpoint.json" "$checkpoint"
    assert_success "Unchanged history would normally suppress the completed repository" history_cli --dry-run --json --non-interactive
    assert_equals 0 "$(jq '.data.summary.items_found' "$out")" "The pending-resume test starts with genuinely skippable items"
    NATIVE_REVIEW_ROOT="$E2E_TEMP_DIR/history-checkpoint-replay"
    create_interactive_review_fixture
    rc=0
    "$E2E_RU_SCRIPT" review --resume --mode=ntm --parallel=1 --plan --json --non-interactive > "$out" 2> "$err" || rc=$?
    assert_equals 0 "$rc" "Pending checkpoint bypasses recency and accepts a fresh same-run plan"
    assert_file_exists "$NATIVE_REVIEW_ROOT/prompt" "Resume actually launches the controlled provider instead of silently skipping"
    assert_equals 2 "$(jq --arg run "$pending_run" '.runs[$run].reviews | length' "$state_file")" "Both validated same-run attempts remain idempotently addressable"
    assert_file_not_exists "$checkpoint" "Completed checkpoint replay clears pending work"
    assert_equals 1 "$(git -C "$RU_PROJECTS_DIR/repo0" rev-list --count HEAD)" "History does not imply that proposed commits were applied"
    assert_equals 1 "$(git --git-dir="$E2E_TEMP_DIR/remotes/repo0.git" rev-list --count main)" "History does not imply publication"
    e2e_cleanup
}

#------------------------------------------------------------------------------
# Run Tests
#------------------------------------------------------------------------------
log_suite_start "E2E Tests: Review Dashboard, Failure Preservation, Local Driver, Portable Stat/Date"

run_test test_ntm_review_final_plan_handoff
run_test test_session_failure_preserves_nonzero_exit_checkpoint_and_digest_isolation
run_test test_runtime_limit_stops_last_active_repo
run_test test_signal_during_launch_registers_then_stops_session
run_test test_failed_signal_shutdown_blocks_resume_until_session_absent
run_test test_local_review_retries_require_fresh_provider_results
run_test test_no_plan_fails_and_resume_skips_completed_repo
run_test test_scoped_resume_retains_unselected_repositories
run_test test_empty_resume_selection_preserves_checkpoint
run_native_tmux_test test_local_driver_direct_log_no_fifo_deadlock_and_nonzero_exit
run_test test_non_interactive_auto_answer_fail_blocks_cleanly
run_test test_dashboard_non_tty_and_conflicting_flag_refusals
run_test test_dashboard_pty_pause_resume_controls_scheduler
run_test test_dashboard_pty_apply_and_bulk_apply_use_shared_engine
run_test test_portable_stat_and_date_capability_detection
run_test test_native_interactive_review_completion_and_questions
run_test test_review_history_cli_discovery_failure_and_resume

print_results
exit "$(get_exit_code)"

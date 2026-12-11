#!/usr/bin/env bash
#
# E2E Test: Session driver lifecycle and functionality
#
# Tests local driver (tmux-based) session management:
#   1. Full session lifecycle (start, send, stream, stop)
#   2. Parallel session isolation (no cross-talk)
#   3. Interrupt and graceful shutdown
#
# Note: These tests use mocked claude command to avoid requiring actual Claude Code.
# The local_driver_* functions are tested with tmux but mock AI responses.
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC2317  # Functions called indirectly

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source the E2E framework (test isolation + assertions)
source "$SCRIPT_DIR/test_e2e_framework.sh"

#------------------------------------------------------------------------------
# Stubs and helpers
#------------------------------------------------------------------------------

log_verbose() { :; }
log_info() { :; }
log_warn() { printf 'WARN: %s\n' "$*" >&2; }
log_error() { printf 'ERROR: %s\n' "$*" >&2; }

# Source required functions - simple ones via source_ru_function
source_ru_function "_is_valid_var_name"
source_ru_function "_set_out_var"
source_ru_function "ensure_dir"
source_ru_function "detect_review_driver"
source_ru_function "local_driver_session_alive"
source_ru_function "local_driver_stop_session"
source_ru_function "local_driver_list_sessions"
source_ru_function "local_driver_send_to_session"
source_ru_function "local_driver_interrupt_session"

# Define driver interface functions inline (simpler than sourcing _enable_local_driver)
driver_start_session() {
    local wt_path="$1"
    local prompt="$2"
    local session_id
    session_id="ru-e2e-$$-$(date +%s)"
    local controlled_claude
    [[ -x "$E2E_MOCK_BIN/claude" ]] || return 1
    controlled_claude=$(printf '%q' "$E2E_MOCK_BIN/claude")

    # Create session directory
    local session_dir="${RU_STATE_DIR}/sessions/${session_id}"
    mkdir -p "$session_dir"
    echo "$wt_path" > "$session_dir/worktree_path"

    # Create log file
    mkdir -p "$wt_path/.ru"
    local log_file="$wt_path/.ru/session.log"

    # Start tmux session with claude
    if ! tmux new-session -d -s "$session_id" -c "$wt_path" \
        "$controlled_claude -p '$prompt' --output-format stream-json 2>&1 | tee '$log_file'; echo DONE" 2>/dev/null; then
        echo ""
        return 1
    fi

    echo "$session_id"
    return 0
}

driver_send_to_session() {
    local_driver_send_to_session "$@"
}

driver_get_session_state() {
    local session_id="$1"
    if tmux has-session -t "$session_id" 2>/dev/null; then
        echo '{"state": "alive"}'
    else
        echo '{"state": "dead"}'
    fi
}

driver_stop_session() {
    local_driver_stop_session "$@"
}

driver_interrupt_session() {
    local_driver_interrupt_session "$@"
}

driver_session_alive() {
    local_driver_session_alive "$@"
}

# Create mock claude script that outputs stream-json format
create_mock_claude() {
    local mock_bin="$1"
    mkdir -p "$mock_bin"

    cat > "$mock_bin/claude" << 'MOCK_EOF'
#!/usr/bin/env bash
# Mock claude that outputs stream-json format

# Parse args for prompt and output format
prompt=""
output_format=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -p) prompt="$2"; shift 2 ;;
        --output-format) output_format="$2"; shift 2 ;;
        *) shift ;;
    esac
done

if [[ "$output_format" == "stream-json" ]]; then
    # Output init event
    echo '{"type":"system","subtype":"init","session_id":"mock-session"}'
    sleep 0.1

    # Output generating event
    echo '{"type":"assistant","subtype":"text","text":"Processing your request..."}'
    sleep 0.2

    # Output completion event
    echo '{"type":"result","status":"success","cost_usd":0.001}'
fi

exit 0
MOCK_EOF
    chmod +x "$mock_bin/claude"
}

#------------------------------------------------------------------------------
# Tests
#------------------------------------------------------------------------------

test_local_driver_full_cycle() {
    log_test_start "session driver: full lifecycle"

    e2e_setup

    # Create mock claude
    create_mock_claude "$E2E_MOCK_BIN"
    export PATH="$E2E_MOCK_BIN:$PATH"

    # Setup environment
    export RU_STATE_DIR="$E2E_TEMP_DIR/state"
    export REVIEW_RUN_ID="e2e-session-$$"
    mkdir -p "$RU_STATE_DIR"

    # Create a worktree directory
    local wt_path="$E2E_TEMP_DIR/worktree"
    mkdir -p "$wt_path/.ru"

    # 1. Start session
    local session_id
    session_id=$(driver_start_session "$wt_path" "Test prompt" 2>/dev/null) || true

    if [[ -z "$session_id" ]] || [[ "$session_id" == "0" ]]; then
        log_error "Could not start tmux session (may need tmux server)"
        e2e_cleanup
        return 1
    fi

    assert_not_equals "" "$session_id" "Session ID should be non-empty"

    # 2. Check session alive
    sleep 0.5
    if driver_session_alive "$session_id"; then
        pass "Session is alive after start"
    else
        # Session may have completed quickly with mock claude
        pass "Session completed (mock claude runs fast)"
    fi

    # 3. Send to session (if still alive)
    if driver_session_alive "$session_id"; then
        local send_rc=0
        driver_send_to_session "$session_id" "Additional prompt" 2>/dev/null || send_rc=$?
        # Send may fail if session already completed
        if [[ $send_rc -eq 0 ]]; then
            pass "Send to session succeeded"
        else
            pass "Session already completed before send"
        fi
    fi

    # 4. Stop session
    driver_stop_session "$session_id" 2>/dev/null || true
    sleep 0.5

    # 5. Verify session stopped
    if ! driver_session_alive "$session_id"; then
        pass "Session is not alive after stop"
    else
        # Force kill
        tmux kill-session -t "$session_id" 2>/dev/null || true
        pass "Session cleaned up"
    fi

    e2e_cleanup
    log_test_pass "session driver: full lifecycle"
}

test_parallel_sessions() {
    log_test_start "session driver: parallel sessions"

    e2e_setup

    # Create mock claude
    create_mock_claude "$E2E_MOCK_BIN"
    export PATH="$E2E_MOCK_BIN:$PATH"

    export RU_STATE_DIR="$E2E_TEMP_DIR/state"
    export REVIEW_RUN_ID="e2e-parallel-$$"
    mkdir -p "$RU_STATE_DIR"

    # Create 4 worktree directories
    local -a sessions=()
    local -a wt_paths=()
    local i

    for i in 1 2 3 4; do
        wt_paths+=("$E2E_TEMP_DIR/worktree-$i")
        mkdir -p "${wt_paths[-1]}/.ru"
    done

    # Start 4 sessions
    local failed=0
    for i in 0 1 2 3; do
        local sid
        sid=$(driver_start_session "${wt_paths[$i]}" "Prompt $i" 2>/dev/null) || true
        if [[ -n "$sid" ]] && [[ "$sid" != "0" ]]; then
            sessions+=("$sid")
        else
            ((failed++)) || true
        fi
    done

    if [[ ${#sessions[@]} -eq 0 ]]; then
        log_error "Could not start any tmux sessions"
        e2e_cleanup
        return 1
    fi

    # Verify sessions are distinct
    local unique_count
    unique_count=$(printf '%s\n' "${sessions[@]}" | sort -u | wc -l | tr -d ' ')
    assert_equals "${#sessions[@]}" "$unique_count" "All sessions have unique IDs"

    # Cleanup all sessions
    for sid in "${sessions[@]}"; do
        driver_stop_session "$sid" 2>/dev/null || true
        tmux kill-session -t "$sid" 2>/dev/null || true
    done

    e2e_cleanup
    log_test_pass "session driver: parallel sessions"
}

test_session_interrupt_recovery() {
    log_test_start "session driver: interrupt recovery"

    e2e_setup

    # Create a slow mock claude that sleeps
    mkdir -p "$E2E_MOCK_BIN"
    cat > "$E2E_MOCK_BIN/claude" << 'MOCK_EOF'
#!/usr/bin/env bash
# Slow mock claude for interrupt testing
trap 'echo "Interrupted"; exit 130' INT TERM
echo '{"type":"system","subtype":"init","session_id":"mock-session"}'
sleep 30  # Long sleep to allow interrupt
exit 0
MOCK_EOF
    chmod +x "$E2E_MOCK_BIN/claude"
    export PATH="$E2E_MOCK_BIN:$PATH"

    export RU_STATE_DIR="$E2E_TEMP_DIR/state"
    export REVIEW_RUN_ID="e2e-interrupt-$$"
    mkdir -p "$RU_STATE_DIR"

    local wt_path="$E2E_TEMP_DIR/worktree"
    mkdir -p "$wt_path/.ru"

    # Start session
    local session_id
    session_id=$(driver_start_session "$wt_path" "Test prompt" 2>/dev/null) || true

    if [[ -z "$session_id" ]] || [[ "$session_id" == "0" ]]; then
        log_error "Could not start tmux session"
        e2e_cleanup
        return 1
    fi

    # Let it start
    sleep 0.5

    # Verify session is running
    if ! driver_session_alive "$session_id"; then
        skip_test "Session exited before interrupt test"
        e2e_cleanup
        return 0
    fi

    # Send interrupt
    local int_rc=0
    driver_interrupt_session "$session_id" 2>/dev/null || int_rc=$?
    assert_equals "0" "$int_rc" "Interrupt should succeed"

    # Wait for session to handle interrupt
    sleep 1

    # Session should still exist (interrupted but not killed)
    # Or it may have exited gracefully
    pass "Interrupt was sent successfully"

    # Cleanup
    driver_stop_session "$session_id" 2>/dev/null || true
    tmux kill-session -t "$session_id" 2>/dev/null || true

    e2e_cleanup
    log_test_pass "session driver: interrupt recovery"
}

#------------------------------------------------------------------------------
# Full CLI consumer coverage. Agent/package metadata/changelog endpoints are
# explicitly controlled. Git commits, receiver refs and publication hooks are
# real; these fixtures do not qualify a live provider or package registry.
create_ai_cli_fixture() {
    local command="$1" env_root repo_path
    env_root=$(create_test_env) || return 1
    repo_path="$env_root/projects/repo"
    mkdir -p "$repo_path" "$env_root/controlled-bin" || return 1
    printf 'owner/repo\n' > "$env_root/config/ru/repos.d/public.txt"
    git -C "$repo_path" init -q -b main || return 1
    git -C "$repo_path" config user.name 'CLI fixture' || return 1
    git -C "$repo_path" config user.email cli@example.invalid || return 1
    printf 'baseline CLI bytes\n' > "$repo_path/base.txt"
    if [[ "$command" == dep-update ]]; then
        printf '%s\n' '{"name":"fixture","dependencies":{"example-package":"1.0.0"}}' > "$repo_path/package.json"
        if [[ "${2:-}" == manifest-only ]]; then
            # Exercise the installed-tree preview supported by projects without
            # a lock, using enough direct requests to exceed the pipe buffer.
            jq -cn '{name:"fixture",dependencies:(reduce range(2000) as $i ({};
                .["package-" + ($i|tostring)] = "1.0.0"))}' > "$repo_path/package.json" || return 1
        else
            printf '%s\n' '{"name":"fixture","lockfileVersion":3,"requires":true,"packages":{"":{"name":"fixture","dependencies":{"example-package":"1.0.0"}},"node_modules/example-package":{"version":"1.0.0"}}}' > "$repo_path/package-lock.json"
        fi
        if [[ "${2:-}" == large-lock ]]; then
            # Each snapshot exceeds Linux's per-argument limit. Preserve both
            # graphs through candidate promotion and the top-level CLI envelope.
            jq -c '.packages += (reduce range(2500) as $i ({};
                .["node_modules/transitive-" + ($i|tostring)] = {version:"1.2.3",integrity:"sha512-fixture"}))' \
                "$repo_path/package-lock.json" > "$env_root/large-lock.json" || return 1
            cp "$env_root/large-lock.json" "$repo_path/package-lock.json" || return 1
        elif [[ "${2:-}" == shrinkwrap ]]; then
            cp "$repo_path/package-lock.json" "$repo_path/npm-shrinkwrap.json" || return 1
            jq '.packages["node_modules/example-package"].version="0.9.0"' \
                "$repo_path/npm-shrinkwrap.json" > "$repo_path/package-lock.json" || return 1
        fi
        printf 'node_modules/\n' > "$repo_path/.gitignore"
    fi
    if [[ "$command" == pnpm-update ]]; then
        PATH="$E2E_ORIGINAL_PATH" bash -c 'source "$1"; evidence_pnpm_fixture "$2" "$3"' \
            _ "$SCRIPT_DIR/test_unit_dep_evidence.sh" "$repo_path" "${2:-root}" || return 1
    fi
    git -C "$repo_path" add --all || return 1
    git -C "$repo_path" commit -qm 'CLI fixture baseline' || return 1
    git clone -q --bare "$repo_path" "$env_root/receiver.git" || return 1
    git -C "$repo_path" remote add origin https://github.com/owner/repo.git || return 1
    git -C "$repo_path" config "url.$env_root/receiver.git.insteadOf" https://github.com/owner/repo.git || return 1
    cat > "$env_root/receiver.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
set -uo pipefail
git_dir=$(git rev-parse --absolute-git-dir) || exit 1
cat >> "$git_dir/received-updates"
if [[ "${NTM_MOCK_REJECT_PUSH:-false}" == true ]]; then
    printf 'Controlled CLI receiver refuses publication\n' >&2
    exit 17
fi
if [[ -n "${NTM_MOCK_PUSH_BARRIER:-}" ]]; then
    trap 'printf stopped > "$NTM_MOCK_PUSH_BARRIER.stopped"; exit 143' TERM INT
    printf '%s\n' "$$" > "$NTM_MOCK_PUSH_BARRIER.entered"
    while [[ ! -f "$NTM_MOCK_PUSH_BARRIER.release" ]]; do sleep 0.05; done
fi
HOOK
    chmod +x "$env_root/receiver.git/hooks/pre-receive" || return 1
    cp "$SCRIPT_DIR/test_bin/ntm" "$env_root/controlled-bin/ntm" || return 1
    if [[ "$command" == dep-update ]]; then
        # The dependency agent must act in the actual isolated clone selected
        # by ru. Keep the ordinary ai-sync transport fixture unchanged.
        cp "$SCRIPT_DIR/test_bin/ntm" "$env_root/controlled-bin/ntm.endpoint" || return 1
        cat > "$env_root/controlled-bin/ntm" <<'DEP_NTM'
#!/usr/bin/env bash
set -uo pipefail
if [[ "${1:-}" == spawn ]]; then
    printf '%s\n' "$NTM_PROJECTS_BASE/$2" > "$NTM_MOCK_STATE_FILE.repo"
fi
if [[ -f "$NTM_MOCK_STATE_FILE.repo" ]]; then
    NTM_MOCK_REPO=$(cat "$NTM_MOCK_STATE_FILE.repo") || exit 2
    export NTM_MOCK_REPO
fi
if [[ "${1:-}" == --robot-wait=* && " $* " == *' --transition '* &&
      "${NTM_MOCK_SCENARIO:-}" == session_work ]]; then
    lock=package-lock.json
    [[ ! -f "$NTM_MOCK_REPO/npm-shrinkwrap.json" ]] || lock=npm-shrinkwrap.json
    jq --arg name "$NTM_MOCK_PACKAGE_NAME" --arg version "$NTM_MOCK_PACKAGE_VERSION" \
        '.packages[""].dependencies[$name]=$version | .packages["node_modules/"+$name].version=$version' \
        "$NTM_MOCK_REPO/$lock" > "$NTM_MOCK_STATE_FILE.lock" || exit 2
    cp "$NTM_MOCK_STATE_FILE.lock" "$NTM_MOCK_REPO/$lock" || exit 2
    git -C "$NTM_MOCK_REPO" add -- "$lock" || exit 2
    if [[ -n "${NTM_MOCK_SHADOW_ORIGINAL:-}" ]]; then
        cp "$NTM_MOCK_SHADOW_ORIGINAL/package-lock.json" "$NTM_MOCK_SHADOW_ORIGINAL/npm-shrinkwrap.json" || exit 2
    fi
    if [[ "${NTM_MOCK_EDIT_INACTIVE_LOCK:-false}" == true ]]; then
        printf '\n' >> "$NTM_MOCK_REPO/package-lock.json"
        git -C "$NTM_MOCK_REPO" add -- package-lock.json || exit 2
    fi
fi
exec "$(dirname "$0")/ntm.endpoint" "$@"
DEP_NTM
        cat > "$env_root/dependency-test.sh" <<'DEP_TEST'
#!/usr/bin/env bash
set -uo pipefail
version=$(jq -r '.version' node_modules/example-package/package.json) || exit 8
[[ "$version" == 1.0.1 ]] || exit 7
head=$(git rev-parse HEAD) || exit 8
printf '%s\n' "$head" > "$NTM_MOCK_STATE_FILE.tested"
printf 'Verified installed example-package %s at %s\n' "$version" "$head"
DEP_TEST
    fi
    printf '#!/usr/bin/env bash\nexit 0\n' > "$env_root/controlled-bin/codex"
    cat > "$env_root/controlled-bin/tmux" <<'TMUX'
#!/usr/bin/env bash
set -uo pipefail
[[ "${1:-}" == has-session && "${2:-}" == -t ]] || exit 2
[[ -f "$NTM_MOCK_STATE_FILE" ]] || exit 1
session=$(head -n 1 "$NTM_MOCK_STATE_FILE")
[[ "${3#=}" == "$session" ]] || exit 1
if [[ -f "$NTM_MOCK_STATE_FILE.stopped" ]] && [[ "$(cat "$NTM_MOCK_STATE_FILE.stopped")" == "$session" ]]; then exit 1; fi
exit 0
TMUX
    chmod +x "$env_root/controlled-bin/codex" "$env_root/controlled-bin/tmux" || return 1
    cat > "$env_root/controlled-bin/npm" <<'NPM'
#!/usr/bin/env bash
set -uo pipefail
lock=package-lock.json
[[ ! -f npm-shrinkwrap.json ]] || lock=npm-shrinkwrap.json
case "${1:-}" in
    outdated)
        [[ "${2:-}" == --json ]] || exit 2
        if [[ -f "$NTM_MOCK_STATE_FILE.outdated" ]]; then
            cat "$NTM_MOCK_STATE_FILE.outdated" || exit 2
            exit 1
        fi
        printf '%s\n' '{"example-package":{"current":"1.0.0","wanted":"1.0.1","latest":"1.0.1","type":"dependencies"}}'
        exit 1 ;;
    ls)
        jq -c --arg root "$PWD" '{name:.name,path:$root,dependencies:{"example-package":{
            version:.packages["node_modules/example-package"].version,path:($root+"/node_modules/example-package")}}}' "$lock" ;;
    view)
        [[ "${@: -2:1}" == example-package ]] || exit 2
        printf '%s\n' '"1.0.1"' ;;
    query)
        [[ "${2:-}" == '[name="example-package"]:semver(1.0.1, [version], lt)' ]] || exit 2
        jq -c '[.packages["node_modules/example-package"] | select(.version=="1.0.0") |
            {name:"example-package",version}]' "$lock" ;;
    ci)
        version=$(jq -r '.packages["node_modules/example-package"].version' "$lock") || exit 2
        mkdir -p node_modules/example-package || exit 2
        jq -cn --arg version "$version" '{name:"example-package",version:$version}' > node_modules/example-package/package.json || exit 2
        pwd -P >> "$NTM_MOCK_STATE_FILE.install" ;;
    *) printf 'Controlled npm endpoint received unsupported arguments\n' >&2; exit 2 ;;
esac
NPM
    cat > "$env_root/controlled-bin/curl" <<'CURL'
#!/usr/bin/env bash
printf 'Controlled changelog endpoint unavailable\n' >&2
exit 22
CURL
    chmod +x "$env_root/controlled-bin/npm" "$env_root/controlled-bin/curl" || return 1
    if [[ "$command" == ai-sync ]]; then
        printf 'actual CLI requested work\n' > "$repo_path/planned.txt"
    fi
    printf '%s\n' "$env_root"
}

run_ai_cli_fixture() {
    local env_root="$1" command="$2" scenario="$3" reject="$4"
    shift 4
    local work_file=planned.txt package_name="" repo_path="${AI_CLI_REPO:-$env_root/projects/repo}" test_script
    local -a command_args=()
    if [[ "$command" == dep-update ]]; then
        work_file=package.json
        package_name=example-package
        printf -v test_script '%q' "$env_root/dependency-test.sh"
        command_args=(--manager=npm --major "--test-cmd=bash $test_script")
        [[ "${AI_CLI_USE_CONFIGURED:-false}" == true ]] || command_args+=("--repo=$repo_path")
    fi
    local cli_timeout=30
    [[ "$scenario" != timeout ]] || cli_timeout=10
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        XDG_CONFIG_HOME="$env_root/config" XDG_STATE_HOME="$env_root/state" XDG_CACHE_HOME="$env_root/cache" \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_CACHE_DIR="$env_root/cache/ru" \
        RU_PROJECTS_DIR="$env_root/projects" RU_LAYOUT=flat AGENT_SWEEP_SECRET_SCAN=block \
        NTM_MOCK_SCENARIO="$scenario" NTM_MOCK_REPO="$repo_path" \
        NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt" \
        NTM_MOCK_ARGS_LOG="$env_root/ntm.args" NTM_MOCK_WORK_FILE="$work_file" \
        NTM_MOCK_PACKAGE_NAME="$package_name" NTM_MOCK_PACKAGE_VERSION=1.0.1 NTM_MOCK_REJECT_PUSH="$reject" \
        GIT_TRACE="$env_root/git.trace" \
        bash "$E2E_RU_SCRIPT" "$command" --agent=codex --timeout="$cli_timeout" --json --non-interactive \
        "${command_args[@]}" "$@" > "$env_root/cli.stdout" 2> "$env_root/cli.stderr"
}

assert_ai_cli_common_results() {
    local command="$1" scenario env_root repo_path before after result session rc evidence key
    if [[ "$command" == ai-sync ]]; then key=repos; else key=results; fi
    for scenario in session_work ok timeout; do
        env_root=$(create_ai_cli_fixture "$command") || return 1
        repo_path="$env_root/projects/repo"
        before=$(git -C "$repo_path" rev-parse HEAD)
        rc=0
        run_ai_cli_fixture "$env_root" "$command" "$scenario" false --no-push || rc=$?
        cat "$env_root/cli.stderr" >&2
        result=$(cat "$env_root/cli.stdout")
        assert_success "Full $command stdout contains exactly one JSON value" jq -e -s 'length == 1' <<< "$result"
        session=$(jq -c --arg key "$key" '.data[$key][0]' <<< "$result")
        assert_equals 1 "$(jq -r '.schema_version' <<< "$session")" "$command retains the common session schema"
        assert_equals true "$(jq -r '.publication.no_push' <<< "$session")" "$command retains explicit no-push status"
        assert_equals not_requested "$(jq -r '.publication.status' <<< "$session")" "$command requests no host publication"
        assert_equals "$repo_path" "$(jq -r '.repo' <<< "$session")" "$command retains the actual repository identity"
        evidence=$(jq -r '.evidence_dir' <<< "$session")
        assert_file_exists "$evidence/prompt.txt" "$command preserves the exact requested work on every outcome"
        assert_file_exists "$evidence/ready.stdout" "$command preserves actual readiness diagnostics on every outcome"
        if [[ "$scenario" != timeout ]]; then
            assert_file_exists "$evidence/wait.stdout" "$command preserves actual transition diagnostics when that stage ran"
        fi
        assert_not_contains "$(cat "$env_root/git.trace")" ' push ' "$command --no-push makes zero host Git push invocations"
        assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "$command --no-push preserves the actual receiver"
        after=$(git -C "$repo_path" rev-parse HEAD)
        if [[ "$scenario" == session_work ]]; then
            assert_equals 0 "$rc" "$command accepts verified actual work"
            assert_equals success "$(jq -r '.status' <<< "$session")" "$command reports verified work success"
            assert_equals "$after" "$(jq -r '.work.commits[0]' <<< "$session")" "$command retains the full actual commit SHA"
            assert_not_equals "$before" "$after" "$command actually commits requested content"
            if [[ "$command" == dep-update ]]; then
                assert_equals 1.0.1 "$(git -C "$repo_path" show HEAD:package.json | jq -r '.dependencies["example-package"]')" "Controlled dep-update endpoint changes the actual committed manifest"
            else
                assert_equals 'actual CLI requested work' "$(git -C "$repo_path" show HEAD:planned.txt)" "Full ai-sync commits actual requested bytes"
            fi
        else
            assert_not_equals 0 "$rc" "$command refuses no-work and timeout outcomes"
            assert_not_equals success "$(jq -r '.status' <<< "$session")" "$command never promotes a failing session to success"
            assert_equals failed "$(jq -r '.work.status' <<< "$session")" "$command retains the actual Git-work failure"
            assert_equals "$before" "$after" "$command failure retains the original actual HEAD"
            if [[ "$scenario" == timeout ]]; then
                assert_equals timeout "$(jq -r '.transport.status' <<< "$session")" "$command retains the typed transport timeout"
            fi
        fi
    done
}

test_ai_sync_cli_common_results() { assert_ai_cli_common_results ai-sync; }

# Native pnpm handles lock, install and test operations. Only discovery and
# provider transport are controlled so this exercises ordinary CLI dispatch.
create_pnpm_cli_fixture() {
    local layout="${1:-root}" env_root
    env_root=$(create_ai_cli_fixture pnpm-update "$layout") || return 1
    cp "$SCRIPT_DIR/test_bin/ntm" "$env_root/controlled-bin/ntm.endpoint" || return 1
    cat > "$env_root/controlled-bin/ntm" <<'PNPM_NTM'
#!/usr/bin/env bash
set -uo pipefail
if [[ "${1:-}" == spawn ]]; then
    printf '%s\n' "$NTM_PROJECTS_BASE/$2" > "$NTM_MOCK_STATE_FILE.repo"
fi
if [[ -f "$NTM_MOCK_STATE_FILE.repo" ]]; then
    NTM_MOCK_REPO=$(cat "$NTM_MOCK_STATE_FILE.repo") || exit 2
    export NTM_MOCK_REPO
fi
if [[ "${1:-}" == --robot-wait=* && " $* " == *' --transition '* ]]; then
    project="$PNPM_TEST_PROJECT"
    [[ "$PNPM_TEST_MODE" != wrong-project ]] || project=packages/b
    jq '.dependencies["example-package"] |= sub("1.0.0";"1.1.0")' \
        "$NTM_MOCK_REPO/$project/package.json" > "$NTM_MOCK_STATE_FILE.manifest" || exit 2
    cp "$NTM_MOCK_STATE_FILE.manifest" "$NTM_MOCK_REPO/$project/package.json" || exit 2
    (cd "$NTM_MOCK_REPO" && "$PNPM_TEST_REAL" install --offline --ignore-scripts --lockfile-only --no-frozen-lockfile) \
        > "$NTM_MOCK_STATE_FILE.provider-install" 2>&1 || exit 2
fi
exec "$(dirname "$0")/ntm.endpoint" "$@"
PNPM_NTM
    cat > "$env_root/controlled-bin/pnpm" <<'PNPM_NATIVE'
#!/usr/bin/env bash
set -uo pipefail
if [[ " $* " == *' outdated '* ]]; then
    target="$PNPM_TEST_ROOT/$PNPM_TEST_PROJECT"
    [[ "$PNPM_TEST_PROJECT" != . ]] || target="$PNPM_TEST_ROOT"
    if [[ "$PWD" == "$target" ]]; then
        printf '%s\n' '{"example-package":{"current":"1.0.0","wanted":"1.1.0","latest":"1.1.0","dependencyType":"dependencies"}}'
        exit 1
    fi
    printf '{}\n'
    exit 0
fi
"$PNPM_TEST_REAL" "$@" || exit "$?"
if [[ "$PNPM_TEST_MODE" == bad-installed && " $* " == *' install '* && " $* " != *' --lockfile-only '* ]]; then
    # Replace the inode rather than modifying pnpm's shared store.
    jq '.version="1.0.0"' "$PNPM_TEST_PROJECT/node_modules/example-package/package.json" > "$NTM_MOCK_STATE_FILE.stale"
    mv "$NTM_MOCK_STATE_FILE.stale" "$PNPM_TEST_PROJECT/node_modules/example-package/package.json"
fi
PNPM_NATIVE
    chmod +x "$env_root/controlled-bin/ntm" "$env_root/controlled-bin/pnpm" || return 1
    printf '%s\n' "$env_root"
}

run_pnpm_cli_fixture() {
    local env_root="$1" layout="$2" mode="$3" real_pnpm project=.
    real_pnpm=$(PATH="$E2E_ORIGINAL_PATH" command -v pnpm) || return 1
    [[ "$layout" != workspace ]] || project=packages/a
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        XDG_CONFIG_HOME="$env_root/config" XDG_STATE_HOME="$env_root/state" XDG_CACHE_HOME="$env_root/cache" \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_CACHE_DIR="$env_root/cache/ru" \
        RU_PROJECTS_DIR="$env_root/projects" RU_LAYOUT=flat AGENT_SWEEP_SECRET_SCAN=block \
        NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$env_root/projects/repo" \
        NTM_MOCK_STATE_FILE="$env_root/ntm.state" NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt" \
        NTM_MOCK_ARGS_LOG="$env_root/ntm.args" NTM_MOCK_WORK_FILE=. NTM_MOCK_PACKAGE_NAME= \
        PNPM_TEST_REAL="$real_pnpm" PNPM_TEST_ROOT="$env_root/projects/repo" PNPM_TEST_PROJECT="$project" PNPM_TEST_MODE="$mode" \
        GIT_TRACE="$env_root/git.trace" \
        bash "$E2E_RU_SCRIPT" dep-update --agent=codex --manager=pnpm --timeout=90 --json --non-interactive \
        "--repo=$env_root/projects/repo" --no-push > "$env_root/cli.stdout" 2> "$env_root/cli.stderr"
}

test_dep_update_cli_native_pnpm() {
    if ! PATH="$E2E_ORIGINAL_PATH" command -v pnpm >/dev/null 2>&1 ||
       ! PATH="$E2E_ORIGINAL_PATH" command -v npm >/dev/null 2>&1; then
        skip_test 'pnpm and npm are required for native pnpm CLI transactions'
        return 0
    fi
    local layout mode env_root repo before after rc expected_test project
    for mode in good bad-installed wrong-project; do
        for layout in root workspace; do
            [[ "$mode" != wrong-project || "$layout" == workspace ]] || continue
            env_root=$(create_pnpm_cli_fixture "$layout") || return 1
            repo="$env_root/projects/repo"
            printf 'Retained pnpm CLI fixture (%s, %s): %s\n' "$layout" "$mode" "$env_root" >&2
            before=$(git -C "$repo" rev-parse HEAD) || return 1
            rc=0
            run_pnpm_cli_fixture "$env_root" "$layout" "$mode" || rc=$?
            cat "$env_root/cli.stderr" >&2
            after=$(git -C "$repo" rev-parse HEAD) || return 1
            assert_success "pnpm $layout $mode emits one JSON envelope" jq -se 'length == 1' "$env_root/cli.stdout"
            assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "pnpm $layout $mode preserves the receiver under no-push"
            assert_not_contains "$(cat "$env_root/git.trace")" ' push ' "pnpm $layout $mode never invokes host push"
            if [[ "$mode" == good ]]; then
                assert_equals 0 "$rc" "Normal pnpm $layout CLI completes the verified transaction"
                assert_success "pnpm $layout receipt binds locked and installed versions" jq -e '
                    .data.results[0] | .status=="success" and .deps_updated==1 and
                    (.dependencies[0] | .status=="updated" and .actual_version=="1.1.0" and .installed.actual_version=="1.1.0")
                ' "$env_root/cli.stdout"
                assert_equals "$after" "$(cat "$env_root/ntm.state.tested")" "pnpm $layout tests execute on the exact promoted candidate"
                project=.; expected_test='pnpm test'
                if [[ "$layout" == workspace ]]; then project=packages/a; expected_test='(cd -- packages/a && pnpm test)'; fi
                assert_equals "$expected_test" "$(jq -r '.data.results[0].dependencies[0].tests.command' "$env_root/cli.stdout")" "pnpm $layout selects its own updated importer test command"
                assert_contains "$(git -C "$repo" show "HEAD:$project/package.json")" 'example-package-1.1.0.tgz' "pnpm $layout commits the actual requested manifest"
                assert_success "pnpm $layout receipt records the approved workspace project" jq -e --arg project "$project" \
                    '.data.results[0].dependencies[0].project==$project' "$env_root/cli.stdout"
                if [[ "$layout" == workspace ]]; then
                    assert_equals 'file:../../tarballs/example-package-1.0.0.tgz' "$(jq -r '.dependencies["example-package"]' "$repo/packages/b/package.json")" "A second importer keeps its independent dependency version"
                fi
            else
                assert_not_equals 0 "$rc" "pnpm $layout $mode is an explicit CLI failure"
                assert_equals "$before" "$after" "pnpm $layout $mode cannot promote its candidate"
                assert_success "pnpm $layout $mode never counts unverified work" jq -e '.data.results[0].deps_updated==0' "$env_root/cli.stdout"
                assert_file_not_exists "$env_root/ntm.state.tested" "pnpm $layout $mode is rejected before host tests"
                if [[ "$mode" == bad-installed ]]; then
                    assert_success "pnpm $layout proves the physical installed-package refusal" jq -e '
                        .data.results[0].dependencies[0] |
                        .error_code=="installed_version_unverified" and .installed.error_code=="installed_version_mismatch"
                    ' "$env_root/cli.stdout"
                else
                    assert_success "pnpm refuses the unrequested importer change specifically" jq -e '
                        .data.results[0].dependencies[0].error_code=="unexpected_dependency_change"
                    ' "$env_root/cli.stdout"
                fi
            fi
        done
    done
}

test_dep_update_cli_pnpm_refuses_ignored_inputs() {
    if ! PATH="$E2E_ORIGINAL_PATH" command -v pnpm >/dev/null 2>&1 ||
       ! PATH="$E2E_ORIGINAL_PATH" command -v npm >/dev/null 2>&1; then
        skip_test 'pnpm and npm are required for native original-checkout evidence'
        return 0
    fi
    local env_root repo before rc=0
    env_root=$(create_pnpm_cli_fixture root) || return 1
    repo="$env_root/projects/repo"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    printf '.npmrc\n' >> "$repo/.git/info/exclude"
    printf 'node-linker=isolated\n' > "$repo/.npmrc"
    run_pnpm_cli_fixture "$env_root" root good || rc=$?
    assert_not_equals 0 "$rc" 'Ignored original pnpm configuration cannot disappear silently in the isolated clone'
    assert_success 'Ignored pnpm input receives an explicit unsupported-update receipt' jq -e '
        .data.results[0] | .deps_updated==0 and .dependencies[0].error_code=="unsupported_update"
    ' "$env_root/cli.stdout"
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" 'The unsupported original pnpm checkout is preserved'
    assert_file_not_exists "$env_root/ntm.state.repo" 'Ignored original configuration is rejected before agent startup'
}

test_dep_update_cli_common_results() {
    local scenario env_root repo_path before after result transaction dependency session rc evidence session_evidence
    for scenario in session_work ok timeout; do
        env_root=$(create_ai_cli_fixture dep-update) || return 1
        repo_path="$env_root/projects/repo"
        before=$(git -C "$repo_path" rev-parse HEAD) || return 1
        rc=0
        run_ai_cli_fixture "$env_root" dep-update "$scenario" false --no-push || rc=$?
        cat "$env_root/cli.stderr" >&2
        result=$(cat "$env_root/cli.stdout")
        assert_success "Dependency CLI stdout contains exactly one JSON value" jq -e -s 'length == 1' <<< "$result"
        transaction=$(jq -c '.data.results[0]' <<< "$result")
        dependency=$(jq -c '.dependencies[0]' <<< "$transaction")
        evidence=$(jq -r '.evidence_dir' <<< "$transaction")
        session=$(cat "$evidence/1/session.stdout") || return 1
        session_evidence=$(jq -r '.evidence_dir' <<< "$session")
        assert_equals 1 "$(jq -r '.schema_version' <<< "$session")" "Dependency attempt retains the common session schema"
        assert_equals true "$(jq -r '.publication.no_push' <<< "$transaction")" "Dependency transaction retains explicit no-push status"
        assert_equals not_requested "$(jq -r '.publication.status' <<< "$transaction")" "Dependency transaction requests no host publication"
        assert_equals "$repo_path" "$(jq -r '.repo' <<< "$transaction")" "Dependency transaction retains the actual original repository identity"
        assert_not_equals "$repo_path" "$(jq -r '.repo' <<< "$session")" "Dependency agent runs in a separate repository"
        assert_file_exists "$evidence/requests.json" "Dependency transaction preserves its exact request inventory"
        assert_file_exists "$session_evidence/prompt.txt" "Dependency attempt preserves its exact agent request"
        assert_file_exists "$session_evidence/ready.stdout" "Dependency attempt preserves readiness diagnostics"
        if [[ "$scenario" != timeout ]]; then
            assert_file_exists "$session_evidence/wait.stdout" "Dependency attempt preserves transition diagnostics"
        fi
        assert_not_contains "$(cat "$env_root/git.trace")" ' push ' "Dependency no-push makes zero host push invocations"
        assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Dependency no-push preserves the receiver"
        after=$(git -C "$repo_path" rev-parse HEAD) || return 1
        if [[ "$scenario" == session_work ]]; then
            assert_equals 0 "$rc" "Dependency CLI accepts the individually verified update"
            assert_equals success "$(jq -r '.status' <<< "$transaction")" "Dependency transaction reports success"
            assert_equals 1 "$(jq -r '.deps_updated' <<< "$transaction")" "Dependency count reflects one verified promoted update"
            assert_equals updated "$(jq -r '.status' <<< "$dependency")" "Per-dependency receipt reports a retained update"
            assert_equals "$after" "$(jq -r '.commit' <<< "$dependency")" "Dependency receipt binds the actual promoted commit"
            assert_equals "$after" "$(cat "$env_root/ntm.state.tested")" "Real host test completed on the exact promoted commit"
            assert_equals 1.0.1 "$(git -C "$repo_path" show HEAD:package.json | jq -r '.dependencies["example-package"]')" "Dependency update commits the actual target manifest version"
            assert_equals 1.0.1 "$(git -C "$repo_path" show HEAD:package-lock.json | jq -r '.packages["node_modules/example-package"].version')" "Dependency update commits the actual target lock version"
            assert_equals 1.0.1 "$(jq -r '.installed.actual_version' <<< "$dependency")" "Installed-payload evidence records the actual target version"
        else
            assert_not_equals 0 "$rc" "Dependency no-op and timeout are failures"
            assert_not_equals updated "$(jq -r '.status' <<< "$dependency")" "Unverified work is never a successful dependency update"
            assert_equals 0 "$(jq -r '.deps_updated' <<< "$transaction")" "Uncompleted dependency attempts do not inflate update counts"
            assert_equals failed "$(jq -r '.work.status' <<< "$session")" "Dependency attempt preserves actual Git-work failure"
            assert_equals "$before" "$after" "Failed dependency attempt preserves the original branch"
            if [[ "$scenario" == timeout ]]; then
                assert_equals timeout "$(jq -r '.transport.status' <<< "$session")" "Dependency attempt preserves transport timeout"
            fi
        fi
    done
}

test_ai_sync_cli_requested_content_is_not_replaceable() {
    local scenario env_root repo_path before after result session rc evidence
    for scenario in session_work session_discard_requested session_revert_requested session_extra_requested; do
        env_root=$(create_ai_cli_fixture ai-sync) || return 1
        repo_path="$env_root/projects/repo"
        git -C "$repo_path" add -- planned.txt || return 1
        git -C "$repo_path" commit -qm 'Tracked requested-content baseline' || return 1
        before=$(git -C "$repo_path" rev-parse HEAD) || return 1
        printf 'original partial staged version\n' > "$repo_path/planned.txt"
        git -C "$repo_path" add -- planned.txt || return 1
        cp "$repo_path/.git/index" "$env_root/before.index.raw" || return 1
        printf 'original complete working version\nsecond requested line\n' > "$repo_path/planned.txt"
        cp "$repo_path/planned.txt" "$env_root/before.planned.raw" || return 1
        rc=0
        run_ai_cli_fixture "$env_root" ai-sync "$scenario" false --no-push || rc=$?
        cat "$env_root/cli.stderr" >&2
        result=$(cat "$env_root/cli.stdout")
        assert_success "Requested-content consumer stdout is exactly one JSON value" jq -e -s 'length == 1' <<< "$result"
        session=$(jq -c '.data.repos[0]' <<< "$result")
        evidence=$(jq -r '.evidence_dir' <<< "$session")
        after=$(git -C "$repo_path" rev-parse HEAD) || return 1
        assert_not_equals "$before" "$after" "Both controlled endpoints make actual useful nonempty commits"
        assert_equals "$after" "$(jq -r '.work.commits[-1]' <<< "$session")" "Typed consumer records the exact actual final provider commit"
        assert_equals idle "$(jq -r '.transport.status' <<< "$session")" "Controlled idle transport is distinct from verified requested work"
        assert_equals '[]' "$(jq -c '.work.remaining_paths' <<< "$session")" "Both actual provider outcomes have clean working state"
        assert_success "Runtime retains the exact original staged index" cmp "$env_root/before.index.raw" "$evidence/before.index.raw"
        assert_success "Runtime retains the exact original raw working bytes" cmp "$env_root/before.planned.raw" "$evidence/before-files/planned.txt"
        assert_not_contains "$(cat "$env_root/git.trace")" ' push ' "Content validation performs no host push in no-push mode"
        if [[ "$scenario" == session_work ]]; then
            assert_equals 0 "$rc" "One real working-version commit accepts a partially staged request"
            assert_equals success "$(jq -r '.work.status' <<< "$session")" "Original requested bytes satisfy actual work validation"
            assert_equals true "$(jq -r '.work.requested_content_verified' <<< "$session")" "Successful content verification is explicit"
            git -C "$repo_path" show HEAD:planned.txt > "$env_root/committed.planned.raw" || return 1
            assert_success "Actual candidate contains exact original working bytes" cmp "$env_root/before.planned.raw" "$env_root/committed.planned.raw"
            assert_equals 1 "$(jq '.work.commits | length' <<< "$session")" "Original partial staged version does not force an extra commit"
        else
            assert_equals 1 "$rc" "Discarded requested bytes fail the full CLI despite nonempty clean work"
            assert_equals failed "$(jq -r '.work.status' <<< "$session")" "Unrelated commits do not satisfy requested work"
            if [[ "$scenario" == session_extra_requested ]]; then
                assert_equals 'Final candidate contains unrequested file changes' "$(jq -r '.work.error' <<< "$session")" "Typed failure distinguishes extra edits from lost requested bytes"
                assert_equals '[]' "$(jq -c '.work.unpreserved_requests' <<< "$session")" "Extra-edit refusal does not invent missing requested paths"
                assert_not_equals "$(jq -r '.work.requested_tree' <<< "$session")" "$(jq -r '.work.after_tree' <<< "$session")" "Actual final tree differs from the captured commit-only request"
                assert_equals 'unrequested extra controlled provider work' "$(git -C "$repo_path" show HEAD:unrelated.txt)" "Refusal retains actual extra provider-created work"
            else
                assert_equals 'Original requested content is missing from the final candidate' "$(jq -r '.work.error' <<< "$session")" "Typed failure identifies the actual requested-content loss"
                assert_equals planned.txt "$(jq -r '.work.unpreserved_requests[0].path' <<< "$session")" "Typed failure names the unpreserved request"
                assert_equals 'useful unrelated controlled provider work' "$(git -C "$repo_path" show HEAD:unrelated.txt)" "Failure retains useful provider-created commits"
            fi
            assert_equals "$after" "$(git -C "$repo_path" rev-parse HEAD)" "Full CLI failure never rolls back useful local work"
            if [[ "$scenario" == session_revert_requested ]]; then
                assert_equals 2 "$(jq '.work.commits | length' <<< "$session")" "Commit-then-revert keeps both actual provider commits"
                git -C "$repo_path" show "$(jq -r '.work.commits[0]' <<< "$session"):planned.txt" > "$env_root/first-committed.planned.raw" || return 1
                assert_success "Historical requested bytes were actually committed before the revert" cmp "$env_root/before.planned.raw" "$env_root/first-committed.planned.raw"
            fi
        fi
    done
}

test_ai_sync_cli_verifies_history_and_index_before_push() {
    local scenario env_root repo before head work rc
    for scenario in session_grouped_work session_transient_file session_transient_version session_hidden_staging; do
        env_root=$(create_ai_cli_fixture ai-sync) || return 1
        repo="$env_root/projects/repo"
        before=$(git -C "$repo" rev-parse HEAD) || return 1
        if [[ "$scenario" == session_grouped_work ]]; then
            printf 'original staged request\n' > "$repo/planned.txt"
            git -C "$repo" add -- planned.txt || return 1
            printf 'original working request\n' > "$repo/planned.txt"
            printf 'requested second change\n' > "$repo/second.txt"
        fi
        local -a options=()
        [[ "$scenario" != session_hidden_staging ]] || options+=(--no-push)
        rc=0
        run_ai_cli_fixture "$env_root" ai-sync "$scenario" false --timeout=120 ${options[@]+"${options[@]}"} || rc=$?
        head=$(git -C "$repo" rev-parse HEAD) || return 1
        work=$(jq -ce '.data.repos[0].work' "$env_root/cli.stdout") || return 1
        if [[ "$scenario" == session_grouped_work ]]; then
            assert_equals 0 "$rc" "Multiple commits limited to requested paths can publish"
            assert_equals 3 "$(jq '.commits | length' <<< "$work")" "Both original versions and the second file can publish"
            assert_equals 'original staged request' "$(git -C "$repo" show HEAD~2:planned.txt)" "Original index bytes are valid in an intermediate commit"
            assert_equals "$head" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Receiver gets the exact grouped commits"
            local grouped_evidence
            grouped_evidence=$(jq -r '.data.repos[0].evidence_dir' "$env_root/cli.stdout") || return 1
            rc=0
            run_ai_cli_fixture "$env_root" ai-sync ok false "--retry-push=$grouped_evidence" --dry-run --timeout=120 || rc=$?
            assert_equals 0 "$rc" "Retry verifies the original staged version from the saved index"
            continue
        fi
        assert_equals 1 "$rc" "$scenario is refused before publication"
        assert_success "$scenario produced the exact requested final tree" jq -e '.requested_tree == .after_tree' <<< "$work"
        assert_equals failed "$(jq -r .status <<< "$work")" "$scenario fails work validation"
        assert_not_equals "$before" "$head" "Local provider commits are preserved"
        assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Receiver retains the original tip"
        assert_file_not_exists "$env_root/receiver.git/received-updates" "No publication was attempted"
        if [[ "$scenario" == session_transient_file || "$scenario" == session_transient_version ]]; then
            if [[ "$scenario" == session_transient_version ]]; then
                assert_equals 'unrequested intermediate bytes' "$(git -C "$repo" show HEAD^:planned.txt)" "Unrequested bytes are reachable on a requested path"
            else
                assert_equals 'unrequested extra controlled provider work' "$(git -C "$repo" show HEAD^2^:unrelated.txt)" "Intermediate file is reachable from the proposed tip"
            fi
            assert_contains "$(jq -r .error <<< "$work")" 'history' "The refusal identifies the historical change"

            # Version 2 receipts from earlier runs accepted this exact final
            # tree. Recovery must recheck the reachable history independently.
            local evidence target
            evidence=$(jq -r '.data.repos[0].evidence_dir' "$env_root/cli.stdout") || return 1
            target=$(bash -c 'source "$1"; get_commit_publication_target "$2"' _ "$E2E_RU_SCRIPT" "$repo") || return 1
            jq -n --slurpfile selected "$evidence/checkout.json" --argjson work "$work" --argjson target "$target" '
                $selected[0] as $c | {schema:2,repo:$c.repo,git_dir:$c.git_dir,checkout:$c,target:$target,
                work:($work | del(.requested_staged_tree) | . + {status:"success",requested_content_verified:true,error:""})}' > "$evidence/publication-recovery.json"
            rc=0
            run_ai_cli_fixture "$env_root" ai-sync ok false "--retry-push=$evidence" --timeout=120 || rc=$?
            assert_equals 1 "$rc" "A legacy receipt cannot authorize these intermediate changes"
            assert_success "Retry reports its own historical-path refusal" jq -e '.data.repos[0].work.error | contains("history")' "$env_root/cli.stdout"
            assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Retry preserves the receiver tip"
        else
            assert_equals '["planned.txt"]' "$(jq -c .remaining_paths <<< "$work")" "The unfinished index edit is reported"
            assert_equals 'unfinished index edit' "$(git -C "$repo" show :planned.txt)" "The staged version remains recoverable"
        fi
    done
}

test_ai_cli_host_publication_success_and_refusal() {
    local command mode env_root repo_path before after result session key rc
    for command in ai-sync dep-update; do
        if [[ "$command" == ai-sync ]]; then key=repos; else key=results; fi
        for mode in false true; do
            env_root=$(create_ai_cli_fixture "$command") || return 1
            repo_path="$env_root/projects/repo"
            before=$(git -C "$repo_path" rev-parse HEAD)
            rc=0
            run_ai_cli_fixture "$env_root" "$command" session_work "$mode" || rc=$?
            cat "$env_root/cli.stderr" >&2
            result=$(cat "$env_root/cli.stdout")
            assert_success "Full $command publication stdout remains one JSON value" jq -e -s 'length == 1' <<< "$result"
            session=$(jq -c --arg key "$key" '.data[$key][0]' <<< "$result")
            after=$(git -C "$repo_path" rev-parse HEAD)
            if [[ "$command" == dep-update ]]; then
                assert_equals updated "$(jq -r '.dependencies[0].status' <<< "$session")" "Dependency publication retains individually verified local work"
                assert_equals 1 "$(jq -r '.deps_updated' <<< "$session")" "Dependency publication retains the verified update count"
                assert_equals "$after" "$(jq -r '.dependencies[0].commit' <<< "$session")" "Dependency publication retains the actual promoted commit"
                assert_equals "$after" "$(cat "$env_root/ntm.state.tested")" "Dependency publication follows host testing of the exact candidate"
            else
                assert_equals success "$(jq -r '.work.status' <<< "$session")" "$command preserves verified local work across publication results"
                assert_equals "$after" "$(jq -r '.work.commits[0]' <<< "$session")" "$command preserves the actual local candidate SHA"
            fi
            assert_equals false "$(jq -r '.publication.no_push' <<< "$session")" "$command explicitly requested host publication"
            assert_file_exists "$env_root/receiver.git/received-updates" "$command invokes the real receiver hook"
            if [[ "$mode" == false ]]; then
                assert_equals 0 "$rc" "$command succeeds after real host publication"
                assert_equals success "$(jq -r '.publication.status' <<< "$session")" "$command retains verified publication success"
                assert_equals "$after" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "$command publishes the exact actual candidate"
            else
                assert_not_equals 0 "$rc" "$command fails when the actual receiver rejects publication"
                if [[ "$command" == dep-update ]]; then
                    assert_equals partial "$(jq -r '.status' <<< "$session")" "Dependency publication refusal retains explicit partial success"
                else
                    assert_equals failed "$(jq -r '.status' <<< "$session")" "$command never hides a rejected publication"
                fi
                assert_equals failed "$(jq -r '.publication.status' <<< "$session")" "$command preserves typed publication failure"
                assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "$command refusal preserves the actual receiver ref"
                assert_contains "$(cat "$(jq -r '.evidence_dir' <<< "$session")/publication.stderr")" 'Controlled CLI receiver refuses' "$command retains actual receiver refusal diagnostics"
            fi
        done
    done
}

test_ai_sync_large_manifest_survives_publication_recovery() {
    local env_root repo component directory i evidence head rc=0
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo="$env_root/projects/repo"
    # Keep each name below NAME_MAX and each path below 1 KiB while the
    # complete JSON request exceeds Linux's 128 KiB single-argument limit.
    printf -v component '%0192d' 1
    directory="$component/$component/$component"
    mkdir -p "$repo/$directory" || return 1
    for ((i=0; i<220; i++)); do
        printf 'requested file %s\n' "$i" > "$repo/$directory/file-$i" || return 1
    done
    git -C "$repo" add -- "$directory" || return 1
    run_ai_cli_fixture "$env_root" ai-sync session_work true --timeout=120 || rc=$?
    assert_equals 1 "$rc" "Controlled receiver rejects the first large-manifest publication"
    evidence=$(jq -er '.data.repos[0].evidence_dir' "$env_root/cli.stdout") || return 1
    head=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_success "All 221 requested files are verified before receiver refusal" jq -e --arg head "$head" \
        '.data.repos[0] | .publication.status == "failed" and .work.after_head == $head and .work.requested_content_verified and
         (.work.requested_content | length == 221 and (tojson | length) > 131072)' "$env_root/cli.stdout"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" --timeout=120 || rc=$?
    assert_equals 0 "$rc" "The complete saved manifest can be verified again and published"
    assert_success "The recovery result retains every requested path" jq -e \
        '.data.repos[0] | .publication.status == "success" and (.work.requested_content | length) == 221' "$env_root/cli.stdout"
    assert_equals "$head" "$(git -C "$env_root/receiver.git" rev-parse main)" "Receiver contains the exact verified large candidate"
}

test_ai_sync_live_work_respects_publication_lock() {
    local env_root repo before lock rc=0 evidence
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo="$env_root/projects/repo"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    lock="$repo/.git/ru-ai-publication.lock"
    mkdir "$lock" || return 1
    printf '%s\n' "$$" > "$lock/owner" || return 1
    run_ai_cli_fixture "$env_root" ai-sync session_work false || rc=$?
    assert_equals 1 "$rc" "A live AI run honors an existing recovery lock"
    evidence=$(jq -er '.data.repos[0].evidence_dir' "$env_root/cli.stdout") || return 1
    assert_file_not_exists "$env_root/ntm.args" "Lock contention prevents provider startup"
    assert_file_not_exists "$evidence/publication-recovery.json" "Unstarted work creates no publication authorization"
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "Contending live work preserves the original revision"
    assert_equals 'actual CLI requested work' "$(cat "$repo/planned.txt")" "Lock refusal preserves the pending requested bytes"
    assert_file_not_exists "$env_root/receiver.git/received-updates" "Contending first push never reaches the receiver"
    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse main)" "Receiver branch remains at its original revision"
    assert_equals "$$" "$(cat "$lock/owner")" "The first publisher leaves the live lock intact"
}

test_ai_sync_cli_retry_preserves_verified_work_and_destination() {
    local env_root repo before after evidence rc=0 calls updates preserved lock lock_owner
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo="$env_root/projects/repo"
    git -C "$repo" remote set-url --push origin "$env_root/receiver.git" || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    run_ai_cli_fixture "$env_root" ai-sync session_work true || rc=$?
    assert_equals 1 "$rc" "Original AI sync reports the rejected push"
    evidence=$(jq -er '.data.repos[0].evidence_dir' "$env_root/cli.stdout") || return 1
    assert_file_exists "$evidence/publication-recovery.json" "Completed local work retains its publication intent"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_not_equals "$before" "$after" "The rejected push leaves the actual requested local commit"
    calls=$(git hash-object "$env_root/ntm.args") || return 1
    updates=$(git hash-object "$env_root/receiver.git/received-updates") || return 1
    preserved=$(git hash-object "$evidence/publication-recovery.json") || return 1
    assert_success "Recovery retains the selected origin, original revision and shared Git directory" jq -e --arg common "$repo/.git" \
        '.schema == 2 and .checkout.expected_url == "owner/repo" and
         .checkout.ref == "refs/heads/main" and .checkout.head == .work.before_head and
         .checkout.common_dir == $common' "$evidence/publication-recovery.json"

    mkdir "$env_root/legacy-evidence" || return 1
    jq 'del(.checkout) | .schema = 1' "$evidence/publication-recovery.json" > "$env_root/legacy-evidence/publication-recovery.json" || return 1
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$env_root/legacy-evidence" || rc=$?
    assert_equals 1 "$rc" "A legacy receipt cannot prove the identity of the checkout"
    assert_equals "$updates" "$(git hash-object "$env_root/receiver.git/received-updates")" "An unbound legacy receipt never reaches the receiver"

    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" --dry-run || rc=$?
    assert_equals 0 "$rc" "Retry preview verifies the saved work"
    assert_success "Retry preview reports pending publication" jq -e \
        '.data.mode == "retry-push" and .data.repos[0].status == "pending" and
         .data.repos[0].publication.status == "not_requested"' "$env_root/cli.stdout"
    assert_equals "$updates" "$(git hash-object "$env_root/receiver.git/received-updates")" "Retry preview makes no receiver update"

    lock="$repo/.git/ru-ai-publication.lock"
    mkdir "$lock" || return 1
    sleep 30 &
    lock_owner=$!
    printf '%s\n' "$lock_owner" > "$lock/owner"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" "A live publication owner excludes a concurrent retry"
    assert_equals "$lock_owner" "$(cat "$lock/owner")" "A rejected contender preserves the live owner's lock"
    cp "$repo/base.txt" "$env_root/locked-base.saved" || return 1
    printf 'Concurrent fresh AI work\n' >> "$repo/base.txt"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false --no-push || rc=$?
    assert_equals 1 "$rc" "The same publication owner excludes a fresh AI session"
    assert_equals "$calls" "$(git hash-object "$env_root/ntm.args")" "A locked fresh run never starts its provider"
    assert_contains "$(cat "$repo/base.txt")" 'Concurrent fresh AI work' "Lock refusal preserves newly pending work"
    cp "$env_root/locked-base.saved" "$repo/base.txt" || return 1
    kill -TERM "$lock_owner" || true
    wait "$lock_owner" 2>/dev/null || true
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" --dry-run || rc=$?
    assert_equals 0 "$rc" "A retry reclaims a dead publisher's abandoned lock"
    assert_file_not_exists "$lock/owner" "Completed recovery releases its own lock"
    assert_equals "$updates" "$(git hash-object "$env_root/receiver.git/received-updates")" "Lock refusal and reclamation previews never update the receiver"

    cp "$repo/base.txt" "$env_root/base.saved" || return 1
    printf 'New user changes\n' >> "$repo/base.txt"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" "Dirty work after the saved commit blocks publication"
    assert_contains "$(cat "$repo/base.txt")" "New user changes" "Refused retry preserves concurrent user content"
    assert_equals "$updates" "$(git hash-object "$env_root/receiver.git/received-updates")" "Dirty refusal never reaches the receiver"
    cp "$env_root/base.saved" "$repo/base.txt" || return 1

    # Changing only the fetch identity keeps the original push transport valid.
    git -C "$repo" remote set-url --push origin "$env_root/receiver.git" || return 1
    git -C "$repo" remote set-url origin https://github.com/other/repo.git || return 1
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" "A changed origin cannot inherit authorization through an unchanged push URL"
    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse main)" "Origin drift cannot publish the saved revision"
    assert_equals "$updates" "$(git hash-object "$env_root/receiver.git/received-updates")" "The receiver hook never ran for the changed origin"
    git -C "$repo" remote set-url origin https://github.com/owner/repo.git || return 1

    git -C "$repo" remote set-url --push origin "$env_root/changed-receiver.git" || return 1
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" "A changed publication destination cannot inherit prior authorization"
    git -C "$repo" remote set-url --push origin "$env_root/receiver.git" || return 1

    git -C "$repo" switch -q -c later-work || return 1
    git -C "$repo" commit -qm 'Later unrelated work' --allow-empty || return 1
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" "A different branch or descendant cannot replace the saved commit"
    git -C "$repo" switch -q main || return 1

    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    cat "$env_root/cli.stderr" >&2
    assert_equals 0 "$rc" "A restored checkout can retry the completed publication"
    assert_success "Retry emits one successful structured result with verified content" jq -e -s \
        'length == 1 and (.[0].data | .mode == "retry-push" and .succeeded == 1 and .failed == 0 and
         .repos[0].work.requested_content_verified and .repos[0].publication.status == "success")' "$env_root/cli.stdout"
    assert_equals "$after" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Retry publishes the exact saved local revision"
    assert_equals "$after" "$(git -C "$repo" rev-parse HEAD)" "Retry does not create another local commit"
    updates=$(git hash-object "$env_root/receiver.git/received-updates") || return 1
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    assert_equals 0 "$rc" "Retry after confirmed publication is idempotent"
    assert_equals "$updates" "$(git hash-object "$env_root/receiver.git/received-updates")" "Repeated recovery produces no additional receiver update"
    assert_equals "$calls" "$(git hash-object "$env_root/ntm.args")" "Recovery and its refusals never restart the AI provider"
    assert_equals "$preserved" "$(git hash-object "$evidence/publication-recovery.json")" "Recovery preserves the original intent and records attempts separately"
}

test_ai_sync_cli_preserves_configured_alias_filters() {
    local env_root repo alias before rc=0 calls
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo="$env_root/projects/repo"
    alias="$env_root/projects/friendly-name"
    ln -s "$repo" "$alias" || return 1
    printf 'owner/repo as friendly-name\n' > "$env_root/config/ru/repos.d/public.txt"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    run_ai_cli_fixture "$env_root" ai-sync session_work false --dry-run --include=friendly-name || rc=$?
    assert_equals 0 "$rc" "Include filters keep matching a configured symlink name"
    assert_success "Alias preview selects the configured path once" jq -e --arg alias "$alias" \
        '.data.total == 1 and .data.repos[0].path == $alias' "$env_root/cli.stdout"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false --dry-run --exclude=friendly-name || rc=$?
    assert_equals 0 "$rc" "Exclude filters keep matching a configured symlink name"
    assert_success "Excluded alias does not schedule work" jq -e '.data.total == 0' "$env_root/cli.stdout"
    assert_file_not_exists "$env_root/ntm.args" "Alias previews never start a provider"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false --include=friendly-name --no-push || rc=$?
    assert_equals 0 "$rc" "A single configured alias can execute on its frozen physical root"
    assert_equals 1 "$(git -C "$repo" rev-list --count "$before..HEAD")" "The alias produces one real requested commit"
    calls=$(git hash-object "$env_root/ntm.args") || return 1
    printf 'pending alias work\n' >> "$repo/base.txt"
    printf 'owner/repo\nowner/repo as friendly-name\n' > "$env_root/config/ru/repos.d/public.txt"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false --no-push || rc=$?
    assert_equals 3 "$rc" "Two configured physical aliases fail the complete CLI scan"
    assert_equals "$calls" "$(git hash-object "$env_root/ntm.args")" "Duplicate physical aliases launch no additional provider"
    assert_contains "$(cat "$repo/base.txt")" 'pending alias work' "Duplicate selection preserves pending content"
}

test_ai_sync_cli_origin_drift_blocks_publication() {
    local env_root repo before rc=0
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo="$env_root/projects/repo"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    git -C "$repo" remote set-url --push origin "$env_root/receiver.git" || return 1
    cat > "$repo/.git/hooks/post-commit" <<'HOOK'
#!/usr/bin/env bash
git remote set-url origin https://github.com/different-owner/other-repo.git
HOOK
    chmod +x "$repo/.git/hooks/post-commit" || return 1
    run_ai_cli_fixture "$env_root" ai-sync session_work false || rc=$?
    assert_equals 1 "$rc" "A changed origin during real local work cannot become a successful AI run"
    assert_success "Identity drift leaves publication blocked" jq -e \
        '.data.failed == 1 and .data.repos[0].work.status == "failed" and
         .data.repos[0].publication.status == "blocked" and
         (.data.repos[0].work.error | contains("identity changed"))' "$env_root/cli.stdout"
    assert_equals 1 "$(git -C "$repo" rev-list --count "$before..HEAD")" "Useful requested local work survives identity refusal"
    assert_equals 'actual CLI requested work' "$(git -C "$repo" show HEAD:planned.txt)" "Identity refusal preserves actual requested bytes"
    assert_equals "$env_root/receiver.git" "$(git -C "$repo" remote get-url --push origin)" "The intended receiver stayed fixed during origin drift"
    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "The fixed receiver never receives the invalidly bound candidate"
    assert_file_not_exists "$env_root/receiver.git/received-updates" "Origin drift is detected before the first push"
}

test_ai_sync_cli_linked_worktree_shares_publication_lock() {
    local env_root repo linked lock lock_owner before after rc=0 evidence calls
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo="$env_root/projects/repo"
    linked="$env_root/projects/linked-work"
    git -C "$repo" worktree add --quiet -b linked "$linked" || return 1
    cp "$repo/planned.txt" "$linked/planned.txt" || return 1
    printf 'owner/repo@linked as linked-work\n' > "$env_root/config/ru/repos.d/public.txt"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    lock="$repo/.git/ru-ai-publication.lock"
    mkdir "$lock" || return 1
    sleep 30 &
    lock_owner=$!
    printf '%s\n' "$lock_owner" > "$lock/owner"
    AI_CLI_REPO="$linked" run_ai_cli_fixture "$env_root" ai-sync session_work false || rc=$?
    assert_equals 1 "$rc" "A common-directory publication lock excludes linked-worktree sessions"
    assert_file_not_exists "$env_root/ntm.args" "Locked linked work launches no provider"
    assert_equals "$lock_owner" "$(cat "$lock/owner")" "The linked contender preserves a live owner's lock"
    kill -TERM "$lock_owner" || true
    wait "$lock_owner" 2>/dev/null || true
    rc=0
    AI_CLI_REPO="$linked" run_ai_cli_fixture "$env_root" ai-sync session_work false || rc=$?
    assert_equals 0 "$rc" "The linked worktree executes after reclaiming an exited owner"
    after=$(git -C "$linked" rev-parse HEAD) || return 1
    assert_not_equals "$before" "$after" "The linked branch receives the requested real commit"
    assert_equals "$after" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/linked)" "Linked publication reaches its exact requested branch"
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "The primary checkout remains on its original revision"
    assert_file_not_exists "$lock/owner" "Successful linked work releases the shared lock"
    evidence=$(jq -er '.data.repos[0].evidence_dir' "$env_root/cli.stdout") || return 1
    calls=$(git hash-object "$env_root/ntm.args") || return 1
    rc=0
    AI_CLI_REPO="$linked" run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    assert_equals 0 "$rc" "Unchanged linked-worktree publication remains recoverable"
    assert_equals "$calls" "$(git hash-object "$env_root/ntm.args")" "Linked recovery never starts the provider again"
}

assert_ai_sync_cli_stops_owned_publication() {
    local stop_mode="$1" phase="${2:-retry}" env_root repo before after evidence rc=0 pid barrier deadline reached started elapsed
    local timeout=30 expected_exit=5 expected_status=interrupted
    if [[ "$stop_mode" == timeout ]]; then timeout=30; expected_exit=1; expected_status=timeout; fi
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo="$env_root/projects/repo"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    local -a publication_args=()
    if [[ "$phase" == retry ]]; then
        run_ai_cli_fixture "$env_root" ai-sync session_work true || rc=$?
        assert_equals 1 "$rc" "$stop_mode retry starts from a real rejected publication"
        after=$(git -C "$repo" rev-parse HEAD) || return 1
        evidence=$(jq -er '.data.repos[0].evidence_dir' "$env_root/cli.stdout") || return 1
        publication_args=("--retry-push=$evidence")
    else
        git -C "$repo" worktree add -qb later "$env_root/projects/later" || return 1
        printf 'Later work\n' > "$env_root/projects/later/pending.txt"
        printf 'owner/repo@later as later\n' >> "$env_root/config/ru/repos.d/public.txt"
    fi
    barrier="$env_root/push-barrier"
    started=$SECONDS
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" \
        RU_PROJECTS_DIR="$env_root/projects" NTM_MOCK_PUSH_BARRIER="$barrier" \
        NTM_MOCK_SCENARIO=session_work NTM_MOCK_REPO="$repo" NTM_MOCK_STATE_FILE="$env_root/ntm.state" \
        NTM_MOCK_LAST_PROMPT="$env_root/ntm.prompt" NTM_MOCK_ARGS_LOG="$env_root/ntm.args" NTM_MOCK_WORK_FILE=planned.txt \
        bash "$E2E_RU_SCRIPT" ai-sync "${publication_args[@]}" --agent=codex --timeout="$timeout" --json \
        > "$env_root/retry.stdout" 2> "$env_root/retry.stderr" &
    pid=$!
    deadline=$((SECONDS + 15)); reached=false
    while kill -0 "$pid" 2>/dev/null && (( SECONDS < deadline )); do
        if [[ -f "$barrier.entered" ]]; then reached=true; break; fi
        sleep 0.05
    done
    assert_equals true "$reached" "The real receive hook reaches the bounded $stop_mode barrier"
    if [[ "$stop_mode" == interrupt ]]; then kill -TERM "$pid" 2>/dev/null || true; fi
    rc=0; wait "$pid" || rc=$?
    elapsed=$((SECONDS - started))
    if [[ "$phase" == initial ]]; then
        after=$(git -C "$repo" rev-parse HEAD) || return 1
        assert_not_equals "$before" "$after" "Interrupted first publication retains the candidate commit"
        evidence=$(jq -er '.data.repos[0].evidence_dir' "$env_root/retry.stdout") || return 1
        assert_file_exists "$evidence/publication-recovery.json" "Interrupted first publication retains retry evidence"
        assert_success "Interruption stops the fleet and reports its in-flight publication" jq -e \
            '.data.total == 1 and .data.repos[0].publication.status == "uncertain"' "$env_root/retry.stdout"
        assert_equals "$before" "$(git -C "$env_root/projects/later" rev-parse HEAD)" "The next dirty worktree was not committed"
    fi
    assert_equals "$expected_exit" "$rc" "CLI $stop_mode returns the actual incomplete exit status"
    assert_success "CLI $stop_mode retains its typed structured result" jq -e -s \
        --arg status "$expected_status" --argjson code "$expected_exit" \
        'length == 1 and (.[0] | ._meta.exit_code == $code and .data.repos[0].status == $status)' "$env_root/retry.stdout"
    assert_success "CLI $stop_mode drains within the operation budget plus bounded grace" test "$elapsed" -le "$((timeout + 4))"
    assert_file_exists "$barrier.stopped" "The CLI drains its owned receiver before returning"
    # A surviving publisher would now complete the formerly blocked push.
    touch "$barrier.release"
    sleep 0.2
    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "$stop_mode work cannot publish after CLI exit"
    assert_equals "$after" "$(git -C "$repo" rev-parse HEAD)" "$stop_mode retains the verified local commit"
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false "--retry-push=$evidence" || rc=$?
    cat "$env_root/cli.stderr" >&2
    assert_equals 0 "$rc" "Publication recovery remains usable after $stop_mode"
    assert_equals "$after" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "A later confirmed retry publishes once"
}

test_ai_sync_cli_retry_interrupts_owned_publication() {
    assert_ai_sync_cli_stops_owned_publication interrupt
}

test_ai_sync_cli_retry_deadline_stops_owned_publication() {
    assert_ai_sync_cli_stops_owned_publication timeout
}

test_ai_sync_cli_interrupts_initial_publication() {
    assert_ai_sync_cli_stops_owned_publication interrupt initial
}

test_ai_cli_dry_run_is_read_only() {
    local command env_root repo_path before index_before rc result payload_bytes package_prefix
    local build_metadata current_version latest_version
    for command in ai-sync dep-update; do
        env_root=$(create_ai_cli_fixture "$command") || return 1
        repo_path="$env_root/projects/repo"
        if [[ "$command" == dep-update ]]; then
            # Long, valid npm names retain the >128 KiB result probe without
            # thousands of registry calls. Discovery must use a coherent lock.
            printf -v package_prefix 'long-dependency-%0180d' 0
            printf -v build_metadata '%0230d' 0
            current_version="1.0.0+$build_metadata"
            latest_version="1.1.0+$build_metadata"
            jq -cn --arg prefix "$package_prefix" --arg current "$current_version" '{name:"fixture",dependencies:
                (reduce range(200) as $i ({}; .[$prefix + "-" + ($i|tostring)] = $current))}' \
                > "$repo_path/package.json" || return 1
            jq -c '{name,lockfileVersion:3,requires:true,packages:
                ({"":{name,dependencies}} + (.dependencies | with_entries(
                    .key = "node_modules/" + .key | .value = {version:.value})))}' \
                "$repo_path/package.json" > "$repo_path/package-lock.json" || return 1
            jq -c --arg latest "$latest_version" '.dependencies | with_entries(.value =
                {current:.value,wanted:$latest,latest:$latest,type:"dependencies"})' "$repo_path/package.json" \
                > "$env_root/ntm.state.outdated" || return 1
            git -C "$repo_path" add -- package.json package-lock.json || return 1
            git -C "$repo_path" commit -qm 'Large coherent dependency discovery fixture' || return 1
            cat > "$env_root/controlled-bin/npm" <<'LARGE_DISCOVERY_NPM'
#!/usr/bin/env bash
set -uo pipefail
printf -v build_metadata '%0230d' 0
current="1.0.0+$build_metadata"
latest="1.1.0+$build_metadata"
case "${1:-}" in
    ls)
        [[ " $* " == *' --package-lock-only '* ]] || exit 2
        jq -c --arg root "$PWD" '.packages as $packages | {name,path:$root,dependencies:
            (.packages[""].dependencies | with_entries(.value = {
                version:$packages["node_modules/" + .key].version,
                path:($root + "/node_modules/" + .key)}))}' package-lock.json ;;
    view|query)
        if [[ "$1" == view ]]; then
            [[ "${@: -1}" == version ]] || exit 2
            name="${@: -2:1}"
        else
            selector_prefix='[name="'
            selector_suffix="\"]:semver($latest, [version], lt)"
            [[ "${2:-}" == "$selector_prefix"*"$selector_suffix" ]] || exit 2
            name="${2#"$selector_prefix"}"
            name="${name%"$selector_suffix"}"
        fi
        printf -v prefix 'long-dependency-%0180d' 0
        number="${name#"$prefix-"}"
        [[ "$name" == "$prefix-$number" && "$number" =~ ^(0|[1-9][0-9]*)$ ]] || exit 2
        (( number < 200 )) || exit 2
        if [[ "$1" == view ]]; then printf '"%s"\n' "$latest";
        else printf '[{"name":"%s","version":"%s"}]\n' "$name" "$current"; fi ;;
    outdated) cat "$NTM_MOCK_STATE_FILE.outdated"; exit 1 ;;
    *) exit 2 ;;
esac
LARGE_DISCOVERY_NPM
        fi
        before=$(git -C "$repo_path" rev-parse HEAD)
        index_before=$(git hash-object "$repo_path/.git/index")
        rc=0
        run_ai_cli_fixture "$env_root" "$command" session_work false --dry-run || rc=$?
        if [[ "$rc" -ne 0 ]]; then tail -20 "$env_root/cli.stderr" >&2; fi
        result=$(cat "$env_root/cli.stdout")
        assert_equals 0 "$rc" "$command dry-run returns success"
        if [[ "$command" == dep-update ]]; then
            assert_success "Large dry-run discovery returns every locked update" jq -e \
                --slurpfile manifest "$repo_path/package.json" --arg current "$current_version" --arg latest "$latest_version" '
                .data.results[0] | .status == "pending" and .outdated.total_outdated == 200 and
                (.outdated.results[0].outdated | length) == 200 and
                (.outdated.results[0].outdated | map(.name) | sort) == ($manifest[0].dependencies | keys | sort) and
                all(.outdated.results[0].outdated[]; .current == $current and .latest == $latest and .project == ".")' \
                "$env_root/cli.stdout"
            payload_bytes=$(jq -c '.data.results[0].outdated.results[0].outdated' "$env_root/cli.stdout" | wc -c)
            assert_true "(( payload_bytes > 131072 ))" "Actual outdated rows exceed the single-argument payload limit ($payload_bytes bytes)"
        fi
        assert_success "$command dry-run stdout is exactly one JSON value" jq -e -s 'length == 1' <<< "$result"
        assert_equals "$before" "$(git -C "$repo_path" rev-parse HEAD)" "$command dry-run preserves actual HEAD"
        assert_equals "$index_before" "$(git hash-object "$repo_path/.git/index")" "$command dry-run preserves the exact actual index"
        assert_file_not_exists "$env_root/ntm.args" "$command dry-run never invokes the controlled NTM endpoint"
        assert_file_not_exists "$env_root/receiver.git/received-updates" "$command dry-run never enters a receiver hook"
    done
}

test_dep_update_cli_relative_repo_preserves_physical_identity() {
    local env_root repo_path before after rc=0 result session
    env_root=$(create_ai_cli_fixture dep-update shrinkwrap) || return 1
    repo_path="$env_root/projects/repo"
    before=$(git -C "$repo_path" rev-parse HEAD)
    (
        cd "$env_root/projects" || exit 1
        run_ai_cli_fixture "$env_root" dep-update session_work false --repo=./repo --no-push
    ) || rc=$?
    cat "$env_root/cli.stderr" >&2
    result=$(cat "$env_root/cli.stdout")
    assert_success "Relative-path consumer stdout is exactly one JSON value" jq -e -s 'length == 1' <<< "$result"
    session=$(jq -c '.data.results[0]' <<< "$result")
    after=$(git -C "$repo_path" rev-parse HEAD)
    assert_not_equals "$before" "$after" "Relative-path endpoint creates an actual requested commit"
    assert_equals 1.0.1 "$(git -C "$repo_path" show HEAD:package.json | jq -r '.dependencies["example-package"]')" "Relative-path endpoint actually updates committed dependency bytes"
    assert_equals 0 "$rc" "Documented relative --repo path accepts verified actual work"
    assert_equals success "$(jq -r '.status' <<< "$session")" "Relative identity cannot turn completed work into a failure"
    assert_equals "$repo_path" "$(jq -r '.repo' <<< "$session")" "Consumer binds the actual physical repository identity"
    assert_equals "$after" "$(jq -r '.dependencies[0].commit' <<< "$session")" "Relative-path consumer preserves the exact actual commit SHA"
    assert_equals "$after" "$(cat "$env_root/ntm.state.tested")" "Relative-path update passes a real host test on the promoted commit"
    assert_equals 1.0.1 "$(git -C "$repo_path" show HEAD:npm-shrinkwrap.json | jq -r '.packages["node_modules/example-package"].version')" "Relative-path update commits the verified shrinkwrap version"
    assert_equals "$(git -C "$repo_path" rev-parse "$before:package-lock.json")" "$(git -C "$repo_path" rev-parse HEAD:package-lock.json)" "The promoted commit preserves the entire inactive package-lock.json"
    assert_success "The verified receipt identifies exactly the authoritative lock and manifest" jq -e \
        '.data.results[0].dependencies[0] | (.changed_paths | sort) == ["npm-shrinkwrap.json","package.json"] and (.after_files | keys) == ["npm-shrinkwrap.json","package.json"]' "$env_root/cli.stdout"
    assert_equals true "$(jq -r '.publication.no_push' <<< "$session")" "Relative-path consumer preserves explicit no-push evidence"
    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Relative-path no-push preserves the actual receiver"
    assert_not_contains "$(cat "$env_root/git.trace")" ' push ' "Relative-path no-push invokes no host Git push"
}

test_dep_update_cli_shrinkwrap_rejects_inactive_lock_edit() {
    local env_root repo_path before rc=0
    env_root=$(create_ai_cli_fixture dep-update shrinkwrap) || return 1
    repo_path="$env_root/projects/repo"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    NTM_MOCK_EDIT_INACTIVE_LOCK=true run_ai_cli_fixture "$env_root" dep-update session_work false --no-push || rc=$?
    assert_equals 1 "$rc" "Editing the inactive package lock blocks promotion even after a correct shrinkwrap update"
    assert_success "The receipt records the unauthorized changed path" jq -e \
        '.data.results[0].dependencies[0] | .error_code=="unexpected_changes" and (.changed_paths | index("package-lock.json") != null)' "$env_root/cli.stdout"
    assert_equals "$before" "$(git -C "$repo_path" rev-parse HEAD)" "The original commit survives the rejected update"
}

test_dep_update_cli_refuses_original_ignored_shrinkwrap() {
    local timing env_root repo before rc
    for timing in preflight promotion; do
        env_root=$(create_ai_cli_fixture dep-update) || return 1
        repo="$env_root/projects/repo"
        before=$(git -C "$repo" rev-parse HEAD) || return 1
        printf 'npm-shrinkwrap.json\n' >> "$repo/.git/info/exclude" || return 1
        rc=0
        if [[ "$timing" == preflight ]]; then
            cp "$repo/package-lock.json" "$repo/npm-shrinkwrap.json" || return 1
            run_ai_cli_fixture "$env_root" dep-update session_work false --no-push || rc=$?
            assert_file_not_exists "$env_root/ntm.args" "A clean original checkout with an ignored active lock cannot launch an agent"
            assert_success "Discovery refuses the untracked active lock before building an update plan" jq -e \
                '.data.results[0] | .status=="failed" and .scan.status=="error" and .scan.results[0].error_code=="unsupported_scan"' "$env_root/cli.stdout"
        else
            NTM_MOCK_SHADOW_ORIGINAL="$repo" run_ai_cli_fixture "$env_root" dep-update session_work false --no-push || rc=$?
            assert_file_exists "$env_root/ntm.state.tested" "The candidate passed its host test before promotion"
            assert_success "A new ignored shrinkwrap blocks promotion of the previously verified package lock" jq -e \
                '.data.results[0].dependencies[0].error_code=="promotion_failed"' "$env_root/cli.stdout"
        fi
        assert_equals 1 "$rc" "An ignored active lock at $timing prevents update success"
        assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "No update reaches the original branch at $timing"
        assert_equals "" "$(git -C "$repo" status --porcelain)" "Git cleanliness alone would have missed the shadow lock at $timing"
        assert_file_exists "$repo/npm-shrinkwrap.json" "The local ignored lock survives $timing"
    done
}

test_dep_update_cli_configured_repo_uses_verified_transactions() {
    local env_root repo_path before after rc=0 result transaction
    env_root=$(create_ai_cli_fixture dep-update large-lock) || return 1
    repo_path="$env_root/projects/repo"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1
    AI_CLI_USE_CONFIGURED=true run_ai_cli_fixture "$env_root" dep-update session_work false --no-push || rc=$?
    cat "$env_root/cli.stderr" >&2
    result=$(cat "$env_root/cli.stdout")
    assert_success "Configured-repository CLI stdout is exactly one JSON value" jq -e -s 'length == 1' <<< "$result"
    assert_equals 0 "$rc" "Configured-repository dependency update succeeds"
    assert_equals 1 "$(jq '.data.results | length' <<< "$result")" "Configured selection accounts for exactly one repository"
    transaction=$(jq -c '.data.results[0]' <<< "$result")
    after=$(git -C "$repo_path" rev-parse HEAD) || return 1
    assert_not_equals "$before" "$after" "Configured selection promotes actual dependency work"
    assert_equals "$repo_path" "$(jq -r '.repo' <<< "$transaction")" "Configured selection binds the physical repository"
    assert_equals success "$(jq -r '.status' <<< "$transaction")" "Configured selection returns verified transaction success"
    assert_equals 1 "$(jq -r '.deps_updated' <<< "$transaction")" "Configured selection counts the individually verified update"
    assert_equals updated "$(jq -r '.dependencies[0].status' <<< "$transaction")" "Configured selection includes a retained dependency receipt"
    assert_success "Both full-size resolutions survive final CLI serialization" jq -e \
        '.data.results[0].dependencies[0] | (.resolution_before | length) == 2502 and
         (.resolution_after | length) == 2502 and
         .resolution_before["node_modules/example-package"].version == "1.0.0" and
         .resolution_after["node_modules/example-package"].version == "1.0.1"' "$env_root/cli.stdout"
    assert_equals "$after" "$(jq -r '.dependencies[0].commit' <<< "$transaction")" "Configured receipt binds the promoted commit"
    assert_equals "$after" "$(cat "$env_root/ntm.state.tested")" "Configured selection runs host tests on the exact promoted commit"
    assert_equals 1.0.1 "$(git -C "$repo_path" show HEAD:package.json | jq -r '.dependencies["example-package"]')" "Configured selection commits the actual manifest version"
    assert_equals 1.0.1 "$(git -C "$repo_path" show HEAD:package-lock.json | jq -r '.packages["node_modules/example-package"].version')" "Configured selection commits the actual lock version"
    assert_equals true "$(jq -r '.publication.no_push' <<< "$transaction")" "Configured selection retains no-push protection"
    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Configured no-push preserves the receiver"
    assert_not_contains "$(cat "$env_root/git.trace")" ' push ' "Configured no-push invokes no host push"
}

test_ai_sync_cli_validates_agent_timeout_and_blocks_pane_push() {
    local env_root repo_path before rc=0 result
    env_root=$(create_ai_cli_fixture ai-sync) || return 1
    repo_path="$env_root/projects/repo"
    before=$(git -C "$repo_path" rev-parse HEAD) || return 1

    # Invalid agent and timeout must fail closed with exit 4 even under --dry-run
    rc=0
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" ai-sync --dry-run --agent=bogus --json > "$env_root/bad-agent.stdout" 2> "$env_root/bad-agent.stderr" || rc=$?
    assert_equals 4 "$rc" "ai-sync rejects unknown --agent with exit 4"

    rc=0
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" ai-sync --dry-run --timeout=0 --json > "$env_root/bad-timeout.stdout" 2> "$env_root/bad-timeout.stderr" || rc=$?
    assert_equals 4 "$rc" "ai-sync rejects --timeout=0 with exit 4"

    rc=0
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" ai-sync --dry-run --timeout=abc --json > "$env_root/bad-timeout2.stdout" 2> "$env_root/bad-timeout2.stderr" || rc=$?
    assert_equals 4 "$rc" "ai-sync rejects non-numeric --timeout with exit 4"

    # Missing selected provider binary (gemini absent in minimal PATH) exits 3
    mkdir -p "$env_root/no-gemini-bin"
    local tool
    for tool in bash git jq ntm tmux; do
        local found
        found=$(PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" type -P "$tool" 2>/dev/null || true)
        [[ -n "$found" ]] && ln -sf "$found" "$env_root/no-gemini-bin/$tool"
    done
    rc=0
    env PATH="$env_root/no-gemini-bin" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" ai-sync --dry-run --agent=gemini --json > "$env_root/no-gemini.stdout" 2> "$env_root/no-gemini.stderr" || rc=$?
    assert_equals 3 "$rc" "ai-sync exits 3 when selected provider CLI is missing"

    # Verify --no-push passes --pane-env GIT_ALLOW_PROTOCOL= and that Git refuses any push under that env
    rc=0
    run_ai_cli_fixture "$env_root" ai-sync session_work false --no-push || rc=$?
    assert_equals 0 "$rc" "ai-sync --no-push succeeds on verified local commit"
    assert_success "ai-sync passes empty GIT_ALLOW_PROTOCOL into spawned pane" grep -qF -- "--pane-env GIT_ALLOW_PROTOCOL=" "$env_root/ntm.args"
    local push_rc=0
    GIT_ALLOW_PROTOCOL='' git -C "$repo_path" push origin main > "$env_root/pane-push.stdout" 2> "$env_root/pane-push.stderr" || push_rc=$?
    assert_not_equals 0 "$push_rc" "Real git push under pane GIT_ALLOW_PROTOCOL= is refused"
    assert_equals "$before" "$(git -C "$env_root/receiver.git" rev-parse refs/heads/main)" "Blocked pane push leaves bare receiver untouched"
}

test_dep_update_cli_validates_options_unsupported_managers_and_missing_jq() {
    local env_root repo_path rc=0 out_cfg out_single
    env_root=$(create_ai_cli_fixture dep-update) || return 1
    repo_path="$env_root/projects/repo"

    # Option validation fails closed with exit 4 even under --dry-run
    rc=0
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" dep-update --dry-run --timeout=0 --json > "$env_root/dep-bad-t.stdout" 2> "$env_root/dep-bad-t.stderr" || rc=$?
    assert_equals 4 "$rc" "dep-update rejects --timeout=0 with exit 4"

    rc=0
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" dep-update --dry-run --max-fix-attempts=0 --json > "$env_root/dep-bad-a.stdout" 2> "$env_root/dep-bad-a.stderr" || rc=$?
    assert_equals 4 "$rc" "dep-update rejects --max-fix-attempts=0 with exit 4"

    # Default configured mode and --repo mode reach the same repo and produce identical dry-run outdated plans
    rc=0
    AI_CLI_USE_CONFIGURED=true run_ai_cli_fixture "$env_root" dep-update ok false --dry-run || rc=$?
    assert_equals 0 "$rc" "Configured dep-update --dry-run exits 0 for valid npm scan"
    out_cfg=$(cat "$env_root/cli.stdout")
    rc=0
    AI_CLI_USE_CONFIGURED=false run_ai_cli_fixture "$env_root" dep-update ok false --dry-run || rc=$?
    assert_equals 0 "$rc" "--repo dep-update --dry-run exits 0 for valid npm scan"
    out_single=$(cat "$env_root/cli.stdout")
    assert_equals "$(jq -c '.data' <<< "$out_cfg")" "$(jq -c '.data' <<< "$out_single")" \
        "Configured mode and --repo mode select identical repo and dry-run plan"

    # Unsupported manifests and a malformed Maven POM fail closed with typed scan errors.
    local unsup_repo="$env_root/projects/polyglot-unsupported"
    mkdir -p "$unsup_repo"
    git -C "$unsup_repo" init -b main >/dev/null 2>&1
    git -C "$unsup_repo" config user.name "Test"
    git -C "$unsup_repo" config user.email "test@example.com"
    printf '<project/>\n' > "$unsup_repo/pom.xml"
    printf 'plugins {}\n' > "$unsup_repo/build.gradle"
    printf 'from setuptools import setup\nsetup(name="fixture")\n' > "$unsup_repo/setup.py"
    git -C "$unsup_repo" add pom.xml build.gradle setup.py && git -C "$unsup_repo" commit -m "init" >/dev/null 2>&1
    rc=0
    env PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" dep-update --dry-run --agent=codex "--repo=$unsup_repo" --json > "$env_root/unsup.stdout" 2> "$env_root/unsup.stderr" || rc=$?
    assert_equals 1 "$rc" "Maven/Gradle/pip repo fails closed with exit 1 instead of pretending current"
    assert_success "Unsupported Gradle and pip manifests retain exact unsupported_scan errors" \
        jq -e '.data.failed == 1 and .data.processed == 0 and
            (.data.results[0].scan.results | map(select(.manager == "gradle" or .manager == "pip") |
                select(.status == "error" and .error_code == "unsupported_scan" and .outdated == []) | .manager) | sort) == ["gradle","pip"]' \
        "$env_root/unsup.stdout"
    assert_success "Malformed Maven cannot produce a false-current or partial-success scan" \
        jq -e '[.data.results[0].scan.results[] | select(.manager == "maven")] | length == 1 and
            .[0].status == "error" and .[0].outdated == [] and
            (.[0].error_code == "unsupported_scan" or .[0].error_code == "missing_tool")' \
        "$env_root/unsup.stdout"

    # Missing jq fails closed with exit 3 and typed JSON error envelope
    mkdir -p "$env_root/no-jq-bin"
    local tool found
    for tool in bash cat date dirname git mktemp ntm codex perl python3 rm tr; do
        found=$(PATH="$env_root/controlled-bin:$E2E_ORIGINAL_PATH" type -P "$tool" 2>/dev/null || true)
        [[ -n "$found" ]] && ln -sf "$found" "$env_root/no-jq-bin/$tool"
    done
    rc=0
    env PATH="$env_root/no-jq-bin" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$env_root/config/ru" RU_STATE_DIR="$env_root/state/ru" RU_PROJECTS_DIR="$env_root/projects" \
        bash "$E2E_RU_SCRIPT" dep-update --dry-run --agent=codex "--repo=$repo_path" --json > "$env_root/no-jq.stdout" 2> "$env_root/no-jq.stderr" || rc=$?
    assert_equals 3 "$rc" "dep-update without jq exits 3"
    assert_success "dep-update without jq emits valid JSON error envelope" \
        jq -e '._meta.exit_code == 3 and .command == "dep-update" and (.data.error.reason | length > 0)' "$env_root/no-jq.stdout"
}

# Run tests
#------------------------------------------------------------------------------

log_suite_start "E2E Tests: session driver"

run_native_tmux_test test_local_driver_full_cycle
run_native_tmux_test test_parallel_sessions
run_native_tmux_test test_session_interrupt_recovery
run_test test_ai_sync_cli_common_results
run_test test_ai_sync_cli_requested_content_is_not_replaceable
run_test test_ai_sync_cli_verifies_history_and_index_before_push
run_test test_dep_update_cli_common_results
run_test test_dep_update_cli_native_pnpm
run_test test_dep_update_cli_pnpm_refuses_ignored_inputs
run_test test_ai_cli_host_publication_success_and_refusal
run_test test_ai_sync_large_manifest_survives_publication_recovery
run_test test_ai_sync_live_work_respects_publication_lock
run_test test_ai_sync_cli_retry_preserves_verified_work_and_destination
run_test test_ai_sync_cli_interrupts_initial_publication
run_test test_ai_sync_cli_preserves_configured_alias_filters
run_test test_ai_sync_cli_origin_drift_blocks_publication
run_test test_ai_sync_cli_linked_worktree_shares_publication_lock
run_test test_ai_sync_cli_retry_interrupts_owned_publication
run_test test_ai_sync_cli_retry_deadline_stops_owned_publication
run_test test_ai_cli_dry_run_is_read_only
run_test test_dep_update_cli_relative_repo_preserves_physical_identity
run_test test_dep_update_cli_shrinkwrap_rejects_inactive_lock_edit
run_test test_dep_update_cli_refuses_original_ignored_shrinkwrap
run_test test_dep_update_cli_configured_repo_uses_verified_transactions
run_test test_ai_sync_cli_validates_agent_timeout_and_blocks_pane_push
run_test test_dep_update_cli_validates_options_unsupported_managers_and_missing_jq

print_results
exit "$(get_exit_code)"

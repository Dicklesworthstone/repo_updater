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

    # Set up remote and push
    git -C "$repo_dir" remote add origin "$remote_dir" >/dev/null 2>&1
    git -C "$repo_dir" push -u origin main >/dev/null 2>&1 || \
        git -C "$repo_dir" push -u origin master >/dev/null 2>&1

    # Create dirty file (must match mock tmux plan output: modified.txt)
    echo "dirty" > "$repo_dir/modified.txt"

    echo "$repo_dir"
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
    e2e_create_mock_ntm ok_with_release
    e2e_init_ru
    # tag-only never needs GitHub; any gh call fails the run loudly.
    printf '#!/usr/bin/env bash\necho "gh $*" >> "%s/gh_calls.log"\nexit 1\n' "$E2E_TEMP_DIR" > "$E2E_MOCK_BIN/gh"
    chmod +x "$E2E_MOCK_BIN/gh"
    mkdir -p "$XDG_CONFIG_HOME/ru/agent-sweep.d"
    printf 'AGENT_SWEEP_RELEASE_STRATEGY=tag-only\n' > "$XDG_CONFIG_HOME/ru/agent-sweep.d/testrepo.conf"

    local repo_dir remote_dir
    repo_dir=$(create_dirty_repo "testrepo")
    remote_dir="$E2E_TEMP_DIR/remotes/testrepo.git"
    printf '1.0.0\n' > "$repo_dir/VERSION"
    printf '# Changelog\n\n## v1.0.0\n\n- First\n' > "$repo_dir/CHANGELOG.md"
    printf 'test:\n\ttest "$$(cat VERSION)" = 1.1.0\n' > "$repo_dir/Makefile"
    git -C "$repo_dir" add VERSION CHANGELOG.md Makefile
    git -C "$repo_dir" commit --quiet -m "Version 1.0.0"
    git -C "$repo_dir" push --quiet origin HEAD 2>/dev/null
    e2e_add_repo "example/testrepo"

    local out exit_code=0
    out=$("$E2E_RU_SCRIPT" agent-sweep --with-release --json 2>"$E2E_TEMP_DIR/release.stderr") || exit_code=$?
    assert_equals "0" "$exit_code" "agent-sweep --with-release exits 0"
    assert_equals "1.1.0" "$(git -C "$repo_dir" show v1.1.0:VERSION 2>/dev/null)" "The tag's VERSION is the planned release"
    assert_equals "## v1.1.0" "$(git -C "$repo_dir" show v1.1.0:CHANGELOG.md 2>/dev/null | grep -m1 '^## ')" "The tag's changelog leads with the planned entry"
    assert_equals "dirty" "$(git -C "$repo_dir" show v1.1.0:modified.txt 2>/dev/null)" "The swept commit is part of the release"
    assert_equals "$(git -C "$repo_dir" rev-parse v1.1.0 2>/dev/null)" "$(git -C "$remote_dir" rev-parse --verify --quiet refs/tags/v1.1.0)" "The receiver has the annotated tag"
    assert_equals "$(git -C "$repo_dir" rev-parse 'v1.1.0^{commit}' 2>/dev/null)" "$(git -C "$remote_dir" rev-parse --verify --quiet HEAD)" "The receiver's branch is the release commit"
    assert_true "[[ ! -s \"$E2E_TEMP_DIR/gh_calls.log\" ]]" "tag-only never calls gh"
    assert_equals "1" "$(printf '%s\n' "$out" | jq -r '.data.summary.succeeded // empty' 2>/dev/null)" "The summary reports the released repo"

    e2e_cleanup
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
    done_repo=$(create_dirty_repo done)
    retry_repo=$(create_dirty_repo retry)
    e2e_add_repo example/done
    e2e_add_repo example/retry
    printf '\n.ru-agent.json\n' >> "$retry_repo/.git/info/exclude"
    jq -cn --arg hook "test -f $E2E_TEMP_DIR/allow-retry" '{agent_sweep:{pre_hook:$hook}}' > "$retry_repo/.ru-agent.json"

    local output exit_code=0 state_dir="$XDG_STATE_HOME/ru/agent-sweep"
    output=$("$E2E_RU_SCRIPT" agent-sweep --execution-mode=apply --secret-scan=warn --json 2>"$E2E_TEMP_DIR/first.stderr") || exit_code=$?
    assert_equals 1 "$exit_code" "the failed first attempt returns a failure"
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

    # The live config now names a different dirty repo. Resume must use the
    # original saved targets and restore apply/warn without requiring flags.
    unexpected_repo=$(create_dirty_repo unexpected)
    printf 'example/unexpected\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    touch "$E2E_TEMP_DIR/allow-retry"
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
    assert_true "grep -q 'already clean' \"$E2E_TEMP_DIR/clean-resume.stderr\"" "the diagnostic explains why recovery is required"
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

# Run tests
setup_cleanup_trap
run_test test_agent_sweep_dry_run_lists_repo
run_test test_agent_sweep_json_dry_run
run_test test_agent_sweep_single_repo_success
run_test test_preflight_rebase_in_progress
run_test test_agent_sweep_json_run_is_one_object
run_test test_agent_sweep_with_release_publishes_versioned_tag
run_test test_agent_sweep_repos_glob_selects_matching
run_test test_agent_sweep_parallel_flags_reach_sweep
run_test test_agent_sweep_show_denylist
run_test test_agent_sweep_debug_flag
run_test test_ai_sync_leading_dry_run_is_a_dry_run
run_test test_ai_sync_include_exclude_globs
run_test test_agent_sweep_show_denylist_json_and_space_repos
run_test test_agent_sweep_resume_retries_only_failed_targets
run_test test_agent_sweep_skipped_target_remains_pending
run_test test_agent_sweep_clean_pending_requires_recovery
run_test test_agent_sweep_preview_needs_no_agent_tools
run_test test_agent_sweep_interrupt_drains_parallel_hooks
print_results
exit "$(get_exit_code)"

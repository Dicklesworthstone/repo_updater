#!/usr/bin/env bash
#
# E2E Test: ru robot-docs command
# Tests machine-readable CLI documentation output
#
# Test coverage:
#   - ru robot-docs outputs valid JSON for all topics
#   - ru robot-docs all includes all topic sections
#   - ru robot-docs with invalid topic exits 4
#   - ru robot-docs includes version and schema_version metadata
#   - ru robot-docs commands lists all known commands
#   - ru robot-docs exit-codes covers all exit codes
#   - ru robot-docs works without --json flag (always JSON)
#   - ru robot-docs schemas includes command schemas
#   - ru --schema shortcut works
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately
set -uo pipefail

#==============================================================================
# Source E2E Test Framework
#==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test_e2e_framework.sh
source "$SCRIPT_DIR/test_e2e_framework.sh"

# Actual output conformance requires python3 + jsonschema (Draft 2020-12)
# and rfc3339_validator so date-time assertions are active.
# This is a test dependency, not a ru runtime dependency; CI must install it.
# Missing jsonschema fails the named conformance proof rather than skipping it.
STRUCTURED_TOON_SH="${TOON_SH_PATH:-${HOME}/.local/lib/toon.sh}"
# The toon_rust CLI decodes TOON in these checks: "toon" since v0.2, "tru" before.
STRUCTURED_TOON_CLI=$(type -P tru || type -P toon || echo tru)
SCHEMA_CONFORMANCE_PREREQS_STATUS=""
SCHEMA_CONFORMANCE_PREREQS_ERROR=""

check_schema_conformance_prereqs() {
    if [[ -n "$SCHEMA_CONFORMANCE_PREREQS_STATUS" ]]; then
        return "$SCHEMA_CONFORMANCE_PREREQS_STATUS"
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        SCHEMA_CONFORMANCE_PREREQS_ERROR="Missing test dependency: python3 (install python3 plus jsonschema and rfc3339-validator)"
        SCHEMA_CONFORMANCE_PREREQS_STATUS=1
        printf '%s\n' "$SCHEMA_CONFORMANCE_PREREQS_ERROR" >&2
        return 1
    fi
    local check_output="" rc=0
    check_output=$(python3 - <<'PY' 2>&1
import importlib.util, sys
missing = []
if importlib.util.find_spec("jsonschema") is None:
    missing.append("jsonschema")
if importlib.util.find_spec("rfc3339_validator") is None:
    missing.append("rfc3339-validator")
if missing:
    print("Missing Python test dependencies for JSON Schema conformance: " + ", ".join(missing) + ". Install with: python3 -m pip install " + " ".join(missing))
    sys.exit(1)
from jsonschema import Draft202012Validator, FormatChecker
if "date-time" not in FormatChecker.checkers:
    print("jsonschema FormatChecker is missing the date-time checker (install rfc3339-validator)")
    sys.exit(1)
PY
    ) || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        SCHEMA_CONFORMANCE_PREREQS_ERROR="${check_output:-Missing python3 jsonschema/rfc3339-validator test dependencies}"
        SCHEMA_CONFORMANCE_PREREQS_STATUS=1
        printf '%s\n' "$SCHEMA_CONFORMANCE_PREREQS_ERROR" >&2
        return 1
    fi
    SCHEMA_CONFORMANCE_PREREQS_STATUS=0
    return 0
}

# PATH without any directory that holds a TOON encoder.
path_without_toon_encoder() {
    local dir kept=""
    local IFS=:
    for dir in $PATH; do
        [[ -x "$dir/tru" || -x "$dir/toon" ]] && continue
        kept+="${kept:+:}$dir"
    done
    printf '%s\n' "$kept"
}

assert_cli_schema() {
    local label="$1" expected_code="$2" command_name="$3"
    shift 3
    local actual_code=0
    "$E2E_RU_SCRIPT" "$@" > "$E2E_LOG_DIR/$label.stdout" 2> "$E2E_LOG_DIR/$label.stderr" || actual_code=$?
    assert_equals "$expected_code" "$actual_code" "$label preserves the actual exit code"
    if ! check_schema_conformance_prereqs; then
        fail "$label cannot validate schema: $SCHEMA_CONFORMANCE_PREREQS_ERROR"
        return 1
    fi
    if python3 - "$E2E_LOG_DIR/schema.stdout" "$E2E_LOG_DIR/$label.stdout" "$command_name" "$actual_code" <<'PY'
import json, sys
from jsonschema import Draft202012Validator, FormatChecker
assert "date-time" in FormatChecker.checkers, "rfc3339_validator is required for date-time validation"
with open(sys.argv[1]) as stream:
    schema = json.load(stream)["data"]["content"]
with open(sys.argv[2]) as stream:
    result = json.load(stream)
Draft202012Validator.check_schema(schema)
Draft202012Validator(schema, format_checker=FormatChecker()).validate(result)
assert result["command"] == sys.argv[3], result
assert result["_meta"]["exit_code"] == int(sys.argv[4]), result
assert result["output_format"] == "json", result
print("validated", sys.argv[2], "exit", sys.argv[4])
PY
    then
        pass "$label validates the advertised output schema and command/exit identity"
    else
        fail "$label does not validate the advertised output schema and command/exit identity"
        cat "$E2E_LOG_DIR/$label.stderr" >&2
    fi
}

setup_structured_conformance() {
    e2e_setup
    export RU_STATE_DIR="$XDG_STATE_HOME/ru" RU_CACHE_DIR="$XDG_CACHE_HOME/ru"
    export RU_CHECK_UPDATES=false RU_LAYOUT=flat
    e2e_create_mock_ntm
    e2e_create_mock_gh 0 '{}'
    # A controlled provider executable satisfies dry-run prerequisites only.
    # Any attempted real agent launch in this suite is an error.
    cat > "$E2E_MOCK_BIN/claude" <<'MOCK'
#!/usr/bin/env bash
case "${1:-}" in
    --version) printf 'controlled-provider-version\n' ;;
    --help) printf 'controlled-provider --output-format stream-json\n' ;;
    *) printf 'Unexpected provider invocation\n' >&2; exit 90 ;;
esac
MOCK
    chmod +x "$E2E_MOCK_BIN/claude"
    "$E2E_RU_SCRIPT" robot-docs schemas > "$E2E_LOG_DIR/schema.stdout" 2> "$E2E_LOG_DIR/schema.stderr"
}

# Keep the configured GitHub identity while routing Git to an offline receiver.
set_structured_origin() {
    local repo="$1" name="$2" receiver="$E2E_TEMP_DIR/$2.git"
    local url="https://github.com/owner/$name.git"
    git clone -q --bare "$repo" "$receiver" || return 1
    git -C "$repo" config remote.origin.url "$url" || return 1
    git -C "$repo" config "url.$receiver.insteadOf" "$url"
}

create_structured_local_repo() {
    local repo="$RU_PROJECTS_DIR/$1"
    mkdir -p "$repo"
    git -C "$repo" init -b main > "$E2E_LOG_DIR/git-init.stdout" 2> "$E2E_LOG_DIR/git-init.stderr" || return 1
    printf 'original bytes\n' > "$repo/tracked.txt"
    git -C "$repo" add tracked.txt || return 1
    git -C "$repo" commit -m 'structured output control' > "$E2E_LOG_DIR/git-commit.stdout" 2> "$E2E_LOG_DIR/git-commit.stderr" || return 1
    set_structured_origin "$repo" "$1"
}

cleanup_structured_conformance() {
    if [[ -n "${STRUCTURED_ARTIFACT_DIR:-}" ]]; then
        mkdir -p "$STRUCTURED_ARTIFACT_DIR"
        cp -a "$E2E_TEMP_DIR" "$STRUCTURED_ARTIFACT_DIR/"
    fi
    unset RU_STATE_DIR RU_CACHE_DIR RU_CHECK_UPDATES RU_LAYOUT
    e2e_cleanup
}

#==============================================================================
# Tests
#==============================================================================

test_valid_json_all_topics() {
    e2e_setup

    local topics=("quickstart" "commands" "examples" "exit-codes" "formats" "schemas" "all")
    for topic in "${topics[@]}"; do
        local output
        output=$("$E2E_RU_SCRIPT" robot-docs "$topic" 2>/dev/null)
        if echo "$output" | python3 -m json.tool >/dev/null 2>&1; then
            pass "robot-docs $topic produces valid JSON"
        else
            fail "robot-docs $topic does NOT produce valid JSON"
        fi
    done

    e2e_cleanup
}

test_envelope_structure() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" robot-docs quickstart 2>/dev/null)

    for key in generated_at version output_format command data; do
        if echo "$output" | python3 -c "import sys,json; d=json.load(sys.stdin); assert '$key' in d" 2>/dev/null; then
            pass "Envelope has key: $key"
        else
            fail "Envelope missing key: $key"
        fi
    done

    local cmd
    cmd=$(echo "$output" | python3 -c "import sys,json; print(json.load(sys.stdin)['command'])" 2>/dev/null)
    assert_equals "robot-docs" "$cmd" "Envelope command = robot-docs"

    local fmt
    fmt=$(echo "$output" | python3 -c "import sys,json; print(json.load(sys.stdin)['output_format'])" 2>/dev/null)
    assert_equals "json" "$fmt" "Envelope output_format = json"

    e2e_cleanup
}

test_schema_version() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" robot-docs quickstart 2>/dev/null)
    local sv
    sv=$(echo "$output" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['schema_version'])" 2>/dev/null)
    assert_equals "1.0.0" "$sv" "schema_version = 1.0.0"

    e2e_cleanup
}

test_all_topic_includes_sections() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" robot-docs all 2>/dev/null)

    for section in quickstart commands examples exit_codes formats schemas; do
        if echo "$output" | python3 -c "import sys,json; d=json.load(sys.stdin)['data']; assert '$section' in d" 2>/dev/null; then
            pass "'all' topic includes section: $section"
        else
            fail "'all' topic missing section: $section"
        fi
    done

    e2e_cleanup
}

test_commands_topic_coverage() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" robot-docs commands 2>/dev/null)

    local expected_commands=("sync" "status" "init" "add" "remove" "list" "doctor" "self-update" "config" "prune" "import" "review" "robot-docs")
    for cmd in "${expected_commands[@]}"; do
        if echo "$output" | python3 -c "
import sys,json
cmds = json.load(sys.stdin)['data']['content']['commands']
names = [c['name'] for c in cmds]
assert '$cmd' in names
" 2>/dev/null; then
            pass "Commands topic includes: $cmd"
        else
            fail "Commands topic missing: $cmd"
        fi
    done

    e2e_cleanup
}

test_exit_codes_coverage() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" robot-docs exit-codes 2>/dev/null)

    for code in 0 1 2 3 4 5; do
        if echo "$output" | python3 -c "
import sys,json
codes = json.load(sys.stdin)['data']['content']['exit_codes']
found = [c for c in codes if c['code'] == $code]
assert len(found) == 1
" 2>/dev/null; then
            pass "Exit codes includes code $code"
        else
            fail "Exit codes missing code $code"
        fi
    done

    e2e_cleanup
}

test_invalid_topic() {
    e2e_setup

    assert_exit_code 4 "Invalid topic exits with code 4" \
        "$E2E_RU_SCRIPT" robot-docs nonexistent_topic

    e2e_cleanup
}

test_default_topic_is_all() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" robot-docs 2>/dev/null)
    local topic
    topic=$(echo "$output" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['topic'])" 2>/dev/null)
    assert_equals "all" "$topic" "Default topic = all"

    e2e_cleanup
}

test_schemas_has_command_schemas() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" robot-docs schemas 2>/dev/null)

    for cmd in status list sync doctor config prune review agent-sweep ai-sync dep-update robot-docs \
        fork-status fork-sync fork-clean commit-sweep init add remove import error; do
        if echo "$output" | python3 -c "
import sys,json
cmds = json.load(sys.stdin)['data']['content']['commands']
assert '$cmd' in cmds
assert 'data_schema' in cmds['$cmd']
" 2>/dev/null; then
            pass "Schemas includes $cmd with data_schema"
        else
            fail "Schemas missing $cmd or data_schema"
        fi
    done

    if echo "$output" | python3 -c "
import sys,json
d = json.load(sys.stdin)['data']['content']
assert 'envelope' in d
assert '\$schema' in d['envelope']
" 2>/dev/null; then
        pass "Schemas has envelope with \$schema"
    else
        fail "Schemas missing envelope or \$schema"
    fi

    e2e_cleanup
}

test_schema_shortcut() {
    e2e_setup

    local output
    output=$("$E2E_RU_SCRIPT" --schema 2>/dev/null)
    if echo "$output" | python3 -c "
import sys,json
d = json.load(sys.stdin)
assert d['data']['topic'] == 'schemas'
assert 'commands' in d['data']['content']
" 2>/dev/null; then
        pass "--schema shortcut returns schemas topic"
    else
        fail "--schema shortcut does not return schemas topic"
    fi

    e2e_cleanup
}

test_version_matches() {
    e2e_setup

    local ru_version
    ru_version=$("$E2E_RU_SCRIPT" --version 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)

    local doc_version
    doc_version=$("$E2E_RU_SCRIPT" robot-docs quickstart 2>/dev/null | python3 -c "import sys,json; print(json.load(sys.stdin)['version'])" 2>/dev/null)

    assert_equals "$ru_version" "$doc_version" "Envelope version matches ru --version"

    e2e_cleanup
}

test_actual_empty_and_failure_schemas() {
    setup_structured_conformance
    if check_schema_conformance_prereqs; then
        pass "The schema proof has its declared validator dependency"
    else
        fail "The schema proof is missing its declared validator dependency: $SCHEMA_CONFORMANCE_PREREQS_ERROR"
    fi
    assert_cli_schema empty-list 0 list list --json
    assert_cli_schema empty-status 0 status status --no-fetch --json
    assert_cli_schema empty-sync 0 sync sync --dry-run --json
    assert_cli_schema empty-prune 0 prune prune --json
    assert_cli_schema empty-ai-sync 0 ai-sync ai-sync --dry-run --json
    assert_cli_schema empty-dep-update 0 dep-update dep-update --dry-run --json
    assert_cli_schema empty-analytics 0 review review --analytics --json
    assert_cli_schema empty-review-status 0 review review --status --format json
    assert_cli_schema empty-config 0 config config --json
    assert_cli_schema empty-doctor 0 doctor doctor --json
    assert_cli_schema empty-agent-sweep 4 agent-sweep agent-sweep --dry-run --json
    assert_cli_schema empty-fork-status 0 fork-status fork-status --json
    assert_cli_schema empty-fork-sync 0 fork-sync fork-sync --dry-run --json
    assert_cli_schema empty-fork-clean 0 fork-clean fork-clean --dry-run --json
    assert_cli_schema empty-commit-sweep 0 commit-sweep commit-sweep --dry-run --json
    assert_cli_schema failed-ai-option 4 ai-sync ai-sync '--unknown="quoted"' --json
    assert_cli_schema failed-dep-option 4 dep-update dep-update --unknown --format json
    assert_cli_schema failed-dep-agent 4 dep-update dep-update --agent=unknown --json
    assert_cli_schema failed-dep-path 4 dep-update dep-update '--repo=/tmp/missing "repo"' --json
    assert_cli_schema failed-review-option 4 review review --mode=unknown --json
    assert_cli_schema failed-sweep-mode 4 agent-sweep agent-sweep --execution-mode=unknown --json
    assert_cli_schema failed-sweep-parallel 4 agent-sweep agent-sweep --parallel=0 --json
    assert_cli_schema failed-sweep-option 4 agent-sweep agent-sweep --unknown --json
    assert_cli_schema failed-config-assignment 4 config config --set=invalid --json
    assert_cli_schema failed-prune-options 4 prune prune --archive --delete --json
    assert_cli_schema failed-docs-topic 4 robot-docs robot-docs 'unknown "topic"'
    assert_cli_schema valid-docs-startup 0 robot-docs robot-docs schemas
    TMPDIR="$E2E_TEMP_DIR/missing-temp-directory" assert_cli_schema failed-docs-startup 3 robot-docs robot-docs schemas
    assert_file_contains "$E2E_LOG_DIR/failed-docs-startup.stderr" 'Failed to create temp file' "Always-structured docs retain the real startup diagnostic"
    assert_cli_schema structured-help 0 review --json review --help
    assert_file_contains "$E2E_LOG_DIR/failed-ai-option.stderr" 'Unknown option' "Argument diagnostics remain on stderr"
    assert_success "Failed option has one typed refusal document" jq -se 'length == 1 and .[0].data.error.code == 4' "$E2E_LOG_DIR/failed-ai-option.stdout"
    cleanup_structured_conformance
}

test_actual_collision_schemas() {
    setup_structured_conformance
    printf '%s\n' owner/shared other/shared owner/shared@release > "$RU_CONFIG_DIR/repos.d/public.txt"
    assert_cli_schema collision-sync 2 sync sync --dry-run --json
    assert_success "Sync retains every colliding request in its structured summary" jq -e \
        '.data.summary.total == 3 and .data.summary.conflicts == 2 and
         ([.data.repos[] | select(.status == "collision" and .action == "skip" and
            .selected_spec == "owner/shared" and (.configured_spec | length > 0))] | length) == 2' \
        "$E2E_LOG_DIR/collision-sync.stdout"
    assert_cli_schema collision-status 2 status status --no-fetch --json
    assert_success "Status reports unavailable freshness for the losing repository and pin" jq -e \
        '.data.total == 3 and ([.data.repos[] | select(.status == "collision" and
            .freshness == "unavailable" and .selected_spec == "owner/shared" and
            (.configured_spec | length > 0))] | length) == 2' "$E2E_LOG_DIR/collision-status.stdout"
    printf '%s\n' owner/shared 'other/shared as other-shared' 'owner/shared@release as release' > "$RU_CONFIG_DIR/repos.d/public.txt"
    assert_cli_schema resolved-collision-sync 0 sync sync --dry-run --json
    assert_cli_schema resolved-collision-status 0 status status --no-fetch --json
    cleanup_structured_conformance
}

test_configured_read_failure_schemas() {
    setup_structured_conformance
    local command_name
    # A nonregular list is invalid even for privileged test users. This avoids
    # treating chmod(000), which root can still read, as an actual I/O failure.
    mkdir "$RU_CONFIG_DIR/repos.d/public.txt" || { fail "Could not create the nonregular list"; cleanup_structured_conformance; return; }
    for command_name in sync status list fork-status fork-sync; do
        # Fork commands currently advertise only the common envelope schema;
        # the reason assertion below checks their actual error payload too.
        assert_cli_schema "bad-list-$command_name" 3 "$command_name" "$command_name" --json
        assert_success "$command_name emits exactly one typed configuration error" jq -se \
            'length == 1 and .[0].data.error.reason == "config_read_failed"' "$E2E_LOG_DIR/bad-list-$command_name.stdout"
    done
    # A selected optional list is independent of another list's invalid entry.
    assert_cli_schema missing-selected-private 0 list list --private --json
    mkdir "$RU_CONFIG_DIR/repos.d/private.txt" || { fail "Could not create the nonregular private list"; cleanup_structured_conformance; return; }
    for command_name in public private; do
        assert_cli_schema "bad-selected-$command_name" 3 list list "--$command_name" --json
        assert_success "Selected $command_name list emits the actual read error" jq -e \
            '.data.error.reason == "config_read_failed"' "$E2E_LOG_DIR/bad-selected-$command_name.stdout"
    done

    # Filtered reads must also reject an existing repos.d with the wrong kind;
    # appending /public.txt must not make that parent look like an absent list.
    export RU_CONFIG_DIR="$E2E_TEMP_DIR/wrong-kind-config"
    mkdir "$RU_CONFIG_DIR" || { fail "Could not create the wrong-kind configuration"; cleanup_structured_conformance; return; }
    printf '%s\n' 'not a directory' > "$RU_CONFIG_DIR/repos.d"
    for command_name in public private; do
        assert_cli_schema "bad-parent-$command_name" 3 list list "--$command_name" --json
        assert_success "Selected $command_name list rejects an invalid parent" jq -e \
            '.data.error.reason == "config_read_failed"' "$E2E_LOG_DIR/bad-parent-$command_name.stdout"
    done
    export RU_CONFIG_DIR="$E2E_TEMP_DIR/searchable-config"
    mkdir -p "$RU_CONFIG_DIR/repos.d" || { fail "Could not create the searchable configuration"; cleanup_structured_conformance; return; }
    printf '%s\n' 'owner/one' > "$RU_CONFIG_DIR/repos.d/public.txt"
    chmod 111 "$RU_CONFIG_DIR/repos.d" || { fail "Could not restrict directory listing"; cleanup_structured_conformance; return; }
    assert_cli_schema searchable-selected-public 0 list list --public --json
    assert_success "Known selected file does not require directory listing" jq -e \
        '.data.total == 1 and .data.repos[0].repo == "owner/one"' "$E2E_LOG_DIR/searchable-selected-public.stdout"
    chmod 755 "$RU_CONFIG_DIR/repos.d" || fail "Could not restore the owned fixture permissions"
    cleanup_structured_conformance
}

# init, add, remove and import in an empty configuration, with and without
# invalid specs: every result validates against its own advertised schema,
# and the add schema rejects a result that drops its invalid specs.
test_actual_config_command_schemas() {
    setup_structured_conformance
    assert_cli_schema created-init 0 init init --json
    assert_cli_schema existing-init 0 init init --json
    assert_cli_schema partial-add 1 add add owner/first invalid-format --json
    assert_cli_schema repeated-add 0 add add owner/first --json
    assert_cli_schema refused-add 4 add add --json
    assert_cli_schema partial-remove 0 remove remove owner/first owner/absent --json
    assert_cli_schema invalid-remove 4 remove remove invalid-format --json
    printf 'owner/second\nnot a repo\nowner/second\n' > "$E2E_TEMP_DIR/import.txt"
    assert_cli_schema dry-import 1 import import --public --dry-run "$E2E_TEMP_DIR/import.txt" --json
    assert_success "The dry import counts one repo, one duplicate and one invalid line" \
        jq -e '.data.imported.public == 1 and .data.duplicates == 1 and .data.invalid == ["not a repo"]' "$E2E_LOG_DIR/dry-import.stdout"
    assert_cli_schema refused-import 4 import import --stars --limit=0 --json
    jq 'del(.data.invalid)' "$E2E_LOG_DIR/partial-add.stdout" > "$E2E_LOG_DIR/add-without-invalid.json"
    if ! check_schema_conformance_prereqs; then
        fail "The add schema negative check requires jsonschema + rfc3339-validator: $SCHEMA_CONFORMANCE_PREREQS_ERROR"
    elif python3 - "$E2E_LOG_DIR/schema.stdout" "$E2E_LOG_DIR/add-without-invalid.json" <<'PY'
import json, sys
from jsonschema import Draft202012Validator, FormatChecker
with open(sys.argv[1]) as stream:
    schema = json.load(stream)["data"]["content"]
with open(sys.argv[2]) as stream:
    result = json.load(stream)
errors = list(Draft202012Validator(schema, format_checker=FormatChecker()).iter_errors(result))
sys.exit(0 if errors else 1)
PY
    then
        pass "The add schema rejects a result without its invalid specs"
    else
        fail "The add schema accepts a result without its invalid specs"
    fi
    cleanup_structured_conformance
}

test_actual_review_action_recovery_schemas() {
    setup_structured_conformance
    mkdir -p "$RU_STATE_DIR/review"
    jq -nc --arg digest "$(printf '%064d' 0)" '
        [42,43][] | {schema_version:1,ts:"2026-01-01T00:00:00Z",repo:"owner/repo",
          action:({op:"comment",target:("issue#" + tostring),body:"Verified fix"} | tojson),
          status:"unknown",message:"Remote outcome unconfirmed",run_id:"schema-recovery",
          plan_digest:$digest,candidate_head:""}
    ' > "$RU_STATE_DIR/review/gh-actions.jsonl"
    assert_cli_schema review-action-receipts 0 review review --actions --json
    local applied_id absent_id
    applied_id=$(jq -r '.data.actions[0].receipt_id' "$E2E_LOG_DIR/review-action-receipts.stdout")
    absent_id=$(jq -r '.data.actions[1].receipt_id' "$E2E_LOG_DIR/review-action-receipts.stdout")
    assert_cli_schema review-action-applied 0 review review --resolve-action="$applied_id" \
        --outcome=applied --evidence='Verified the exact comment at the remote' --json
    assert_cli_schema review-action-absent 0 review review --resolve-action="$absent_id" \
        --outcome=not-applied --evidence='Verified the request never reached the remote' --json
    assert_cli_schema review-actions-resolved 0 review review --actions --json
    assert_success "Both verified outcomes leave no unresolved receipts" \
        jq -e '.data.unresolved_count == 0 and .data.actions == []' "$E2E_LOG_DIR/review-actions-resolved.stdout"
    assert_file_not_exists "$E2E_LOG_DIR/gh_calls.log" "Schema recovery commands do not contact GitHub"

    if ! check_schema_conformance_prereqs; then
        fail "Recovery schema negative checks require jsonschema: $SCHEMA_CONFORMANCE_PREREQS_ERROR"
    elif python3 - "$E2E_LOG_DIR/schema.stdout" "$E2E_LOG_DIR/review-action-receipts.stdout" "$E2E_LOG_DIR/review-action-applied.stdout" <<'PY'
import copy, json, sys
from jsonschema import Draft202012Validator, FormatChecker
schema, inspection, resolution = [json.load(open(path)) for path in sys.argv[1:]]
validator = Draft202012Validator(schema["data"]["content"], format_checker=FormatChecker())
mutants = [copy.deepcopy(inspection), copy.deepcopy(inspection), copy.deepcopy(resolution), copy.deepcopy(resolution)]
del mutants[0]["data"]["actions"][0]["receipt_id"]
mutants[1]["data"]["actions"][0]["status"] = "ok"
del mutants[2]["data"]["resolution"]["evidence"]
mutants[3]["data"]["outcome"] = "not-applied"
for result in mutants:
    assert list(validator.iter_errors(result)), result
PY
    then
        pass "Recovery schemas reject missing receipt evidence and contradictory outcomes"
    else
        fail "Recovery schemas accepted invalid actual-output mutations"
    fi
    cleanup_structured_conformance
}

# A real fork one commit behind its upstream: each fork command and
# commit-sweep must validate against its own advertised data schema, and the
# schema must reject a fork-sync result that drops its per-repo outcomes.
test_actual_fork_schemas() {
    setup_structured_conformance
    local upstream="$E2E_TEMP_DIR/upstream.git" seed="$E2E_TEMP_DIR/seed" fork="$RU_PROJECTS_DIR/forkrepo"
    git init -q --bare -b main "$upstream"
    git clone -q "$upstream" "$seed" 2>/dev/null
    printf 'one\n' > "$seed/README.md"
    git -C "$seed" add README.md
    git -C "$seed" -c user.name=Fork -c user.email=fork@example.invalid commit -qm one
    git -C "$seed" push -q origin HEAD:main 2>/dev/null
    git clone -q "$upstream" "$fork" 2>/dev/null
    set_structured_origin "$fork" forkrepo || return 1
    git -C "$fork" remote add upstream "$upstream"
    printf 'two\n' >> "$seed/README.md"
    git -C "$seed" -c user.name=Fork -c user.email=fork@example.invalid commit -qam two
    git -C "$seed" push -q origin HEAD:main 2>/dev/null
    git -C "$fork" fetch -q upstream
    printf 'owner/forkrepo\n' > "$RU_CONFIG_DIR/repos.d/public.txt"

    assert_cli_schema populated-fork-status 0 fork-status fork-status --no-fetch --json
    assert_success "fork-status reports the fork one commit behind" jq -e '.data.repos[0].status == "behind" and .data.repos[0].behind == 1' "$E2E_LOG_DIR/populated-fork-status.stdout"
    assert_cli_schema dry-fork-sync 0 fork-sync fork-sync --dry-run --no-fetch --json
    assert_cli_schema dry-fork-clean 0 fork-clean fork-clean --dry-run --no-fetch --json
    assert_cli_schema dry-commit-sweep 0 commit-sweep commit-sweep --dry-run --json
    assert_cli_schema actual-fork-sync 0 fork-sync fork-sync --no-fetch --json
    assert_success "fork-sync reports the actual synced repository" jq -e '.data.synced == 1 and .data.repos[0].status == "synced"' "$E2E_LOG_DIR/actual-fork-sync.stdout"
    jq 'del(.data.repos)' "$E2E_LOG_DIR/actual-fork-sync.stdout" > "$E2E_LOG_DIR/fork-sync-without-repos.json"
    if ! check_schema_conformance_prereqs; then
        fail "The fork-sync schema negative check requires jsonschema + rfc3339-validator: $SCHEMA_CONFORMANCE_PREREQS_ERROR"
    elif python3 - "$E2E_LOG_DIR/schema.stdout" "$E2E_LOG_DIR/fork-sync-without-repos.json" <<'PY'
import json, sys
from jsonschema import Draft202012Validator, FormatChecker
with open(sys.argv[1]) as stream:
    schema = json.load(stream)["data"]["content"]
with open(sys.argv[2]) as stream:
    result = json.load(stream)
errors = list(Draft202012Validator(schema, format_checker=FormatChecker()).iter_errors(result))
sys.exit(0 if errors else 1)
PY
    then
        pass "The fork-sync schema rejects a result without its per-repo outcomes"
    else
        fail "The fork-sync schema accepts a result without its per-repo outcomes"
    fi
    cleanup_structured_conformance
}

test_actual_populated_and_dry_schemas() {
    setup_structured_conformance
    create_structured_local_repo repo0 || { fail "Could not create real Git control"; cleanup_structured_conformance; return; }
    printf 'owner/repo0\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    local repo="$RU_PROJECTS_DIR/repo0" before_head before_index
    printf '%s\n' '{"name":"structured-demo","dependencies":{"fixture":"^1.0.0"}}' > "$repo/package.json"
    cat > "$repo/package-lock.json" <<'LOCK'
{"name":"structured-demo","lockfileVersion":3,"packages":{
  "":{"name":"structured-demo","dependencies":{"fixture":"^1.0.0"}},
  "node_modules/fixture":{"version":"1.0.0","resolved":"https://registry.npmjs.org/fixture/-/fixture-1.0.0.tgz"}
}}
LOCK
    git -C "$repo" add package.json package-lock.json && git -C "$repo" commit -qm 'Track npm fixture inputs' || {
        fail "Could not commit the npm fixture"; cleanup_structured_conformance; return;
    }
    before_head=$(git -C "$repo" rev-parse HEAD)
    before_index=$(git -C "$repo" ls-files --stage -z | git hash-object --stdin)
    printf '%s\n' "$before_head" > "$E2E_LOG_DIR/head.before"
    git -C "$repo" ls-files --stage -z > "$E2E_LOG_DIR/index.before"
    assert_cli_schema populated-list 0 list list --paths --format json
    assert_cli_schema populated-status 0 status status --no-fetch --json
    assert_cli_schema clean-sweep 0 agent-sweep agent-sweep --dry-run --format json
    printf 'peer staged bytes\n' > "$repo/peer staged.txt"
    git -C "$repo" add 'peer staged.txt' || { fail "Could not stage real peer control"; cleanup_structured_conformance; return; }
    before_index=$(git -C "$repo" ls-files --stage -z | git hash-object --stdin)
    git -C "$repo" ls-files --stage -z > "$E2E_LOG_DIR/index.before"
    printf 'uncommitted bytes\n' >> "$repo/tracked.txt"
    assert_cli_schema dry-sweep 0 agent-sweep agent-sweep --dry-run --format json
    assert_cli_schema json-last-sweep 0 agent-sweep agent-sweep --dry-run --format text --json
    local text_code=0
    "$E2E_RU_SCRIPT" agent-sweep --dry-run --json --format text > "$E2E_LOG_DIR/text-last.stdout" 2> "$E2E_LOG_DIR/text-last.stderr" || text_code=$?
    assert_equals 0 "$text_code" "Last explicit text flag preserves success exit"
    assert_equals '' "$(cat "$E2E_LOG_DIR/text-last.stdout")" "Last explicit text flag keeps human prose off stdout"
    assert_file_contains "$E2E_LOG_DIR/text-last.stderr" 'repo0' "Last explicit text flag retains the human preview"
    assert_cli_schema dry-ai-sync 0 ai-sync ai-sync --dry-run --json
    assert_cli_schema filtered-ai-sync 0 ai-sync ai-sync --dry-run --include=missing --json
    assert_success "AI preview preserves the real dirty path" jq -e --arg path "$repo" '.data.total == 1 and .data.repos == [{path:$path,status:"pending"}]' "$E2E_LOG_DIR/dry-ai-sync.stdout"
    assert_success "Sweep format flag preserves dirty repository selection" jq -e '.data.mode == "dry-run" and .data.repos == ["owner/repo0"]' "$E2E_LOG_DIR/dry-sweep.stdout"

    cat > "$E2E_MOCK_BIN/npm" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
    'ls --package-lock-only --depth=0 --json --long --ignore-scripts --include=dev --include=optional --include=peer --workspaces=false --global=false')
        jq -c --arg path "$PWD" '{name,path:$path,dependencies:{fixture:{version:.packages["node_modules/fixture"].version,path:($path + "/node_modules/fixture")}}}' package-lock.json ;;
    'view --json --workspaces=false --global=false --tag=latest -- fixture version')
        printf '"1.0.1"\n' ;;
    'query [name="fixture"]:semver(1.0.1, [version], lt) --package-lock-only --ignore-scripts --workspaces=false --global=false')
        jq -c '[.packages["node_modules/fixture"] | select(.version == "1.0.0") | {name:"fixture",version}]' package-lock.json ;;
    *) printf 'Unexpected npm invocation: %s\n' "$*" >&2; exit 91 ;;
esac
MOCK
    chmod +x "$E2E_MOCK_BIN/npm"
    assert_cli_schema dry-dep-update 0 dep-update dep-update --dry-run --repo="$repo" --format json
    assert_success "Dependency preview reports the locked and available versions" jq -e '.data.processed == 1 and .data.updated == 0 and .data.results[0].status == "pending" and (.data.results[0].outdated.results[0].outdated | map({name,current,latest}) == [{name:"fixture",current:"1.0.0",latest:"1.0.1"}])' "$E2E_LOG_DIR/dry-dep-update.stdout"
    assert_file_contains "$E2E_LOG_DIR/dry-dep-update.stderr" 'Would update 1 deps' "Dependency dry-run prose remains on stderr"
    # Default discovery (no --repo) must reach the configured clone and report
    # a configured but uncloned repo as skipped with its reason (issue #17).
    printf 'owner/repo0\nowner/not-cloned\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    assert_cli_schema default-dep-update 0 dep-update dep-update --dry-run --format json
    assert_success "Default dependency discovery processes the configured clone" jq -e --arg repo "$repo" '.data.processed == 1 and ([.data.results[] | select(.status == "pending") | .repo] == [$repo])' "$E2E_LOG_DIR/default-dep-update.stdout"
    assert_success "Default dependency discovery reports the uncloned repo as skipped" jq -e --arg missing "$RU_PROJECTS_DIR/not-cloned" '.data.skipped == 1 and ([.data.results[] | select(.status == "skipped")] == [{repo:$missing,status:"skipped",reason:"not cloned locally"}])' "$E2E_LOG_DIR/default-dep-update.stdout"
    assert_file_contains "$E2E_LOG_DIR/default-dep-update.stderr" 'Would update 1 deps' "Default dependency preview reaches the configured clone"
    printf 'owner/repo0\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    assert_cli_schema dry-ad-hoc 0 sync sync owner/new-repo --dry-run --json
    assert_cli_schema invalid-ad-hoc 2 sync sync 'bad "repository"' --dry-run --json

    create_structured_local_repo orphan || { fail "Could not create orphan control"; cleanup_structured_conformance; return; }
    assert_cli_schema populated-prune 0 prune prune --json
    assert_cli_schema dry-prune 0 prune prune --archive --dry-run --json
    assert_success "Prune preview retains the actual orphan path" jq -e --arg path "$RU_PROJECTS_DIR/orphan" '.data.orphans | any(.path == $path)' "$E2E_LOG_DIR/dry-prune.stdout"
    assert_dir_exists "$RU_PROJECTS_DIR/orphan" "Prune dry-run preserves the real orphan"
    assert_success "Archive preview records no mutation" jq -e '.data.dry_run == true and .data.completed == 0 and .data.operations == []' "$E2E_LOG_DIR/dry-prune.stdout"
    assert_cli_schema dry-delete-prune 0 prune prune --delete --force --dry-run --json
    assert_dir_exists "$RU_PROJECTS_DIR/orphan" "Delete preview preserves the same real orphan"
    assert_success "Delete preview records no mutation" jq -e '.data.mode == "delete" and .data.dry_run == true and .data.completed == 0 and .data.operations == []' "$E2E_LOG_DIR/dry-delete-prune.stdout"
    assert_cli_schema assigned-config 0 config config '--set=UPDATE_STRATEGY=ff-only' --json
    assert_cli_schema populated-config 0 config config --print --format json
    assert_cli_schema populated-doctor 0 doctor doctor --json

    e2e_create_mock_gh 0 "$(e2e_graphql_response_with_items 1)"
    assert_cli_schema populated-review-discovery 0 review review --dry-run --mode=local --json
    assert_success "Controlled discovery retains both actual issue and PR payloads" jq -e '.data.summary.items_found == 2 and (.data.items | length) == 2' "$E2E_LOG_DIR/populated-review-discovery.stdout"
    e2e_create_mock_gh 0 "$(e2e_graphql_response_empty 1)"
    assert_cli_schema empty-review-discovery 0 review review --dry-run --mode=local --json
    e2e_create_mock_gh 1 '{}'
    assert_cli_schema failed-review-auth 3 review review --dry-run --json
    assert_file_contains "$E2E_LOG_DIR/failed-review-auth.stderr" 'auth' "Controlled auth failure retains stderr diagnostics"
    e2e_create_mock_gh 0 '{}'
    mkdir -p "$RU_STATE_DIR/worktrees/schema-run"
    printf '{}\n' > "$RU_STATE_DIR/worktrees/schema-run/mapping.json"
    assert_cli_schema failed-review-apply 4 review review --apply --dry-run --json
    assert_success "Existing apply envelope keeps its payload without double nesting" jq -e '.data.mode == "apply" and .data.error == "invalid_mapping" and (.data | has("generated_at") | not)' "$E2E_LOG_DIR/failed-review-apply.stdout"
    mkdir -p "$RU_STATE_DIR/metrics"
    printf '{"reviews":{"total":2},"timing":{"total_duration_minutes":3}}\n' > "$RU_STATE_DIR/metrics/$(date -u +%Y-%m).json"
    assert_cli_schema populated-analytics 0 review review --analytics --json
    assert_success "Analytics retains recorded metrics" jq -e '.data.metrics.reviews.total == 2' "$E2E_LOG_DIR/populated-analytics.stdout"
    assert_equals "$before_head" "$(git -C "$repo" rev-parse HEAD)" "Structured dry/error flows preserve real HEAD"
    assert_equals "$before_index" "$(git -C "$repo" ls-files --stage -z | git hash-object --stdin)" "Structured dry/error flows preserve exact real staged entries"
    assert_file_contains "$repo/tracked.txt" 'uncommitted bytes' "Structured dry/error flows preserve unstaged bytes"
    git -C "$repo" rev-parse HEAD > "$E2E_LOG_DIR/head.after"
    git -C "$repo" ls-files --stage -z > "$E2E_LOG_DIR/index.after"
    assert_success "Structured dry/error flows preserve every byte of retained NUL staged entries" cmp "$E2E_LOG_DIR/index.before" "$E2E_LOG_DIR/index.after"

    if ! check_schema_conformance_prereqs; then
        fail "Advertised schema mutation checks require jsonschema + rfc3339-validator: $SCHEMA_CONFORMANCE_PREREQS_ERROR"
    elif python3 - "$E2E_LOG_DIR/schema.stdout" "$E2E_LOG_DIR/populated-list.stdout" "$E2E_LOG_DIR/dry-ai-sync.stdout" <<'PY'
import copy, json, sys
from jsonschema import Draft202012Validator, FormatChecker, ValidationError
schema = json.load(open(sys.argv[1]))["data"]["content"]
assert "date-time" in FormatChecker.checkers
validator = Draft202012Validator(schema, format_checker=FormatChecker())
listing = json.load(open(sys.argv[2]))
preview = json.load(open(sys.argv[3]))
mutants = [copy.deepcopy(listing), copy.deepcopy(listing), copy.deepcopy(preview), copy.deepcopy(listing)]
mutants[0]["data"]["total"] = "1"
del mutants[1]["data"]["repos"]
mutants[2]["data"]["repos"][0]["status"] = False
mutants[3]["generated_at"] = "invalid timestamp"
for original in (listing, preview):
    validator.validate(original)
for mutant in mutants:
    try:
        validator.validate(mutant)
    except ValidationError:
        continue
    raise AssertionError("Advertised schema accepted altered actual payload: " + repr(mutant))
PY
    then
        pass "Advertised schemas reject changed payload types and missing required fields beside valid actual outputs"
    else
        fail "Advertised schemas did not discriminate altered actual outputs"
    fi
    cleanup_structured_conformance
}

test_structured_workflow_source_api() {
    e2e_setup
    local output="$E2E_LOG_DIR/source-api.stdout"
    if bash -c '
        source "$1"
        JSON_OUTPUT=true OUTPUT_FORMAT=json
        already_wrapped() {
            emit_structured "$(build_json_envelope review '\''{"mode":"status","useful":"quoted \\\"value\\\""}'\'' '\''{"duration_seconds":13,"summary":{"n":2},"exit_code":0}'\'')"
            return 7
        }
        rc=0
        run_structured_workflow review already_wrapped || rc=$?
        [[ "$rc" == 7 && "$OUTPUT_FORMAT" == json ]]
    ' _ "$E2E_RU_SCRIPT" > "$output" 2> "$E2E_LOG_DIR/source-api.stderr"; then
        pass "Source API retains actual workflow exit and caller format"
    else
        fail "Source API changed exit or caller format"
        cat "$E2E_LOG_DIR/source-api.stderr" >&2
    fi
    assert_success "Already-enveloped metadata and quoted payload survive once" jq -se 'length == 1 and .[0]._meta.exit_code == 7 and .[0]._meta.duration_seconds == 13 and .[0]._meta.summary.n == 2 and (.[0].data | has("generated_at") | not) and (. [0].data.useful | contains("value"))' "$output"
    if bash -c '
        source "$1"
        JSON_OUTPUT=true OUTPUT_FORMAT=json
        bad_stream() { printf "{}\n{}\n"; }
        rc=0
        run_structured_workflow review bad_stream || rc=$?
        [[ "$rc" == 3 ]]
    ' _ "$E2E_RU_SCRIPT" > "$E2E_LOG_DIR/bad-stream.stdout" 2> "$E2E_LOG_DIR/bad-stream.stderr"; then
        pass "Two JSON objects refuse as one structured result"
    else
        fail "Multiple JSON values were accepted as one result"
    fi
    assert_success "Malformed stream reports a single typed error" jq -se 'length == 1 and .[0]._meta.exit_code == 3 and .[0].data.error.reason == "invalid_structured_output"' "$E2E_LOG_DIR/bad-stream.stdout"
    local bin="$E2E_TEMP_DIR/no-jq-bin" tool
    mkdir -p "$bin"
    for tool in bash date mktemp cat rm dirname python3; do
        ln -s "$(type -P "$tool")" "$bin/$tool"
    done
    if PATH="$bin" "$bin/bash" -c '
        source "$1"
        command -v jq && exit 93
        JSON_OUTPUT=true OUTPUT_FORMAT=json
        already_wrapped() {
            emit_structured "$(build_json_envelope review '\''{"mode":"status","useful":"Python control"}'\'' '\''{"duration_seconds":13,"summary":{"n":2},"exit_code":0}'\'')"
            return 7
        }
        rc=0
        run_structured_workflow review already_wrapped || rc=$?
        [[ "$rc" == 7 && "$OUTPUT_FORMAT" == json ]]
    ' _ "$E2E_RU_SCRIPT" > "$E2E_LOG_DIR/no-jq.stdout" 2> "$E2E_LOG_DIR/no-jq.stderr"; then
        pass "Actual jq-free PATH retains the Python workflow result and exit"
    else
        fail "Actual jq-free workflow did not preserve its result"
        cat "$E2E_LOG_DIR/no-jq.stderr" >&2
    fi
    assert_success "Python branch retains the same already-enveloped metadata" jq -se 'length == 1 and .[0]._meta.exit_code == 7 and .[0]._meta.duration_seconds == 13 and .[0]._meta.summary.n == 2 and .[0].data.useful == "Python control"' "$E2E_LOG_DIR/no-jq.stdout"

    # Bare Linux fallback: neither jq nor python3 is installed, only coreutils + perl-base
    if command -v perl >/dev/null 2>&1; then
        local minimal_bin="$E2E_TEMP_DIR/no-jq-no-python-bin"
        mkdir -p "$minimal_bin"
        for tool in bash date mktemp cat rm dirname perl tr sed grep mkdir basename uname head tail; do
            local tool_path
            tool_path=$(type -P "$tool" 2>/dev/null || true)
            [[ -n "$tool_path" ]] && ln -s "$tool_path" "$minimal_bin/$tool"
        done
        if PATH="$minimal_bin" "$minimal_bin/bash" -c '
            source "$1"
            command -v jq && exit 93
            command -v python3 && exit 94
            JSON_OUTPUT=true OUTPUT_FORMAT=json
            already_wrapped() {
                emit_structured "$(build_json_envelope review '\''{"mode":"status","useful":"Perl control","nested":{"generated_at":"2020-01-01T00:00:00Z"}}'\'' '\''{"duration_seconds":13,"summary":{"n":2},"exit_code":0}'\'')"
                return 7
            }
            rc=0
            run_structured_workflow review already_wrapped || rc=$?
            [[ "$rc" == 7 && "$OUTPUT_FORMAT" == json ]]
        ' _ "$E2E_RU_SCRIPT" > "$E2E_LOG_DIR/no-jq-no-py.stdout" 2> "$E2E_LOG_DIR/no-jq-no-py.stderr"; then
            pass "Minimal PATH without jq or python3 retains workflow result and exit"
        else
            fail "Minimal PATH without jq or python3 broke run_structured_workflow"
            cat "$E2E_LOG_DIR/no-jq-no-py.stderr" >&2
        fi
        assert_success "Perl fallback retains already-enveloped metadata and injects exit_code" jq -se 'length == 1 and .[0]._meta.exit_code == 7 and .[0]._meta.duration_seconds == 13 and .[0]._meta.summary.n == 2 and .[0].data.useful == "Perl control"' "$E2E_LOG_DIR/no-jq-no-py.stdout"

        if PATH="$minimal_bin" "$minimal_bin/bash" -c '
            source "$1"
            command -v jq && exit 93
            command -v python3 && exit 94
            JSON_OUTPUT=true OUTPUT_FORMAT=json
            bad_stream() { printf "{}\n{}\n"; }
            rc=0
            run_structured_workflow review bad_stream || rc=$?
            [[ "$rc" == 3 ]]
        ' _ "$E2E_RU_SCRIPT" > "$E2E_LOG_DIR/no-jq-no-py-bad.stdout" 2> "$E2E_LOG_DIR/no-jq-no-py-bad.stderr"; then
            pass "Perl fallback rejects multi-object stream with exit 3"
        else
            fail "Perl fallback accepted multi-object stream"
            cat "$E2E_LOG_DIR/no-jq-no-py-bad.stderr" >&2
        fi
        assert_success "Perl fallback emits typed invalid_structured_output error" jq -se 'length == 1 and .[0]._meta.exit_code == 3 and .[0].data.error.reason == "invalid_structured_output"' "$E2E_LOG_DIR/no-jq-no-py-bad.stdout"

        local docs_rc=0
        PATH="$minimal_bin" "$minimal_bin/bash" "$E2E_RU_SCRIPT" robot-docs all > "$E2E_LOG_DIR/no-jq-no-py-docs-all.stdout" 2> "$E2E_LOG_DIR/no-jq-no-py-docs-all.stderr" || docs_rc=$?
        assert_equals 0 "$docs_rc" "robot-docs all succeeds without jq or python3"
        assert_success "robot-docs all without jq or python3 produces one valid envelope without double-wrapping" jq -se 'length == 1 and .[0].command == "robot-docs" and .[0]._meta.exit_code == 0 and .[0].data.topic == "all" and (.[0].data | has("schemas"))' "$E2E_LOG_DIR/no-jq-no-py-docs-all.stdout"
    fi
    cleanup_structured_conformance
}

# Actual PTY stdin/stderr and captured stdout exercise the source API dispatcher.
# The negative control reproduces only its original asynchronous worker statement
# without explicit stdin forwarding; no provider or GitHub service is invoked.
test_structured_dispatcher_preserves_actual_tty_approval() {
    e2e_setup
    if TOON_SH_PATH="$STRUCTURED_TOON_SH" RU_TEST_TOON_CLI="$STRUCTURED_TOON_CLI" python3 - "$E2E_RU_SCRIPT" "$E2E_LOG_DIR" <<'PY'
import json, os, pty, select, subprocess, sys, time

script = r'''
source "$1"
JSON_OUTPUT=true OUTPUT_FORMAT="$4"
[[ -t 0 && -t 2 && ! -t 1 ]] || { printf 'Caller is not the required actual TTY/captured-stdout fixture\n' >&2; exit 83; }
printf 'CALLER_TTY_STDIN_STDERR\n' >&2
approval_workflow() {
    [[ -t 0 && -t 2 && ! -t 1 ]] || { printf 'NO_TTY_APPROVAL_STDIN\n' >&2; return 84; }
    printf 'ACTUAL_TTY_APPROVAL_REQUEST\n' >&2
    local approval
    IFS= read -r approval || return 85
    [[ "$approval" == yes ]] || return 86
    printf '{"mode":"status","approval":"yes","useful":"retained caller payload"}\n'
}
if [[ "$3" == baseline ]]; then
    # Original faulty worker launch, intentionally missing <&0.
    ( OUTPUT_FORMAT=json approval_workflow ) > "$2" &
    worker_pid="${!:-}"
    rc=0
    wait "$worker_pid" || rc=$?
    cat "$2"
    exit "$rc"
fi
run_structured_workflow review approval_workflow
'''

def run_case(mode, output_format):
    master, slave = pty.openpty()
    label = "pty-" + mode + "-" + output_format
    output_path = os.path.join(sys.argv[2], label + ".stdout")
    proc = subprocess.Popen(["bash", "-c", script, "_", sys.argv[1], output_path + ".worker", mode, output_format],
                            stdin=slave, stderr=slave, stdout=subprocess.PIPE)
    os.close(slave)
    diagnostics = bytearray()
    approval_sent = False
    deadline = time.monotonic() + 10
    try:
        while time.monotonic() < deadline:
            ready, _, _ = select.select([master], [], [], 0.05)
            if ready:
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                diagnostics.extend(chunk)
                if b"ACTUAL_TTY_APPROVAL_REQUEST" in diagnostics:
                    os.write(master, b"yes\n")
                    approval_sent = True
                    break
            if proc.poll() is not None:
                break
        output, _ = proc.communicate(timeout=max(0.1, deadline - time.monotonic()))
        while select.select([master], [], [], 0.05)[0]:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            diagnostics.extend(chunk)
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=2)
        os.close(master)
    with open(output_path, "wb") as stream:
        stream.write(output)
    with open(os.path.join(sys.argv[2], label + ".stderr"), "wb") as stream:
        stream.write(diagnostics)
    assert b"CALLER_TTY_STDIN_STDERR" in diagnostics, diagnostics
    if mode == "baseline":
        assert proc.returncode == 84, (proc.returncode, output, diagnostics)
        assert not approval_sent and b"NO_TTY_APPROVAL_STDIN" in diagnostics, diagnostics
        assert output == b"", output
        return None
    assert approval_sent and proc.returncode == 0, (proc.returncode, output, diagnostics)
    if output_format == "toon":
        decoded = subprocess.run([os.environ["RU_TEST_TOON_CLI"], "--decode"], input=output, capture_output=True, check=True)
        output = decoded.stdout
    result = json.loads(output)
    assert result["command"] == "review" and result["output_format"] == output_format, result
    assert result["_meta"]["exit_code"] == 0, result
    assert result["data"] == {"mode":"status", "approval":"yes", "useful":"retained caller payload"}, result
    return result

run_case("baseline", "json")
json_result = run_case("actual", "json")
toon_result = run_case("actual", "toon")
assert json_result["data"] == toon_result["data"] and json_result["_meta"] == toon_result["_meta"]
print("Actual TTY approval preserved through JSON capture and actual TOON conversion; missing-stdin baseline refused")
PY
    then
        pass "Actual dispatcher retains TTY approval and useful JSON/TOON payload beside the failing missing-stdin baseline"
    else
        fail "Actual dispatcher did not preserve TTY approval or conversion"
    fi
    cleanup_structured_conformance
}

test_actual_workflow_toon_and_fallback() {
    setup_structured_conformance
    create_structured_local_repo repo0 || { fail "Could not create TOON Git control"; cleanup_structured_conformance; return; }
    printf 'owner/repo0\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    printf 'dirty bytes\n' >> "$RU_PROJECTS_DIR/repo0/tracked.txt"
    assert_cli_schema json-sweep-control 0 agent-sweep agent-sweep --dry-run --json
    local code=0
    TOON_SH_PATH="$STRUCTURED_TOON_SH" "$E2E_RU_SCRIPT" agent-sweep --dry-run --format toon > "$E2E_LOG_DIR/actual.toon" 2> "$E2E_LOG_DIR/actual-toon.stderr" || code=$?
    assert_equals 0 "$code" "Actual encoder workflow preserves success exit"
    if "$STRUCTURED_TOON_CLI" --decode < "$E2E_LOG_DIR/actual.toon" > "$E2E_LOG_DIR/decoded.json" 2> "$E2E_LOG_DIR/decode.stderr" &&
       jq -e '.output_format == "toon" and .command == "agent-sweep"' "$E2E_LOG_DIR/decoded.json" >/dev/null &&
       jq -ne --argjson original "$(cat "$E2E_LOG_DIR/json-sweep-control.stdout")" --argjson decoded "$(cat "$E2E_LOG_DIR/decoded.json")" '$original.data == $decoded.data and $original._meta == $decoded._meta' >/dev/null; then
        pass "Actual TOON decode preserves the JSON command payload and metadata"
    else
        fail "Actual TOON round trip did not preserve the command result"
        cat "$E2E_LOG_DIR/actual-toon.stderr" "$E2E_LOG_DIR/decode.stderr" >&2
    fi
    # ru calls an installed encoder itself, so the fallback needs both the
    # helper and every encoder to be absent.
    export TOON_SH_PATH="$E2E_TEMP_DIR/missing-toon.sh"
    PATH="$(path_without_toon_encoder)" assert_cli_schema missing-encoder-fallback 0 agent-sweep agent-sweep --dry-run --format toon
    assert_file_contains "$E2E_LOG_DIR/missing-encoder-fallback.stderr" 'falling back to JSON' "Missing encoder fallback is explicit on stderr"
    assert_success "Fallback preserves the same actual dirty-repository payload" jq -ne --argjson original "$(cat "$E2E_LOG_DIR/json-sweep-control.stdout")" --argjson fallback "$(cat "$E2E_LOG_DIR/missing-encoder-fallback.stdout")" '$original.data == $fallback.data'
    unset TOON_SH_PATH
    cleanup_structured_conformance
}

test_actual_review_interrupt_envelope() {
    setup_structured_conformance
    printf 'owner/repo0\n' > "$RU_CONFIG_DIR/repos.d/public.txt"
    export STRUCTURED_READY_FILE="$E2E_TEMP_DIR/control-ready"
    cat > "$E2E_MOCK_BIN/gh" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == auth ]]; then exit 0; fi
if [[ "${1:-}" == api && "${2:-}" == graphql ]]; then
    : > "$STRUCTURED_READY_FILE"
    sleep 1
    printf '%s\n' '{"data":{"repo0":{"nameWithOwner":"owner/repo0","isArchived":false,"isFork":false,"issues":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]},"pullRequests":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}'
    exit 0
fi
printf 'Unexpected controlled gh invocation\n' >&2
exit 92
MOCK
    chmod +x "$E2E_MOCK_BIN/gh"
    assert_cli_schema stable-delayed-review 0 review review --dry-run --json
    export STRUCTURED_READY_FILE="$E2E_TEMP_DIR/graphql-ready"
    "$E2E_RU_SCRIPT" review --dry-run --json > "$E2E_LOG_DIR/interrupted.stdout" 2> "$E2E_LOG_DIR/interrupted.stderr" &
    local cli_pid=$! i code=0
    for ((i=0; i<100; i++)); do
        [[ ! -f "$STRUCTURED_READY_FILE" ]] || break
        sleep 0.02
    done
    assert_file_exists "$STRUCTURED_READY_FILE" "Actual review reached the controlled discovery endpoint"
    assert_dir_exists "$RU_STATE_DIR/review.lock.d" "Actual interrupted review holds the physical lock before the signal"
    kill -TERM "$cli_pid" || fail "Could not interrupt this test's owned CLI process"
    wait "$cli_pid" || code=$?
    assert_equals 5 "$code" "Structured actual review interruption retains exit 5"
    assert_success "Interrupted result is one envelope with actual interruption status" jq -se 'length == 1 and .[0].command == "review" and .[0]._meta.exit_code == 5' "$E2E_LOG_DIR/interrupted.stdout"
    assert_file_contains "$E2E_LOG_DIR/interrupted.stderr" 'Review interrupted' "Original review interrupt diagnostic survives"
    assert_false "[[ -d \"$RU_STATE_DIR/review.lock.d\" ]]" "Interrupted child releases its actual review lock"
    unset STRUCTURED_READY_FILE
    cleanup_structured_conformance
}

test_help_robot_docs_readme_parity_and_denylist_schema() {
    setup_structured_conformance

    local help_out commands_out
    help_out=$("$E2E_RU_SCRIPT" --help 2>&1)
    commands_out=$("$E2E_RU_SCRIPT" robot-docs commands 2>/dev/null)

    # Every command advertised by robot-docs commands appears in ru --help
    local cmd missing_help=""
    while IFS= read -r cmd; do
        [[ -n "$cmd" ]] || continue
        if ! printf '%s\n' "$help_out" | grep -E "^[[:space:]]+${cmd}([[:space:]]|$)" >/dev/null; then
            missing_help+=" $cmd"
        fi
    done < <(printf '%s\n' "$commands_out" | jq -r '.data.content.commands[].name')
    assert_equals "" "$missing_help" "Every robot-docs command appears in ru --help"

    # Command flags in robot-docs agree with runtime capabilities
    assert_equals "true" "$(printf '%s\n' "$commands_out" | jq -r '
        (.data.content.commands | map({(.name): ([.flags[]?.flag])}) | add) as $m |
        (($m["ai-sync"] | length) >= 7) and
        (($m["dep-update"] | length) >= 10) and
        (($m["self-update"] | index("--check")) != null) and
        (($m["config"] | index("--check")) == null) and
        (($m["add"] | index("--public")) != null) and
        (($m["remove"] | index("--private")) != null) and
        (($m["remove"] | index("--public")) != null) and
        (($m["agent-sweep"] | index("--max-file-mb=N")) != null)
    ')" "robot-docs command flag tables match actual CLI capabilities"

    # README privacy disclosure accurately names external AI providers
    local repo_root
    repo_root=$(cd "$SCRIPT_DIR/.." && pwd)
    assert_true "grep -q 'AI-assisted workflows' '$repo_root/README.md'" "README discloses external AI-assisted workflows"
    assert_false "grep -q 'No data sent anywhere except to GitHub' '$repo_root/README.md'" "README no longer claims no data leaves machine outside GitHub"

    # agent-sweep --show-denylist --json conforms to advertised Draft 2020-12 schema
    assert_cli_schema denylist-sweep 0 agent-sweep agent-sweep --show-denylist --json

    cleanup_structured_conformance
}

prepare_readme_agent_sweep_fixture() {
    local config_dir="$1" state_dir="$2" projects_dir="$3" seed_repo="$4" resumable="$5"
    mkdir -p "$config_dir/repos.d" "$projects_dir" || return 1
    printf 'test_owner/myproject\n' > "$config_dir/repos.d/public.txt" || return 1
    git clone --quiet -- "$seed_repo" "$projects_dir/myproject" || return 1
    local url="https://github.com/test_owner/myproject.git"
    git -C "$projects_dir/myproject" remote set-url origin "$url" || return 1
    git -C "$projects_dir/myproject" config "url.$seed_repo.insteadOf" "$url" || return 1

    if [[ "$resumable" == true ]]; then
        (
            # Use the production state writers for a completed repository in
            # an interrupted run. This is CLI acceptance, so no agent is needed.
            # shellcheck source=/dev/null
            source "$E2E_RU_SCRIPT" || exit 1
            # Sourcing ru installs its general temporary-results cleanup;
            # keep the fixture's durable journal for the following CLI process.
            trap - EXIT
            RU_CONFIG_DIR="$config_dir"
            RU_STATE_DIR="$state_dir"
            RU_PROJECTS_DIR="$projects_dir"
            PROJECTS_DIR="$projects_dir"
            LAYOUT=flat
            setup_agent_sweep_results || exit 1
            SWEEP_REPOS=(test_owner/myproject)
            SWEEP_WITH_RELEASE=false
            SWEEP_OPTIONS=$(jq -cn --arg dir "$projects_dir" \
                '{projects_dir:$dir,layout:"flat",execution_mode:"agent",secret_scan:"warn",max_file_mb:"",repos_filter:""}') || exit 1
            record_repo_result test_owner/myproject success "README fixture completed repository" || exit 1
            save_agent_sweep_state interrupted || exit 1
        ) || return 1
    fi
}

test_readme_examples_full_cli_acceptance() {
    if ! command -v python3 >/dev/null 2>&1; then
        skip_test "Full-CLI README example acceptance requires python3"
        return 0
    fi

    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    # Isolated controlled stubs so no README example talks to live GitHub, npm, ntm, or AI providers
    mkdir -p "$E2E_TEMP_DIR/readme-bin"
    local tool
    for tool in gh ntm claude codex gemini tmux npm; do
        cat > "$E2E_TEMP_DIR/readme-bin/$tool" <<'STUB'
#!/usr/bin/env bash
case "$(basename "$0"):$*" in
    gh:auth\ status*) exit 0 ;;
    gh:api\ graphql*)
        printf '%s\n' '{"data":{"rateLimit":{"remaining":5000,"resetAt":"2099-01-01T00:00:00Z"},"repo_0":{"issues":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}},"pullRequests":{"nodes":[],"pageInfo":{"hasNextPage":false,"endCursor":null}}}}}'
        exit 0 ;;
    gh:*) exit 1 ;;
    npm:ls\ --package-lock-only*) jq -c --arg path "$PWD" '{name,path:$path,dependencies:{}}' package-lock.json ;;
    *) exit 1 ;;
esac
STUB
        chmod +x "$E2E_TEMP_DIR/readme-bin/$tool"
    done

    # Create a local repo fixture for --repo=./my-project and configured commands
    local demo_repo="$E2E_TEMP_DIR/my-project"
    mkdir -p "$demo_repo"
    git -C "$demo_repo" init -b main >/dev/null 2>&1
    git -C "$demo_repo" config user.name "Test"
    git -C "$demo_repo" config user.email "test@example.com"
    printf '{"name":"demo","version":"1.0.0"}\n' > "$demo_repo/package.json"
    printf '%s\n' '{"name":"demo","lockfileVersion":3,"packages":{"":{"name":"demo","version":"1.0.0"}}}' > "$demo_repo/package-lock.json"
    git -C "$demo_repo" add package.json package-lock.json && git -C "$demo_repo" commit -m "init" >/dev/null 2>&1

    local repo_root
    repo_root=$(cd "$SCRIPT_DIR/.." && pwd)
    local extractor='
import re, shlex, sys
fence = shell = False
for n, raw in enumerate(open(sys.argv[1], encoding="utf-8").read().split("\n"), 1):
    s = raw.strip()
    if s.startswith("```"):
        if fence:
            fence = shell = False
        else:
            fence, shell = True, s[3:].strip() in ("", "bash", "sh", "shell", "console")
        continue
    if not (fence and shell):
        continue
    line = s[2:] if s.startswith("$ ") else s
    if not line.startswith("ru "):
        continue
    line = re.split(r"\s+\|\s+", line, maxsplit=1)[0]
    line = re.sub(r"\s+2>/dev/null\b", "", line).strip()
    if any(t in line for t in ("$(", "`", "&&", ";", " > ", " < ", ">>")) or re.search(r"<[A-Za-z_-]+>|\.\.\.|\[[A-Z]", line):
        continue
    lexer = shlex.shlex(line, posix=True)
    lexer.whitespace_split = True
    lexer.commenters = "#"
    try:
        args = list(lexer)[1:]
    except ValueError:
        continue
    if not args:
        continue
    sys.stdout.write(str(n) + "\x1f" + "\x1f".join(args) + "\x00")
'
    local record lineno rc examples=0 rejected=""
    local -a fields args
    while IFS= read -r -d '' record; do
        IFS=$'\x1f' read -r -a fields <<< "$record"
        lineno="${fields[0]}"
        args=("${fields[@]:1}")
        [[ "${args[0]}" == "(bash,"* ]] && continue
        examples=$((examples + 1))
        rc=0
        local err_file="$E2E_TEMP_DIR/err-$lineno.log"
        local example_config="$E2E_TEMP_DIR/cfg-$lineno"
        local example_state="$E2E_TEMP_DIR/state-$lineno"
        local example_projects="$E2E_TEMP_DIR/proj-$lineno"
        if [[ "${args[0]}" == agent-sweep ]]; then
            local resumable=false example_arg
            for example_arg in "${args[@]}"; do
                [[ "$example_arg" != --resume ]] || resumable=true
            done
            if ! prepare_readme_agent_sweep_fixture "$example_config" "$example_state" \
                "$example_projects" "$demo_repo" "$resumable" > "$E2E_TEMP_DIR/fixture-$lineno.log" 2>&1; then
                rejected+=" README:$lineno(fixture setup failed: ru ${args[*]})"
                continue
            fi
        fi
        (
            cd "$E2E_TEMP_DIR" || exit 99
            PATH="$E2E_TEMP_DIR/readme-bin:$PATH" \
            RU_CONFIG_DIR="$example_config" \
            RU_STATE_DIR="$example_state" \
            RU_PROJECTS_DIR="$example_projects" \
            RU_NON_INTERACTIVE=true \
            timeout 10 "$E2E_RU_SCRIPT" "${args[@]}" >/dev/null 2>"$err_file"
        ) || rc=$?
        if [[ "$rc" -eq 124 ]]; then
            rejected+=" README:$lineno(rc=124: ru ${args[*]})"
        elif [[ "$rc" -eq 4 ]]; then
            # `ru review --apply` exits 4 specifically when no prior --plan worktrees exist
            if ! { [[ "${args[0]}" == "review" ]] && grep -q "No review worktrees directory found" "$err_file" 2>/dev/null; }; then
                rejected+=" README:$lineno(rc=4: ru ${args[*]})"
            fi
        fi
    done < <(python3 -c "$extractor" "$repo_root/README.md")

    assert_true "[[ $examples -ge 80 ]]" "Full-CLI README examples executed ($examples)"
    assert_equals "" "$rejected" "No README example is rejected as invalid args (rc=4) or hangs (rc=124) by full CLI"

    # Planted negative: an actual unknown flag MUST exit 4 under the same CLI harness
    local neg_rc=0
    (
        cd "$E2E_TEMP_DIR" || exit 99
        PATH="$E2E_TEMP_DIR/readme-bin:$PATH" \
        RU_CONFIG_DIR="$E2E_TEMP_DIR/cfg-neg" \
        RU_STATE_DIR="$E2E_TEMP_DIR/state-neg" \
        RU_PROJECTS_DIR="$E2E_TEMP_DIR/proj-neg" \
        RU_NON_INTERACTIVE=true \
        "$E2E_RU_SCRIPT" agent-sweep --definitely-not-a-flag >/dev/null 2>&1
    ) || neg_rc=$?
    assert_equals "4" "$neg_rc" "Planted negative: unknown option exits 4 in full-CLI harness"

    e2e_cleanup
}

#==============================================================================
# Run Tests
#==============================================================================

run_test test_valid_json_all_topics
run_test test_envelope_structure
run_test test_schema_version
run_test test_all_topic_includes_sections
run_test test_commands_topic_coverage
run_test test_exit_codes_coverage
run_test test_invalid_topic
run_test test_default_topic_is_all
run_test test_schemas_has_command_schemas
run_test test_schema_shortcut
run_test test_version_matches
run_test test_actual_empty_and_failure_schemas
run_test test_actual_collision_schemas
run_test test_configured_read_failure_schemas
run_test test_actual_config_command_schemas
run_test test_actual_review_action_recovery_schemas
run_test test_actual_fork_schemas
run_test test_actual_populated_and_dry_schemas
run_test test_structured_workflow_source_api
run_test test_structured_dispatcher_preserves_actual_tty_approval
run_test test_actual_workflow_toon_and_fallback
run_test test_actual_review_interrupt_envelope
run_test test_help_robot_docs_readme_parity_and_denylist_schema
test_dashboard_and_antigravity_cli_parity() {
    e2e_setup
    local docs_json="" help_text=""
    docs_json=$("$E2E_RU_SCRIPT" robot-docs commands 2>/dev/null)
    help_text=$("$E2E_RU_SCRIPT" --help 2>&1)

    if printf "%s\n" "$docs_json" | jq -e '.data.content.commands[]? | select(.name == "review") | .flags[]? | select(.flag == "--dashboard")' >/dev/null; then
        pass "robot-docs documents review --dashboard"
    else
        fail "robot-docs missing review --dashboard"
    fi
    assert_contains "$help_text" "--dashboard" "ru --help documents --dashboard"

    if printf "%s\n" "$docs_json" | jq -e '.data.content.commands[]? | select(.name == "ai-sync") | .flags[]? | select(.flag == "--agent=TYPE" and (.description | contains("antigravity")))' >/dev/null; then
        pass "robot-docs ai-sync --agent=TYPE lists antigravity"
    else
        fail "robot-docs ai-sync --agent=TYPE missing antigravity"
    fi

    if printf "%s\n" "$docs_json" | jq -e '.data.content.commands[]? | select(.name == "dep-update") | .flags[]? | select(.flag == "--agent=TYPE" and (.description | contains("antigravity")))' >/dev/null; then
        pass "robot-docs dep-update --agent=TYPE lists antigravity"
    else
        fail "robot-docs dep-update --agent=TYPE missing antigravity"
    fi

    # Planted negatives: unknown agent errors for ai-sync and dep-update must list antigravity
    local rc=0 err=""
    err=$("$E2E_RU_SCRIPT" ai-sync --agent=bogus 2>&1) || rc=$?
    assert_equals "4" "$rc" "ai-sync rejects unknown agent with exit 4"
    assert_contains "$err" "antigravity" "ai-sync unknown agent error lists antigravity"

    rc=0
    err=$("$E2E_RU_SCRIPT" dep-update --agent=bogus 2>&1) || rc=$?
    assert_equals "4" "$rc" "dep-update rejects unknown agent with exit 4"
    assert_contains "$err" "antigravity" "dep-update unknown agent error lists antigravity"

    # Positive controls: ai-sync and dep-update accept antigravity/agy without exit 4
    rc=0
    "$E2E_RU_SCRIPT" ai-sync --agent=antigravity --help >/dev/null 2>&1 || rc=$?
    assert_equals "0" "$rc" "ai-sync --agent=antigravity --help exits 0"

    rc=0
    "$E2E_RU_SCRIPT" dep-update --agent=agy --help >/dev/null 2>&1 || rc=$?
    assert_equals "0" "$rc" "dep-update --agent=agy --help exits 0"

    # agent-sweep --show-denylist --json with empty custom denylist under set -u
    rc=0
    local dl_out=""
    dl_out=$("$E2E_RU_SCRIPT" agent-sweep --show-denylist --json 2>/dev/null) || rc=$?
    assert_equals "0" "$rc" "agent-sweep --show-denylist --json exits 0"
    if printf "%s\n" "$dl_out" | jq -e '.data.mode == "denylist" and (.data.patterns | type == "array")' >/dev/null; then
        pass "agent-sweep --show-denylist --json returns valid denylist schema"
    else
        fail "agent-sweep --show-denylist --json schema invalid"
    fi

    e2e_cleanup
}

run_test test_readme_examples_full_cli_acceptance
run_test test_dashboard_and_antigravity_cli_parity

print_results
exit "$(get_exit_code)"

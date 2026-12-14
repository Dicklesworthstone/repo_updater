#!/usr/bin/env bash
#
# Unit tests for package manager detection functions
# Tests: detect_package_managers and dependency scan failure propagation
#
# Covers detection of:
# - npm (package.json, package-lock.json, yarn.lock, pnpm-lock.yaml)
# - pip (pyproject.toml, requirements.txt, setup.py, Pipfile)
# - cargo (Cargo.toml)
# - go (go.mod)
# - composer (composer.json)
# - bundler (Gemfile)
# - maven (pom.xml)
# - gradle (build.gradle, build.gradle.kts)
#
# shellcheck disable=SC2034  # Variables are used by sourced functions from ru
# shellcheck disable=SC1090  # Dynamic sourcing is intentional
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Source the test framework
source "$SCRIPT_DIR/test_framework.sh"

#==============================================================================
# Environment Setup
#==============================================================================

# Minimal log functions to avoid sourcing all of ru
log_info() { :; }
log_error() { :; }
log_debug() { :; }
log_success() { :; }
log_warn() { :; }

# Extract functions using awk with brace counting
extract_function() {
    local func_name="$1"
    local file="$2"
    awk -v fn="$func_name" '
        $0 ~ "^"fn"\\(\\)" {
            printing=1
            depth=0
        }
        printing {
            print
            for(i=1; i<=length($0); i++) {
                c = substr($0, i, 1)
                if(c == "{") depth++
                if(c == "}") depth--
            }
            if(depth == 0 && /}/) exit
        }
    ' "$file"
}

source <(extract_function "detect_package_managers" "$PROJECT_DIR/ru")
for scan_function in _resolve_node_manager _dep_scan_pnpm _dep_scan_yarn_classic _dep_scan_error _dep_scan_pip_pins _check_outdated_for_manager check_outdated_deps \
    _dep_scan_pipenv dep_update_pipenv_run dep_update_pipenv_code _dep_scan_bundler dep_update_bundler_run dep_update_bundler_code _dep_scan_npm_locked _dep_update_npm_lock_path _dep_update_npm_lock_inputs dep_update_npm_lock_snapshot _dep_update_evidence_error \
    dep_update_checkout_identity dep_update_checkout_matches git_routing_environment_safe agent_sweep_repo_git_dir sweep_checkout_nodes _prune_identity_keys \
    repo_matches_requested_ref check_remote_mismatch get_remote_url normalize_url parse_repo_url \
    _is_safe_path_segment _set_out_var _set_out_array _is_valid_var_name \
    cmd_dep_update _dep_update_skipped_json _dep_update_timeout_json _dep_update_interrupted_json run_dep_update_deadline run_interruptible_ai_deadline supervise_ai_deadline _filter_outdated_deps _filter_major_updates \
    validate_ai_session_result detect_test_command detect_dep_update_test_command run_test_gate \
    dep_update_python_environment_code dep_update_pip_code _dep_update_evidence_file dep_update_go_workspace_safe \
    dep_update_go_workspace_file_hash dep_update_go_workspace_inputs dep_update_go_workspace_copy _dep_scan_go_workspace \
    dep_update_cargo_workspace_state _dep_scan_cargo_workspace _dep_scan_cargo_workspace_rows; do
    source_ru_function "$scan_function"
done
# Match the function's complete closing line, not the literal JSON's }'.
source <(sed -n '/^_robot_docs_schemas()/,/^}$/p' "$PROJECT_DIR/ru")

#==============================================================================
# Test Setup/Teardown
#==============================================================================

TEMP_DIR=""

setup_test_env() {
    TEMP_DIR=$(mktemp -d)
}

cleanup_test_env() {
    if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
    fi
}

# Helper to create a minimal project structure
create_test_project() {
    local name="$1"
    local project_dir="$TEMP_DIR/$name"
    mkdir -p "$project_dir"
    echo "$project_dir"
}

# Helper to assert JSON contains expected managers
assert_has_manager() {
    local json="$1"
    local manager="$2"
    local msg="${3:-JSON should contain manager '$manager'}"

    if echo "$json" | jq -e ".managers | index(\"$manager\")" &>/dev/null; then
        _tf_pass "$msg"
    else
        _tf_fail "$msg" "Expected manager '$manager' in: $json"
    fi
}

# Helper to assert JSON does not contain a manager
assert_no_manager() {
    local json="$1"
    local manager="$2"
    local msg="${3:-JSON should not contain manager '$manager'}"

    if ! echo "$json" | jq -e ".managers | index(\"$manager\")" &>/dev/null; then
        _tf_pass "$msg"
    else
        _tf_fail "$msg" "Unexpected manager '$manager' in: $json"
    fi
}

# Helper to assert file mapping
assert_file_mapping() {
    local json="$1"
    local manager="$2"
    local expected_file="$3"
    local msg="${4:-File mapping for '$manager' should be '$expected_file'}"

    local actual_file
    actual_file=$(echo "$json" | jq -r ".files.\"$manager\" // empty")

    if [[ "$actual_file" == "$expected_file" ]]; then
        _tf_pass "$msg"
    else
        _tf_fail "$msg" "Expected file '$expected_file', got '$actual_file'"
    fi
}

#==============================================================================
# Test: Invalid input handling
#==============================================================================

test_detect_returns_error_for_empty_path() {
    setup_test_env

    local result
    result=$(detect_package_managers "")
    local exit_code=$?

    assert_equals 1 "$exit_code" "Should return exit code 1 for empty path"
    assert_contains "$result" '"error"' "Output should contain error field"

    cleanup_test_env
}

test_detect_returns_error_for_nonexistent_path() {
    local result
    result=$(detect_package_managers "/nonexistent/path/12345")
    local exit_code=$?

    assert_equals 1 "$exit_code" "Should return exit code 1 for nonexistent path"
    assert_contains "$result" '"error"' "Output should contain error field"
}

test_detect_returns_empty_for_no_managers() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "empty_project")

    local result
    result=$(detect_package_managers "$project_dir")
    local exit_code=$?

    assert_equals 1 "$exit_code" "Should return exit code 1 when no managers found"

    local managers_count
    managers_count=$(echo "$result" | jq '.managers | length')
    assert_equals 0 "$managers_count" "Managers array should be empty"

    cleanup_test_env
}

#==============================================================================
# Test: npm/Node.js detection
#==============================================================================

test_detect_npm_via_package_json() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "npm_project")
    echo '{"name": "test", "version": "1.0.0"}' > "$project_dir/package.json"

    local result
    result=$(detect_package_managers "$project_dir")
    local exit_code=$?

    assert_equals 0 "$exit_code" "Should return exit code 0 for npm project"
    assert_has_manager "$result" "npm" "Should detect npm from package.json"
    assert_file_mapping "$result" "npm" "package.json"

    cleanup_test_env
}

test_detect_npm_via_package_lock() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "npm_lock_project")
    echo '{}' > "$project_dir/package-lock.json"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "npm" "Should detect npm from package-lock.json"
    assert_file_mapping "$result" "npm" "package-lock.json"

    cleanup_test_env
}

test_detect_yarn_via_yarn_lock() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "yarn_project")
    touch "$project_dir/yarn.lock"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "yarn" "Should detect yarn from yarn.lock"
    assert_file_mapping "$result" "yarn" "yarn.lock"

    cleanup_test_env
}

test_detect_pnpm_via_pnpm_lock() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "pnpm_project")
    touch "$project_dir/pnpm-lock.yaml"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "pnpm" "Should detect pnpm from pnpm-lock.yaml"
    assert_file_mapping "$result" "pnpm" "pnpm-lock.yaml"

    cleanup_test_env
}

test_npm_package_json_takes_precedence_over_lock() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "npm_both")
    echo '{"name": "test"}' > "$project_dir/package.json"
    echo '{}' > "$project_dir/package-lock.json"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "npm" "Should detect npm"
    assert_file_mapping "$result" "npm" "package.json" "package.json should take precedence"

    cleanup_test_env
}

#==============================================================================
# Test: Python detection
#==============================================================================

test_detect_pip_via_pyproject() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "python_pyproject")
    echo '[project]' > "$project_dir/pyproject.toml"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "pip" "Should detect pip from pyproject.toml"
    assert_file_mapping "$result" "pip" "pyproject.toml"

    cleanup_test_env
}

test_detect_pip_via_requirements() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "python_requirements")
    echo 'requests==2.28.0' > "$project_dir/requirements.txt"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "pip" "Should detect pip from requirements.txt"
    assert_file_mapping "$result" "pip" "requirements.txt"

    cleanup_test_env
}

test_detect_pip_via_setup_py() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "python_setup")
    echo 'from setuptools import setup; setup()' > "$project_dir/setup.py"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "pip" "Should detect pip from setup.py"
    assert_file_mapping "$result" "pip" "setup.py"

    cleanup_test_env
}

test_detect_pipenv_via_pipfile() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "pipenv_project")
    echo '[[source]]' > "$project_dir/Pipfile"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "pipenv" "Should detect pipenv from Pipfile"
    assert_file_mapping "$result" "pipenv" "Pipfile"

    cleanup_test_env
}

test_pyproject_takes_precedence_over_requirements() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "python_both")
    echo '[project]' > "$project_dir/pyproject.toml"
    echo 'requests' > "$project_dir/requirements.txt"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "pip" "Should detect pip"
    assert_file_mapping "$result" "pip" "pyproject.toml" "pyproject.toml should take precedence"

    cleanup_test_env
}

#==============================================================================
# Test: Rust (cargo) detection
#==============================================================================

test_detect_cargo_via_cargo_toml() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "rust_project")
    echo '[package]' > "$project_dir/Cargo.toml"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "cargo" "Should detect cargo from Cargo.toml"
    assert_file_mapping "$result" "cargo" "Cargo.toml"

    cleanup_test_env
}

#==============================================================================
# Test: Go detection
#==============================================================================

test_detect_go_via_go_mod() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "go_project")
    echo 'module example.com/test' > "$project_dir/go.mod"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "go" "Should detect go from go.mod"
    assert_file_mapping "$result" "go" "go.mod"

    cleanup_test_env
}

#==============================================================================
# Test: PHP (composer) detection
#==============================================================================

test_detect_composer_via_composer_json() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "php_project")
    echo '{"name": "test/test"}' > "$project_dir/composer.json"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "composer" "Should detect composer from composer.json"
    assert_file_mapping "$result" "composer" "composer.json"

    cleanup_test_env
}

#==============================================================================
# Test: Ruby (bundler) detection
#==============================================================================

test_detect_bundler_via_gemfile() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "ruby_project")
    echo 'source "https://rubygems.org"' > "$project_dir/Gemfile"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "bundler" "Should detect bundler from Gemfile"
    assert_file_mapping "$result" "bundler" "Gemfile"

    cleanup_test_env
}

#==============================================================================
# Test: Java (maven) detection
#==============================================================================

test_detect_maven_via_pom_xml() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "maven_project")
    echo '<project></project>' > "$project_dir/pom.xml"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "maven" "Should detect maven from pom.xml"
    assert_file_mapping "$result" "maven" "pom.xml"

    cleanup_test_env
}

#==============================================================================
# Test: Java/Kotlin (gradle) detection
#==============================================================================

test_detect_gradle_via_build_gradle() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "gradle_project")
    echo 'plugins {}' > "$project_dir/build.gradle"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "gradle" "Should detect gradle from build.gradle"
    assert_file_mapping "$result" "gradle" "build.gradle"

    cleanup_test_env
}

test_detect_gradle_via_build_gradle_kts() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "kotlin_gradle_project")
    echo 'plugins {}' > "$project_dir/build.gradle.kts"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "gradle" "Should detect gradle from build.gradle.kts"
    assert_file_mapping "$result" "gradle" "build.gradle.kts"

    cleanup_test_env
}

test_gradle_kts_takes_precedence_over_groovy() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "gradle_both")
    echo 'plugins {}' > "$project_dir/build.gradle"
    echo 'plugins {}' > "$project_dir/build.gradle.kts"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "gradle" "Should detect gradle"
    assert_file_mapping "$result" "gradle" "build.gradle.kts" "Kotlin DSL should take precedence"

    cleanup_test_env
}

#==============================================================================
# Test: Multi-language projects
#==============================================================================

test_detect_multiple_managers_in_polyglot_project() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "polyglot_project")

    # Add multiple package manager files
    echo '{"name": "test"}' > "$project_dir/package.json"
    echo '[project]' > "$project_dir/pyproject.toml"
    echo 'module test' > "$project_dir/go.mod"

    local result
    result=$(detect_package_managers "$project_dir")
    local exit_code=$?

    assert_equals 0 "$exit_code" "Should return exit code 0"
    assert_has_manager "$result" "npm" "Should detect npm"
    assert_has_manager "$result" "pip" "Should detect pip"
    assert_has_manager "$result" "go" "Should detect go"

    local managers_count
    managers_count=$(echo "$result" | jq '.managers | length')
    assert_equals 3 "$managers_count" "Should detect exactly 3 managers"

    cleanup_test_env
}

test_detect_all_supported_managers() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "all_managers")

    # Add all supported package manager files
    echo '{"name": "test"}' > "$project_dir/package.json"
    echo '[project]' > "$project_dir/pyproject.toml"
    echo '[package]' > "$project_dir/Cargo.toml"
    echo 'module test' > "$project_dir/go.mod"
    echo '{"name": "test/test"}' > "$project_dir/composer.json"
    echo 'source "https://rubygems.org"' > "$project_dir/Gemfile"
    echo '<project></project>' > "$project_dir/pom.xml"
    echo 'plugins {}' > "$project_dir/build.gradle"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_has_manager "$result" "npm"
    assert_has_manager "$result" "pip"
    assert_has_manager "$result" "cargo"
    assert_has_manager "$result" "go"
    assert_has_manager "$result" "composer"
    assert_has_manager "$result" "bundler"
    assert_has_manager "$result" "maven"
    assert_has_manager "$result" "gradle"

    local managers_count
    managers_count=$(echo "$result" | jq '.managers | length')
    assert_equals 8 "$managers_count" "Should detect all 8 managers"

    cleanup_test_env
}

#==============================================================================
# Test: JSON output format
#==============================================================================

test_output_is_valid_json() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "json_test")
    echo '{"name": "test"}' > "$project_dir/package.json"

    local result
    result=$(detect_package_managers "$project_dir")

    if echo "$result" | jq . &>/dev/null; then
        _tf_pass "Output should be valid JSON"
    else
        _tf_fail "Output should be valid JSON" "Got: $result"
    fi

    cleanup_test_env
}

test_output_has_required_fields() {
    setup_test_env

    local project_dir
    project_dir=$(create_test_project "fields_test")
    echo '{"name": "test"}' > "$project_dir/package.json"

    local result
    result=$(detect_package_managers "$project_dir")

    assert_contains "$result" '"managers"' "Output should contain 'managers' field"
    assert_contains "$result" '"files"' "Output should contain 'files' field"

    cleanup_test_env
}

#==============================================================================
# Dependency scan contracts. Controlled commands prove status/JSON handling,
# not registry availability, installed project dependencies, or AI updates.
# These cases need no temporary files and isolate command doubles in subshells.
#==============================================================================

assert_dep_scan_result() {
    local result="$1" actual_rc="$2" expected_rc="$3" predicate="$4" message="$5"
    assert_equals "$expected_rc" "$actual_rc" "$message: exit status"
    # Stream to a concurrent reader: a here-string can block in Bash's
    # pre-exec heredoc write on this host even for a modest caller result.
    if printf '%s\n' "$result" | jq -se "length == 1 and (.[0] | $predicate)" >/dev/null; then
        _tf_pass "$message: result"
    else
        _tf_fail "$message: result" "Got: $result"
    fi
}

test_dep_scan_npm_contract() {
    (
        # Exercise the registry protocol independently of the native graph
        # reader, which is covered by the real npm transaction fixtures.
        _resolve_node_manager() { printf 'npm\tpackage.json\n'; }
        local scan_failures_before=$TF_ASSERTIONS_FAILED
        local scan_graph='{"status":"success","manager":"npm","dependencies":[]}' scan_graph_rc=0
        dep_update_npm_lock_snapshot() { printf '%s\n' "$scan_graph"; return "$scan_graph_rc"; }
        npm() {
            [[ "$PWD" == "$PROJECT_DIR" ]] || return 91
            case "${1:-}" in
                view)
                    [[ "$*" == 'view --json --workspaces=false --global=false --tag=latest -- example version' ]] || return 92
                    printf '%s' "$scan_payload"
                    return "$scan_tool_rc" ;;
                query)
                    [[ "$*" == *' --package-lock-only --ignore-scripts --workspaces=false --global=false' ]] || return 93
                    printf '%s' "$scan_comparison"
                    return "$scan_comparison_rc" ;;
                *) return 94 ;;
            esac
        }
        local scan_payload='"1.1.0"' scan_tool_rc=0 scan_comparison='[]' scan_comparison_rc=0 result rc
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.status == "ok" and .total_outdated == 0 and .failed_managers == 0' "npm empty verified graph"

        scan_graph='{"status":"success","manager":"npm","dependencies":[{"name":"example","project":".","current":"1.0.0"}]}'
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.status == "ok" and .total_outdated == 0 and .failed_managers == 0' "npm native comparison finds no newer version"

        scan_comparison='[{"name":"example","version":"1.0.0"}]'
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 1 and .results[0].outdated[0] == {name:"example",project:".",current:"1.0.0",latest:"1.1.0"}' "npm registry update retains locked current version"

        scan_graph='{"status":"success","manager":"npm","dependencies":[{"name":"example","project":"packages/a","current":"1.0.0"},{"name":"example","project":"packages/b","current":"1.0.0"}]}'
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 2 and [.results[0].outdated[].project] == ["packages/a","packages/b"] and all(.results[0].outdated[]; .current == "1.0.0")' "npm workspace identities survive shared registry comparison"

        local bad_payload
        for bad_payload in '' '{' '[]' '{} {}' '"1.1.0" "1.2.0"' \
            '{"error":{"code":"E403","summary":"registry refused"}}' 'null' '"MISSING"' '"1"'; do
            scan_payload="$bad_payload"
            result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 \
                '.status == "error" and .failed_managers == 1 and .results[0].error_code == "invalid_output"' \
                "npm refuses invalid registry payload $bad_payload"
        done
        scan_payload='"1.1.0"' scan_tool_rc=1
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "command_failed"' "npm registry exit 1 is an incomplete scan"

        scan_tool_rc=2
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "command_failed"' "npm partial registry output with command failure"
        scan_tool_rc=0 scan_comparison_rc=42
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "command_failed"' "npm failed native version comparison"
        scan_comparison_rc=0
        for bad_payload in '' '{}' '[] []' '[{"name":"another","version":"1.0.0"}]' '[{"name":"example","version":null}]'; do
            scan_comparison="$bad_payload"
            result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 \
                '.results[0].error_code == "invalid_output"' "npm refuses malformed native comparison $bad_payload"
        done
        scan_graph_rc=3
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "unsupported_scan"' "npm failed native inventory is not a current project"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
}

test_dep_scan_other_manager_contracts() {
    (
        setup_test_env
        printf 'module example/main\n' > "$TEMP_DIR/go.mod"
        local scan_failures_before=$TF_ASSERTIONS_FAILED
        cargo-outdated() { return 0; }
        cargo() { printf '%s' "$scan_payload"; return "$scan_tool_rc"; }
        go() {
            [[ "$*" != 'env GOWORK' ]] || return 0
            printf '%s' "$scan_payload"; return "$scan_tool_rc"
        }
        composer() { printf '%s' "$scan_payload"; return "$scan_tool_rc"; }
        # Also contain historical adapters when running these same controls
        # against a prior ru revision. They must never reach a real tool.
        npm() { return 42; }
        pip() { return 42; }
        bundle() { return 42; }
        mvn() { return 42; }
        local scan_payload scan_tool_rc=0 result rc manager
        for manager in cargo go composer; do
            case "$manager" in
                cargo) scan_payload='{"crate_name":"app","dependencies":[{"name":"example","project":"1.0.0","compat":"1.1.0","latest":"1.1.0","kind":"Normal","platform":null}]}' ;;
                go) scan_payload=$'{"Path":"example/main","Main":true}\n{"Path":"example/dep","Version":"v1.0.0","Update":{"Version":"v1.1.0"}}' ;;
                composer) scan_payload='{"locked":[{"name":"example/pkg","version":"1.0.0","latest":"1.1.0","direct-dependency":true}]}' ;;
            esac
            scan_tool_rc=0
            result=$(check_outdated_deps "$TEMP_DIR" "$manager"); rc=$?
            assert_dep_scan_result "$result" "$rc" 0 \
                '.status == "ok" and .total_outdated == 1' "$manager valid outdated"
            scan_tool_rc=42
            result=$(check_outdated_deps "$TEMP_DIR" "$manager"); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 \
                '.results[0].error_code == "command_failed"' "$manager partial output refused"
            scan_tool_rc=0 scan_payload='{}'
            result=$(check_outdated_deps "$TEMP_DIR" "$manager"); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 \
                '.results[0].error_code == "invalid_output"' "$manager wrong schema refused"
            case "$manager" in
                cargo) scan_payload='{"crate_name":"app","dependencies":[]}' ;;
                go) scan_payload='{"Path":"example/main","Main":true}' ;;
                composer) scan_payload='{"locked":[]}' ;;
            esac
            result=$(check_outdated_deps "$TEMP_DIR" "$manager"); rc=$?
            assert_dep_scan_result "$result" "$rc" 1 \
                '.status == "ok" and .total_outdated == 0' "$manager valid current"
        done
        scan_payload='{"Path":"example/dep","Version":"v1.0.0","Error":{"Err":"registry unavailable"}}'
        result=$(check_outdated_deps "$TEMP_DIR" go); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "invalid_output"' "Go embedded registry error"

        for manager in pip pipenv yarn bundler maven gradle unknown; do
            result=$(check_outdated_deps "$PROJECT_DIR" "$manager"); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 \
                '.status == "error" and .failed_managers == 1 and (.results[0].error | length > 0)' \
                "$manager is an explicit limitation"
        done
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
}

test_dep_scan_go_direct_requirements() {
    (
        setup_test_env
        local before=$TF_ASSERTIONS_FAILED project="$TEMP_DIR/go-project" result rc bad
        git init -q "$project" || return 1
        printf 'module example.test/app\n\ngo 1.24\n' > "$project/go.mod"
        printf 'package app\n' > "$project/app_test.go"
        local main='{"Path":"example.test/app","Main":true}'
        local direct='{"Path":"example.test/direct","Version":"v1.0.0","Update":{"Version":"v1.1.0"}}'
        local explicit_direct='{"Path":"example.test/explicit","Version":"v1.0.0","Main":false,"Indirect":false,"Update":{"Version":"v1.1.0"}}'
        local indirect='{"Path":"example.test/indirect","Version":"v1.0.0","Indirect":true,"Update":{"Version":"v1.1.0"}}'
        local replaced='{"Path":"example.test/replaced","Version":"v1.0.0","Replace":{"Path":"../replacement"},"Update":{"Version":"v1.1.0"}}'
        local scan_payload scan_tool_rc=0 JSON_OUTPUT=true
        local ARGS=(--major --no-push "--repo=$project")
        ntm() { return 98; }
        claude() { return 98; }
        scan_payload=$(printf '%s\n' "$main" "$direct" "$indirect" "$replaced" "$explicit_direct")
        go() {
            [[ "$*" != 'env GOWORK' ]] || return 0
            [[ "$PWD" == "$project" && "$1" == list && "$2" == -mod=readonly &&
               "$3" == -modfile=*/scan.mod && "${*:4}" == '-m -u -json all' &&
               "$GOWORK" == off && "$GOFLAGS" == -mod=readonly && "$GOTOOLCHAIN" == local ]] || return 91
            local modfile=${3#-modfile=}
            cmp -s "$modfile" "$project/go.mod" || return 91
            [[ ! -f "$project/go.sum" ]] || cmp -s "${modfile%.mod}.sum" "$project/go.sum" || return 91
            printf 'scan checksum\n' > "${modfile%.mod}.sum" || return 91
            printf '%s\n' "$scan_payload"
            return "$scan_tool_rc"
        }
        run_dep_update_transactions() {
            printf 'transaction\n' >> "$TEMP_DIR/transactions"
            jq -cn --arg repo "$1" --arg command "$3" --argjson plan "$2" \
                '{repo:$repo,status:"failed",exit_code:2,deps_updated:0,dependencies:[],
                  error:"Controlled transaction boundary",observed_plan:$plan,observed_command:$command}'
            return 2
        }
        : > "$TEMP_DIR/transactions"

        result=$(GOFLAGS="-modfile=$TEMP_DIR/foreign.mod" check_outdated_deps "$project" go); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 2 and [.results[0].outdated[].name] == ["example.test/direct","example.test/explicit"]' \
            'Go plans only direct unreplaced requirements'
        assert_file_not_exists "$project/go.sum" 'Go checksum writes stay outside the scanned project'
        printf 'existing checksum\n' > "$project/go.sum"
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command == "go test ./..." and
             [.results[0].observed_plan.results[0].outdated[].name] == ["example.test/direct","example.test/explicit"]' \
            'Go caller sends only owned requirements to the transaction boundary'
        assert_equals transaction "$(cat "$TEMP_DIR/transactions")" 'Mixed Go graph starts one transaction'

        : > "$TEMP_DIR/transactions"
        scan_payload=$(printf '%s\n' "$main" "$indirect" "$replaced")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.failed == 0 and .processed == 0 and .skipped == 1 and .results[0].reason == "no outdated dependencies"' \
            'Transitive or replaced Go updates do not schedule direct dependency work'
        assert_equals '' "$(cat "$TEMP_DIR/transactions")" 'No agent transaction for out-of-scope Go graph'

        for bad in \
            '{"Path":"example.test/indirect","Indirect":true,"Error":{"Err":"registry unavailable"}}' \
            '{"Path":"example.test/indirect","Indirect":true,"Update":{"Error":{"Err":"registry unavailable"}}}' \
            '{"Path":"example.test/indirect","Indirect":"true","Version":"v1.0.0","Update":{"Version":"v1.1.0"}}' \
            '{"Path":"example.test/replaced","Replace":{"Path":"../replacement","Error":{"Err":"missing module"}}}' \
            '{"Path":"example.test/replaced","Replace":{"Path":"example.test/fork","Update":{"Error":{"Err":"registry unavailable"}}}}' \
            '{"Path":"example.test/indirect","Indirect":true,"Update":{"Version":null}}'; do
            scan_payload=$(printf '%s\n' "$main" "$direct" "$bad")
            result=$(cmd_dep_update); rc=$?
            assert_dep_scan_result "$result" "$rc" 1 \
                '.failed == 1 and .processed == 0 and .results[0].scan.results[0].error_code == "invalid_output"' \
                'Go filtering cannot hide a malformed or failed graph member'
        done
        scan_payload=$(printf '%s\n' "$main" "$direct" "$indirect")
        scan_tool_rc=42
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .processed == 0 and .results[0].scan.results[0].error_code == "command_failed"' \
            'A failed Go scan cannot schedule its partial direct results'
        assert_equals '' "$(cat "$TEMP_DIR/transactions")" 'Invalid Go scans never reach transaction setup'
        assert_equals 'existing checksum' "$(cat "$project/go.sum")" 'Successful and failed scans preserve the original checksums'
        printf 'go 1.24\nuse ./go-project\n' > "$TEMP_DIR/go.work"
        result=$(GOWORK=off cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].scan.results[0].error_code == "unsupported_scan"' \
            'Go discovery refuses an enclosing physical workspace even with GOWORK disabled'
        assert_equals '' "$(cat "$TEMP_DIR/transactions")" 'Workspace discovery never schedules a transaction'
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

go_workspace_discovery_fixture() {
    local repo="$1" proxy="$2" name version versions
    mkdir -p "$repo/alpha" "$repo/nested/beta space" "$proxy"
    git init -q "$repo" || return 1
    printf 'go 1.20\nuse (\n ./alpha\n "./nested/beta space"\n)\n' > "$repo/go.work"
    printf 'module example.test/alpha\n\ngo 1.20\nrequire (\n example.test/shared v1.0.0\n example.test/side v1.0.0\n example.test/beta v0.0.0\n)\n' > "$repo/alpha/go.mod"
    printf 'module example.test/beta\n\ngo 1.20\nrequire example.test/shared v1.1.0\n' > "$repo/nested/beta space/go.mod"
    git -C "$repo" add go.work alpha/go.mod 'nested/beta space/go.mod' || return 1
    for name in shared side indirect beta; do
        mkdir -p "$proxy/example.test/$name/@v"
        versions='v1.0.0'
        [[ "$name" != shared ]] || versions=$'v1.0.0\nv1.1.0\nv1.2.0'
        [[ "$name" != indirect ]] || versions=$'v1.0.0\nv1.2.0'
        [[ "$name" != beta ]] || versions=v0.0.0
        printf '%s\n' "$versions" > "$proxy/example.test/$name/@v/list"
        while IFS= read -r version; do
            printf 'module example.test/%s\n\ngo 1.20\n' "$name" > "$proxy/example.test/$name/@v/$version.mod"
            [[ "$name" != shared ]] || printf 'require example.test/indirect v1.0.0\n' >> "$proxy/example.test/$name/@v/$version.mod"
            printf '{"Version":"%s","Time":"2024-01-01T00:00:00Z"}\n' "$version" > "$proxy/example.test/$name/@v/$version.info"
        done < <(printf '%s\n' "$versions")
    done
}

test_dep_scan_native_go_workspace() {
    if ! command -v go >/dev/null 2>&1 || [[ "$(GOTOOLCHAIN=local go version 2>/dev/null)" != 'go version go1.'* ]]; then
        skip_test 'The native Go toolchain is required for workspace discovery'
        return 0
    fi
    (
        setup_test_env
        local before=$TF_ASSERTIONS_FAILED repo="$TEMP_DIR/workspace" proxy="$TEMP_DIR/proxy" inputs result rc original
        local GOENV=off GOPROXY="file://$proxy" GOSUMDB=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on
        local GOMODCACHE="$TEMP_DIR/modules" GOCACHE="$TEMP_DIR/build-cache"
        export GOENV GOPROXY GOSUMDB GOTOOLCHAIN GOFLAGS GO111MODULE GOMODCACHE GOCACHE
        unset GOWORK
        go_workspace_discovery_fixture "$repo" "$proxy" || return 1
        original=$(git -C "$repo" diff --cached --binary)
        inputs=$(dep_update_go_workspace_inputs "$repo"); rc=$?
        assert_equals 0 "$rc" 'Native workspace inputs accept two owned tracked members'
        assert_equals '["alpha","nested/beta space"]' "$(jq -c '[.members[].project]' <<< "$inputs")" 'Workspace inputs preserve paths with spaces'
        assert_equals '[null,null,null]' "$(jq -c '[.file_hashes["go.work.sum"],.file_hashes["alpha/go.sum"],.file_hashes["nested/beta space/go.sum"]]' <<< "$inputs")" 'Missing checksum files are retained as explicit inputs'
        result=$(_dep_scan_go_workspace "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.manager == "go" and .status == "ok" and .outdated == [{name:"example.test/shared",current:"v1.1.0",latest:"v1.2.0",workspace:true,projects:["alpha","nested/beta space"]}]' \
            'Native workspace discovery groups the direct shared module at its actual selected version'
        assert_equals "$original" "$(git -C "$repo" diff --cached --binary)" 'Workspace discovery leaves the caller index unchanged'
        assert_equals '' "$(git -C "$repo" diff --name-only)" 'Workspace discovery leaves tracked source bytes unchanged'
        assert_equals '' "$(git -C "$repo" ls-files --others --exclude-standard)" 'Native checksum additions stay in the private workspace'
        result=$(GOWORK="$repo/go.work" _dep_scan_go_workspace "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 '.outdated | length == 1' 'An explicit matching workspace remains supported'
        printf '// Concurrent workspace edit\n' >> "$repo/go.work"
        mkdir "$TEMP_DIR/copy"
        rc=0; dep_update_go_workspace_copy "$repo" "$inputs" "$TEMP_DIR/copy" || rc=$?
        assert_not_equals 0 "$rc" 'A captured workspace cannot be copied after its source bytes change'
        printf 'module example.test/root\n\ngo 1.20\n' > "$repo/go.mod"
        git -C "$repo" add go.mod || return 1
        GOWORK="$repo/go.work" go work edit -use=. "$repo/go.work" || return 1
        inputs=$(dep_update_go_workspace_inputs "$repo"); rc=$?
        assert_equals 0 "$rc" 'A tracked root module is supported when explicitly included in the workspace'
        assert_equals true "$(jq 'any(.members[]; .project == "." and .module == "example.test/root" and .manifest_path == "go.mod")' <<< "$inputs")" 'Root member identity is recorded explicitly'
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

test_dep_go_workspace_input_boundaries() {
    if ! command -v go >/dev/null 2>&1 || [[ "$(GOTOOLCHAIN=local go version 2>/dev/null)" != 'go version go1.'* ]]; then
        skip_test 'The native Go toolchain is required for workspace input validation'
        return 0
    fi
    (
        setup_test_env
        local before=$TF_ASSERTIONS_FAILED repo proxy result rc variation selected
        local GOENV=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on
        local GOMODCACHE="$TEMP_DIR/modules" GOCACHE="$TEMP_DIR/build-cache"
        export GOENV GOTOOLCHAIN GOFLAGS GO111MODULE GOMODCACHE GOCACHE
        unset GOWORK
        for variation in disabled foreign untracked member_untracked external symlink duplicate_module duplicate_member root_outside \
            workspace_replace member_replace vendor member_vendor nested_workspace parent_workspace untracked_sum missing_tracked_sum; do
            repo="$TEMP_DIR/$variation/workspace"; proxy="$TEMP_DIR/$variation/proxy"; selected=''
            go_workspace_discovery_fixture "$repo" "$proxy" || return 1
            case "$variation" in
                disabled) selected=off ;;
                foreign) selected="$TEMP_DIR/foreign.work" ;;
                untracked) git -C "$repo" rm --cached -q -- go.work || return 1 ;;
                member_untracked) git -C "$repo" rm --cached -q -- alpha/go.mod || return 1 ;;
                external)
                    mkdir "$TEMP_DIR/$variation/outside"
                    printf 'module example.test/outside\n\ngo 1.20\n' > "$TEMP_DIR/$variation/outside/go.mod"
                    printf 'go 1.20\nuse ../outside\n' > "$repo/go.work"
                    ;;
                symlink)
                    mv "$repo/alpha" "$repo/alpha-original" || return 1
                    ln -s alpha-original "$repo/alpha" || return 1
                    ;;
                duplicate_module) printf 'module example.test/alpha\n\ngo 1.20\n' > "$repo/nested/beta space/go.mod" ;;
                duplicate_member) printf '\nuse alpha\n' >> "$repo/go.work" ;;
                root_outside)
                    printf 'module example.test/root\n\ngo 1.20\n' > "$repo/go.mod"
                    git -C "$repo" add go.mod || return 1
                    ;;
                workspace_replace) printf '\nreplace example.test/side => ./alpha\n' >> "$repo/go.work" ;;
                member_replace) printf '\nreplace example.test/shared => ./local\n' >> "$repo/alpha/go.mod" ;;
                vendor) mkdir "$repo/vendor" ;;
                member_vendor) mkdir "$repo/alpha/vendor" ;;
                nested_workspace) printf 'go 1.20\nuse .\n' > "$repo/alpha/go.work" ;;
                parent_workspace) printf 'go 1.20\nuse ./workspace/alpha\n' > "$TEMP_DIR/$variation/go.work" ;;
                untracked_sum) printf 'A candidate checksum input\n' > "$repo/alpha/go.sum" ;;
                missing_tracked_sum)
                    printf 'A tracked checksum input\n' > "$repo/alpha/go.sum"
                    git -C "$repo" add alpha/go.sum || return 1
                    mv "$repo/alpha/go.sum" "$TEMP_DIR/$variation/retained-go.sum" || return 1
                    ;;
            esac
            rc=0; result=$(GOWORK="$selected" dep_update_go_workspace_inputs "$repo") || rc=$?
            assert_not_equals 0 "$rc" "Workspace inputs refuse $variation"
            assert_equals '' "$result" "Rejected $variation inputs provide no usable workspace snapshot"
            if [[ "$variation" == untracked_sum ]]; then
                rc=0; result=$(GOWORK='' dep_update_go_workspace_inputs "$repo" false) || rc=$?
                assert_equals 0 "$rc" 'An owned candidate may inspect newly generated regular checksums'
                assert_equals true "$(jq '.file_hashes["alpha/go.sum"] != null' <<< "$result")" 'New candidate checksums are hashed, not omitted'
            fi
        done
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

test_dep_go_workspace_graph_failures() {
    if ! command -v go >/dev/null 2>&1 || [[ "$(GOTOOLCHAIN=local go version 2>/dev/null)" != 'go version go1.'* ]]; then
        skip_test 'The native Go toolchain is required for workspace graph validation'
        return 0
    fi
    (
        setup_test_env
        local before=$TF_ASSERTIONS_FAILED repo="$TEMP_DIR/workspace" proxy="$TEMP_DIR/proxy" result rc variation graph code
        local GOENV=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on GOPROXY=off GOSUMDB=off
        local GOMODCACHE="$TEMP_DIR/modules" GOCACHE="$TEMP_DIR/build-cache"
        local GO_WORKSPACE_GRAPH GO_WORKSPACE_RETURN=0
        export GOENV GOTOOLCHAIN GOFLAGS GO111MODULE GOPROXY GOSUMDB GOMODCACHE GOCACHE
        unset GOWORK
        go_workspace_discovery_fixture "$repo" "$proxy" || return 1
        graph='[{"Path":"example.test/alpha","Main":true},{"Path":"example.test/beta","Main":true},
            {"Path":"example.test/shared","Version":"v1.1.0","Update":{"Path":"example.test/shared","Version":"v1.2.0"}},
            {"Path":"example.test/side","Version":"v1.0.0"},
            {"Path":"example.test/indirect","Version":"v1.0.0","Indirect":true,"Update":{"Path":"example.test/indirect","Version":"v1.2.0"}}]'
        go() {
            if [[ "$1" == list ]]; then
                printf '%s\n' "$GO_WORKSPACE_GRAPH" | jq -c '.[]'
                return "$GO_WORKSPACE_RETURN"
            fi
            command go "$@"
        }
        for variation in indirect_error indirect_update_error missing_main missing_direct duplicate replacement wrong_update incomplete_exit; do
            GO_WORKSPACE_RETURN=0; code=invalid_output
            case "$variation" in
                indirect_error) GO_WORKSPACE_GRAPH=$(jq '.[4].Error={Err:"registry failure"}' <<< "$graph") ;;
                indirect_update_error) GO_WORKSPACE_GRAPH=$(jq '.[4].Update.Error={Err:"update failure"}' <<< "$graph") ;;
                missing_main) GO_WORKSPACE_GRAPH=$(jq 'map(select(.Path!="example.test/beta"))' <<< "$graph") ;;
                missing_direct) GO_WORKSPACE_GRAPH=$(jq 'map(select(.Path!="example.test/side"))' <<< "$graph") ;;
                duplicate) GO_WORKSPACE_GRAPH=$(jq '. + [.[2]]' <<< "$graph") ;;
                replacement) GO_WORKSPACE_GRAPH=$(jq '.[2].Replace={Path:"../outside"}' <<< "$graph") ;;
                wrong_update) GO_WORKSPACE_GRAPH=$(jq '.[2].Update.Path="example.test/other"' <<< "$graph") ;;
                incomplete_exit) GO_WORKSPACE_GRAPH=$graph; GO_WORKSPACE_RETURN=42; code=command_failed ;;
            esac
            rc=0; result=$(_dep_scan_go_workspace "$repo") || rc=$?
            assert_dep_scan_result "$result" "$rc" 3 \
                ".manager==\"go\" and .status==\"error\" and .error_code==\"$code\" and .outdated==[]" \
                "Workspace graph failure $variation cannot authorize partial work"
        done
        assert_equals '' "$(git -C "$repo" diff --name-only)" 'Failed graph readers preserve tracked workspace inputs'
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

test_dep_scan_composer_locked_direct_requirements() {
    (
        setup_test_env
        local before=$TF_ASSERTIONS_FAILED project="$TEMP_DIR/composer-project" result rc bad
        mkdir -p "$project/vendor/composer"
        git init -q "$project" || return 1
        printf '%s\n' '{"require":{"example/runtime":"^1.0"},"require-dev":{"example/testing":"^1.0"},"scripts":{"test":"php tests.php"}}' > "$project/composer.json"
        printf '%s\n' '{"packages":[{"name":"example/runtime","version":"1.0.0"}],"packages-dev":[{"name":"example/testing","version":"1.0.0"}]}' > "$project/composer.lock"
        printf '%s\n' '{"packages":[{"name":"example/runtime","version":"0.9.0"},{"name":"example/transitive","version":"1.0.0"}]}' > "$project/vendor/composer/installed.json"
        local scan_payload='{"locked":[{"name":"example/runtime","version":"1.0.0","latest":"1.1.0","direct-dependency":true},{"name":"example/testing","version":"1.0.0","latest":"1.1.0","direct-dependency":true}]}'
        local scan_tool_rc=0 JSON_OUTPUT=true COMPOSER=unrelated.json
        local ARGS=(--major --no-push "--repo=$project")
        ntm() { return 98; }
        claude() { return 98; }
        composer() {
            [[ "$PWD" == "$project" ]] || return 91
            printf '%s\n' "$COMPOSER:$*" >> "$TEMP_DIR/composer.calls"
            if [[ "$COMPOSER" != composer.json || "$*" != '--no-interaction --no-plugins --no-scripts outdated --direct --locked --format=json' ]]; then
                # This models the old installed/all-dependency query; its
                # versions and transitive package cannot authorize a lock update.
                printf '%s\n' '{"installed":[{"name":"example/runtime","version":"0.9.0","latest":"1.1.0"},{"name":"example/transitive","version":"1.0.0","latest":"1.1.0","direct-dependency":false}]}'
                return 0
            fi
            printf '%s\n' "$scan_payload"
            return "$scan_tool_rc"
        }
        run_dep_update_transactions() {
            printf 'transaction\n' >> "$TEMP_DIR/transactions"
            jq -cn --arg repo "$1" --arg command "$3" --argjson plan "$2" \
                '{repo:$repo,status:"failed",exit_code:2,deps_updated:0,dependencies:[],
                  error:"Controlled transaction boundary",observed_plan:$plan,observed_command:$command}'
            return 2
        }
        : > "$TEMP_DIR/transactions"
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command == "composer test" and .results[0].observed_plan.total_outdated == 2 and
             [.results[0].observed_plan.results[0].outdated[] | {name,current}] ==
             [{name:"example/runtime",current:"1.0.0"},{name:"example/testing",current:"1.0.0"}]' \
            'Composer caller plans runtime and development updates from the owned lock'
        assert_equals transaction "$(cat "$TEMP_DIR/transactions")" 'Direct locked Composer requests reach one transaction'
        assert_equals 'composer.json:--no-interaction --no-plugins --no-scripts outdated --direct --locked --format=json' \
            "$(cat "$TEMP_DIR/composer.calls")" 'Composer discovery selects direct locked dependencies without plugins or scripts'
        assert_equals unrelated.json "$COMPOSER" 'Composer scan does not alter the caller environment'

        : > "$TEMP_DIR/transactions"
        scan_payload='{"locked":[]}'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.failed == 0 and .processed == 0 and .skipped == 1' \
            'Current Composer direct locks skip work despite stale vendor packages'
        assert_equals '' "$(cat "$TEMP_DIR/transactions")" 'No agent transaction for current locked Composer dependencies'
        scan_payload='[]'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.failed == 0 and .processed == 0 and .skipped == 1' \
            'Native empty Composer package collection has no direct update work'
        for bad in \
            '{"installed":[]}' \
            '{"locked":[{"name":"example/transitive","version":"1.0.0","latest":"1.1.0","direct-dependency":false}]}' \
            '{"locked":[{"name":"example/runtime","version":"1.0.0","latest":"1.1.0","direct-dependency":"true"}]}' \
            '{"locked":[{"name":"example/runtime","version":null,"latest":"1.1.0"}]}' \
            '{"locked":[],"error":"registry unavailable"}' \
            '{"locked":[]} {"locked":[]}'; do
            scan_payload="$bad"
            result=$(cmd_dep_update); rc=$?
            assert_dep_scan_result "$result" "$rc" 1 \
                '.failed == 1 and .processed == 0 and .results[0].scan.results[0].error_code == "invalid_output"' \
                'Composer refuses installed, transitive, malformed or failed locked evidence'
        done
        scan_payload='{"locked":[]}' scan_tool_rc=42
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .processed == 0 and .results[0].scan.results[0].error_code == "command_failed"' \
            'A failed Composer scan cannot claim current locks'
        assert_equals '' "$(cat "$TEMP_DIR/transactions")" 'Invalid Composer scans never reach transaction setup'
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

test_dep_scan_yarn_classic() {
    (
        setup_test_env
        TEMP_DIR=$(cd "$TEMP_DIR" && pwd -P)
        local before=$TF_ASSERTIONS_FAILED project="$TEMP_DIR/classic" result rc
        git init -q "$project" || return 1
        printf '%s\n' '{"packageManager":"yarn@1.22.22","devDependencies":{"example":"^1.0.0"}}' > "$project/package.json"
        printf '# yarn lockfile v1\n' > "$project/yarn.lock"
        local table='{"type":"table","data":{"head":["Package","Current","Wanted","Latest","Package Type","URL"],"body":[["example","1.0.0","1.1.0","2.0.0","devDependencies",""]]}}'
        local yarn_output="$table" yarn_rc=1 yarn_version=1.22.22
        yarn() {
            [[ "$PWD" == "$project" ]] || return 99
            if [[ "$1" == --version ]]; then printf '%s\n' "$yarn_version"; return; fi
            [[ "$*" == 'outdated --json --non-interactive --no-progress --production=false' ]] || return 99
            printf '%s' "$yarn_output"
            return "$yarn_rc"
        }
        local JSON_OUTPUT=true ARGS=(--dry-run --major "--repo=$project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 '.results[0].outdated.results[0].outdated == [{name:"example",current:"1.0.0",wanted:"1.1.0",latest:"2.0.0",dependencyType:"devDependencies"}]' "Classic preview uses the project lock and manifest"
        yarn_rc=0 yarn_output=''
        result=$(check_outdated_deps "$project" yarn); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 '.total_outdated == 0 and .status == "ok"' "Classic has empty stdout for current dependencies"
        yarn_rc=1
        result=$(check_outdated_deps "$project" yarn); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.failed_managers == 1' "Failed Classic command without a table"
        yarn_output=${table/example/unowned}
        result=$(check_outdated_deps "$project" yarn); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.failed_managers == 1' "Classic table must belong to the declared project"
        yarn_output="$table" yarn_rc=2
        result=$(check_outdated_deps "$project" yarn); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "command_failed"' "Classic failure with partial output"
        yarn_version=4.0.0
        result=$(check_outdated_deps "$project" yarn); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "unsupported_scan"' "Modern Yarn cannot interpret a Classic lock"
        yarn_version=1.22.22 yarn_rc=0 yarn_output=''
        printf '%s\n' '{"private":true,"workspaces":["classic"]}' > "$TEMP_DIR/package.json"
        result=$(check_outdated_deps "$project" yarn); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "unsupported_scan"' "An enclosing workspace cannot supply the scan"
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

test_dep_scan_pnpm_workspace() {
    (
        local before=$TF_ASSERTIONS_FAILED result rc
        setup_test_env
        TEMP_DIR=$(cd "$TEMP_DIR" && pwd -P)
        ntm() { return 98; }
        claude() { return 98; }
        run_dep_update_transactions() { touch "$TEMP_DIR/transaction.called"; return 98; }
        local root="$TEMP_DIR/workspace" child="$TEMP_DIR/workspace/packages/member with spaces"
        mkdir -p "$child"
        git init -q "$root" || return 1
        printf '{}\n' > "$root/package.json"
        printf '{}\n' > "$child/package.json"
        touch "$root/pnpm-workspace.yaml"
        local member_payload='{"lib":{"wanted":"2.0.0","latest":"3.1.0","dependencyType":"devDependencies"}}'
        local member_rc=1
        pnpm() {
            case "$*" in
                'list --recursive --depth=-1 --json') jq -cn --arg p "$child" --arg r "$root" 'if $ENV.RU_PNPM_LIST_ROOT then [{path:$r},{path:$p}] else [{path:$p}] end' ;;
                'outdated --format json')
                    if [[ "$PWD" == "$root" ]]; then
                        printf '%s\n' '{"lib":{"current":"1.0.0","wanted":"1.0.0","latest":"1.1.0","dependencyType":"dependencies"}}'
                        return 1
                    fi
                    [[ "$PWD" == "$child" ]] || return 22
                    printf '%s\n' "$member_payload"
                    return "$member_rc"
                    ;;
                *) return 22 ;;
            esac
        }
        local JSON_OUTPUT=true ARGS=(--dry-run --major "--repo=$root")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.processed == 1 and (.results[0].outdated.results[0].outdated |
                length == 2 and .[0].project == "." and .[1].project == "packages/member with spaces"
                and .[1].current == "MISSING" and .[1].wanted == "2.0.0")' "pnpm retains root and workspace versions of the same dependency"
        ARGS=(--dry-run "--repo=$root")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.results[0].outdated.total_outdated == 1 and .results[0].outdated.results[0].outdated[0].project == "."' \
            "pnpm filters major changes using locked version for a missing install"
        ARGS=("--repo=$root")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].error_code == "test_command_unavailable" and .results[0].test_detection_exit == 1' \
            "pnpm apply requires tracked manifests and usable tests"
        assert_equals false "$(test -e "$TEMP_DIR/transaction.called" && echo true || echo false)" \
            "pnpm fixture without tracked test inputs cannot start a transaction"
        member_rc=9
        result=$(check_outdated_deps "$root" pnpm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.total_outdated == 0 and .results[0].error_code == "command_failed"' \
            "a failed workspace package invalidates partial pnpm results"
        for member_payload in '{}' '{"lib":{"wanted":"1","dependencyType":"dependencies"}}' '[]' '{} {}'; do
            member_rc=1
            result=$(check_outdated_deps "$root" pnpm); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 '.total_outdated == 0 and .failed_managers == 1' "pnpm refuses invalid result $member_payload"
        done
        member_payload='{}' member_rc=0
        result=$(check_outdated_deps "$root" pnpm); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 '.total_outdated == 1' "a current workspace member contributes no rows"
        rm "$root/package.json"
        export RU_PNPM_LIST_ROOT=1
        result=$(check_outdated_deps "$root" pnpm); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 '.failed_managers == 0 and .total_outdated == 0' "pnpm checks members under a manifest-less workspace root"
        touch "$child/yarn.lock"
        result=$(check_outdated_deps "$root" pnpm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "manager_mismatch"' "pnpm refuses conflicting workspace ownership"
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

# The legacy RubyGems index is a native file:// registry, so discovery never
# depends on public registry timing or packages installed in the developer bundle.
test_dep_discovery_native_bundler() {
    if ! command -v bundle >/dev/null || ! ruby -rbundler -rrubygems/package -e "" 2>/dev/null; then
        skip_test "Ruby and Bundler are required for the native registry fixture"
        return 0
    fi
    local root project registry result rc before failures_before=$TF_ASSERTIONS_FAILED
    root=$(mktemp -d) || return 1
    project="$root/project"; registry="$root/registry"
    mkdir -p "$project" "$registry" || return 1
    ruby "$SCRIPT_DIR/fixtures/bundler_registry.rb" "$registry" current > "$root/index.log" || return 1
    printf 'source "file://%s/"\ngem "ru-app", "< 2", require: false\ngroup :test do\n  gem "ru-development"\nend\n' \
        "$registry" > "$project/Gemfile"
    (cd "$project" && BUNDLE_GEMFILE="$project/Gemfile" bundle lock) > "$root/lock.log" 2>&1 || { cat "$root/lock.log" >&2; return 1; }
    git -C "$project" init -q && git -C "$project" add Gemfile Gemfile.lock &&
        git -C "$project" -c user.name=Test -c user.email=test@example.invalid commit -qm baseline || return 1
    before=$(git -C "$project" write-tree) || return 1
    rc=0; result=$(CI=true RU_CHECK_UPDATES=false "$PROJECT_DIR/ru" dep-update "--repo=$project" --dry-run --json) || rc=$?
    assert_dep_scan_result "$result" "$rc" 0 '.data.skipped == 1 and .data.failed == 0' "Locked Bundler project is current"
    ruby "$SCRIPT_DIR/fixtures/bundler_registry.rb" "$registry" outdated >> "$root/index.log" || return 1
    rc=0; result=$(CI=true RU_CHECK_UPDATES=false "$PROJECT_DIR/ru" dep-update "--repo=$project" --manager=bundler --dry-run --json) || rc=$?
    assert_dep_scan_result "$result" "$rc" 0 '.data.results[0].outdated | .total_outdated == 1 and
        .results[0].outdated == [{name:"ru-app",current:"1.0",latest:"1.5",major_update:false}]' "Bundler selects compatible direct non-major updates"
    rc=0; result=$(CI=true RU_CHECK_UPDATES=false "$PROJECT_DIR/ru" dep-update "--repo=$project" --major --dry-run --json) || rc=$?
    assert_dep_scan_result "$result" "$rc" 0 '.data.results[0].outdated | .total_outdated == 2 and
        any(.results[0].outdated[]; .name=="ru-development" and .latest=="2.0" and .major_update)' "Development gem and Ruby major versions are supported"
    assert_equals "$before" "$(git -C "$project" write-tree)" "Bundler preview preserves the index"
    mkdir "$root/providers" || return 1
    local provider
    for provider in ntm claude; do
        printf '#!/bin/sh\ntouch "%s"\nexit 94\n' "$root/started" > "$root/providers/$provider"
        chmod +x "$root/providers/$provider" || return 1
    done
    assert_equals "" "$(git -C "$project" status --porcelain --untracked-files=all)" "Bundler preview leaves the checkout untouched"
    mkdir -p "$project/.bundle" || return 1
    printf '%s\n' 'BUNDLE_WITHOUT: development' > "$project/.bundle/config"
    rc=0; result=$(PATH="$root/providers:$PATH" CI=true RU_CHECK_UPDATES=false "$PROJECT_DIR/ru" dep-update \
        "--repo=$project" --manager=bundler --no-push --test-cmd=false --json) || rc=$?
    assert_dep_scan_result "$result" "$rc" 1 '.data.results[0].scan.results[0].error_code == "unsupported_scan"' \
        "A project Bundler override refuses an update before provider execution"
    assert_file_not_exists "$root/started" "An unsupported bundle configuration never launches a provider"
    mv "$project/.bundle/config" "$root/original-bundle-config" || return 1
    printf 'gem "ru-added"\n' >> "$project/Gemfile"
    rc=0; result=$(CI=true RU_CHECK_UPDATES=false "$PROJECT_DIR/ru" dep-update "--repo=$project" --dry-run --json) || rc=$?
    assert_dep_scan_result "$result" "$rc" 1 '.data.results[0].scan.results[0].error_code == "unsupported_scan"' "A stale Gemfile.lock fails the scan"
    printf 'File.write("%s", "executed")\n' "$root/executed" >> "$project/Gemfile"
    rc=0; result=$(CI=true RU_CHECK_UPDATES=false "$PROJECT_DIR/ru" dep-update "--repo=$project" --dry-run --json) || rc=$?
    assert_dep_scan_result "$result" "$rc" 1 '.data.results[0].scan.results[0].error_code == "unsupported_scan"' "Executable Gemfiles need project-specific discovery"
    assert_file_not_exists "$root/executed" "Discovery never executes an unsupported Gemfile"
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_scan_pip_pins() {
    if ! python3 -I -m pip index versions --help >/dev/null 2>&1; then
        skip_test "pip index versions unavailable for native offline discovery"
        return 0
    fi
    (
        local before=$TF_ASSERTIONS_FAILED repo wheels result rc
        setup_test_env
        repo=$(create_test_project python-pins)
        wheels=$(create_test_project python-index)
        # Real pip's finder only reads wheel filenames here. Disable all remote
        # indexes; a dependency outside this directory must fail the scan.
        export PIP_CONFIG_FILE=/dev/null PIP_NO_INDEX=1 PIP_FIND_LINKS="$wheels"
        touch "$wheels/ru_demo-1.2-py3-none-any.whl" "$wheels/ru_demo-1.10-py3-none-any.whl"
        touch "$wheels/other-1.0-py3-none-any.whl" "$wheels/other-2.0-py3-none-any.whl"
        printf '%s\n' '# pinned project' 'Ru.Demo==1.2 # keep this package' 'other==1.0' > "$repo/requirements.txt"
        result=$(check_outdated_deps "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 2 and (.results[0].outdated | map(select(.name == "ru-demo")) |
              . == [{name:"ru-demo",current:"1.2",latest:"1.10",major_update:false}])' "pip reads project pins and PEP 440 ordering"
        result=$(_filter_major_updates "$result"); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 1 and .results[0].outdated[0].name == "ru-demo"' "pip excludes epoch or release-major changes by default"
        printf '%s\n' 'ru-demo==1.10.0' > "$repo/requirements.txt"
        result=$(check_outdated_deps "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 '.total_outdated == 0' "PEP 440 equivalent pin is current"
        printf '%s\n' 'ru-demo==1.2' 'missing-package==1' > "$repo/requirements.txt"
        result=$(check_outdated_deps "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "command_failed" and .total_outdated == 0' "pip refuses incomplete index evidence"
        printf '%s\n' 'missing-package==1' '-r other.txt' > "$repo/requirements.txt"
        result=$(check_outdated_deps "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "unsupported_scan"' "pip validates all project inputs before index access"
        printf '%s\n' 'ru-demo==1.10' > "$repo/requirements.txt"
        result=$(PIP_NO_INDEX=0 PIP_INDEX_URL="file://$wheels/missing" check_outdated_deps "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "command_failed"' "a valid local result cannot hide a missing index"
        mkdir "$repo/.venv"
        touch "$repo/.venv/pyvenv.cfg"
        result=$(check_outdated_deps "$repo"); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "unsupported_scan"' "refuse a different interpreter from the project virtual environment"
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

test_node_manager_selection() {
    setup_test_env
    local fixture="$TEMP_DIR/project" before=$TF_ASSERTIONS_FAILED result rc manager
    git init -q "$fixture" || return 1
    (
        # A wrong-tool invocation leaves an observable trace even though scans
        # run in command substitutions.
        npm() { echo called >> "$TEMP_DIR/npm-called"; printf '{}\n'; }
        local JSON_OUTPUT=true ARGS=(--dry-run "--repo=$fixture")
        pnpm() { return 23; }
        local expected_error
        for manager in pnpm yarn; do
            expected_error=unsupported_scan
            [[ "$manager" != pnpm ]] || expected_error=command_failed
            printf '{"packageManager":"%s@4.0.0"}\n' "$manager" > "$fixture/package.json"
            result=$(detect_package_managers "$fixture"); rc=$?
            assert_dep_scan_result "$result" "$rc" 0 ".managers == [\"$manager\"]" "$manager declaration without lock"
            result=$(cmd_dep_update); rc=$?
            assert_dep_scan_result "$result" "$rc" 1 \
                ".results[0].scan.results[0] | .manager == \"$manager\" and .error_code == \"$expected_error\"" "$manager selects its own scanner"
            result=$(check_outdated_deps "$fixture" npm); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "manager_mismatch"' "explicit npm scan rejects $manager"
        done
        printf '{"devEngines":{"packageManager":{"name":"pnpm","version":"11.x"}}}\n' > "$fixture/package.json"
        result=$(detect_package_managers "$fixture"); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 '.managers == ["pnpm"]' "devEngines manager is honored"
        local malformed
        for malformed in false null; do
            printf '{"devEngines":{"packageManager":%s}}\n' "$malformed" > "$fixture/package.json"
            result=$(detect_package_managers "$fixture"); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 '.error_code == "node_manager_unresolved"' "invalid explicit engine manager $malformed"
        done
        mkdir -p "$fixture/lock-only"
        printf '{}\n' > "$fixture/lock-only/package-lock.json"
        result=$(check_outdated_deps "$fixture/lock-only" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "unsupported_scan"' "npm cannot discover an ancestor manifest for a lockfile-only root"
        printf '{}\n' > "$fixture/package.json"
        touch "$fixture/pnpm-lock.yaml"
        result=$(detect_package_managers "$fixture"); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 '.managers == ["pnpm"] and .files.pnpm == "pnpm-lock.yaml"' "lockfile selects pnpm"
        printf '{"packageManager":"npm@10.0.0"}\n' > "$fixture/package.json"
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 '.failed == 1 and .results[0].error_code == "node_manager_unresolved"' "manifest and lockfile disagreement fails early"
        printf '{}\n' > "$fixture/package.json"
        touch "$fixture/yarn.lock"
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 '.failed == 1 and .results[0].error_code == "node_manager_unresolved"' "competing manager lockfiles fail early"
        assert_equals false "$(test -e "$TEMP_DIR/npm-called" && echo true || echo false)" "wrong npm tool was never invoked"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
    local result_rc=$?
    cleanup_test_env
    return "$result_rc"
}

test_dep_scan_cargo_workspace_contract() {
    (
        local scan_failures_before=$TF_ASSERTIONS_FAILED result rc bad_payload
        local scan_tool_rc=0 scan_check_args=false
        cargo-outdated() { return 0; }
        cargo() {
            if [[ "$scan_check_args" == true &&
                ( "$PWD" != "$PROJECT_DIR" || "$*" != 'outdated --workspace --root-deps-only --format json' ) ]]; then
                return 91
            fi
            printf '%s' "$scan_payload"
            return "$scan_tool_rc"
        }
        local current='{"crate_name":"gamma","dependencies":[]}'
        local alpha='{"crate_name":"alpha","dependencies":[{"name":"shared","project":"1.0.0","compat":"---","latest":"1.2.0","kind":"Normal","platform":null},{"name":"major_dep","project":"1.0.0","compat":"1.5.0","latest":"2.0.0","kind":"Development","platform":"cfg(windows)"}]}'
        local beta='{"crate_name":"beta","dependencies":[{"name":"shared","project":"2.0.0","compat":"2.1.0","latest":"2.1.0","kind":"Build","platform":"cfg(unix)"}]}'
        local workspace="$alpha"$'\n'"$beta"$'\n'"$current"
        local scan_payload="$current"
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.status == "ok" and .total_outdated == 0' "Cargo single member current"
        scan_payload="$beta"
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 1 and .results[0].outdated[0] == {name:"shared",current:"2.0.0",latest:"2.1.0",compat:"2.1.0",kind:"Build",platform:"cfg(unix)",crate_name:"beta"}' \
            "Cargo single member retains complete context"
        scan_payload="$current"$'\n''{"crate_name":"delta","dependencies":[]}'
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.status == "ok" and .total_outdated == 0' "Cargo multiple current members"
        scan_payload="$workspace"
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 3 and (.results[0].outdated | map(.crate_name)) == ["alpha","alpha","beta"]
             and (.results[0].outdated | map(select(.name == "shared")) | length) == 2
             and .results[0].outdated[0].compat == "---" and .results[0].outdated[0].platform == null
             and .results[0].outdated[1].kind == "Development" and .results[0].outdated[1].platform == "cfg(windows)"' \
            "Cargo workspace preserves duplicate names and member contexts"
        scan_payload=$(jq -c '.dependencies[0].project="2.0.0-rc.1+b.5" | .dependencies[0].latest="2.1.0-rc.2+b.6"' <<< "$beta")
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 1 and .results[0].outdated[0].latest == "2.1.0-rc.2+b.6"' "Cargo prerelease plus build metadata"
        scan_payload=$(jq -c '.crate_name="résumé_app" | .dependencies[0].name="résumé_crate" | .dependencies[0].latest="2.1.0-0.3a+001"' <<< "$beta")
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 1 and .results[0].outdated[0].name == "résumé_crate"
             and .results[0].outdated[0].crate_name == "résumé_app" and .results[0].outdated[0].latest == "2.1.0-0.3a+001"' \
            "Cargo Unicode names and numeric build metadata remain usable"

        local scan_bad_case=0
        for bad_payload in '' '{}' '[]' '{"crate_name":"","dependencies":[]}' \
            '{"crate_name":"app","dependencies":null}' \
            "$current"$'\n''{"crate_name":"broken","dependencies":[{}]}' \
            "$current"$'\n''{"crate_name":"truncated"' \
            "$current"$'\n'"$current" \
            "$(jq -c '.dependencies[0].latest="---"' <<< "$beta")" \
            "$(jq -c '.dependencies[0].latest="Removed"' <<< "$beta")" \
            "$(jq -c '.dependencies[0].compat=null' <<< "$beta")" \
            "$(jq -c '.dependencies[0].kind={}' <<< "$beta")" \
            "$(jq -c '.dependencies[0].platform=[]' <<< "$beta")" \
            "$(jq -c '.dependencies[0].name="parent->child"' <<< "$beta")" \
            "$(jq -c '.dependencies[0].name="bad name"' <<< "$beta")" \
            "$(jq -c '.dependencies[0].name="bad\nname"' <<< "$beta")" \
            "$(jq -c '.dependencies[0].project="01.2.3"' <<< "$beta")" \
            "$(jq -c '.dependencies[0].latest="1.2.3-01"' <<< "$beta")" \
            "$(jq -c '.dependencies[0].latest="1.2.3\n"' <<< "$beta")"; do
            ((scan_bad_case+=1))
            scan_payload="$bad_payload"
            result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
            assert_dep_scan_result "$result" "$rc" 3 \
                '.status == "error" and .results[0].error_code == "invalid_output"' "Cargo invalid stream $scan_bad_case refused"
        done
        scan_payload="$beta" scan_tool_rc=42
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.results[0].error_code == "command_failed"' "Cargo valid partial member on failure"
        scan_tool_rc=0 scan_check_args=true
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.total_outdated == 1' "Cargo executes workspace direct-dependency scan in repository"
        scan_check_args=false

        # Exercise the real caller and filters, with only tool/agent boundaries
        # controlled. No dependency update, Cargo execution or AI proof claimed.
        detect_package_managers() { printf '%s\n' '{"managers":["cargo"]}'; }
        ntm() { return 92; }
        claude() { return 93; }
        run_dep_update_transactions() { printf 'UNEXPECTED transaction\n' >&2; return 94; }
        local JSON_OUTPUT=true ARGS=(--dry-run "--repo=$PROJECT_DIR")
        scan_payload="$workspace"
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.processed == 1 and .failed == 0 and .results[0].outdated.total_outdated == 2
             and (.results[0].outdated.results[0].outdated | map(.crate_name)) == ["alpha","beta"]' \
            "Cargo caller retains both members through default minor filter"
        ARGS=(--dry-run --major "--repo=$PROJECT_DIR")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.results[0].outdated.total_outdated == 3 and .results[0].outdated.results[0].outdated[1].platform == "cfg(windows)"' \
            "Cargo caller major opt-in preserves target context"
        ARGS=(--dry-run --major '--include=^major_dep$' "--repo=$PROJECT_DIR")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.results[0].outdated.total_outdated == 1 and .results[0].outdated.results[0].outdated[0].crate_name == "alpha"' \
            "Cargo caller name filter retains member identity"
        ARGS=(--dry-run --major '--exclude=.' "--repo=$PROJECT_DIR")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.processed == 0 and .skipped == 1 and .failed == 0' "Cargo caller all updates explicitly excluded"
        ARGS=(--dry-run --major "--repo=$PROJECT_DIR")
        scan_payload="$current"$'\n''{"crate_name":"delta","dependencies":[]}'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.processed == 0 and .skipped == 1 and .failed == 0 and .results[0].reason == "no outdated dependencies"' \
            "Cargo caller skips current multi-member scan"
        scan_payload="$beta" scan_tool_rc=42
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .processed == 0 and .results[0].scan.results[0].error_code == "command_failed"' \
            "Cargo caller refuses partial member result"
        scan_tool_rc=0
        scan_payload=$(jq -c '.dependencies[0].latest="---"' <<< "$beta")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .processed == 0 and .results[0].scan.results[0].error_code == "invalid_output"' \
            "Cargo caller major opt-in cannot pass status marker to an update"
        scan_payload=$(jq -c '.dependencies[0].name="parent->child"' <<< "$beta")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .processed == 0 and .results[0].scan.results[0].error_code == "invalid_output"' \
            "Cargo caller cannot pass transitive label to a manifest update"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
}

# Real manifest reads, caller selection and host gate execution; Cargo and AI
# remain controlled boundaries. A supplied root retains every generated file.
test_dep_scan_cargo_shared_native() {
    if ! command -v cargo >/dev/null || ! command -v cargo-outdated >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native shared Cargo discovery requires Cargo, cargo-outdated and Python 3.11+'
        return 0
    fi
    (
        source "$PROJECT_DIR/ru"
        source <(sed -n '/^# Native shared Cargo fixture helpers\./,/^# End native shared Cargo fixture helpers\./p' "$PROJECT_DIR/scripts/test_unit_dep_evidence.sh")
        local root repo layout fixture_layout key file content result request expected raw rc variation original_path="$PATH" index_before
        local native inventory manifests='{}' reports rows duplicate_inventory conflicting_inventory relative hash
        local failures_before=$TF_ASSERTIONS_FAILED CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS=2 CARGO_NET_OFFLINE=true CARGO_SHARED_SCAN_INPUT
        root=$(mktemp -d "${TMPDIR:-/tmp}/ru-cargo-shared-discovery.XXXXXX") || return 1
        CARGO_HOME="$root/cargo-home"; CARGO_TARGET_DIR="$root/build"
        export CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS CARGO_NET_OFFLINE CARGO_SHARED_SCAN_INPUT
        printf 'Retained native shared Cargo discovery fixtures: %s\n' "$root" >&2
        for layout in virtual rooted unaliased; do
            repo="$root/$layout"; fixture_layout="$layout"; key=shared
            [[ "$layout" != unaliased ]] || fixture_layout=virtual
            evidence_cargo_shared_files "$repo" "$fixture_layout" || return 1
            if [[ "$layout" == unaliased ]]; then
                key=alpha
                for file in Cargo.toml a/Cargo.toml b/Cargo.toml a/src/lib.rs b/src/lib.rs b/build.rs; do
                    content=$(cat "$repo/$file") || return 1
                    printf '%s\n' "${content//shared/alpha}" > "$repo/$file"
                done
            fi
            git -C "$repo" init -q -b main && git -C "$repo" config user.name 'RU Cargo discovery fixture' &&
                git -C "$repo" config user.email 'cargo-discovery@example.invalid' &&
                git -C "$repo" add . && git -C "$repo" commit -qm 'Native Cargo discovery baseline' || return 1
            index_before=$(git -C "$repo" hash-object .git/index) || return 1
            raw=$(cd "$repo" && cargo outdated --workspace --root-deps-only --format json) || return 1
            printf '%s\n' "$raw" > "$root/$layout-native.json"
            if [[ "$layout" == unaliased ]]; then
                assert_success 'Real cargo-outdated exposes inherited root keys in workspace_dependencies' \
                    jq -se 'any(.[]; (.workspace_dependencies//[]|length)>0)' <<< "$raw"
            fi
            result=$(check_outdated_deps "$repo" cargo) || return 1
            printf '%s\n' "$result" > "$root/$layout-discovery.json"
            assert_success "$layout produces one group and preserves the independent same-package declaration" \
                jq -e --arg key "$key" '.status=="ok" and .total_outdated==2 and
                ([.results[].outdated[] | select(.workspace==true and .workspace_key==$key)]|length)==1 and
                ([.results[].outdated[] | select(.crate_name=="independent" and .name=="alpha" and .current=="0.9.0")]|length)==1' <<< "$result"
            request=$(jq -ce --arg key "$key" '.results[].outdated[] | select(.workspace==true and .workspace_key==$key)' <<< "$result") || return 1
            expected=$(evidence_cargo_shared_request "$fixture_layout" | jq -Sc --arg key "$key" '.workspace_members | map(.key=$key)') || return 1
            assert_equals "$expected" "$(jq -Sc '.workspace_members' <<< "$request")" \
                "$layout expands every inherited kind and platform despite native row collapsing"
            assert_success 'The grouped request carries the actual installed and requested native package versions' \
                jq -e '.name=="alpha" and .current=="1.0.0" and .latest=="2.0.0"' <<< "$request"
            assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" 'Native shared discovery preserves the original index'
            assert_equals '' "$(git -C "$repo" status --porcelain)" 'Native shared discovery leaves source and lock files unchanged'
        done
        # Start with a real inventory, then exercise the scanner schema boundary
        # with a second alias matching one report. No alternate registry is used.
        native=$(cd "$repo" && cargo metadata --format-version=1 --locked --offline) || return 1
        while IFS= read -r -d '' relative; do
            hash=$(git -C "$repo" hash-object -- "$relative") || return 1
            manifests=$(jq -c --arg path "$relative" --arg hash "$hash" '. + {($path):$hash}' <<< "$manifests") || return 1
        done < <(git -C "$repo" ls-files -z -- Cargo.toml '*/Cargo.toml')
        inventory=$(dep_update_cargo_workspace_state "$repo" "$native" "$manifests") || return 1
        reports=$(jq -cs '.' <<< "$raw") || return 1
        rows=$(jq -c '[.[] | .crate_name as $member | (.dependencies+(.workspace_dependencies//[]))[] |
            {name,current:.project,latest,compat,kind,platform,crate_name:$member}]' <<< "$reports") || return 1
        result=$(_dep_scan_cargo_workspace_rows "$inventory" "$reports" "$rows") || return 1
        assert_success 'The actual native inventory remains an accepted scanner control' \
            jq -e 'length==2 and ([.[] | select(.workspace==true) | .workspace_key])==["alpha"]' <<< "$result"
        duplicate_inventory=$(jq -c '.groups.alpha as $group |
            ($group.dependency_keys | map(select((fromjson)[0]=="a")) | .[0]) as $key |
            (.edges[$key] | .member.key="mirror_alpha" | .requirement.rename="mirror_alpha" |
                .dependency_key=([.member.crate_name,.requirement.name,.member.key,(.member.kind//"normal"),(.member.platform//"")] | tojson)) as $copy |
            .edges[$copy.dependency_key]=$copy |
            .groups.mirror_alpha=($group | .workspace_key="mirror_alpha" |
                .workspace_members=[$copy.member] | .dependency_keys=[$copy.dependency_key])' <<< "$inventory") || return 1
        result=$(_dep_scan_cargo_workspace_rows "$duplicate_inventory" "$reports" "$rows") || return 1
        assert_success 'Same-source schema candidates preserve their two distinct shared root keys' \
            jq -e '([.[] | select(.workspace==true) | .workspace_key] | sort)==["alpha","mirror_alpha"]' <<< "$result"
        for variation in conflicting-registry mismatched-resolution-source; do
            conflicting_inventory=$(jq -c --arg variation "$variation" '
                .groups.mirror_alpha.dependency_keys[0] as $key |
                .edges[$key].resolved[0].source="registry+https://other.invalid/index" |
                if $variation=="conflicting-registry" then
                    .edges[$key].requirement.source="registry+https://other.invalid/index"
                else . end' <<< "$duplicate_inventory") || return 1
            rc=0; result=$(_dep_scan_cargo_workspace_rows "$conflicting_inventory" "$reports" "$rows" 2> "$root/$variation.stderr") || rc=$?
            assert_equals 3 "$rc" "$variation cannot authorize shared updates from an ambiguous package report"
            assert_equals '' "$result" "$variation emits no partially authorized shared update array"
            assert_file_contains "$root/$variation.stderr" 'cannot distinguish shared declarations from different sources' \
                "$variation reports the specific registry-source ambiguity"
        done
        # Exercise legacy rows and malformed partial reports with real native
        # metadata and manifests; only cargo-outdated's report varies.
        mkdir "$root/bin" || return 1
        printf '#!/usr/bin/env bash\n[[ "$*" == "outdated --workspace --root-deps-only --format json" ]] || exit 2\ncat "$CARGO_SHARED_SCAN_INPUT"\n' > "$root/bin/cargo-outdated"
        chmod +x "$root/bin/cargo-outdated" || return 1
        PATH="$root/bin:$original_path"; export PATH
        jq -cs '.[] | {crate_name,dependencies:((.dependencies//[])+(.workspace_dependencies//[]))}' "$root/unaliased-native.json" > "$root/legacy.json" || return 1
        CARGO_SHARED_SCAN_INPUT="$root/legacy.json"
        result=$(check_outdated_deps "$repo" cargo) || return 1
        assert_success 'Legacy dependency rows retain the same complete native shared-owner binding' \
            jq -e '([.results[].outdated[] | select(.workspace==true and .workspace_key=="alpha") | .workspace_members|length])==[4]' <<< "$result"
        for variation in missing-member missing-row conflicting-latest stale-current; do
            CARGO_SHARED_SCAN_INPUT="$root/$variation.json"
            case "$variation" in
                missing-member) jq -c 'select(.crate_name!="b")' "$root/legacy.json" > "$CARGO_SHARED_SCAN_INPUT" ;;
                missing-row) jq -c 'if .crate_name=="b" then .dependencies=[] else . end' "$root/legacy.json" > "$CARGO_SHARED_SCAN_INPUT" ;;
                conflicting-latest) jq -c 'if .crate_name=="b" then .dependencies |= map(.latest="3.0.0") else . end' "$root/legacy.json" > "$CARGO_SHARED_SCAN_INPUT" ;;
                stale-current) jq -c 'if .crate_name=="a" then .dependencies |= map(.project="0.5.0") else . end' "$root/legacy.json" > "$CARGO_SHARED_SCAN_INPUT" ;;
            esac
            rc=0; result=$(check_outdated_deps "$repo" cargo) || rc=$?
            assert_not_equals 0 "$rc" "$variation cannot be mistaken for a complete shared update plan"
            assert_success "$variation has a typed discovery failure and no partially authorized update" \
                jq -e '.status=="error" and .failed_managers==1 and .total_outdated==0 and .results[0].status=="error" and (.results[0].error_code|length)>0' <<< "$result"
        done
        [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
    )
}

test_cargo_workspace_test_command() {
    local retained_root="${1:-}" fixture_root created_fixture=false
    if [[ -n "$retained_root" ]]; then
        fixture_root=$(mktemp -d "$retained_root/cargo-test-scope.XXXXXX") || return 1
    else
        setup_test_env
        fixture_root="$TEMP_DIR"
        created_fixture=true
    fi
    mkdir -p "$fixture_root/standalone/src" "$fixture_root/rooted/member/src" \
        "$fixture_root/rooted/src" "$fixture_root/virtual/member/src" \
        "$fixture_root/virtual/primary/src" "$fixture_root/npm-mixed/src" \
        "$fixture_root/make-mixed/src" "$fixture_root/empty" || return 1
    printf '[package]\nname="app"\nversion="0.1.0"\n' > "$fixture_root/standalone/Cargo.toml"
    printf '[package]\nname="app"\nversion="0.1.0"\n[workspace]\nmembers=["member"]\ndefault-members=["."]\n' > "$fixture_root/rooted/Cargo.toml"
    printf '[workspace]\nmembers=["primary","member"]\ndefault-members=["primary"]\n' > "$fixture_root/virtual/Cargo.toml"
    printf '[package]\nname="member"\nversion="0.1.0"\n' > "$fixture_root/rooted/member/Cargo.toml"
    printf '[package]\nname="member"\nversion="0.1.0"\n' > "$fixture_root/virtual/member/Cargo.toml"
    printf '[package]\nname="primary"\nversion="0.1.0"\n' > "$fixture_root/virtual/primary/Cargo.toml"
    printf '[package]\nname="app"\nversion="0.1.0"\n' > "$fixture_root/npm-mixed/Cargo.toml"
    printf '[package]\nname="app"\nversion="0.1.0"\n' > "$fixture_root/make-mixed/Cargo.toml"
    printf '{"scripts":{"test":"echo node-test"}}\n' > "$fixture_root/npm-mixed/package.json"
    printf 'test:\n\ttrue\n' > "$fixture_root/make-mixed/Makefile"
    local package_path
    for package_path in standalone rooted rooted/member virtual; do
        git init -q "$fixture_root/$package_path" || return 1
    done
    for package_path in standalone rooted rooted/member virtual/primary virtual/member npm-mixed make-mixed; do
        printf '#[test]\nfn sample() { assert_eq!(2 + 2, 4); }\n' > "$fixture_root/$package_path/src/lib.rs"
    done
    (
        local scan_failures_before=$TF_ASSERTIONS_FAILED kind result rc
        local JSON_OUTPUT=true ARGS=()
        log_warn() { :; }
        log_success() { :; }
        log_verbose() { :; }
        cargo-outdated() { return 0; }
        cargo() {
            if [[ "${1:-}" == outdated ]]; then
                printf '{"crate_name":"app","dependencies":[{"name":"example","project":"1.0.0","compat":"1.1.0","latest":"1.1.0","kind":"Normal","platform":null}]}\n'
            else
                { pwd -P; printf '%s\n' "$@"; } > "$RU_SCOPE_TRACE"
                printf 'controlled Cargo argv: %s\n' "$*"
                printf 'controlled Cargo boundary\n' >&2
                return "$RU_SCOPE_CARGO_RC"
            fi
        }
        ntm() { return 92; }
        claude() { return 93; }
        run_dep_update_transactions() {
            local repo="$1" plan="$2" command="$3" no_push="$6"
            # Stop at this boundary; never fabricate completed work or tests.
            jq -cn --arg repo "$(cd "$repo" && pwd -P)" --arg command "$command" \
                --argjson plan "$plan" --argjson no_push "$no_push" \
                '{repo:$repo,status:"failed",exit_code:2,deps_updated:0,dependencies:[],
                  deps_outdated_before:$plan.total_outdated,
                  publication:{no_push:$no_push,status:"not_requested"},
                  error:"Controlled transaction boundary",observed_command:$command,observed_plan:$plan}'
            return 2
        }
        for kind in standalone rooted virtual rooted/member; do
            result=$(detect_test_command "$fixture_root/$kind"); rc=$?
            assert_equals 0 "$rc" "$kind detects Rust tests"
            assert_equals 'cargo test --workspace' "$result" "$kind selects every workspace member"
            ARGS=(--major --no-push "--repo=$fixture_root/$kind")
            result=$(cmd_dep_update); rc=$?
            assert_dep_scan_result "$result" "$rc" 1 \
                '.failed == 1 and .updated == 0 and .results[0].error == "Controlled transaction boundary"
                 and .results[0].observed_command == "cargo test --workspace"
                 and .results[0].observed_plan.total_outdated == 1
                 and .results[0].observed_plan.results[0].manager == "cargo"
                 and .results[0].publication.no_push == true' "$kind caller forwards automatic command"
        done
        result=$(detect_test_command "$fixture_root/npm-mixed"); rc=$?
        assert_equals 0 "$rc" "mixed npm manifest detects tests"
        assert_equals 'npm test' "$result" "npm test retains precedence over Cargo"
        result=$(detect_test_command "$fixture_root/make-mixed"); rc=$?
        assert_equals 0 "$rc" "Cargo plus Makefile detects tests"
        assert_equals 'cargo test --workspace' "$result" "Cargo retains precedence over Makefile"
        result=$(detect_test_command "$fixture_root/empty"); rc=$?
        assert_equals 1 "$rc" "empty project still has no detected tests"
        assert_equals '' "$result" "empty project does not fabricate a command"
        ARGS=(--major --no-push '--test-cmd=printf explicit-test' "--repo=$fixture_root/rooted")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].error == "Controlled transaction boundary" and .results[0].observed_command == "printf explicit-test"
             and .results[0].observed_plan.total_outdated == 1' "explicit command overrides automatic workspace command"
        ARGS=(--major --no-push --test-cmd= "--repo=$fixture_root/rooted")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"' "explicit blank command still fails"

        # Execute the actual standalone host gate. The child Cargo function is
        # a command-boundary double, not a compiler or workspace-test simulator.
        export -f cargo
        export RU_SCOPE_TRACE RU_SCOPE_CARGO_RC
        for RU_SCOPE_CARGO_RC in 0 7; do
            RU_SCOPE_TRACE="$fixture_root/gate-$RU_SCOPE_CARGO_RC.trace"
            result=$(run_test_gate "$fixture_root/rooted" '' 10); rc=$?
            assert_dep_scan_result "$result" "$rc" "$RU_SCOPE_CARGO_RC" \
                ".ran == true and .exit_code == $RU_SCOPE_CARGO_RC and .ok == ($RU_SCOPE_CARGO_RC == 0)
                 and .command == \"cargo test --workspace\"" "host gate preserves command and actual child exit $RU_SCOPE_CARGO_RC"
            assert_equals $'test\n--workspace' "$(tail -n +2 "$RU_SCOPE_TRACE")" "host gate child receives both Cargo arguments ($RU_SCOPE_CARGO_RC)"
            assert_equals "$(cd "$fixture_root/rooted" && pwd -P)" "$(head -n 1 "$RU_SCOPE_TRACE")" "host gate child runs in repository ($RU_SCOPE_CARGO_RC)"
        done
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
    local result_rc=$?
    if [[ "$created_fixture" == true ]]; then cleanup_test_env; fi
    return "$result_rc"
}

# A root fallback suite must not inherit workspaces=true and run only members.
test_dep_update_npm_workspace_test_scope() {
    local failures_before=$TF_ASSERTIONS_FAILED runner repo plan command expected result_rc=0
    setup_test_env
    for runner in jest vitest; do
        repo="$TEMP_DIR/$runner"
        mkdir -p "$repo/packages/a" || return 1
        printf '%s\n' '{"name":"root","private":true,"workspaces":["packages/*"]}' > "$repo/package.json"
        printf '%s\n' '{"name":"member","version":"1.0.0"}' > "$repo/packages/a/package.json"
        printf 'workspaces=true\n' > "$repo/.npmrc"
        printf 'module.exports = {};\n' > "$repo/$runner.config.js"
        printf 'module.exports = {};\n' > "$repo/packages/a/$runner.config.js"
        git -C "$repo" init -q || return 1
        git -C "$repo" add package.json packages/a/package.json .npmrc || return 1
        plan='{"status":"ok","failed_managers":0,"results":[{"manager":"npm","status":"ok","outdated":[{"name":"alpha","project":"."}]}]}'
        expected="$runner"
        [[ "$runner" != vitest ]] || expected+=' run'
        command=$(detect_dep_update_test_command "$repo" "$plan") || return 1
        assert_equals "npm --workspaces=false exec --offline -- $expected" "$command" "$runner fallback explicitly tests the root importer without fetching tools"
        plan='{"status":"ok","failed_managers":0,"results":[{"manager":"npm","status":"ok","outdated":[{"name":"alpha","project":"packages/a"}]}]}'
        command=$(detect_dep_update_test_command "$repo" "$plan") || return 1
        assert_equals "npm --workspace=packages/a exec --offline -- $expected" "$command" "$runner fallback explicitly tests the selected member"
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]] || result_rc=1
    cleanup_test_env
    return "$result_rc"
}

# Real manifest selection and shell command chaining with controlled tool/AI
# boundaries. No package manager, compiler, registry or AI work is exercised.
test_dep_update_manager_test_selection() {
    local retained_root="${1:-}" fixture_root created_fixture=false
    if [[ -n "$retained_root" ]]; then
        fixture_root=$(mktemp -d "$retained_root/manager-tests.XXXXXX") || return 1
    else
        setup_test_env
        fixture_root="$TEMP_DIR"
        created_fixture=true
    fi
    local project_kind
    for project_kind in project no-npm-tests no-go-tests; do
        git init -q "$fixture_root/$project_kind" || return 1
    done
    mkdir -p "$fixture_root/project/src" || return 1
    printf '{"scripts":{"test":"echo node-test"}}\n' > "$fixture_root/project/package.json"
    printf '[package]\nname="app"\nversion="0.1.0"\n' > "$fixture_root/project/Cargo.toml"
    printf '#[test]\nfn sample() { assert_eq!(2 + 2, 4); }\n' > "$fixture_root/project/src/lib.rs"
    printf 'module example.test/app\ngo 1.24\n' > "$fixture_root/project/go.mod"
    printf 'package app\nimport "testing"\nfunc TestExample(t *testing.T) {}\n' > "$fixture_root/project/example_test.go"
    printf '{"scripts":{"test":"echo php-test"}}\n' > "$fixture_root/project/composer.json"
    printf '{}\n' > "$fixture_root/no-npm-tests/package.json"
    printf '[package]\nname="fallback"\nversion="0.1.0"\n' > "$fixture_root/no-npm-tests/Cargo.toml"
    printf '{"scripts":{"test":"echo node-test"}}\n' > "$fixture_root/no-go-tests/package.json"
    printf 'module example.test/no_tests\ngo 1.24\n' > "$fixture_root/no-go-tests/go.mod"
    (
        local scan_failures_before=$TF_ASSERTIONS_FAILED result rc manager expected scan bad_scan
        local planned_managers='npm cargo go composer' compound npm_latest=1.1.0
        local JSON_OUTPUT=true ARGS=()
        log_warn() { :; }
        log_success() { :; }
        log_verbose() { :; }
        record_manager_test() {
            local tool="$1"
            shift
            printf '%s:%s\n' "$tool" "$*" >> "$RU_MANAGER_TEST_TRACE"
            printf 'controlled %s test child\n' "$tool"
            printf 'controlled %s stderr\n' "$tool" >&2
            [[ "$RU_MANAGER_FAIL" != "$tool" ]] || return 7
        }
        dep_update_npm_lock_snapshot() {
            printf '%s\n' '{"status":"success","manager":"npm","dependencies":[{"name":"node_dep","project":".","current":"1.0.0"}]}'
        }
        npm() {
            if [[ "${1:-}" == view ]]; then
                if [[ " $planned_managers " == *' npm '* ]]; then
                    printf '"%s"\n' "$npm_latest"
                else printf '"1.0.0"\n'; fi
            elif [[ "${1:-}" == query ]]; then
                if [[ " $planned_managers " == *' npm '* ]]; then
                    printf '[{"name":"node_dep","version":"1.0.0"}]\n'
                else printf '[]\n'; fi
            else record_manager_test npm "$@"; fi
        }
        cargo-outdated() { return 0; }
        cargo() {
            if [[ "${1:-}" == outdated ]]; then
                if [[ " $planned_managers " == *' cargo '* ]]; then
                    printf '{"crate_name":"app","dependencies":[{"name":"rust_dep","project":"1.0.0","compat":"1.1.0","latest":"1.1.0","kind":"Normal","platform":null}]}\n'
                else printf '{"crate_name":"app","dependencies":[]}\n'; fi
            else record_manager_test cargo "$@"; fi
        }
        go() {
            if [[ "$*" == 'env GOWORK' ]]; then return 0
            elif [[ "${1:-}" == list ]]; then
                if [[ " $planned_managers " == *' go '* ]]; then
                    printf '{"Path":"example.test/dep","Version":"v1.0.0","Update":{"Version":"v1.1.0"}}\n'
                else printf '{"Path":"example.test/app","Main":true}\n'; fi
            else record_manager_test go "$@"; fi
        }
        composer() {
            if [[ " $* " == *' outdated '* ]]; then
                if [[ " $planned_managers " == *' composer '* ]]; then
                    printf '{"locked":[{"name":"example/vendor","version":"1.0.0","latest":"1.1.0","direct-dependency":true}]}\n'
                else printf '{"locked":[]}\n'; fi
            else record_manager_test composer "$@"; fi
        }
        ntm() { return 92; }
        claude() { return 93; }
        run_dep_update_transactions() {
            local repo="$1" plan="$2" command="$3" no_push="$6"
            jq -cn --arg repo "$(cd "$repo" && pwd -P)" --arg command "$command" \
                --argjson plan "$plan" --argjson no_push "$no_push" \
                '{repo:$repo,status:"failed",exit_code:2,deps_updated:0,dependencies:[],
                  deps_outdated_before:$plan.total_outdated,
                  publication:{no_push:$no_push,status:"not_requested"},
                  error:"Controlled transaction boundary",observed_command:$command,observed_plan:$plan}'
            return 2
        }
        result=$(detect_test_command "$fixture_root/project"); rc=$?
        assert_equals 0 "$rc" "general mixed-project detection succeeds"
        assert_equals 'npm test' "$result" "general callers retain npm precedence"
        for manager in npm cargo go composer; do
            case "$manager" in
                npm) expected='npm test' ;;
                cargo) expected='cargo test --workspace' ;;
                go) expected='go test ./...' ;;
                composer) expected='composer test' ;;
            esac
            result=$(detect_test_command "$fixture_root/project" "$manager"); rc=$?
            assert_equals 0 "$rc" "$manager-specific detection succeeds"
            assert_equals "$expected" "$result" "$manager-specific detection ignores unrelated manifests"
        done
        result=$(detect_test_command "$fixture_root/project" unknown); rc=$?
        assert_equals 1 "$rc" "unknown manager cannot use a generic runner"
        assert_equals '' "$result" "unknown manager emits no test command"

        ARGS=(--major --no-push "--repo=$fixture_root/project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .updated == 0 and .results[0].observed_command == "npm test && cargo test --workspace && go test ./... && composer test"
             and .results[0].observed_plan.total_outdated == 4
             and .results[0].publication.no_push == true' "mixed updates forward all four suites once"
        compound=$(printf '%s\n' "$result" | jq -r '.results[0].observed_command')
        ARGS=(--major --no-push --manager=cargo "--repo=$fixture_root/project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command == "cargo test --workspace"' "Cargo-only manager filter selects Cargo tests in mixed project"
        ARGS=(--major --no-push "--repo=$fixture_root/project")
        planned_managers=cargo
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command == "cargo test --workspace"' "current managers do not select unrelated suites"
        planned_managers='npm cargo go composer'
        ARGS=(--major --no-push '--include=^rust_dep$' "--repo=$fixture_root/project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command == "cargo test --workspace"' "name filtering removes unrelated managers from test selection"
        npm_latest=2.0.0
        ARGS=(--no-push "--repo=$fixture_root/project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command == "cargo test --workspace && go test ./... && composer test"' "major filtering removes managers without remaining updates"
        npm_latest=1.1.0
        scan=$(check_outdated_deps "$fixture_root/project")
        scan=$(printf '%s\n' "$scan" | jq -c '.results += [.results[] | select(.manager == "cargo")]')
        result=$(detect_dep_update_test_command "$fixture_root/project" "$scan"); rc=$?
        assert_equals 0 "$rc" "repeated manager records remain usable"
        assert_equals 'npm test && cargo test --workspace && go test ./... && composer test' "$result" "repeated manager records select one suite"
        for bad_scan in '{"status":"error"}' \
            '{"status":"ok","failed_managers":0,"results":[{"status":"ok","manager":"","outdated":[{}]}]}' \
            '{"status":"ok","failed_managers":0,"results":[{"status":"ok","manager":"unknown","outdated":[{}]}]}' \
            '{"status":"ok","failed_managers":0,"results":[]}' \
            "$scan"$'\n'"$scan"; do
            result=$(detect_dep_update_test_command "$fixture_root/project" "$bad_scan"); rc=$?
            assert_equals 1 "$rc" "invalid or empty manager plan cannot select tests"
            assert_equals '' "$result" "invalid plan emits no partial command"
        done
        ARGS=(--major --no-push --manager=npm "--repo=$fixture_root/no-npm-tests")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"' "missing npm suite cannot fall back to Cargo tests"
        ARGS=(--major --no-push --manager=go "--repo=$fixture_root/no-go-tests")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"' "missing Go suite cannot fall back to npm tests"
        ARGS=(--major --no-push --manager=go '--test-cmd=printf custom-test' "--repo=$fixture_root/no-go-tests")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command == "printf custom-test"' "explicit project suite replaces automatic manager selection"
        ARGS=(--major --no-push --test-cmd= "--repo=$fixture_root/project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"' "blank explicit command still blocks update"

        export -f record_manager_test npm cargo go composer
        export RU_MANAGER_TEST_TRACE RU_MANAGER_FAIL
        for RU_MANAGER_FAIL in '' npm cargo go composer; do
            RU_MANAGER_TEST_TRACE="$fixture_root/child-${RU_MANAGER_FAIL:-none}.trace"
            case "$RU_MANAGER_FAIL" in
                '') expected=$'npm:test\ncargo:test --workspace\ngo:test ./...\ncomposer:test' ;;
                npm) expected='npm:test' ;;
                cargo) expected=$'npm:test\ncargo:test --workspace' ;;
                go) expected=$'npm:test\ncargo:test --workspace\ngo:test ./...' ;;
                composer) expected=$'npm:test\ncargo:test --workspace\ngo:test ./...\ncomposer:test' ;;
            esac
            result=$(run_test_gate "$fixture_root/project" "$compound" 10); rc=$?
            if [[ -z "$RU_MANAGER_FAIL" ]]; then
                assert_dep_scan_result "$result" "$rc" 0 '.ran == true and .ok == true and .exit_code == 0' "all selected tool boundaries execute successfully"
            else
                assert_dep_scan_result "$result" "$rc" 7 '.ran == true and .ok == false and .exit_code == 7' "$RU_MANAGER_FAIL failure survives the actual host gate"
            fi
            assert_equals "$expected" "$(cat "$RU_MANAGER_TEST_TRACE")" "actual child order stops at ${RU_MANAGER_FAIL:-no failure}"
        done
        mkdir -p "$fixture_root/project/tests" || return 1
        printf '%s\n' '[packages]' > "$fixture_root/project/Pipfile"
        printf '{}\n' > "$fixture_root/project/Pipfile.lock"
        printf '%s\n' 'def test_app(): assert True' > "$fixture_root/project/tests/test_app.py"
        _dep_scan_pipenv() {
            printf '%s\n' '{"manager":"pipenv","status":"ok","outdated":[{"name":"app","current":"1.0.0","latest":"1.1.0","category":"default","major_update":false}]}'
        }
        ARGS=(--no-push --manager=pipenv "--repo=$fixture_root/project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command=="python -m pytest" and .results[0].observed_plan.results[0].manager=="pipenv"' \
            'A Pipenv update selects the Python suite when no --test-cmd was supplied'
        printf '%s\n' '<project/>' > "$fixture_root/project/pom.xml"
        scan='{"status":"ok","failed_managers":0,"total_outdated":1,"results":[
            {"manager":"npm","status":"ok","outdated":[{"name":"node_dep","current":"1.0.0","latest":"1.1.0"}]},
            {"manager":"maven","status":"ok","outdated":[]}]}'
        check_outdated_deps() { printf '%s\n' "$scan"; }
        ARGS=(--no-push "--repo=$fixture_root/project")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].observed_command=="npm test" and .results[0].observed_plan.total_outdated==1' \
            'A current Maven project does not block the selected npm update'
        result=$(detect_test_command "$fixture_root/project" maven); rc=$?
        assert_equals 0 "$rc" 'Maven-specific test detection accepts a selected Maven plan'
        assert_equals 'mvn test' "$result" 'A Maven update selects its native lifecycle in a mixed project'
        local maven_scan
        maven_scan='{"status":"ok","failed_managers":0,"total_outdated":1,"results":[
            {"manager":"maven","status":"ok","outdated":[{"name":"dev.fixture:alpha","current":"1.0.0","latest":"1.1.0"}]}]}'
        result=$(detect_dep_update_test_command "$fixture_root/project" "$maven_scan"); rc=$?
        assert_equals 0 "$rc" 'An actionable Maven update automatically selects its tests'
        assert_equals 'mvn test' "$result" 'Maven dependency updates use the selected native test command'
        local maven_row
        for maven_row in '{"manager":"maven","status":"error","outdated":[]}' \
            '{"manager":"maven","status":"ok","outdated":null}' \
            '{"manager":"maven","status":"ok","outdated":[{"name":"app"}]}' \
            '{"manager":"unknown","status":"ok","outdated":[]}'; do
            bad_scan=$(printf '%s\n' "$scan" | jq -c --argjson row "$maven_row" '.results[1]=$row') || return 1
            result=$(detect_dep_update_test_command "$fixture_root/project" "$bad_scan" 2>/dev/null); rc=$?
            assert_equals 1 "$rc" "Rejected companion manager cannot select a partial suite: $maven_row"
        done
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
    local result_rc=$?
    if [[ "$created_fixture" == true ]]; then cleanup_test_env; fi
    return "$result_rc"
}

test_dep_scan_missing_tools_and_partial_results() {
    (
        # This test controls the npm transport independently of project selection.
        _resolve_node_manager() { printf 'npm\tpackage.json\n'; }
        local scan_failures_before=$TF_ASSERTIONS_FAILED
        local scan_missing=jq result rc
        npm() { return 42; }
        cargo() { return 42; }
        command() {
            if [[ "$1" == -v && "${2:-}" == "$scan_missing" ]]; then return 1; fi
            builtin command "$@"
        }
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.error_code == "missing_tool"' "missing jq"
        scan_missing=npm
        result=$(check_outdated_deps "$PROJECT_DIR" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "missing_tool"' "missing npm"
        scan_missing=cargo-outdated
        result=$(check_outdated_deps "$PROJECT_DIR" cargo); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.results[0].error_code == "missing_tool"' "missing cargo-outdated"
        scan_missing=''
        dep_update_npm_lock_snapshot() {
            printf '%s\n' '{"status":"success","manager":"npm","dependencies":[{"name":"example","project":".","current":"1.0.0"}]}'
        }
        npm() {
            case "${1:-}" in
                view) printf '"1.1.0"\n' ;;
                query) printf '[{"name":"example","version":"1.0.0"}]\n' ;;
                *) return 91 ;;
            esac
        }
        detect_package_managers() { printf '%s\n' '{"managers":["npm","gradle"]}'; }
        local manager=outer-sentinel
        result=$(check_outdated_deps "$PROJECT_DIR"); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 \
            '.total_outdated == 1 and .failed_managers == 1 and (.results | length == 2)' "mixed-manager failure preserves partial results"
        # Command substitution isolates variables even in a broken scanner.
        # Call directly so this assertion can actually detect the old leak.
        check_outdated_deps "$PROJECT_DIR" >/dev/null; rc=$?
        assert_equals outer-sentinel "$manager" "scanner does not leak its loop variable"
        detect_package_managers() { printf '%s\n' '{"managers":["npm"]}'; return 42; }
        result=$(check_outdated_deps "$PROJECT_DIR"); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.error_code == "detection_failed"' "partial detection failure"
        detect_package_managers() { printf '%s\n' '{"managers":[]}'; return 1; }
        result=$(check_outdated_deps "$PROJECT_DIR"); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 '.status == "ok" and .total_outdated == 0' "no detected managers"
        detect_package_managers() { printf '%s\n' '{"managers":null}'; }
        result=$(check_outdated_deps "$PROJECT_DIR"); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.error_code == "detection_failed"' "malformed detection result"
        result=$(check_outdated_deps "${PROJECT_DIR}/does-not-exist-scan-fixture" npm); rc=$?
        assert_dep_scan_result "$result" "$rc" 3 '.error_code == "invalid_repo"' "invalid repository"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
}

test_dep_update_counts_scan_failure() {
    (
        # This test controls the npm transport independently of project selection.
        _resolve_node_manager() { printf 'npm\tpackage.json\n'; }
        local scan_failures_before=$TF_ASSERTIONS_FAILED
        # Discovery must work on a machine that has never installed agent tools.
        command() {
            if [[ "$1" == -v && ( "${2:-}" == ntm || "${2:-}" == claude ) ]]; then return 1; fi
            builtin command "$@"
        }
        run_dep_update_transactions() { printf 'UNEXPECTED transaction\n' >&2; return 94; }
        detect_package_managers() { printf '%s\n' '{"managers":["npm"]}'; }
        dep_update_npm_lock_snapshot() {
            jq -cn --arg current "$scan_current" '{status:"success",manager:"npm",dependencies:[{name:"example",project:".",current:$current}]}'
        }
        npm() {
            case "${1:-}" in
                view) printf '%s' "$scan_payload"; return "$scan_tool_rc" ;;
                query) printf '%s\n' "$scan_comparison" ;;
                *) return 91 ;;
            esac
        }
        local JSON_OUTPUT=true ARGS=(--dry-run --major "--repo=$PROJECT_DIR")
        local scan_payload='{"error":{"code":"E403"}}' scan_tool_rc=0 result rc
        local scan_current=1.0.0 scan_comparison='[{"name":"example","version":"1.0.0"}]'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .skipped == 0 and .processed == 0 and .results[0].status == "failed"
             and .results[0].scan.results[0].error_code == "invalid_output"' "dep-update counts scanner failure"
        scan_payload='"1.0.0"' scan_comparison='[]'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.failed == 0 and .skipped == 1 and .results[0].reason == "no outdated dependencies"' "dep-update skips verified current"
        scan_payload='"1.1.0"' scan_comparison='[{"name":"example","version":"1.0.0"}]'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.failed == 0 and .processed == 1 and .results[0].status == "pending"' "dep-update valid dry-run"
        ARGS=(--dry-run "--repo=$PROJECT_DIR")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.processed == 1 and .results[0].outdated.total_outdated == 1' "default filter keeps minor update"
        scan_payload='"2.0.0"'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.skipped == 1 and .processed == 0 and (.results[0].reason | contains("only major"))' "default filter excludes major update"
        scan_payload='"1.1.0-rc.2+b.6"' scan_current=1.0.0-rc.1+b.5
        scan_comparison='[{"name":"example","version":"1.0.0-rc.1+b.5"}]'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.processed == 1 and .results[0].outdated.total_outdated == 1' "prerelease and build metadata are classifiable"
        ARGS=(--dry-run --major '--include=[' "--repo=$PROJECT_DIR")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .processed == 0 and .results[0].error == "Dependency filtering failed"' "invalid regex does not fail open"
        ARGS=(--dry-run "--repo=$PROJECT_DIR")
        # Independently retain the caller's defense against an unclassifiable
        # scanner record, even if a future manager emits one.
        check_outdated_deps() {
            printf '%s\n' '{"status":"ok","failed_managers":0,"total_outdated":1,"results":[{"manager":"npm","status":"ok","outdated":[{"name":"example","current":"MISSING","latest":"1.1.0"}]}]}'
        }
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .processed == 0 and .results[0].error == "Dependency version classification failed"' "unknown current version cannot be skipped as major"
        command() {
            if [[ "$1" == -v && "${2:-}" == jq ]]; then return 1; fi
            builtin command "$@"
        }
        result=$(cmd_dep_update); rc=$?
        assert_equals 3 "$rc" "dep-update missing jq returns dependency error"
        assert_equals '' "$result" "dep-update emits no malformed payload without jq"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
}

test_dep_update_discovery_deadline() {
    (
        local failures_before=$TF_ASSERTIONS_FAILED fixture result rc started elapsed evidence child_pid
        fixture=$(mktemp -d "${TMPDIR:-/tmp}/ru-scan-deadline.XXXXXX") || return 1
        mkdir -p "$fixture/hung" "$fixture/healthy"
        local JSON_OUTPUT=true ARGS=(--dry-run --major --timeout=2)
        local PROJECTS_DIR="$fixture" LAYOUT=flat
        get_all_repos() {
            _set_out_array "$1" fixture/hung fixture/healthy
            _set_out_array "$2"
            _set_out_array "$3"
        }
        resolve_repo_spec() {
            printf -v "$4" '%s' "$1"
            printf -v "$5" '%s' ''
            printf -v "$6" '%s' ''
            printf -v "$7" '%s' "$fixture/${1##*/}"
            printf -v "$8" '%s' "$1"
        }
        local project_kind
        for project_kind in hung healthy; do
            git init -q "$fixture/$project_kind" || return 1
            git -C "$fixture/$project_kind" remote add origin "https://github.com/fixture/$project_kind" || return 1
        done
        detect_package_managers() { printf '{"managers":["npm"]}\n'; }
        _resolve_node_manager() { printf 'npm\tpackage.json\n'; }
        dep_update_npm_lock_snapshot() {
            printf '%s\n' '{"status":"success","manager":"npm","dependencies":[{"name":"example","project":".","current":"1.0.0"}]}'
        }
        npm() {
            if [[ "$PWD" == "$fixture/hung" ]]; then
                # A grandchild that ignores TERM must still be contained by
                # the scan's process group. It must never write after timeout.
                bash -c 'trap "" TERM; printf "%s\n" "$BASHPID" > "$1"; sleep 5; printf leaked > "$2"' \
                    _ "$fixture/child.pid" "$fixture/leaked" &
                wait
                printf '"1.1.0"\n'
            elif [[ "${1:-}" == view ]]; then
                printf '"1.1.0"\n'
            elif [[ "${1:-}" == query ]]; then
                printf '[{"name":"example","version":"1.0.0"}]\n'
            else
                return 91
            fi
        }
        run_dep_update_transactions() { printf 'unexpected update\n' > "$fixture/updated"; return 92; }
        started=$SECONDS
        result=$(cmd_dep_update); rc=$?
        elapsed=$((SECONDS - started))
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .skipped == 0 and .processed == 1 and .updated == 0 and
             .results[0].status == "timeout" and .results[0].error_code == "deadline_expired" and
             .results[0].exit_code == 124 and .results[0].phase == "discovery" and
             .results[0].deps_updated == 0 and .results[1].status == "pending"' \
            "stalled discovery times out and the next repository still runs"
        assert_success "scan finishes within the bounded deadline and termination grace" test "$elapsed" -le 5
        assert_file_not_exists "$fixture/updated" "discovery timeout never starts an update"
        evidence=$(printf '%s\n' "$result" | jq -r '.results[0].evidence_dir')
        assert_file_exists "$evidence/scan.json" "partial scan bytes are retained"
        assert_file_exists "$evidence/scan.stderr" "scan diagnostics are retained"
        assert_file_exists "$fixture/child.pid" "the controlled scanner actually started its child"
        child_pid=$(cat "$fixture/child.pid")
        local child_state
        child_state=$(ps -o stat= -p "$child_pid" 2>/dev/null) || child_state=""
        assert_success "timed-out scanner child is stopped" test -z "${child_state//[Z[:space:]]/}"
        assert_file_not_exists "$fixture/leaked" "timed-out scanner cannot mutate later"

        # Complete-looking output is not usable if the manager never returns.
        check_outdated_deps() {
            printf '{"status":"ok","failed_managers":0,"total_outdated":0,"results":[]}\n'
            sleep 5
        }
        ARGS=(--dry-run --major --timeout=1 "--repo=$fixture/healthy")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .skipped == 0 and .results[0].status == "timeout"' \
            "partial current JSON cannot turn a hanging scan into success"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
    )
}

test_dep_update_shares_discovery_budget() {
    (
        local failures_before=$TF_ASSERTIONS_FAILED fixture result rc
        fixture=$(mktemp -d "${TMPDIR:-/tmp}/ru-scan-budget.XXXXXX") || return 1
        git init -q "$fixture" || return 1
        local JSON_OUTPUT=true ARGS=(--major --no-push --timeout=8 "--repo=$fixture" --test-cmd=true)
        detect_package_managers() { printf '{"managers":["npm"]}\n'; }
        ntm() { return 0; }
        claude() { return 0; }
        check_outdated_deps() {
            sleep 2
            printf '{"status":"ok","failed_managers":0,"total_outdated":1,"results":[{"manager":"npm","status":"ok","outdated":[{"name":"example","current":"1.0.0","latest":"1.1.0"}]}]}\n'
        }
        run_dep_update_transactions() {
            jq -cn --argjson budget "$4" --argjson deadline "$8" --argjson now "$SECONDS" \
                '{status:"failed",exit_code:7,deps_updated:0,dependencies:[],budget:$budget,deadline:$deadline,started:$now,
                  error:"Controlled transaction failure"}'
            return 7
        }
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].budget > 0 and .results[0].budget <= 6 and
             .results[0].deadline - .results[0].started <= .results[0].budget' \
            "updates receive the remaining budget and the original absolute deadline"

        ARGS=(--major --no-push --timeout=1 "--repo=$fixture")
        check_outdated_deps() {
            printf '{"status":"ok","failed_managers":0,"total_outdated":1,"results":[{"manager":"npm","status":"ok","outdated":[{"name":"example","current":"1.0.0","latest":"1.1.0"}]}]}\n'
        }
        detect_dep_update_test_command() { sleep 5; printf 'true\n'; }
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].status == "timeout" and .results[0].phase == "test_detection"' \
            "test discovery also consumes the original deadline"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
    )
}

# Optional argument supplies retained read-only fixtures to the focused helper
# runner. The stock suite creates and cleans its own fixtures as usual.
test_dep_scan_npm_lockfile_contract() {
    local fixture_root="${1:-}" created_fixture=false
    if [[ -z "$fixture_root" ]]; then
        setup_test_env
        fixture_root="$TEMP_DIR"
        created_fixture=true
        local kind
        for kind in yarn pnpm npm; do
            git init -q "$fixture_root/$kind" || return 1
        done
        printf '{}\n' > "$fixture_root/yarn/package.json"
        printf '{}\n' > "$fixture_root/pnpm/package.json"
        printf '{}\n' > "$fixture_root/npm/package.json"
        printf '{"lockfileVersion":3,"packages":{"":{}}}\n' > "$fixture_root/npm/package-lock.json"
        touch "$fixture_root/yarn/yarn.lock" "$fixture_root/pnpm/pnpm-lock.yaml"
        git -C "$fixture_root/npm" add package.json package-lock.json || return 1
    fi
    (
        local scan_failures_before=$TF_ASSERTIONS_FAILED result rc project_kind
        ntm() { return 92; }
        claude() { return 93; }
        run_dep_update_transactions() { printf 'UNEXPECTED transaction\n' >&2; return 94; }
        local JSON_OUTPUT=true
        pnpm() { return 23; }
        local expected_error
        for project_kind in yarn pnpm; do
            expected_error=unsupported_scan
            [[ "$project_kind" != pnpm ]] || expected_error=command_failed
            local ARGS=(--dry-run --major "--repo=$fixture_root/$project_kind")
            result=$(cmd_dep_update); rc=$?
            assert_dep_scan_result "$result" "$rc" 1 \
                ".failed == 1 and .skipped == 0 and .processed == 0
                 and .results[0].scan.results[0].error_code == \"$expected_error\"" \
                "$project_kind lockfile cannot use npm current result"
        done
        local ARGS=(--dry-run --major "--repo=$fixture_root/npm")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.failed == 0 and .skipped == 1 and .results[0].reason == "no outdated dependencies"' \
            "plain npm project verifies an empty tracked lock without registry discovery"
        mv "$fixture_root/npm/package-lock.json" "$fixture_root/retained-package-lock.json" || return 1
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .skipped == 0 and .processed == 0 and .results[0].scan.results[0].error_code == "unsupported_scan"' \
            "plain npm project without a lock cannot claim all dependencies current"
        mv "$fixture_root/retained-package-lock.json" "$fixture_root/npm/package-lock.json" || return 1
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
    local result_rc=$?
    if [[ "$created_fixture" == true ]]; then cleanup_test_env; fi
    return "$result_rc"
}

# The actual caller runs. Discovery and the transaction boundary are controlled;
# no project test, completed update or AI session is fabricated.
test_dep_update_requires_test_command() {
    (
        # This test controls the npm transport independently of project selection.
        _resolve_node_manager() { printf 'npm\tpackage.json\n'; }
        local scan_failures_before=$TF_ASSERTIONS_FAILED result rc
        local detection_output='' detection_exit=1 expected_test_command="echo 'No tests configured'"
        local JSON_OUTPUT=true ARGS=(--major --no-push "--repo=$PROJECT_DIR")
        ntm() { return 92; }
        claude() { return 93; }
        log_warn() { :; }
        log_success() { :; }
        detect_package_managers() { printf '{"managers":["npm"]}\n'; }
        dep_update_npm_lock_snapshot() {
            printf '%s\n' '{"status":"success","manager":"npm","dependencies":[{"name":"example","project":".","current":"1.0.0"}]}'
        }
        npm() {
            case "${1:-}" in
                view) printf '"1.1.0"\n' ;;
                query) printf '[{"name":"example","version":"1.0.0"}]\n' ;;
                *) return 91 ;;
            esac
        }
        detect_test_command() { printf '%s' "$detection_output"; return "$detection_exit"; }
        run_dep_update_transactions() {
            [[ "$6" == true ]] || return 74
            [[ "$3" == "$expected_test_command" ]] || return 75
            jq -cn --arg repo "$(cd "$1" && pwd -P)" --arg command "$3" --argjson plan "$2" \
                '{repo:$repo,status:"failed",exit_code:2,deps_updated:0,dependencies:[],
                  deps_outdated_before:$plan.total_outdated,
                  publication:{no_push:true,status:"not_requested"},
                  error:"Controlled transaction boundary",observed_command:$command,observed_plan:$plan}'
            return 2
        }

        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .updated == 0 and .results[0].error_code == "test_command_unavailable"
             and .results[0].test_detection_exit == 1' "missing test command blocks updates"

        detection_output='npm test' detection_exit=42 expected_test_command='npm test'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"
             and .results[0].test_detection_exit == 42' "failed detection cannot supply a test command"

        detection_output='   ' detection_exit=0 expected_test_command='   '
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"' "blank detected test command blocks updates"

        ARGS+=("--test-cmd=   ")
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"' "blank explicit test command blocks updates"

        ARGS=(--major --no-push --test-cmd= "--repo=$PROJECT_DIR")
        detection_output='npm test' detection_exit=0 expected_test_command='npm test'
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.failed == 1 and .results[0].error_code == "test_command_unavailable"' "empty explicit command does not fall back to detection"

        ARGS=(--major --no-push "--repo=$PROJECT_DIR")
        detection_output='npm test' detection_exit=0
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.updated == 0 and .failed == 1 and .results[0].publication.no_push == true
             and .results[0].observed_command == "npm test"
             and .results[0].error == "Controlled transaction boundary"' "detected command reaches the transaction boundary"
        assert_dep_scan_result "$result" "$rc" 1 \
            '.results[0].deps_outdated_before == 1 and .results[0].deps_updated == 0' \
            "discovery is not counted as a verified update"

        detection_output='' detection_exit=42 expected_test_command='make check'
        ARGS+=(--test-cmd=make\ check)
        result=$(cmd_dep_update); rc=$?
        assert_dep_scan_result "$result" "$rc" 1 \
            '.updated == 0 and .failed == 1 and .results[0].deps_outdated_before == 1
             and .results[0].deps_updated == 0 and .results[0].observed_command == "make check"' "explicit command overrides failed automatic detection"
        result=$(_robot_docs_schemas); rc=$?
        assert_dep_scan_result "$result" "$rc" 0 \
            '.commands["dep-update"].data_schema.properties.results.items.properties |
             .deps_outdated_before.type == "integer" and .deps_updated.type == "integer"' \
            "advertised schema distinguishes discovery and verified update counts"
        [[ "$TF_ASSERTIONS_FAILED" -eq "$scan_failures_before" ]]
    )
}

test_detect_test_command_go_workspace_owned_tests() {
    (
        setup_test_env
        local before=$TF_ASSERTIONS_FAILED mode repo directory result rc index_before untracked_before
        # Native member validation has separate coverage; exercise source ownership
        # against the validated member list without invoking a package manager.
        dep_update_go_workspace_inputs() {
            printf '%s\n' '{"members":[{"project":"."},{"project":"nested/member space"}]}'
        }
        for mode in excluded root member; do
            repo="$TEMP_DIR/workspace-$mode"
            mkdir -p "$repo/nested/member space" "$repo/nested/not-member" "$repo/pkg" || return 1
            git init -q "$repo" || return 1
            printf 'go 1.20\nuse (\n .\n "./nested/member space"\n)\n' > "$repo/go.work"
            printf 'module example.test/root\n\ngo 1.20\n' > "$repo/go.mod"
            printf 'module example.test/member\n\ngo 1.20\n' > "$repo/nested/member space/go.mod"
            printf 'module example.test/nonmember\n\ngo 1.20\n' > "$repo/nested/not-member/go.mod"
            printf '/ignored_test.go\n' > "$repo/.gitignore"
            for directory in testdata .hidden _generated pkg/vendor nested/not-member; do
                mkdir -p "$repo/$directory" || return 1
                printf 'package excluded\n\nimport "testing"\n\nfunc TestExcluded(t *testing.T) { t.Fatal("outside selected package patterns") }\n' \
                    > "$repo/$directory/excluded_test.go"
            done
            printf 'package excluded\n' > "$repo/.hidden_test.go"
            printf 'package excluded\n' > "$repo/_ignored_test.go"
            case "$mode" in
                root) directory="$repo/pkg" ;;
                member) directory="$repo/nested/member space" ;;
                excluded) directory='' ;;
            esac
            if [[ -n "$directory" ]]; then
                printf 'package owned\n\nimport "testing"\n\nfunc TestOwned(t *testing.T) {}\n' > "$directory/owned_test.go"
            fi
            git -C "$repo" add --all || return 1
            printf 'package ignored\n' > "$repo/ignored_test.go"
            printf 'package untracked\n' > "$repo/untracked_test.go"
            index_before=$(git -C "$repo" hash-object .git/index) || return 1
            untracked_before=$(git -C "$repo" ls-files --others --exclude-standard) || return 1
            rc=0; result=$(detect_test_command "$repo" go) || rc=$?
            if [[ "$mode" == excluded ]]; then
                assert_not_equals 0 "$rc" 'Nonmember, Go-excluded and untracked tests cannot authorize a workspace test command'
                assert_equals '' "$result" 'No test command is emitted without a tracked test in an owned member'
            else
                assert_equals 0 "$rc" "$mode member tracked tests are discovered inside their own traversal root"
                assert_equals 'go test ./... ./nested/member\ space/...' "$result" 'The command retains every owned member, including the root and a path with spaces'
            fi
            assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" "$mode discovery preserves index bytes"
            assert_equals '' "$(git -C "$repo" diff --name-only)" "$mode discovery preserves all tracked source bytes"
            assert_equals "$untracked_before" "$(git -C "$repo" ls-files --others --exclude-standard)" "$mode discovery preserves untracked inputs"
        done
        cleanup_test_env
        [[ "$TF_ASSERTIONS_FAILED" -eq "$before" ]]
    )
}

#==============================================================================
# Main Test Runner
#==============================================================================

main() {
    echo "Running package manager detection tests..."
    echo ""

    # Invalid input tests
    run_test test_detect_returns_error_for_empty_path
    run_test test_detect_returns_error_for_nonexistent_path
    run_test test_detect_returns_empty_for_no_managers

    # npm/Node.js tests
    run_test test_detect_npm_via_package_json
    run_test test_detect_npm_via_package_lock
    run_test test_detect_yarn_via_yarn_lock
    run_test test_detect_pnpm_via_pnpm_lock
    run_test test_npm_package_json_takes_precedence_over_lock

    # Python tests
    run_test test_detect_pip_via_pyproject
    run_test test_detect_pip_via_requirements
    run_test test_detect_pip_via_setup_py
    run_test test_detect_pipenv_via_pipfile
    run_test test_pyproject_takes_precedence_over_requirements

    # Rust tests
    run_test test_detect_cargo_via_cargo_toml

    # Go tests
    run_test test_detect_go_via_go_mod

    # PHP tests
    run_test test_detect_composer_via_composer_json

    # Ruby tests
    run_test test_detect_bundler_via_gemfile

    # Java tests
    run_test test_detect_maven_via_pom_xml
    run_test test_detect_gradle_via_build_gradle
    run_test test_detect_gradle_via_build_gradle_kts
    run_test test_gradle_kts_takes_precedence_over_groovy

    # Multi-language tests
    run_test test_detect_multiple_managers_in_polyglot_project
    run_test test_detect_all_supported_managers

    # JSON format tests
    run_test test_output_is_valid_json
    run_test test_output_has_required_fields

    run_test test_dep_scan_npm_contract
    run_test test_dep_scan_other_manager_contracts
    run_test test_dep_scan_go_direct_requirements
    run_test test_dep_scan_native_go_workspace
    run_test test_dep_go_workspace_input_boundaries
    run_test test_dep_go_workspace_graph_failures
    run_test test_detect_test_command_go_workspace_owned_tests
    run_test test_dep_scan_composer_locked_direct_requirements
    run_test test_dep_scan_yarn_classic
    run_test test_dep_scan_pnpm_workspace
    run_test test_dep_discovery_native_bundler
    run_test test_dep_scan_pip_pins
    run_test test_node_manager_selection
    run_test test_dep_scan_cargo_workspace_contract
    run_test test_dep_scan_cargo_shared_native
    run_test test_cargo_workspace_test_command
    run_test test_dep_update_npm_workspace_test_scope
    run_test test_dep_update_manager_test_selection
    run_test test_dep_scan_missing_tools_and_partial_results
    run_test test_dep_update_counts_scan_failure
    run_test test_dep_update_discovery_deadline
    run_test test_dep_update_shares_discovery_budget
    run_test test_dep_scan_npm_lockfile_contract
    run_test test_dep_update_requires_test_command

    echo ""
    print_results
}

main "$@"

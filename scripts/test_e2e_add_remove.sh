#!/usr/bin/env bash
#
# E2E Test: ru add/remove workflow
# Tests adding and removing repositories from the config
#
# Test coverage:
#   - ru add adds repos to public.txt
#   - ru add validates repo format
#   - ru add detects duplicates
#   - ru add supports multiple repos at once
#   - ru list shows configured repos
#   - ru list --paths shows local paths
#   - ru remove removes repos from public.txt
#   - ru remove matches by owner/repo (not substring)
#   - ru remove handles not-found gracefully
#   - ru import --stars/--org/--user/--limit (controlled gh stub): visibility
#     routing, limits, --private, dry run, fail-closed listing, validation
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

#==============================================================================
# Tests: ru add
#==============================================================================

test_add_single_repo() {
    e2e_setup

    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    # Initialize config
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" add owner/repo 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "ru add exits with code 0"
    assert_contains "$output" "Added" "Output confirms repo added"
    assert_file_contains "$repos_file" "owner/repo" "public.txt contains the repo"

    e2e_cleanup
}

test_add_multiple_repos() {
    e2e_setup

    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add cli/cli charmbracelet/gum koalaman/shellcheck 2>&1

    assert_file_contains "$repos_file" "cli/cli" "public.txt contains cli/cli"
    assert_file_contains "$repos_file" "charmbracelet/gum" "public.txt contains charmbracelet/gum"
    assert_file_contains "$repos_file" "koalaman/shellcheck" "public.txt contains koalaman/shellcheck"

    e2e_cleanup
}

test_add_duplicate_repo() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo 2>&1

    local output
    output=$("$E2E_RU_SCRIPT" add owner/repo 2>&1)

    assert_contains "$output" "Already configured" "Duplicate is detected"

    e2e_cleanup
}

test_add_invalid_format() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local output
    output=$("$E2E_RU_SCRIPT" add "invalid-format" 2>&1)

    assert_contains "$output" "Invalid" "Invalid format is rejected"

    e2e_cleanup
}

test_add_and_remove_invalid_specs_fail() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt" exit_code

    exit_code=0
    "$E2E_RU_SCRIPT" add "invalid-format" >/dev/null 2>&1 || exit_code=$?
    assert_equals "4" "$exit_code" "add with only an invalid spec is a bad argument"
    exit_code=0
    "$E2E_RU_SCRIPT" add owner/good "invalid-format" >/dev/null 2>&1 || exit_code=$?
    assert_equals "1" "$exit_code" "add with a valid and an invalid spec is a partial failure"
    assert_file_contains "$repos_file" "owner/good" "the valid repo is still added"
    exit_code=0
    "$E2E_RU_SCRIPT" remove "invalid-format" >/dev/null 2>&1 || exit_code=$?
    assert_equals "4" "$exit_code" "remove with only an invalid spec is a bad argument"
    exit_code=0
    "$E2E_RU_SCRIPT" remove owner/good "invalid-format" >/dev/null 2>&1 || exit_code=$?
    assert_equals "1" "$exit_code" "remove with a valid and an invalid spec is a partial failure"

    e2e_cleanup
}

test_config_commands_print_one_json_result() {
    e2e_setup
    local out exit_code
    exit_code=0
    out=$("$E2E_RU_SCRIPT" --json init 2>/dev/null) || exit_code=$?
    assert_equals "0 init true 0" "$exit_code $(printf '%s\n' "$out" | jq -r '"\(.command) \(.data.created) \(._meta.exit_code)"' 2>/dev/null)" "init reports the created configuration"
    out=$("$E2E_RU_SCRIPT" --json init 2>/dev/null)
    assert_equals "false" "$(printf '%s\n' "$out" | jq -r '.data.created' 2>/dev/null)" "a second init reports the existing configuration"

    exit_code=0
    out=$("$E2E_RU_SCRIPT" --json add owner/one "invalid-format" 2>/dev/null) || exit_code=$?
    assert_equals "1" "$(printf '%s\n' "$out" | jq -s 'length' 2>/dev/null)" "add prints exactly one JSON document"
    assert_equals "1 owner/one invalid_format 1" \
        "$exit_code $(printf '%s\n' "$out" | jq -r '"\(.data.added[0].repo) \(.data.invalid[0].reason) \(._meta.exit_code)"' 2>/dev/null)" \
        "add reports the added and the invalid spec with the exit code"
    out=$("$E2E_RU_SCRIPT" --json add owner/one 2>/dev/null)
    assert_equals "owner/one public 0" "$(printf '%s\n' "$out" | jq -r '"\(.data.already_configured[0].repo) \(.data.already_configured[0].list) \(._meta.exit_code)"' 2>/dev/null)" \
        "a repeated add reports the repo as already configured"

    exit_code=0
    out=$("$E2E_RU_SCRIPT" --json remove owner/one owner/missing 2>/dev/null) || exit_code=$?
    assert_equals "0 owner/one owner/missing 0" \
        "$exit_code $(printf '%s\n' "$out" | jq -r '"\(.data.removed[0].repo) \(.data.not_found[0]) \(._meta.exit_code)"' 2>/dev/null)" \
        "remove reports the removed and the missing repo"
    exit_code=0
    out=$("$E2E_RU_SCRIPT" --json add 2>/dev/null) || exit_code=$?
    assert_equals "4 missing_repository 4" "$exit_code $(printf '%s\n' "$out" | jq -r '"\(.data.error.reason) \(._meta.exit_code)"' 2>/dev/null)" \
        "an add without a repo prints its refusal as JSON"

    e2e_cleanup
}

test_add_https_url() {
    e2e_setup

    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add "https://github.com/owner/repo" 2>&1

    assert_file_contains "$repos_file" "https://github.com/owner/repo" "HTTPS URL is added"

    e2e_cleanup
}

test_add_no_args() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" add 2>&1) || exit_code=$?

    assert_equals "4" "$exit_code" "ru add with no args exits with code 4"
    assert_contains "$output" "Usage" "Shows usage message"

    e2e_cleanup
}

#==============================================================================
# Tests: ru list
#==============================================================================

test_list_shows_repos() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo1 owner/repo2 2>&1

    local output
    output=$("$E2E_RU_SCRIPT" list 2>&1)

    assert_contains "$output" "owner/repo1" "list shows repo1"
    assert_contains "$output" "owner/repo2" "list shows repo2"

    e2e_cleanup
}

test_list_empty() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local output
    output=$("$E2E_RU_SCRIPT" list 2>&1)

    assert_contains "$output" "No repositories configured" "Empty list message shown"

    e2e_cleanup
}

test_list_paths_mode() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo 2>&1

    local output
    output=$("$E2E_RU_SCRIPT" list --paths 2>&1)

    # Should show a path containing the repo name
    assert_contains "$output" "repo" "Path output contains repo name"

    e2e_cleanup
}

#==============================================================================
# Tests: ru remove
#==============================================================================

test_remove_single_repo() {
    e2e_setup

    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo 2>&1

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" remove owner/repo 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "ru remove exits with code 0"
    assert_contains "$output" "Removed" "Output confirms repo removed"
    if [[ -f "$repos_file" ]] && ! grep -q "^owner/repo$" "$repos_file"; then
        pass "public.txt no longer contains the repo"
    else
        fail "public.txt no longer contains the repo"
    fi

    e2e_cleanup
}

test_remove_not_found() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" remove nonexistent/repo 2>&1) || exit_code=$?

    assert_equals "1" "$exit_code" "ru remove exits with code 1 for not found"
    assert_contains "$output" "Not found" "Not found message shown"

    e2e_cleanup
}

test_remove_no_substring_match() {
    e2e_setup

    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    # Add two repos with similar names
    "$E2E_RU_SCRIPT" add owner/repo owner/repo-extra 2>&1

    # Remove only owner/repo
    "$E2E_RU_SCRIPT" remove owner/repo 2>&1

    # owner/repo-extra should still be present
    assert_file_contains "$repos_file" "owner/repo-extra" "repo-extra still present after removing repo"

    e2e_cleanup
}

test_remove_no_args() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" remove 2>&1) || exit_code=$?

    assert_equals "4" "$exit_code" "ru remove with no args exits with code 4"
    assert_contains "$output" "Usage" "Shows usage message"

    e2e_cleanup
}

test_remove_preserves_comments() {
    e2e_setup

    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add owner/repo 2>&1

    # Add a comment manually
    echo "# My custom comment" >> "$repos_file"

    "$E2E_RU_SCRIPT" remove owner/repo 2>&1

    assert_file_contains "$repos_file" "My custom comment" "Comments are preserved"

    e2e_cleanup
}

#==============================================================================
# Tests: Private repos (--private flag)
#==============================================================================

test_add_private_repo() {
    e2e_setup

    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    local private_file="$XDG_CONFIG_HOME/ru/repos.d/private.txt"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" add --private secret/repo 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "ru add --private exits with code 0"
    assert_contains "$output" "Added" "Output confirms repo added"
    assert_contains "$output" "private" "Output mentions private"
    if [[ -f "$repos_file" ]] && ! grep -q "secret/repo" "$repos_file"; then
        pass "public.txt does NOT contain the private repo"
    else
        fail "public.txt does NOT contain the private repo"
    fi

    if [[ -f "$private_file" ]] && grep -q "secret/repo" "$private_file"; then
        pass "private.txt contains the private repo"
    else
        fail "private.txt should contain secret/repo"
    fi

    e2e_cleanup
}

test_list_public_filter() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add public/repo1 public/repo2 2>&1
    "$E2E_RU_SCRIPT" add --private private/repo 2>&1

    local output
    output=$("$E2E_RU_SCRIPT" list --public 2>&1)

    assert_contains "$output" "public/repo1" "Shows public repo1"
    assert_contains "$output" "public/repo2" "Shows public repo2"
    assert_not_contains "$output" "private/repo" "list --public excludes private repo"

    e2e_cleanup
}

test_list_private_filter() {
    e2e_setup

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add public/repo 2>&1
    "$E2E_RU_SCRIPT" add --private private/repo1 private/repo2 2>&1

    local output
    output=$("$E2E_RU_SCRIPT" list --private 2>&1)

    assert_contains "$output" "private/repo1" "Shows private repo1"
    assert_contains "$output" "private/repo2" "Shows private repo2"
    assert_not_contains "$output" "public/repo" "list --private excludes public repo"

    e2e_cleanup
}

test_remove_from_private() {
    e2e_setup

    local private_file="$XDG_CONFIG_HOME/ru/repos.d/private.txt"

    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add --private secret/repo 2>&1

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" remove secret/repo 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "ru remove exits with code 0 for private repo"
    assert_contains "$output" "Removed" "Output confirms repo removed"
    assert_contains "$output" "private" "Output mentions it was from private"

    if [[ -f "$private_file" ]] && grep -q "secret/repo" "$private_file"; then
        fail "private.txt should no longer contain secret/repo"
    else
        pass "secret/repo removed from private.txt"
    fi

    e2e_cleanup
}

#==============================================================================
# Tests: ru import from GitHub (--stars, --org, --user, --limit)
# A controlled gh stub stands in for GitHub: it proves the CLI wiring,
# selection, limits, visibility routing and failure handling, not live API
# behavior. Any call the stub does not expect exits 99.
#==============================================================================

create_import_gh_stub() {
    e2e_create_mock_gh_custom '
case "$*" in
    "auth status"*) exit 0 ;;
    "api --paginate user/starred?per_page=100 "*)
        printf "%s\t%s\n" starowner/public-one false starowner/secret-two true starowner/public-three false
        exit 0 ;;
    "repo list acme "*)
        printf "%s\t%s\n" acme/alpha false acme/beta false acme/gamma true
        exit 0 ;;
    "repo list missing "*)
        echo "GraphQL: Could not resolve to a User with the login of missing" >&2
        exit 1 ;;
esac
echo "unexpected gh call: $*" >&2
exit 99'
}

test_import_stars_routes_by_visibility() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    create_import_gh_stub
    local public_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    local private_file="$XDG_CONFIG_HOME/ru/repos.d/private.txt"

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" import --stars 2>&1) || exit_code=$?

    assert_equals "0" "$exit_code" "ru import --stars exits 0"
    assert_file_contains "$public_file" "starowner/public-one" "public starred repo goes to public.txt"
    assert_file_contains "$public_file" "starowner/public-three" "second public starred repo goes to public.txt"
    assert_file_contains "$private_file" "starowner/secret-two" "private starred repo goes to private.txt"
    assert_false "grep -q 'secret-two' '$public_file'" "private starred repo is not in public.txt"
    assert_false "grep -q '^.* gh api repos/' '$E2E_LOG_DIR/gh_calls.log'" "visibility comes from the listing, not per-repo lookups"
    assert_not_contains "$output" "unexpected gh call" "only expected gh calls are made"

    e2e_cleanup
}

test_import_org_limit_and_private() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    create_import_gh_stub
    local public_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    local private_file="$XDG_CONFIG_HOME/ru/repos.d/private.txt"

    local exit_code=0
    "$E2E_RU_SCRIPT" import --org=acme --limit=2 >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "ru import --org=acme --limit=2 exits 0"
    assert_file_contains "$public_file" "acme/alpha" "first org repo imported"
    assert_file_contains "$public_file" "acme/beta" "second org repo imported"
    assert_false "grep -q 'acme/gamma' '$public_file' '$private_file'" "--limit=2 stops after two repos"

    exit_code=0
    "$E2E_RU_SCRIPT" import --org=acme --private >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "ru import --org=acme --private exits 0"
    assert_file_contains "$private_file" "acme/gamma" "--private forces the remaining repo into private.txt"

    e2e_cleanup
}

test_import_dry_run_writes_nothing() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    create_import_gh_stub
    local repos_dir="$XDG_CONFIG_HOME/ru/repos.d"
    local before after
    before=$(cat "$repos_dir"/*.txt 2>/dev/null)

    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" import --stars --dry-run 2>&1) || exit_code=$?
    after=$(cat "$repos_dir"/*.txt 2>/dev/null)

    assert_equals "0" "$exit_code" "ru import --stars --dry-run exits 0"
    assert_contains "$output" "Import Preview" "dry run shows a preview"
    assert_equals "$before" "$after" "dry run leaves the repo lists unchanged"

    e2e_cleanup
}

test_import_failed_listing_imports_nothing() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    create_import_gh_stub
    local repos_dir="$XDG_CONFIG_HOME/ru/repos.d"
    local before after
    before=$(cat "$repos_dir"/*.txt 2>/dev/null)

    # acme lists fine, but missing fails: nothing may be imported
    local output exit_code=0
    output=$("$E2E_RU_SCRIPT" import --org=acme --user=missing 2>&1) || exit_code=$?
    after=$(cat "$repos_dir"/*.txt 2>/dev/null)

    assert_equals "3" "$exit_code" "a failed GitHub listing exits 3"
    assert_contains "$output" "Could not list GitHub user missing" "the failing source is named"
    assert_contains "$output" "Could not resolve" "gh's error is shown"
    assert_equals "$before" "$after" "nothing is imported when any listing fails"

    e2e_cleanup
}

test_import_github_argument_validation() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    create_import_gh_stub

    local args exit_code
    for args in "--stars --limit=0" "--stars --limit=two" "--org=bad.name" "--limit=3"; do
        exit_code=0
        # shellcheck disable=SC2086  # each case is a list of separate flags
        "$E2E_RU_SCRIPT" import $args >/dev/null 2>&1 || exit_code=$?
        assert_equals "4" "$exit_code" "ru import $args exits 4"
    done

    local out
    out=$("$E2E_RU_SCRIPT" --json import --stars --limit=0 2>/dev/null)
    assert_equals "invalid_limit 4" "$(printf '%s\n' "$out" | jq -r '"\(.data.error.reason) \(._meta.exit_code)"' 2>/dev/null)" \
        "a refused import prints its reason as JSON"
    exit_code=0
    out=$("$E2E_RU_SCRIPT" --json import --stars --dry-run 2>/dev/null) || exit_code=$?
    assert_equals "1" "$(printf '%s\n' "$out" | jq -s 'length' 2>/dev/null)" "an import prints exactly one JSON document"
    assert_equals "$exit_code true import" "$(printf '%s\n' "$out" | jq -r '"\(._meta.exit_code) \(.data.dry_run) \(.command)"' 2>/dev/null)" \
        "the import result carries the dry run and the exit code"

    e2e_cleanup
}

test_add_and_remove_visibility_flags() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local exit_code=0 out
    "$E2E_RU_SCRIPT" add --public octocat/pub-one >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "ru add --public exits 0"
    assert_file_contains "$RU_CONFIG_DIR/repos.d/public.txt" "octocat/pub-one" "ru add --public writes to public.txt"

    exit_code=0
    out=$("$E2E_RU_SCRIPT" --json add --public --private octocat/both 2>/dev/null) || exit_code=$?
    assert_equals "4" "$exit_code" "ru add --public --private exits 4"
    assert_equals "conflicting_visibility_flags 4" "$(printf '%s\n' "$out" | jq -r '"\(.data.error.reason) \(._meta.exit_code)"' 2>/dev/null)"         "ru add --public --private reports conflicting_visibility_flags in JSON"

    # Negative: --private must not remove a repo that lives only in public.txt
    exit_code=0
    "$E2E_RU_SCRIPT" remove --private octocat/pub-one >/dev/null 2>&1 || exit_code=$?
    assert_equals "1" "$exit_code" "ru remove --private refuses to touch public-only repo"
    assert_file_contains "$RU_CONFIG_DIR/repos.d/public.txt" "octocat/pub-one" "public.txt entry remains intact after remove --private"

    # Put the same repo in both public.txt and private.txt to prove targeted removal
    "$E2E_RU_SCRIPT" add --public octocat/dual >/dev/null 2>&1
    printf '%s\n' "octocat/dual" >> "$RU_CONFIG_DIR/repos.d/private.txt"
    assert_file_contains "$RU_CONFIG_DIR/repos.d/public.txt" "octocat/dual" "octocat/dual in public.txt"
    assert_file_contains "$RU_CONFIG_DIR/repos.d/private.txt" "octocat/dual" "octocat/dual in private.txt"

    exit_code=0
    "$E2E_RU_SCRIPT" remove --private octocat/dual >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "ru remove --private exits 0"
    assert_file_contains "$RU_CONFIG_DIR/repos.d/public.txt" "octocat/dual" "ru remove --private keeps public.txt entry"
    assert_false "grep -q 'octocat/dual' '$RU_CONFIG_DIR/repos.d/private.txt'" "ru remove --private deletes private.txt entry"

    exit_code=0
    "$E2E_RU_SCRIPT" remove --public octocat/dual >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "ru remove --public exits 0"
    assert_false "grep -q 'octocat/dual' '$RU_CONFIG_DIR/repos.d/public.txt'" "ru remove --public deletes public.txt entry"

    exit_code=0
    out=$("$E2E_RU_SCRIPT" --json remove --public --private octocat/pub-one 2>/dev/null) || exit_code=$?
    assert_equals "4" "$exit_code" "ru remove --public --private exits 4"
    assert_equals "conflicting_visibility_flags 4" "$(printf '%s\n' "$out" | jq -r '"\(.data.error.reason) \(._meta.exit_code)"' 2>/dev/null)"         "ru remove --public --private reports conflicting_visibility_flags in JSON"

    exit_code=0
    "$E2E_RU_SCRIPT" remove --private >/dev/null 2>&1 || exit_code=$?
    assert_equals "4" "$exit_code" "ru remove --private without repo exits 4"

    e2e_cleanup
}

test_import_github_space_separated_flags() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    create_import_gh_stub

    local exit_code=0 out_eq out_space out_lead
    out_eq=$("$E2E_RU_SCRIPT" --json import --org=acme --limit=1 --dry-run 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "ru import --org=acme --limit=1 --dry-run exits 0"

    exit_code=0
    out_space=$("$E2E_RU_SCRIPT" --json import --org acme --limit 1 --dry-run 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "ru import --org acme --limit 1 --dry-run exits 0"

    exit_code=0
    out_lead=$("$E2E_RU_SCRIPT" --json --org acme --limit 1 --dry-run import 2>/dev/null) || exit_code=$?
    assert_equals "0" "$exit_code" "ru --org acme --limit 1 --dry-run import exits 0"

    assert_equals "$(printf '%s\n' "$out_eq" | jq -c '.data')" "$(printf '%s\n' "$out_space" | jq -c '.data')"         "space-separated import flags match equals form"
    assert_equals "$(printf '%s\n' "$out_eq" | jq -c '.data')" "$(printf '%s\n' "$out_lead" | jq -c '.data')"         "leading import flags match trailing form"

    e2e_cleanup
}

test_named_checkout_configuration_round_trip() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    local out rc=0 paths
    out=$("$E2E_RU_SCRIPT" --json add 'owner/project@main as project-main' \
        'https://github.com/owner/project.git@release in clients/acme as project-stable' 2>"$E2E_LOG_DIR/named-add.stderr") || rc=$?
    assert_equals 0 "$rc" 'Distinct pinned checkouts can be added together'
    assert_equals 2 "$(printf '%s\n' "$out" | jq '.data.added | length')" 'Both named checkouts are actually added'
    rc=0
    out=$("$E2E_RU_SCRIPT" --json add --private 'git@github.com:owner/project.git@review in experiments as project-review' 2>/dev/null) || rc=$?
    assert_equals 0 "$rc" 'A separate private-list checkout can share the repository identity'
    assert_equals 1 "$(printf '%s\n' "$out" | jq '.data.added | length')" 'Private-list checkout is not lost as a duplicate'
    out=$("$E2E_RU_SCRIPT" --json add 'ssh://git@github.com/owner/project.git@main as project-main' 2>/dev/null)
    assert_equals 0 "$(printf '%s\n' "$out" | jq '.data.added | length')" 'Equivalent URL spelling does not duplicate the same checkout'
    assert_equals 1 "$(printf '%s\n' "$out" | jq '.data.already_configured | length')" 'Equivalent checkout remains explicitly reported as a duplicate'
    paths=$("$E2E_RU_SCRIPT" list --paths 2>/dev/null)
    assert_equals 3 "$(printf '%s\n' "$paths" | wc -l | tr -d ' ')" 'All three configured destinations remain discoverable'
    assert_contains "$paths" "$RU_PROJECTS_DIR/project-main" 'Default named path resolves'
    assert_contains "$paths" "$RU_PROJECTS_DIR/clients/acme/project-stable" 'Grouped pinned path resolves'
    assert_contains "$paths" "$RU_PROJECTS_DIR/experiments/project-review" 'Private grouped path resolves'

    rc=0
    out=$("$E2E_RU_SCRIPT" --json remove 'git@github.com:owner/project.git@release in clients/acme as project-stable' 2>/dev/null) || rc=$?
    assert_equals 0 "$rc" 'Qualified removal accepts equivalent repository URL spelling'
    assert_file_contains "$RU_CONFIG_DIR/repos.d/public.txt" 'owner/project@main as project-main' 'Qualified removal preserves another branch checkout'
    assert_file_contains "$RU_CONFIG_DIR/repos.d/private.txt" 'project-review' 'Qualified removal preserves a separate private checkout'
    assert_false "grep -q 'project-stable' '$RU_CONFIG_DIR/repos.d/public.txt'" 'Only the specified checkout is removed'
    rc=0
    "$E2E_RU_SCRIPT" --json remove owner/project >/dev/null 2>&1 || rc=$?
    assert_equals 0 "$rc" 'An unqualified repository removal still selects all of its checkouts'
    assert_equals '' "$("$E2E_RU_SCRIPT" list --paths 2>/dev/null)" 'Unqualified removal leaves no configured clone of that repository'
    e2e_cleanup
}

test_checkout_configuration_refuses_invalid_and_colliding_specs() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    "$E2E_RU_SCRIPT" add 'owner/project@main as shared' >/dev/null 2>&1
    local before out rc spec
    before=$(cat "$RU_CONFIG_DIR/repos.d/public.txt")
    for spec in 'other/project as shared' 'owner/project@release as shared' \
        'owner/project as ../escape' 'owner/project@-unsafe as other' 'owner/project in a in b'; do
        rc=0
        out=$("$E2E_RU_SCRIPT" --json add "$spec" 2>/dev/null) || rc=$?
        assert_equals 4 "$rc" 'Invalid or conflicting selection is refused by add'
        assert_equals 1 "$(printf '%s\n' "$out" | jq '.data.invalid | length')" 'Rejected selection is represented in machine output'
        assert_equals "$before" "$(cat "$RU_CONFIG_DIR/repos.d/public.txt")" 'Refused selection preserves the exact configured entries'
    done
    for spec in 'owner/project as ../escape' 'owner/project@-unsafe as other'; do
        rc=0
        "$E2E_RU_SCRIPT" --json remove "$spec" >/dev/null 2>&1 || rc=$?
        assert_equals 4 "$rc" 'Invalid qualified removal cannot broaden into a repository-wide removal'
        assert_equals "$before" "$(cat "$RU_CONFIG_DIR/repos.d/public.txt")" 'Invalid removal preserves all existing selections'
    done
    e2e_cleanup
}

test_import_linked_checkouts_with_full_layout() {
    e2e_setup
    export RU_LAYOUT=full
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    local origin='ssh://deploy@forge.example/acme/lib.git' result rc=0
    local clone="$RU_PROJECTS_DIR/forge.example/acme/libs/lib" tagged="$RU_PROJECTS_DIR/older"
    mkdir -p "$clone"
    git init -q --initial-branch=main "$clone" || return 1
    git -C "$clone" -c user.name=Fixture -c user.email=fixture@example.test commit -q --allow-empty -m initial || return 1
    git -C "$clone" remote add origin "$origin"
    git -C "$clone" update-ref refs/remotes/origin/main HEAD
    git -C "$clone" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    git -C "$clone" branch --set-upstream-to=origin/main main >/dev/null || return 1
    git -C "$clone" -c user.name=Fixture -c user.email=fixture@example.test tag -a v1.0 -m release || return 1
    git -C "$clone" worktree add -q --detach "$tagged" HEAD || return 1
    result=$("$E2E_RU_SCRIPT" import --from-checkouts --public --dry-run --json 2>/dev/null) || return 1
    assert_equals "$origin in libs" "$(jq -r --arg p "$clone" '.data.selections[]|select(.path==$p)|.spec' <<< "$result")" 'The full-layout group retains its unpinned default branch'
    assert_equals "$origin@v1.0 as older" "$(jq -r --arg p "$tagged" '.data.selections[]|select(.path==$p)|.spec' <<< "$result")" 'A linked, detached checkout retains its tag and local directory'
    git -C "$clone" config branch.main.merge refs/heads/other
    result=$("$E2E_RU_SCRIPT" import --from-checkouts --public --json 2>/dev/null) || rc=$?
    assert_equals "1 $clone" "$rc $(jq -r '.data.invalid[]' <<< "$result")" 'An incompatible tracking branch is reported rather than repinned'
    assert_equals "$tagged" "$(jq -r '.data.selections[].path' <<< "$result")" 'The independent tagged checkout remains eligible'
    unset RU_LAYOUT
    e2e_cleanup
}

test_import_existing_checkouts_in_place() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    local clone="$RU_PROJECTS_DIR/clients/east/app" list="$RU_CONFIG_DIR/repos.d/private.txt" result rc=0
    mkdir -p "$clone"
    git init -q --initial-branch=release "$clone" || return 1
    git -C "$clone" -c user.name=Fixture -c user.email=fixture@example.test commit -q --allow-empty -m initial || return 1
    git -C "$clone" remote add origin git@forge.example:team/product.git
    git -C "$clone" update-ref refs/remotes/origin/release HEAD
    printf 'local work\n' > "$clone/draft"
    git -C "$clone" add draft
    git init -q "$clone/nested"
    ln -s "$clone" "$RU_PROJECTS_DIR/alias"
    result=$("$E2E_RU_SCRIPT" import --from-checkouts --private --dry-run --json 2>/dev/null) || return 1
    assert_equals 1 "$(jq -r '.data.imported.private' <<< "$result")" 'Preview finds only the outer checkout'
    local preview
    preview=$(jq -c '.data.selections' <<< "$result")
    assert_equals "$clone" "$(jq -r '.[0].path' <<< "$preview")" 'Preview identifies the physical checkout destination'
    assert_equals private "$(jq -r '.[0].list' <<< "$preview")" 'Preview identifies the destination list'
    assert_false "[ -f '$list' ] && grep -q 'product' '$list'" 'Preview leaves the configuration alone'
    result=$("$E2E_RU_SCRIPT" import --from-checkouts --private --json 2>/dev/null) || return 1
    assert_equals 1 "$(jq -r '.data.imported.private' <<< "$result")" 'The existing checkout is adopted'
    assert_equals "$preview" "$(jq -c '.data.selections' <<< "$result")" 'Execution registers exactly what the preview selected'
    assert_file_contains "$list" 'git@forge.example:team/product.git@release in clients/east as app' 'The origin, branch, nested group and name round-trip'
    assert_equals "$clone" "$("$E2E_RU_SCRIPT" list --paths 2>/dev/null)" 'Ordinary sync selection resolves to the original directory'
    assert_equals 'local work' "$(git -C "$clone" show :draft)" 'The original index contents survive import'
    git init -q "$RU_PROJECTS_DIR/unpublished"
    result=$("$E2E_RU_SCRIPT" import --from-checkouts --private --json 2>/dev/null) || rc=$?
    assert_equals '1 1 1' "$rc $(jq -r '[.data.duplicates,(.data.invalid|length)]|join(" ")' <<< "$result")" 'Repeated import reports the duplicate and the unrepresentable checkout'
    assert_equals '[]' "$(jq -c '.data.selections' <<< "$result")" 'A duplicate or rejected checkout is never reported as newly registered'
    e2e_cleanup
}

test_import_preserves_clone_transport() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    local input="$E2E_TEMP_DIR/urls" list="$XDG_CONFIG_HOME/ru/repos.d/private.txt" rc=0
    local url='git@fleet.example:team/project.git' remote="$E2E_TEMP_DIR/remote.git"
    git init -q --bare --initial-branch=main "$remote"
    git -c user.name=Fixture -c user.email=fixture@example.test -C "$remote" update-ref refs/heads/main \
        "$(printf 'initial\n' | git -c user.name=Fixture -c user.email=fixture@example.test -C "$remote" commit-tree "$(git -C "$remote" mktree </dev/null)")"
    printf '%s\n' "$url" > "$input"
    "$E2E_RU_SCRIPT" import --private "$input" >/dev/null 2>&1 || rc=$?
    assert_equals 0 "$rc" 'An SSH repository imports successfully'
    assert_file_contains "$list" "$url" 'Import retains the explicit clone URL'
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$remote.insteadOf" GIT_CONFIG_VALUE_0="$url" \
        GIT_ALLOW_PROTOCOL=file "$E2E_RU_SCRIPT" sync --non-interactive >/dev/null 2>&1 || rc=$?
    assert_equals 0 "$rc" 'Sync clones using the imported transport'
    assert_equals "$(git -C "$remote" rev-parse HEAD)" "$(git -C "$RU_PROJECTS_DIR/project" rev-parse HEAD)" 'The imported clone contains the expected commit'
    printf '%s\n' 'http://example:password@forge.example/team/internal.git' 'ssh://employee@forge.example/team/other' > "$input"
    "$E2E_RU_SCRIPT" import --private "$input" >/dev/null 2>&1
    assert_file_contains "$list" 'http://forge.example/team/internal.git' 'HTTP transport is preserved without credentials'
    assert_file_contains "$list" 'ssh://employee@forge.example/team/other' 'SSH username is preserved on the default port'
    e2e_cleanup
}

test_import_preserves_distinct_checkout_selections() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    create_import_gh_stub
    "$E2E_RU_SCRIPT" add 'owner/project@main as project-main' >/dev/null 2>&1
    local input="$E2E_TEMP_DIR/checkouts.txt" out rc=0
    printf '%s\n' 'owner/project@release as project-stable' \
        'git@github.com:owner/project.git@main as project-main' \
        'other/project as project-main' 'owner/project as ../escape' > "$input"
    out=$("$E2E_RU_SCRIPT" --json import --public "$input" 2>/dev/null) || rc=$?
    assert_equals 1 "$rc" 'Import reports partial success when other requested selections are invalid'
    assert_equals 1 "$(printf '%s\n' "$out" | jq '.data.imported.public')" 'Import retains a distinct branch and directory for the same repository'
    assert_equals 1 "$(printf '%s\n' "$out" | jq '.data.duplicates')" 'Import coalesces only the equivalent checkout'
    assert_equals 2 "$(printf '%s\n' "$out" | jq '.data.invalid | length')" 'Import identifies unsafe and conflicting destinations'
    assert_equals 2 "$("$E2E_RU_SCRIPT" list --paths 2>/dev/null | wc -l | tr -d ' ')" 'Imported selections are usable by ordinary list resolution'
    assert_file_contains "$RU_CONFIG_DIR/repos.d/public.txt" 'project-stable' 'Imported pinned checkout is durable'
    assert_false "grep -q 'other/project\\|escape' '$RU_CONFIG_DIR/repos.d/public.txt'" 'Refused import entries never enter the configuration'
    e2e_cleanup
}

#==============================================================================
# Run Tests
#==============================================================================

test_custom_lists_and_partial_checkout_removal() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1
    local lists="$XDG_CONFIG_HOME/ru/repos.d" out rc=0 before
    printf '%s\n' 'owner/project@main in clients as customer-main' > "$lists/clients.txt"
    out=$("$E2E_RU_SCRIPT" add --json 'git@github.com:owner/project.git@main in clients as customer-main' 2>/dev/null)
    assert_equals '0 clients' "$(printf '%s\n' "$out" | jq -r '"\(.data.added|length) \(.data.already_configured[0].list)"')" "Custom list participates in duplicate selection"
    out=$("$E2E_RU_SCRIPT" add --json 'other/project in clients as customer-main' 2>/dev/null) || rc=$?
    assert_equals '4 path_collision' "$rc $(printf '%s\n' "$out" | jq -r '.data.invalid[0].reason')" "Another list cannot claim a custom list destination"

    before=$(cat "$lists/public.txt")
    printf '%s\n' 'owner/project@release as customer-stable' \
        'owner/project@main in clients as customer-main' \
        'other/project in clients as customer-main' > "$E2E_TEMP_DIR/checkouts.txt"
    rc=0
    out=$("$E2E_RU_SCRIPT" import --json --public --dry-run "$E2E_TEMP_DIR/checkouts.txt" 2>/dev/null) || rc=$?
    assert_equals '1 1 1 1' "$rc $(printf '%s\n' "$out" | jq -r '"\(.data.imported.public) \(.data.duplicates) \(.data.invalid|length)"')" "Import preview uses complete selections across custom lists"
    assert_equals "$before" "$(cat "$lists/public.txt")" "Import preview preserves the target list"

    "$E2E_RU_SCRIPT" add --private 'owner/project@release in releases as customer-stable' >/dev/null 2>&1
    rc=0
    "$E2E_RU_SCRIPT" remove 'owner/project@release' >/dev/null 2>&1 || rc=$?
    assert_equals '0' "$rc" "A branch-only qualifier selects its named checkout"
    assert_file_contains "$lists/clients.txt" 'customer-main' "Branch-only removal preserves the other configured pin"
    assert_false "grep -q customer-stable '$lists/private.txt'" "Branch-only removal removes the requested pin"

    "$E2E_RU_SCRIPT" add --private 'owner/project@review in experiments as customer-review' >/dev/null 2>&1
    "$E2E_RU_SCRIPT" remove 'owner/project in clients' >/dev/null 2>&1
    assert_false "grep -q customer-main '$lists/clients.txt'" "Group-only removal selects the matching checkout"
    assert_file_contains "$lists/private.txt" 'customer-review' "Group-only removal preserves other groups"
    "$E2E_RU_SCRIPT" remove 'owner/project as customer-review' >/dev/null 2>&1
    assert_false "grep -q customer-review '$lists/private.txt'" "Name-only removal selects the matching checkout"
    e2e_cleanup
}

run_test test_add_single_repo
run_test test_custom_lists_and_partial_checkout_removal
run_test test_add_multiple_repos
run_test test_add_duplicate_repo
run_test test_named_checkout_configuration_round_trip
run_test test_checkout_configuration_refuses_invalid_and_colliding_specs
run_test test_import_preserves_distinct_checkout_selections
run_test test_import_preserves_clone_transport
run_test test_import_existing_checkouts_in_place
run_test test_import_linked_checkouts_with_full_layout
run_test test_add_invalid_format
run_test test_add_and_remove_invalid_specs_fail
run_test test_config_commands_print_one_json_result
run_test test_add_https_url
run_test test_add_no_args
run_test test_list_shows_repos
run_test test_list_empty
run_test test_list_paths_mode
run_test test_remove_single_repo
run_test test_remove_not_found
run_test test_remove_no_substring_match
run_test test_remove_no_args
run_test test_remove_preserves_comments
run_test test_add_private_repo
run_test test_list_public_filter
run_test test_list_private_filter
run_test test_remove_from_private
run_test test_import_stars_routes_by_visibility
run_test test_import_org_limit_and_private
run_test test_import_dry_run_writes_nothing
run_test test_import_failed_listing_imports_nothing
run_test test_import_github_argument_validation
run_test test_add_and_remove_visibility_flags
test_add_remove_reject_unknown_options_and_empty_group() {
    e2e_setup
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local rc=0 out="" summary=""
    local jq_reason_exit='"\(.data.error.reason) \(._meta.exit_code)"'
    out=$("$E2E_RU_SCRIPT" --json add --check 2>/dev/null) || rc=$?
    assert_equals "4" "$rc" "ru add --check exits 4"
    summary=$(printf "%s\n" "$out" | jq -r "$jq_reason_exit" 2>/dev/null)
    assert_equals "unknown_option 4" "$summary" "ru --json add --check emits unknown_option refusal"

    rc=0
    out=$("$E2E_RU_SCRIPT" --json remove --check 2>/dev/null) || rc=$?
    assert_equals "4" "$rc" "ru remove --check exits 4"
    summary=$(printf "%s\n" "$out" | jq -r "$jq_reason_exit" 2>/dev/null)
    assert_equals "unknown_option 4" "$summary" "ru --json remove --check emits unknown_option refusal"

    rc=0
    out=$("$E2E_RU_SCRIPT" --json add --group "" owner/repo 2>/dev/null) || rc=$?
    assert_equals "4" "$rc" "ru add --group empty exits 4"
    local empty_group_meta=""
    empty_group_meta=$(printf "%s\n" "$out" | jq -r "._meta.exit_code" 2>/dev/null)
    assert_equals "4" "$empty_group_meta" "ru --json add --group empty preserves exit_code 4"

    # Positive control: valid --group writes 'owner/repo in custom' to public.txt and remove cleans it safely
    rc=0
    "$E2E_RU_SCRIPT" --json add --group custom owner/sample-repo >/dev/null 2>&1 || rc=$?
    assert_equals "0" "$rc" "ru add --group custom exits 0"
    assert_file_contains "$RU_CONFIG_DIR/repos.d/public.txt" "owner/sample-repo in custom" "grouped repo entry written to public.txt"

    rc=0
    "$E2E_RU_SCRIPT" --json remove owner/sample-repo >/dev/null 2>&1 || rc=$?
    assert_equals "0" "$rc" "ru remove cleans repo safely"

    e2e_cleanup
}

run_test test_import_github_space_separated_flags
run_test test_add_remove_reject_unknown_options_and_empty_group

print_results
exit "$(get_exit_code)"

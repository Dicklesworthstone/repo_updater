#!/usr/bin/env bash
#
# E2E Test: ru status workflow
# Tests status display for multiple repos, fetch modes
#
# Test coverage:
#   - Multi-repo status display
#   - --fetch mode (default) updates from remote
#   - --no-fetch mode uses cached state
#   - Status correctly shows current/ahead/behind/diverged
#   - Dirty repo detection
#
# shellcheck disable=SC2034  # Variables used by sourced functions
# shellcheck disable=SC1091  # Sourced files checked separately
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test_e2e_framework.sh
source "$SCRIPT_DIR/test_e2e_framework.sh"

#==============================================================================
# Helper Functions
#==============================================================================

# Create a bare "remote" repository with initial commit
create_remote_repo() {
    local name="$1"
    local remote_dir="$E2E_TEMP_DIR/remotes/$name.git"
    local work_dir="$E2E_TEMP_DIR/work/$name"

    mkdir -p "$remote_dir" "$work_dir"
    git init --bare "$remote_dir" >/dev/null 2>&1
    git -C "$remote_dir" symbolic-ref HEAD refs/heads/main

    git clone "$remote_dir" "$work_dir" >/dev/null 2>&1
    git -C "$work_dir" config user.email "test@test.com"
    git -C "$work_dir" config user.name "Test User"
    git -C "$work_dir" checkout -b main 2>/dev/null || true
    echo "content for $name" > "$work_dir/file.txt"
    git -C "$work_dir" add file.txt
    git -C "$work_dir" commit -m "Initial commit" >/dev/null 2>&1
    git -C "$work_dir" push -u origin main >/dev/null 2>&1

    echo "$remote_dir"
}

# Clone a repo to projects dir (simulating already-cloned repo)
# Adds a "test-fetch" remote for actual git operations while setting origin to match config.
clone_to_projects() {
    local remote_dir="$1"
    local name="$2"
    local target="$TEST_PROJECTS_DIR/$name"

    git clone "$remote_dir" "$target" >/dev/null 2>&1
    git -C "$target" config user.email "test@test.com"
    git -C "$target" config user.name "Test User"
    # Keep a reference to the actual bare repo for fetching in tests
    git -C "$target" remote add test-fetch "$remote_dir" 2>/dev/null || true
    # Set origin URL to match config (testowner/$name) for mismatch detection to pass
    git -C "$target" remote set-url origin "https://github.com/testowner/$name" 2>/dev/null

    echo "$target"
}

# Add commit to work dir and push (simulates remote change)
add_remote_commit() {
    local work_dir="$1"
    local msg="${2:-Remote change}"

    echo "$msg" >> "$work_dir/file.txt"
    git -C "$work_dir" add file.txt
    git -C "$work_dir" commit -m "$msg" >/dev/null 2>&1
    git -C "$work_dir" push >/dev/null 2>&1
}

# Add local commit without push
add_local_commit() {
    local repo_dir="$1"
    local msg="${2:-Local change}"

    echo "$msg" >> "$repo_dir/file.txt"
    git -C "$repo_dir" add file.txt
    git -C "$repo_dir" commit -m "$msg" >/dev/null 2>&1
}

# Make repo dirty
make_dirty() {
    local repo_dir="$1"
    echo "dirty content" >> "$repo_dir/file.txt"
}

# Set up status test environment (calls e2e_setup + creates mock gh + projects dir)
setup_status_env() {
    e2e_setup

    # Create mock gh for auth check
    cat > "$E2E_MOCK_BIN/gh" << 'EOF'
#!/usr/bin/env bash
if [[ "$1" == "auth" && "$2" == "status" ]]; then
    echo "Logged in to github.com as testuser"
    exit 0
elif [[ "$1" == "repo" && "$2" == "clone" ]]; then
    shift 2
    source="$1"
    target="$2"
    shift 2
    git clone "$source" "$target" "$@" 2>&1
    exit $?
else
    echo "Mock gh: unhandled command: $*" >&2
    exit 1
fi
EOF
    chmod +x "$E2E_MOCK_BIN/gh"

    # Projects directory
    export TEST_PROJECTS_DIR="$E2E_TEMP_DIR/projects"
    mkdir -p "$TEST_PROJECTS_DIR"
}

# Initialize ru config
init_test_config() {
    "$E2E_RU_SCRIPT" init >/dev/null 2>&1

    local config_file="$XDG_CONFIG_HOME/ru/config"
    local tmp_file="$config_file.tmp"

    # Use temp file approach for macOS/Linux compatibility (sed -i differs)
    if grep -q "^PROJECTS_DIR=" "$config_file" 2>/dev/null; then
        sed "s|^PROJECTS_DIR=.*|PROJECTS_DIR=$TEST_PROJECTS_DIR|" "$config_file" > "$tmp_file" && mv "$tmp_file" "$config_file"
    else
        echo "PROJECTS_DIR=$TEST_PROJECTS_DIR" >> "$config_file"
    fi
    # LAYOUT=flat is already the default, no need to change
}

# Add repo URL to config (must look like owner/repo for parsing)
add_repo_to_config() {
    local repo_name="$1"
    local repos_file="$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    echo "testowner/$repo_name" >> "$repos_file"
}

#==============================================================================
# Tests: Basic Status
#==============================================================================

test_status_shows_current() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "current-test")
    clone_to_projects "$remote" "current-test"

    init_test_config
    add_repo_to_config "current-test"

    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)
    local exit_code=$?

    assert_equals "0" "$exit_code" "status exits with code 0"
    assert_contains "$output" "current" "Shows 'current' status"

    e2e_cleanup
}

test_status_shows_behind() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "behind-test")
    clone_to_projects "$remote" "behind-test"

    # Add commit to remote (via work dir)
    add_remote_commit "$E2E_TEMP_DIR/work/behind-test" "New remote commit"

    # Fetch from local test-fetch remote to update origin tracking refs offline
    git -C "$TEST_PROJECTS_DIR/behind-test" fetch test-fetch >/dev/null 2>&1
    git -C "$TEST_PROJECTS_DIR/behind-test" update-ref refs/remotes/origin/main refs/remotes/test-fetch/main 2>/dev/null || true

    init_test_config
    add_repo_to_config "behind-test"

    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    assert_contains "$output" "behind" "Shows 'behind' status"

    e2e_cleanup
}

test_status_shows_ahead() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "ahead-test")
    clone_to_projects "$remote" "ahead-test"

    # Add local commit without pushing
    add_local_commit "$TEST_PROJECTS_DIR/ahead-test" "Local commit"

    init_test_config
    add_repo_to_config "ahead-test"

    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    assert_contains "$output" "ahead" "Shows 'ahead' status"

    e2e_cleanup
}

test_status_shows_diverged() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "diverged-test")
    clone_to_projects "$remote" "diverged-test"

    # Add local commit
    add_local_commit "$TEST_PROJECTS_DIR/diverged-test" "Local diverge"

    # Add remote commit
    add_remote_commit "$E2E_TEMP_DIR/work/diverged-test" "Remote diverge"

    # Fetch from local test-fetch remote to update origin tracking refs offline
    git -C "$TEST_PROJECTS_DIR/diverged-test" fetch test-fetch >/dev/null 2>&1
    git -C "$TEST_PROJECTS_DIR/diverged-test" update-ref refs/remotes/origin/main refs/remotes/test-fetch/main 2>/dev/null || true

    init_test_config
    add_repo_to_config "diverged-test"

    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    assert_contains "$output" "diverged" "Shows 'diverged' status"

    e2e_cleanup
}

test_status_shows_dirty() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "dirty-test")
    clone_to_projects "$remote" "dirty-test"

    # Make it dirty
    make_dirty "$TEST_PROJECTS_DIR/dirty-test"

    init_test_config
    add_repo_to_config "dirty-test"

    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    # Dirty indicator is typically * or similar
    assert_contains "$output" "*" "Shows dirty indicator"

    e2e_cleanup
}

#==============================================================================
# Tests: Multi-Repo Status
#==============================================================================

test_status_inspects_submodules_and_reports_unreadable_indexes() {
    setup_status_env
    init_test_config
    local remote repo sub_remote output rc=0
    remote=$(create_remote_repo status-inspection)
    repo=$(clone_to_projects "$remote" status-inspection)
    sub_remote=$(create_remote_repo status-child)
    git -c protocol.file.allow=always -C "$repo" submodule add --quiet "$sub_remote" nested || return 1
    git -C "$repo" commit -qm "Add submodule" || return 1
    git -C "$repo" config submodule.nested.ignore all
    printf 'uncommitted work\n' > "$repo/nested/new-file"
    add_repo_to_config status-inspection
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive) || rc=$?
    assert_equals 0 "$rc" "A readable checkout with a dirty submodule is classified"
    assert_equals '["ahead",true]' "$(jq -c '.data.repos[0] | [.status,.dirty]' <<< "$output")" \
        "Configured ignore rules cannot conceal work inside a submodule"

    mv "$repo/.git/index" "$E2E_TEMP_DIR/original-index"
    printf 'unreadable index\n' > "$repo/.git/index"
    rc=0
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive 2> "$E2E_LOG_DIR/unreadable-index.stderr") || rc=$?
    assert_equals 1 "$rc" "A failed worktree inspection fails the status command"
    assert_equals '["inspection_failed",null,-1,-1]' \
        "$(jq -c '.data.repos[0] | [.status,.dirty,.ahead,.behind]' <<< "$output")" "Unreadable index has no invented state"
    assert_equals 'unreadable index' "$(cat "$repo/.git/index")" "Read-only status preserves the unreadable index"
    e2e_preserve_on_failure
    e2e_cleanup
}

test_status_reports_checkout_interventions() {
    setup_status_env
    init_test_config
    local remote clone sibling output rc=0 saved before
    remote=$(create_remote_repo "held")
    clone=$(clone_to_projects "$remote" "held")
    add_repo_to_config held
    git -C "$clone" config "url.file://$remote.insteadOf" https://github.com/testowner/held
    sibling="$TEST_PROJECTS_DIR/sibling"
    git -C "$clone" worktree add -qb other "$sibling" HEAD || return 1
    git -C "$sibling" branch -u origin/main >/dev/null
    echo 'testowner/held as sibling' >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"

    printf 'staged edit\n' > "$clone/file.txt"
    git -C "$clone" add file.txt
    printf 'working edit\n' > "$clone/file.txt"
    saved=$(git -C "$clone" stash create) || return 1
    git -C "$clone" update-ref refs/worktree/ru/autostash-recovery "$saved" "" || return 1
    before=$(git -C "$clone" rev-parse --path-format=absolute --git-path FETCH_HEAD)
    printf 'preserve interrupted fetch evidence\n' > "$before"
    output=$("$E2E_RU_SCRIPT" status --fetch --json 2>/dev/null) || rc=$?
    assert_equals 2 "$rc" "A held checkout requires intervention"
    assert_success "Status names the recovery and exact snapshot while the sibling stays healthy" jq -e --arg oid "$saved"         '(.data.repos[] | select(.path | endswith("/held")) |
         .status == "conflict" and .operation == "autostash_recovery" and .recovery_commit == $oid and .freshness == "unavailable") and
         (.data.repos[] | select(.path | endswith("/sibling")) | .status == "current" and .freshness == "fetched")' <<< "$output"
    assert_equals 'preserve interrupted fetch evidence' "$(cat "$before")" "Intervention blocks fetching into the affected worktree"

    git -C "$clone" update-ref -d refs/worktree/ru/autostash-recovery "$saved"
    git -C "$clone" commit -qam local || return 1
    printf 'sibling edit\n' > "$sibling/file.txt"
    git -C "$sibling" commit -qam other || return 1
    git -C "$clone" merge --no-edit other >/dev/null 2>&1 && return 1
    rc=0
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json 2>/dev/null) || rc=$?
    assert_equals 2 "$rc" "Unfinished merge requires intervention in cached mode"
    assert_success "Merge in progress is named" jq -e '.data.repos[] | select(.operation == "MERGE_HEAD" and .dirty)' <<< "$output"
    git -C "$clone" merge --abort || return 1
    git -C "$clone" merge --squash other >/dev/null 2>&1 && return 1
    rc=0
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json 2>/dev/null) || rc=$?
    assert_equals 2 "$rc" "An unresolved index without MERGE_HEAD still needs intervention"
    assert_success "Squash conflict names the unmerged index" jq -e '.data.repos[] | select(.operation == "unmerged_index")' <<< "$output"
    e2e_cleanup
}

test_status_parallel_fetches_independent_repositories() {
    setup_status_env
    init_test_config
    local repo remote clone sibling output rc=0 probe="$E2E_TEMP_DIR/probe" real_git
    mkdir "$probe"
    real_git=$(command -v git)
    for repo in first second; do
        remote=$(create_remote_repo "$repo")
        clone=$(clone_to_projects "$remote" "$repo")
        git -C "$clone" config "url.file://$remote.insteadOf" "https://github.com/testowner/$repo"
        add_repo_to_config "$repo"
        if [[ "$repo" == first ]]; then
            sibling="$TEST_PROJECTS_DIR/sibling"
            git -C "$clone" worktree add -qb other "$sibling" HEAD || return 1
            git -C "$sibling" branch -u origin/main >/dev/null
            echo 'testowner/first as sibling' >> "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
        fi
    done
    # The first and second repositories must both enter fetch before either
    # can finish. The sibling must start after the first fetch releases the
    # shared reference database. Every fetch still goes to a real bare repo.
    cat > "$E2E_MOCK_BIN/git" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -C && "$3" == fetch ]]; then
    name=${2##*/}
    if [[ "$name" == sibling && ! -f "$STATUS_PROBE/first.done" ]]; then exit 82; fi
    : > "$STATUS_PROBE/$name.entered"
    if [[ "$name" != sibling ]]; then
        for ((n=0; n<400; n++)); do
            [[ -f "$STATUS_PROBE/first.entered" && -f "$STATUS_PROBE/second.entered" ]] && break
            sleep 0.05
        done
        [[ -f "$STATUS_PROBE/first.entered" && -f "$STATUS_PROBE/second.entered" ]] || exit 83
    fi
    "$STATUS_REAL_GIT" "$@" || exit $?
    : > "$STATUS_PROBE/$name.done"
    exit 0
fi
exec "$STATUS_REAL_GIT" "$@"
SH
    chmod +x "$E2E_MOCK_BIN/git"
    output=$(STATUS_PROBE="$probe" STATUS_REAL_GIT="$real_git" "$E2E_RU_SCRIPT" status -j2 --json --fetch 2>/dev/null) || rc=$?
    assert_equals 0 "$rc" "Independent fetches overlap and shared references are serialized"
    assert_success "Parallel rows stay in configured order and every checkout is fresh" jq -e --arg p "$TEST_PROJECTS_DIR" \
        '(.data.repos | map(.path)) == [($p+"/first"), ($p+"/sibling"), ($p+"/second")] and all(.data.repos[]; .status == "current" and .freshness == "fetched")' <<< "$output"
    assert_success "The linked worktree was also fetched" test -f "$probe/sibling.done"
    rc=0
    output=$("$E2E_RU_SCRIPT" -j0 status --json 2>/dev/null) || rc=$?
    assert_equals 4 "$rc" "Invalid status concurrency refuses the run"
    e2e_cleanup
}

test_status_multiple_repos() {
    setup_status_env

    # Create multiple repos in different states
    local remote1 remote2 remote3
    remote1=$(create_remote_repo "multi1")
    remote2=$(create_remote_repo "multi2")
    remote3=$(create_remote_repo "multi3")

    clone_to_projects "$remote1" "multi1"
    clone_to_projects "$remote2" "multi2"
    clone_to_projects "$remote3" "multi3"

    # Make multi2 behind
    add_remote_commit "$E2E_TEMP_DIR/work/multi2" "Remote commit"
    git -C "$TEST_PROJECTS_DIR/multi2" fetch test-fetch >/dev/null 2>&1
    git -C "$TEST_PROJECTS_DIR/multi2" update-ref refs/remotes/origin/main refs/remotes/test-fetch/main 2>/dev/null || true

    # Make multi3 ahead
    add_local_commit "$TEST_PROJECTS_DIR/multi3" "Local commit"

    init_test_config
    add_repo_to_config "multi1"
    add_repo_to_config "multi2"
    add_repo_to_config "multi3"

    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    # All repos should be mentioned
    assert_contains "$output" "multi1" "Shows multi1"
    assert_contains "$output" "multi2" "Shows multi2"
    assert_contains "$output" "multi3" "Shows multi3"

    e2e_cleanup
}

#==============================================================================
# Tests: Fetch Modes
#==============================================================================

test_status_uses_only_the_configured_checkout() {
    setup_status_env
    init_test_config

    local remote parent worktree output before
    remote=$(create_remote_repo parent)
    parent=$(clone_to_projects "$remote" parent)
    worktree="$TEST_PROJECTS_DIR/linked"
    git -C "$parent" remote set-url origin "$remote"
    before=$(git -C "$parent" rev-parse refs/remotes/origin/main)
    add_remote_commit "$E2E_TEMP_DIR/work/parent" "Update parent remote"
    mkdir -p "$parent/child"
    git -C "$parent" worktree add -b 'topic/DIRTY=unexpected' "$worktree" main >/dev/null 2>&1
    git -C "$worktree" branch --set-upstream-to=origin/main >/dev/null 2>&1
    add_repo_to_config "child in parent"
    output=$("$E2E_RU_SCRIPT" status --fetch --json --non-interactive)
    assert_equals not_git "$(jq -r '.data.repos[0].status' <<< "$output")" "An ordinary subdirectory is not a checkout"
    assert_equals unavailable "$(jq -r '.data.repos[0].freshness' <<< "$output")" "No fetch was attempted for the child"
    assert_equals "$before" "$(git -C "$parent" rev-parse refs/remotes/origin/main)" "Child status preserves parent tracking refs"
    add_repo_to_config linked
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive)
    assert_equals '["current","topic/DIRTY=unexpected",false]' \
        "$(jq -c '.data.repos[] | select(.repo=="testowner/linked") | [.status,.branch,.dirty]' <<< "$output")" \
        "Linked worktree has its own branch and correctly typed fields"
    e2e_cleanup
}

test_status_checks_configured_branch_and_tag() {
    setup_status_env
    init_test_config

    local remote repo output
    remote=$(create_remote_repo pinned)
    repo=$(clone_to_projects "$remote" pinned)
    git -C "$repo" branch release main
    add_repo_to_config "pinned@release"
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive)
    assert_equals '["pin_mismatch","main","release"]' \
        "$(jq -c '.data.repos[0] | [.status,.branch,.requested_ref]' <<< "$output")" \
        "Current upstream does not mask a different checked-out branch at the same commit"
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)
    assert_contains "$output" "main (expected release)" "Human status identifies actual and requested branch"
    git -C "$repo" checkout release >/dev/null 2>&1
    git -C "$repo" branch --set-upstream-to=origin/main >/dev/null 2>&1
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive)
    assert_equals no_upstream "$(jq -r '.data.repos[0].status' <<< "$output")" "An unrelated upstream cannot certify a missing origin pin"
    git -C "$remote" branch release main
    git -C "$repo" fetch -q "$remote" refs/heads/release:refs/remotes/origin/release
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive)
    assert_equals current "$(jq -r '.data.repos[0].status' <<< "$output")" "Selected branch compares against its configured origin pin"
    assert_equals origin/main "$(git -C "$repo" rev-parse --abbrev-ref '@{u}')" "Status preserves unrelated tracking configuration"
    git -C "$repo" tag -a v1 -m v1
    git -C "$repo" checkout --detach v1 >/dev/null 2>&1
    printf '%s\n' "testowner/pinned@v1" > "$XDG_CONFIG_HOME/ru/repos.d/public.txt"
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive)
    assert_equals '["current","","v1"]' "$(jq -c '.data.repos[0] | [.status,.branch,.requested_ref]' <<< "$output")" \
        "Detached checkout at the pinned annotated tag is current"
    add_local_commit "$repo" "Leave the pinned tag"
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive)
    assert_equals pin_mismatch "$(jq -r '.data.repos[0].status' <<< "$output")" "Detached checkout moved off the tag"
    e2e_cleanup
}

test_status_no_fetch_uses_cache() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "nofetch-test")
    clone_to_projects "$remote" "nofetch-test"

    # Add remote commit but don't fetch yet
    add_remote_commit "$E2E_TEMP_DIR/work/nofetch-test" "Remote commit"

    init_test_config
    add_repo_to_config "nofetch-test"

    # Without fetching, status should show current (not behind)
    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    assert_contains "$output" "current" "--no-fetch shows current (not fetched)"

    e2e_cleanup
}

test_status_requested_fetch_failure_is_visible() {
    setup_status_env
    local remote repo output rc=0 before
    remote=$(create_remote_repo fetch-error)
    repo=$(clone_to_projects "$remote" fetch-error)
    git -C "$repo" config "url.$E2E_TEMP_DIR/missing-remote.git.insteadOf" "https://github.com/testowner/fetch-error"
    before=$(git -C "$repo" rev-parse HEAD)
    init_test_config
    add_repo_to_config fetch-error
    output=$("$E2E_RU_SCRIPT" status --fetch --json --non-interactive 2> "$E2E_LOG_DIR/fetch-failure.stderr") || rc=$?
    assert_equals 1 "$rc" "Failed requested fetch makes status fail"
    assert_equals fetch_failed "$(jq -r '.data.repos[0].status' <<< "$output")" "Failure is typed in JSON"
    assert_equals failed "$(jq -r '.data.repos[0].freshness' <<< "$output")" "Cached refs are not certified as fresh"
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "Status failure preserves HEAD"
    # jq is optional: without it, the failed fetch must still fail status.
    local nojq_bin="$E2E_TEMP_DIR/no-jq-bin" tool tool_path
    mkdir -p "$nojq_bin"
    for tool in bash git cat sed awk grep sort tr head tail cut mktemp mkdir rm mv cp ls date dirname basename \
        wc find env uname id sleep tee xargs stat readlink touch chmod ln comm uniq paste diff cmp od printf rmdir \
        ps hostname python3; do
        tool_path=$(type -P "$tool") && ln -sf "$tool_path" "$nojq_bin/$tool"
    done
    rc=0
    output=$(PATH="$E2E_MOCK_BIN:$nojq_bin" "$E2E_RU_SCRIPT" status --fetch --json --non-interactive 2> "$E2E_LOG_DIR/fetch-failure-nojq.stderr") || rc=$?
    assert_equals 1 "$rc" "Without jq, a failed requested fetch still makes status fail"
    assert_not_contains "$(cat "$E2E_LOG_DIR/fetch-failure-nojq.stderr")" "jq: command not found" "Status does not call a missing jq"
    rc=0
    output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive 2> "$E2E_LOG_DIR/cached-status.stderr") || rc=$?
    assert_equals 0 "$rc" "Explicit cached status succeeds without fetching"
    assert_equals cached "$(jq -r '.data.repos[0].freshness' <<< "$output")" "No-fetch data is labeled cached"
    e2e_preserve_on_failure
    e2e_cleanup
}

test_status_fetch_verifies_checkout_ownership() {
    setup_status_env
    init_test_config
    local remote repo before fetch_file output rc=0
    remote=$(create_remote_repo ownership)
    repo=$(clone_to_projects "$remote" ownership)
    add_repo_to_config ownership
    before=$(git -C "$repo" rev-parse refs/remotes/origin/main)
    add_remote_commit "$E2E_TEMP_DIR/work/ownership" "Unfetched change"
    fetch_file="$repo/.git/FETCH_HEAD"
    printf 'preserve this fetch record\n' > "$fetch_file"
    git -C "$repo" remote set-url origin https://github.com/other/ownership
    git -C "$repo" config "url.$remote.insteadOf" https://github.com/other/ownership
    output=$("$E2E_RU_SCRIPT" status --fetch --json --non-interactive) || rc=$?
    assert_equals 1 "$rc" "Status cannot refresh the requested identity from a replacement checkout"
    assert_equals '["mismatch",true,"unavailable",-1,-1]' \
        "$(jq -c '.data.repos[0] | [.status,.mismatch,.freshness,.ahead,.behind]' <<< "$output")" "Replacement has no fresh counts"
    assert_equals "$before" "$(git -C "$repo" rev-parse refs/remotes/origin/main)" "Refusal preserves replacement tracking refs"
    assert_equals 'preserve this fetch record' "$(cat "$fetch_file")" "Refusal preserves replacement FETCH_HEAD"

    git -C "$repo" remote set-url origin https://github.com/testowner/ownership
    git -C "$repo" config --replace-all "url.$remote.insteadOf" https://github.com/testowner/ownership
    rc=0
    output=$(GIT_INDEX_FILE="$E2E_TEMP_DIR/alternate.index" "$E2E_RU_SCRIPT" status --fetch --json --non-interactive) || rc=$?
    assert_equals 4 "$rc" "An inherited index cannot stand in for the configured checkout"
    assert_equals unsafe_git_environment "$(jq -r '.data.error.reason' <<< "$output")" "Routing refusal is machine-readable"
    assert_equals 'preserve this fetch record' "$(cat "$fetch_file")" "Routing refusal precedes fetch"
    rc=0
    output=$("$E2E_RU_SCRIPT" status --fetch --json --non-interactive) || rc=$?
    assert_equals 0 "$rc" "Verified origin can be refreshed"
    assert_equals '["behind",false,"fetched",1]' \
        "$(jq -c '.data.repos[0] | [.status,.mismatch,.freshness,.behind]' <<< "$output")" "Verified checkout sees its remote update"
    e2e_preserve_on_failure
    e2e_cleanup
}

test_status_fetch_updates_refs() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "fetch-test")
    clone_to_projects "$remote" "fetch-test"

    # Add remote commit
    add_remote_commit "$E2E_TEMP_DIR/work/fetch-test" "Remote commit"

    init_test_config
    add_repo_to_config "fetch-test"

    # Fetch from the test-fetch remote (which points to actual bare repo),
    # then update the origin refs to match. This simulates what --fetch would do
    # if origin were reachable.
    git -C "$TEST_PROJECTS_DIR/fetch-test" fetch test-fetch >/dev/null 2>&1
    git -C "$TEST_PROJECTS_DIR/fetch-test" update-ref refs/remotes/origin/main refs/remotes/test-fetch/main 2>/dev/null || true

    # Now status with --no-fetch should show behind (refs were just updated)
    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    assert_contains "$output" "behind" "--fetch shows behind (fetched remote)"

    e2e_cleanup
}

#==============================================================================
# Tests: Missing Repos
#==============================================================================

test_status_shows_missing() {
    setup_status_env

    init_test_config
    add_repo_to_config "missing-repo"  # No actual repo exists

    local output
    output=$("$E2E_RU_SCRIPT" status --no-fetch --non-interactive 2>&1)

    assert_contains "$output" "missing" "Shows 'missing' for non-existent repo"

    e2e_cleanup
}

#==============================================================================
# Tests: JSON Output
#==============================================================================

test_status_json_output() {
    setup_status_env

    local remote
    remote=$(create_remote_repo "json-test")
    clone_to_projects "$remote" "json-test"

    init_test_config
    add_repo_to_config "json-test"

    local json_output
    json_output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive 2>/dev/null)
    local exit_code=$?

    assert_equals "0" "$exit_code" "status --json exits with code 0"

    # Check if valid JSON
    if printf '%s\n' "$json_output" | python3 -c "import sys, json; json.load(sys.stdin)" 2>/dev/null; then
        pass "JSON output is valid"
    else
        fail "JSON output is invalid"
    fi

    e2e_cleanup
}

test_status_json_revlist_failure() {
    # NOTE: This test validates JSON output with diverged/unusual histories.
    # The actual rev-list failure case (outputting -1) is tested via mock in
    # test_local_git.sh:test_status_revlist_failure_numeric which uses a mock
    # git wrapper to force the failure scenario.
    setup_status_env

    # Create a remote repo
    local remote
    remote=$(create_remote_repo "revlist-test")
    clone_to_projects "$remote" "revlist-test"
    local repo_dir="$TEST_PROJECTS_DIR/revlist-test"

    init_test_config
    add_repo_to_config "revlist-test"

    # Create unrelated histories (diverged state)
    # NOTE: This doesn't actually cause rev-list to fail, but validates
    # JSON output in edge cases. See test_local_git.sh for the -1 test.
    git -C "$repo_dir" checkout --orphan temp-orphan >/dev/null 2>&1
    echo "orphan content" > "$repo_dir/orphan.txt"
    git -C "$repo_dir" add orphan.txt
    git -C "$repo_dir" commit -m "Orphan commit" >/dev/null 2>&1
    local orphan_sha
    orphan_sha=$(git -C "$repo_dir" rev-parse HEAD)
    git -C "$repo_dir" checkout main >/dev/null 2>&1
    # Point origin/main to the orphan commit (creates diverged status)
    git -C "$repo_dir" update-ref refs/remotes/origin/main "$orphan_sha"

    # Run status with this diverged state
    local json_output
    json_output=$("$E2E_RU_SCRIPT" status --no-fetch --json --non-interactive 2>/dev/null)
    local exit_code=$?

    # Should still exit cleanly (exit code 0 or 2 for diverged)
    if [[ "$exit_code" -le 2 ]]; then
        pass "status --json exits cleanly with diverged history"
    else
        fail "status --json exit code $exit_code (expected 0-2)"
    fi

    # Check if valid JSON
    if printf '%s\n' "$json_output" | python3 -c "import sys, json; json.load(sys.stdin)" 2>/dev/null; then
        pass "JSON output is valid with diverged history"
    else
        fail "JSON output is invalid with diverged history"
    fi

    # Check that ahead/behind are numeric (not "?")
    local ahead behind
    ahead=$(printf '%s\n' "$json_output" | python3 -c "import sys, json; data=json.load(sys.stdin); print(data['data']['repos'][0]['ahead'])" 2>/dev/null || echo "ERROR")
    behind=$(printf '%s\n' "$json_output" | python3 -c "import sys, json; data=json.load(sys.stdin); print(data['data']['repos'][0]['behind'])" 2>/dev/null || echo "ERROR")

    # Check ahead is numeric
    if [[ "$ahead" =~ ^-?[0-9]+$ ]]; then
        pass "ahead is numeric ($ahead)"
    else
        fail "ahead is not numeric: $ahead"
    fi

    # Check behind is numeric
    if [[ "$behind" =~ ^-?[0-9]+$ ]]; then
        pass "behind is numeric ($behind)"
    else
        fail "behind is not numeric: $behind"
    fi

    e2e_cleanup
}

#==============================================================================
# Run Tests
#==============================================================================

log_suite_start "E2E Tests: ru status workflow"

run_test test_status_shows_current
run_test test_status_shows_behind
run_test test_status_shows_ahead
run_test test_status_shows_diverged
run_test test_status_shows_dirty
run_test test_status_inspects_submodules_and_reports_unreadable_indexes
run_test test_status_reports_checkout_interventions
run_test test_status_parallel_fetches_independent_repositories
run_test test_status_multiple_repos
run_test test_status_uses_only_the_configured_checkout
run_test test_status_checks_configured_branch_and_tag
run_test test_status_no_fetch_uses_cache
run_test test_status_requested_fetch_failure_is_visible
run_test test_status_fetch_verifies_checkout_ownership
run_test test_status_fetch_updates_refs
run_test test_status_shows_missing
run_test test_status_json_output
run_test test_status_json_revlist_failure

print_results
exit "$(get_exit_code)"

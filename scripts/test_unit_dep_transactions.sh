#!/usr/bin/env bash
# Real local Git and native dependency resolution around controlled AI responses. These tests
# prove transaction boundaries; they do not qualify a live AI provider.
# shellcheck disable=SC1090,SC1091,SC2034,SC2317
set -uo pipefail

TX_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TX_PROJECT_DIR="$(cd "$TX_SCRIPT_DIR/.." && pwd)"
source "$TX_SCRIPT_DIR/test_framework.sh"
source "$TX_PROJECT_DIR/ru"
source <(sed -n '/^# Native shared Cargo fixture helpers\./,/^# End native shared Cargo fixture helpers\./p' "$TX_SCRIPT_DIR/test_unit_dep_evidence.sh")
TX_ORIGINAL_PATH="$PATH"
TX_REAL_NPM="$(command -v npm || true)"

tx_json_assert() {
    local json="$1" filter="$2" message="$3"
    assert_success "$message" jq -e "$filter" <<< "$json"
}

tx_plan() {
    jq -cn --argjson names "$1" '{status:"ok",failed_managers:0,total_outdated:($names|length),results:[{manager:"npm",status:"ok",outdated:[$names[]|{name:.,current:"1.0.0",wanted:"1.1.0",latest:"1.1.0",type:"dependencies"}]}]}'
}

tx_create_fixture() {
    local mode="$1" names="${2:-}" root repo
    [[ -n "$names" ]] || names='["alpha","beta","gamma"]'
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-dep-transaction.XXXXXX") || return 1
    repo="$root/project"
    mkdir -p "$repo" "$root/bin" || return 1
    printf '0\n' > "$root/agent.count"
    printf '%s\n' "$mode" > "$root/scenario"
    printf 'owned baseline source\n' > "$repo/base.txt"
    printf 'node_modules/\n' > "$repo/.gitignore"
    jq -cn --argjson names "$names" '{name:"ru-transaction-fixture",version:"1.0.0",private:true,dependencies:(reduce $names[] as $name ({}; .[$name]="1.0.0"))}' > "$repo/package.json" || return 1
    if [[ "$mode" == lock-only ]]; then
        jq '.dependencies.alpha="^1.0.0"' "$repo/package.json" > "$root/manifest" || return 1
        cp "$root/manifest" "$repo/package.json" || return 1
    fi
    if [[ "$mode" == already-current || "$mode" == stale-plan ]]; then
        local version=1.1.0
        [[ "$mode" != stale-plan ]] || version=1.0.5
        jq --arg version "$version" '.dependencies.alpha=$version' "$repo/package.json" > "$root/manifest" || return 1
        cp "$root/manifest" "$repo/package.json" || return 1
    fi
    jq '{name:.name,version:.version,lockfileVersion:3,requires:true,packages:({"":{name:.name,version:.version,dependencies:.dependencies}} + (.dependencies|to_entries|map({key:("node_modules/"+.key),value:{version:(.value|ltrimstr("^"))}})|from_entries))}' "$repo/package.json" > "$repo/package-lock.json" || return 1
    git -C "$repo" init -q -b main || return 1
    git -C "$repo" config user.name 'RU transaction fixture' || return 1
    git -C "$repo" config user.email fixture@example.invalid || return 1
    git -C "$repo" add . || return 1
    git -C "$repo" commit -qm 'Transaction baseline' || return 1
    git clone -q --bare -- "$repo" "$root/receiver.git" || return 1
    git clone -q --bare -- "$repo" "$root/other.git" || return 1
    git -C "$repo" remote add origin "$root/receiver.git" || return 1
    cat > "$root/receiver.git/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
set -uo pipefail
while read -r old new ref; do
    printf '%s %s %s\n' "$old" "$new" "$ref" >> "$TX_ROOT/received-updates"
    [[ "$TX_MODE" != push-rejected ]] || exit 17
    if [[ -n "${TX_RETRY_BARRIER:-}" ]]; then
        printf '%s\n' "$$" > "$TX_RETRY_BARRIER.entered"
        trap 'printf "stopped\n" > "$TX_RETRY_BARRIER.stopped"; exit 143' TERM INT
        while [[ ! -f "$TX_RETRY_BARRIER.release" ]]; do sleep 0.05; done
    fi
    for commit in $(git rev-list "$old..$new"); do
        tree=$(git show -s --format=%T "$commit") || exit 2
        awk -v head="$commit" -v tree="$tree" '$1==head && $2==tree {found=1} END {exit !found}' "$TX_ROOT/tested" || exit 18
    done
done
HOOK
    cat > "$root/bin/ntm" <<'NTM'
#!/usr/bin/env bash
set -uo pipefail
printf '%s\n' "$*" >> "$TX_ROOT/ntm.args"
case "${1:-}" in
    spawn)
        repo="$NTM_PROJECTS_BASE/$2"
        session="$2"
        for arg in "$@"; do [[ "$arg" != --label=* ]] || session+="--${arg#*=}"; done
        printf '%s\n' "$repo" > "$TX_ROOT/ntm.repo"
        printf '%s\n' "$session" > "$TX_ROOT/ntm.state"
        count=$(cat "$TX_ROOT/agent.count") || exit 2
        printf '%s\n' "$((count+1))" > "$TX_ROOT/agent.count"
        jq -r --argjson n "$count" '[.results[].outdated[]][$n].name' "$TX_ROOT/plan.json" > "$TX_ROOT/target"
        printf 'controlled provider spawn output\n'
        printf '{"success":true,"session":"%s"}\n' "$session" ;;
    --robot-status) printf '{"success":true,"sessions":{}}\n' ;;
    --robot-send=*)
        for arg in "$@"; do [[ "$arg" != --msg=* ]] || printf '%s\n' "${arg#*=}" > "$TX_ROOT/last-prompt"; done
        printf '{"success":true,"delivered":true}\n' ;;
    --robot-wait=*)
        if [[ " $* " == *' --transition '* ]]; then
            bash "$TX_ROOT/agent.sh" > "$TX_ROOT/agent.stdout" 2> "$TX_ROOT/agent.stderr" || exit "$?"
        fi
        printf '{"success":true,"condition":"idle"}\n' ;;
    --robot-tail=*) printf '{"success":true,"content":"controlled transaction"}\n' ;;
    kill)
        [[ "${2:-}" == "$(cat "$TX_ROOT/ntm.state")" ]] || exit 2
        printf '%s\n' "$2" > "$TX_ROOT/ntm.stopped"
        printf '{"success":true}\n' ;;
    *) exit 2 ;;
esac
NTM
    cat > "$root/bin/tmux" <<'TMUX'
#!/usr/bin/env bash
set -uo pipefail
[[ "${1:-}" == has-session && "${2:-}" == -t ]] || exit 2
[[ -f "$TX_ROOT/ntm.state" ]] || exit 1
session=$(cat "$TX_ROOT/ntm.state") || exit 2
[[ "${3#=}" == "$session" ]] || exit 1
if [[ -f "$TX_ROOT/ntm.stopped" && "$(cat "$TX_ROOT/ntm.stopped")" == "$session" ]]; then exit 1; fi
exit 0
TMUX
    printf '#!/usr/bin/env bash\nexit 0\n' > "$root/bin/codex"
    cat > "$root/bin/npm" <<'NPM'
#!/usr/bin/env bash
set -uo pipefail
printf '%s | %s\n' "$PWD" "$*" >> "$TX_ROOT/npm.calls"
if [[ "${1:-}" == view && -n "${TX_SCAN_PLAN:-}" ]]; then
    if [[ "$TX_MODE" == scan-interrupt ]]; then
        sleep 20 & child=$!
        printf '%s\n' "$child" > "$TX_ROOT/timeout.child"
        wait "$child" || exit "$?"
        printf 'scan completed after cancellation\n' > "$TX_ROOT/scan.completed"
    fi
    # The native ls and query calls still read the real Git fixture lock.
    jq -e --arg name "${@: -2:1}" '[.results[].outdated[] | select(.name==$name)][0].latest // error("unknown package")' "$TX_SCAN_PLAN" || exit 2
    case "$TX_MODE" in
        scanner-remote) git -C "$TX_ROOT/project" remote set-url origin https://github.com/other/project.git || exit 2 ;;
        scanner-ref) git -C "$TX_ROOT/project" switch -q release || exit 2 ;;
        scanner-replaced)
            if [[ ! -d "$TX_ROOT/selected-original" ]]; then
                cp -a "$TX_ROOT/project" "$TX_ROOT/duplicate" &&
                    mv "$TX_ROOT/project" "$TX_ROOT/selected-original" &&
                    mv "$TX_ROOT/duplicate" "$TX_ROOT/project" || exit 2
            fi ;;
    esac
    exit 0
fi
if [[ "${TX_NATIVE_NPM:-false}" == true || "${1:-}" != ci ]]; then
    exec "$TX_REAL_NPM" "$@"
fi
[[ "$TX_MODE" != install-failure ]] || exit 13
while IFS=$'\t' read -r name version; do
    [[ "$TX_MODE" != install-stale || "$name" != alpha ]] || version=1.0.0
    mkdir -p "node_modules/$name" || exit 2
    jq -cn --arg name "$name" --arg version "$version" '{name:$name,version:$version,main:"index.js"}' > "node_modules/$name/package.json" || exit 2
    printf 'module.exports = require("./package.json").version;\n' > "node_modules/$name/index.js"
done < <(jq -r '.packages|to_entries[]|select(.key|startswith("node_modules/"))|[.key|ltrimstr("node_modules/")] + [.value.version]|@tsv' package-lock.json)
printf 'Materialized locked fixture packages\n'
NPM
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -uo pipefail
repo=$(cat "$TX_ROOT/ntm.repo") || exit 2
name=$(cat "$TX_ROOT/target") || exit 2
before=$(git -C "$repo" rev-parse HEAD) || exit 2
printf '%s\n' "$before" > "$TX_ROOT/agent.before"
if [[ "$TX_MODE" == agent-timeout || ( "$TX_MODE" == second-agent-timeout && "$name" == beta ) ]]; then
    sleep 20 & child=$!
    printf '%s\n' "$child" > "$TX_ROOT/timeout.child"
    wait "$child"
fi
[[ "$TX_MODE" != no-op ]] || exit 0
[[ "$TX_MODE" != agent-branch ]] || git -C "$repo" switch -qc provider-branch || exit 2
if [[ "$TX_MODE" == squash-history ]]; then
    printf 'failed private intermediate source\n' > "$repo/base.txt"
    git -C "$repo" add base.txt || exit 2
    git -C "$repo" commit -qm 'Private invalid intermediate' || exit 2
    git -C "$repo" show "$before:base.txt" > "$repo/base.txt" || exit 2
fi
version=1.1.0
[[ "$TX_MODE" != wrong-dependency ]] || name=beta
[[ "$TX_MODE" != wrong-version ]] || version=1.2.0
if [[ "$TX_MODE" == native-success ]]; then
    (cd "$repo" && npm install "alpha@$version" --save-exact --package-lock-only --ignore-scripts --no-audit --no-fund --registry="$TX_REGISTRY" --cache="$TX_ROOT/agent-cache") || exit 2
else
    if [[ "$TX_MODE" != lock-only ]]; then
        jq --arg name "$name" --arg version "$version" '.dependencies[$name]=$version' "$repo/package.json" > "$TX_ROOT/manifest.candidate" || exit 2
        cp "$TX_ROOT/manifest.candidate" "$repo/package.json" || exit 2
    fi
    if [[ "$TX_MODE" != manifest-only ]]; then
        jq --arg name "$name" --arg version "$version" --arg mode "$TX_MODE" '
          (if $mode=="lock-only" then . else .packages[""].dependencies[$name]=$version end) |
          .packages["node_modules/"+$name].version=$version' "$repo/package-lock.json" > "$TX_ROOT/lock.candidate" || exit 2
        cp "$TX_ROOT/lock.candidate" "$repo/package-lock.json" || exit 2
    fi
fi
case "$TX_MODE" in
    unexpected) printf 'unrequested source change\n' > "$repo/base.txt" ;;
    changed-script)
        jq '.scripts.test="true"' "$repo/package.json" > "$TX_ROOT/manifest.candidate" || exit 2
        cp "$TX_ROOT/manifest.candidate" "$repo/package.json" || exit 2 ;;
    manifest-mode) chmod +x "$repo/package.json" ;;
    original-concurrent) printf 'concurrent original user work\n' >> "$TX_ROOT/project/base.txt" ;;
    original-branch) git -C "$TX_ROOT/project" switch -qc user-branch || exit 2 ;;
    original-remote) git -C "$TX_ROOT/project" remote set-url origin "$TX_ROOT/other.git" || exit 2 ;;
esac
git -C "$repo" add --all || exit 2
git -C "$repo" commit -qm "Provider updates $name to $version" || exit 2
if [[ "$TX_MODE" == agent-revert ]]; then
    git -C "$repo" show "$before:package.json" > "$repo/package.json" || exit 2
    git -C "$repo" show "$before:package-lock.json" > "$repo/package-lock.json" || exit 2
    git -C "$repo" add package.json package-lock.json || exit 2
    git -C "$repo" commit -qm 'Provider reverts its attempt' || exit 2
fi
AGENT
    cat > "$root/project-test.sh" <<'TEST'
#!/usr/bin/env bash
set -uo pipefail
[[ -f "$TX_ROOT/ntm.stopped" ]] || exit 21
[[ "$(cat "$TX_ROOT/ntm.stopped")" == "$(cat "$TX_ROOT/ntm.state")" ]] || exit 22
target=$(cat "$TX_ROOT/target") || exit 2
head=$(git rev-parse HEAD) || exit 2
tree=$(git rev-parse 'HEAD^{tree}') || exit 2
actual=$(jq -r '.version' "node_modules/$target/package.json") || exit 2
printf '%s %s %s %s\n' "$head" "$tree" "$target" "$actual" >> "$TX_ROOT/tests.trace"
printf 'Actual installed %s %s at %s\n' "$target" "$actual" "$head"
printf 'Raw test stderr for %s\n' "$target" >&2
[[ "$actual" == 1.1.0 ]] || exit 23
if [[ "$TX_MODE" == test-timeout ]]; then
    sleep 20 & child=$!
    printf '%s\n' "$child" > "$TX_ROOT/timeout.child"
    wait "$child"
fi
case "$TX_MODE" in
    test-failure) exit 17 ;;
    second-test-failure|middle-test-failure) [[ "$target" != beta ]] || exit 17 ;;
    test-dirty) printf 'test changed candidate\n' >> base.txt ;;
    test-branch) git switch -qc tests-branch || exit 2 ;;
    test-swap)
        jq '.version="1.0.0"' node_modules/alpha/package.json > "$TX_ROOT/swapped-package" || exit 2
        cp "$TX_ROOT/swapped-package" node_modules/alpha/package.json || exit 2 ;;
esac
if [[ "${TX_NATIVE_NPM:-false}" == true ]]; then
    node -e 'if(require("alpha") !== "1.1.0")process.exit(24)' || exit 24
fi
printf '%s %s\n' "$head" "$tree" >> "$TX_ROOT/tested"
TEST
    chmod +x "$root/bin/ntm" "$root/bin/tmux" "$root/bin/npm" "$root/bin/codex" "$root/receiver.git/hooks/pre-receive" || return 1
    printf '%s\n' "$root"
}

tx_assert_scenario() {
    local mode="$1" publication="$2" root repo before after plan command result rc=0 count=0 expected='[]' evidence
    local failures_before=$TF_ASSERTIONS_FAILED names='["alpha"]' no_push=true timeout=45
    local TX_ROOT TX_MODE="$mode" TX_NATIVE_NPM=false NPM_CONFIG_CACHE PATH="$TX_ORIGINAL_PATH"
    root=$(tx_create_fixture "$mode") || return 1
    TX_ROOT="$root"; repo="$root/project"; PATH="$root/bin:$TX_ORIGINAL_PATH"; NPM_CONFIG_CACHE="$root/npm-cache"
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE PATH
    export CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block
    printf 'Retained transaction fixture %s/%s: %s\n' "$mode" "$publication" "$root" >&2
    case "$mode" in
        two-success|second-test-failure) names='["alpha","beta"]' ;;
        middle-test-failure) names='["alpha","beta","gamma"]' ;;
    esac
    plan=$(tx_plan "$names") || return 1
    printf '%s\n' "$plan" > "$root/plan.json"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    case "$mode" in
        original-dirty) printf 'uncommitted original work\n' >> "$repo/base.txt" ;;
        already-owned) mkdir "$repo/.git/ru-dep-update.lock" || return 1 ;;
        index-mismatch)
            printf 'staged original content\n' > "$repo/base.txt"
            git -C "$repo" add base.txt || return 1
            git -C "$repo" show HEAD:base.txt > "$repo/base.txt" || return 1 ;;
    esac
    sha256sum "$repo/.git/index" > "$root/index.before"
    [[ "$publication" != push ]] || no_push=false
    case "$mode" in agent-timeout|test-timeout) timeout=4 ;; esac
    printf -v command 'bash %q' "$root/project-test.sh"
    result=$(run_dep_update_transactions "$repo" "$plan" "$command" "$timeout" codex "$no_push" 1) 2> "$root/transaction.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    printf '%s\n' "$rc" > "$root/result.exit"
    tx_json_assert "$result" 'type=="object" and (.dependencies|type=="array") and (.deps_updated|type=="number")' "$mode/$publication returns one typed transaction"
    tx_json_assert "$result" '.deps_updated==([.dependencies[]|select(.status=="updated")]|length)' "$mode/$publication counts only promoted dependency receipts"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_equals "$after" "$(jq -r '.after_head' <<< "$result")" "$mode/$publication reports the actually observed original HEAD"
    case "$mode" in
        success|lock-only|squash-history|push-rejected) count=1; expected='["alpha"]' ;;
        two-success) count=2; expected='["alpha","beta"]' ;;
        second-test-failure) count=1; expected='["alpha"]' ;;
        middle-test-failure) count=2; expected='["alpha","gamma"]' ;;
    esac
    assert_equals "$count" "$(jq -r '.deps_updated' <<< "$result")" "$mode/$publication has the independently expected successful count"
    assert_equals "$expected" "$(jq -c '[.dependencies[]|select(.status=="updated")|.name]' <<< "$result")" "$mode/$publication retains exactly the valid dependency requests"
    case "$mode" in success|two-success|lock-only|squash-history|already-current) assert_equals 0 "$rc" "$mode/$publication exits successfully" ;;
        *) assert_not_equals 0 "$rc" "$mode/$publication propagates the unsuccessful request" ;; esac
    if [[ "$count" -gt 0 ]]; then
        assert_equals "$count" "$(git -C "$repo" rev-list --count "$before..$after")" "$mode/$publication retains one host commit per accepted dependency"
        tx_json_assert "$result" 'all(.dependencies[]|select(.status=="updated"); .before_version=="1.0.0" and .actual_version=="1.1.0" and .commit==.verified_head and .tests.verified_head==.commit and .tests.ran==true and .tests.ok==true and .installed.actual_version=="1.1.0")' "$mode/$publication versions and tests bind to actual retained commits"
        while IFS= read -r dependency; do
            local name commit tree
            name=$(jq -r '.name' <<< "$dependency"); commit=$(jq -r '.commit' <<< "$dependency")
            tree=$(git -C "$repo" show -s --format=%T "$commit") || return 1
            assert_success "$mode/$publication exact accepted commit and tree were tested" awk -v head="$commit" -v tree="$tree" '$1==head && $2==tree {found=1} END {exit !found}' "$root/tested"
            assert_equals 1.1.0 "$(git -C "$repo" show "HEAD:package-lock.json" | jq -r --arg name "$name" '.packages["node_modules/"+$name].version')" "$mode/$publication actually retains the requested locked version"
        done < <(jq -c '.dependencies[]|select(.status=="updated")' <<< "$result")
    else
        assert_equals "$before" "$after" "$mode/$publication preserves the original commit on refusal"
    fi
    if [[ "$publication" == push && "$count" -gt 0 && "$mode" != push-rejected ]]; then
        assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode publishes the tested accepted HEAD to the real receiver"
        assert_equals success "$(jq -r '.publication.status' <<< "$result")" "$mode confirms publication separately"
    else
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode/$publication leaves the real receiver unchanged"
        [[ "$mode" == push-rejected ]] || assert_file_not_exists "$root/received-updates" "$mode/$publication invokes no receiver push"
    fi
    case "$mode" in
        second-test-failure|middle-test-failure)
            assert_equals 1.0.0 "$(git -C "$repo" show HEAD:package-lock.json | jq -r '.packages["node_modules/beta"].version')" "$mode never retains the failed middle dependency"
            assert_equals partial "$(jq -r '.status' <<< "$result")" "$mode explicitly reports partial success" ;;
        already-current)
            assert_equals skipped "$(jq -r '.dependencies[0].status' <<< "$result")" 'Already-current dependency has an explicit skipped receipt'
            assert_equals 0 "$(cat "$root/agent.count")" 'Already-current dependency starts no agent'
            assert_file_not_exists "$root/tests.trace" 'Already-current result claims no new test execution' ;;
        squash-history)
            assert_not_contains "$(git -C "$repo" log --format=%s "$before..$after")" 'Private invalid intermediate' 'Invalid intermediate history cannot be published'
            assert_equals 'owned baseline source' "$(git -C "$repo" show HEAD:base.txt)" 'Squashing retains only the verified final dependency tree' ;;
        install-stale) assert_file_not_exists "$root/tests.trace" 'Stale installed payload is refused before tests' ;;
        already-owned) assert_dir_exists "$repo/.git/ru-dep-update.lock" 'An existing ownership lock is preserved' ;;
        index-mismatch)
            assert_equals "$(cat "$root/index.before")" "$(sha256sum "$repo/.git/index")" 'Refused staged/worktree mismatch preserves exact user index bytes' ;;
        original-concurrent) assert_file_contains "$repo/base.txt" 'concurrent original user work' 'Concurrent original work is never reset' ;;
        agent-timeout|test-timeout)
            assert_equals timeout "$(jq -r '.status' <<< "$result")" "$mode records the expired total deadline"
            if [[ -f "$root/timeout.child" ]]; then
                local child child_state
                child=$(cat "$root/timeout.child")
                child_state=$(ps -o stat= -p "$child" 2>/dev/null || true)
                assert_true "[[ -z '$child_state' || '$child_state' == Z* ]]" "$mode stops its actual owned child process"
            fi ;;
    esac
    evidence=$(jq -er '.evidence_dir' <<< "$result") || return 1
    assert_file_exists "$evidence/requests.json" "$mode/$publication retains its requested inventory"
    assert_file_exists "$evidence/result.json" "$mode/$publication retains its final receipt"
    if [[ "$publication" == push && "$count" -gt 0 ]]; then
        assert_file_exists "$evidence/publication-recovery.json" "$mode/$publication retains authorized publication intent"
    else
        assert_file_not_exists "$evidence/publication-recovery.json" "$mode/$publication cannot authorize unverified or no-push work"
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_success_and_partial() {
    local mode publication failures=0
    for publication in no-push push; do
        for mode in success two-success lock-only squash-history second-test-failure middle-test-failure already-current; do
            tx_assert_scenario "$mode" "$publication" || ((failures+=1))
        done
    done
    [[ "$failures" -eq 0 ]]
}

test_dep_transaction_refusals() {
    local mode failures=0
    for mode in no-op wrong-dependency wrong-version manifest-only unexpected changed-script install-failure install-stale test-failure test-dirty test-branch test-swap agent-branch agent-revert original-dirty original-concurrent original-branch original-remote already-owned index-mismatch manifest-mode stale-plan; do
        tx_assert_scenario "$mode" push || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

test_dep_transaction_deadlines_and_rejected_publication() {
    local mode failures=0
    for mode in agent-timeout test-timeout push-rejected; do
        tx_assert_scenario "$mode" push || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

test_dep_cli_cancellation() {
    local failures_before=$TF_ASSERTIONS_FAILED mode root repo before after later_before
    local pid child child_state barrier rc started elapsed evidence names expected_agents expected_updates expected_commits
    local TX_ROOT TX_MODE TX_NATIVE_NPM=false NPM_CONFIG_CACHE PATH="$TX_ORIGINAL_PATH"
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE PATH
    for mode in scan-interrupt second-agent-timeout test-timeout promotion-interrupt promotion-no-push promotion-dirty publication-interrupt; do
        names='["alpha","beta","gamma"]'
        [[ "$mode" != publication-interrupt ]] || names='["alpha"]'
        root=$(tx_create_fixture "$mode" "$names") || return 1
        TX_ROOT="$root"; TX_MODE="$mode"; repo="$root/project"; NPM_CONFIG_CACHE="$root/npm-cache"
        printf 'Retained dependency cancellation fixture %s: %s\n' "$mode" "$root" >&2
        mkdir -p "$root/config/ru/repos.d" "$root/state/ru" "$root/cache/ru" || return 1
        tx_plan "$names" > "$root/plan.json" || return 1
        printf 'owner/project@main\nowner/z-later@main\n' > "$root/config/ru/repos.d/public.txt"
        git -C "$repo" remote set-url origin https://github.com/owner/project.git || return 1
        git -C "$repo" config "url.$root/receiver.git.insteadOf" https://github.com/owner/project.git || return 1
        git clone -q --no-hardlinks -- "$repo" "$root/z-later" || return 1
        git -C "$root/z-later" remote set-url origin https://github.com/owner/z-later.git || return 1
        git -C "$root/z-later" config "url.$root/other.git.insteadOf" https://github.com/owner/z-later.git || return 1
        before=$(git -C "$repo" rev-parse HEAD) || return 1
        later_before=$(git -C "$root/z-later" rev-parse HEAD) || return 1
        barrier="$root/timeout.child"
        local -a extra_env=() extra_args=()
        if [[ "$mode" == publication-interrupt ]]; then
            barrier="$root/publication.entered"
            extra_env+=("TX_RETRY_BARRIER=$root/publication")
        fi
        if [[ "$mode" == promotion-* ]]; then
            cat > "$repo/.git/hooks/post-merge" <<'HOOK'
#!/usr/bin/env bash
set -uo pipefail
git rev-parse HEAD > "$TX_ROOT/promotion.head" || exit 2
cp "$TX_ROOT/npm.calls" "$TX_ROOT/promotion.npm-calls" || exit 2
cp "$TX_ROOT/tests.trace" "$TX_ROOT/promotion.tests-trace" || exit 2
if [[ "$TX_MODE" == promotion-dirty ]]; then
    printf 'Concurrent user work after promotion\n' >> base.txt
fi
sleep 20 & child=$!
printf '%s\n' "$child" > "$TX_ROOT/timeout.child"
wait "$child" || exit "$?"
printf 'promotion hook completed after cancellation\n' > "$TX_ROOT/promotion.completed"
HOOK
            chmod +x "$repo/.git/hooks/post-merge" || return 1
            [[ "$mode" != promotion-no-push ]] || extra_args+=(--no-push)
        fi
        started=$SECONDS
        env PATH="$root/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
            RU_CONFIG_DIR="$root/config/ru" RU_STATE_DIR="$root/state/ru" RU_CACHE_DIR="$root/cache/ru" \
            RU_PROJECTS_DIR="$root" RU_LAYOUT=flat TX_SCAN_PLAN="$root/plan.json" \
            ${extra_env[@]+"${extra_env[@]}"} \
            bash "$TX_PROJECT_DIR/ru" dep-update --agent=codex --timeout=45 --json --non-interactive \
            ${extra_args[@]+"${extra_args[@]}"} "--test-cmd=bash $root/project-test.sh" > "$root/cancel.stdout" 2> "$root/cancel.stderr" &
        pid=$!
        while [[ ! -f "$barrier" ]] && kill -0 "$pid" 2>/dev/null && (( SECONDS - started < 30 )); do sleep 0.05; done
        assert_file_exists "$barrier" "$mode reaches the real owned blocking process"
        if [[ ! -f "$barrier" ]]; then
            kill -TERM "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            cat "$root/cancel.stderr" >&2
            return 1
        fi
        child=$(cat "$barrier")
        assert_true "[[ '$child' =~ ^[1-9][0-9]*$ ]]" "$mode records an actual owned process PID"
        started=$SECONDS
        kill -TERM "$pid" || return 1
        rc=0; wait "$pid" || rc=$?
        elapsed=$((SECONDS-started))
        assert_equals 5 "$rc" "$mode cancellation returns the interruption exit code"
        assert_true "[[ $elapsed -lt 10 ]]" "$mode cancellation drains work without waiting for the repository deadline"
        child_state=$(ps -o stat= -p "$child" 2>/dev/null || true)
        assert_true "[[ -z '$child_state' || '$child_state' == Z* ]]" "$mode stops its owned child before returning"
        assert_success "$mode retains one interrupted result and stops later repositories" jq -e --arg repo "$repo" '
            ._meta.exit_code==5 and .data.failed==1 and .data.updated==0 and (.data.results|length)==1 and
            (.data.results[0] | .repo==$repo and .status=="interrupted" and .exit_code==5)' "$root/cancel.stdout"
        expected_agents=1; expected_updates=0
        case "$mode" in
            scan-interrupt) expected_agents=0 ;;
            second-agent-timeout) expected_agents=2; expected_updates=1 ;;
            promotion-interrupt|promotion-no-push|publication-interrupt) expected_updates=1 ;;
        esac
        assert_equals "$expected_agents" "$(cat "$root/agent.count")" "$mode starts no later dependency agent"
        assert_success "$mode counts only completed validated updates" jq -e --argjson expected "$expected_updates" \
            '.data.results[0].deps_updated==$expected' "$root/cancel.stdout"
        after=$(git -C "$repo" rev-parse HEAD) || return 1
        expected_commits=$expected_updates
        [[ "$mode" != promotion-dirty ]] || expected_commits=1
        assert_equals "$expected_commits" "$(git -C "$repo" rev-list --count "$before..$after")" "$mode preserves precisely the observed local commits"
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode leaves its blocked receiver unchanged"
        assert_equals "$later_before" "$(git -C "$root/z-later" rev-parse HEAD)" "$mode never mutates the next configured repository"
        if [[ "$mode" == promotion-dirty ]]; then
            assert_equals ' M base.txt' "$(git -C "$repo" status --porcelain)" 'Uncertain promotion preserves concurrent user work'
            assert_file_contains "$repo/base.txt" 'Concurrent user work after promotion' 'Cancellation never resets concurrent user content'
        else
            assert_equals "" "$(git -C "$repo" status --porcelain)" "$mode preserves a clean original checkout"
        fi
        assert_dir_not_exists "$repo/.git/ru-dep-update.lock" "$mode releases its completed transaction ownership"
        if [[ "$mode" != scan-interrupt ]]; then
            assert_file_exists "$root/ntm.stopped" "$mode confirms owned provider cleanup"
        fi
        if [[ "$expected_updates" -gt 0 ]]; then
            evidence=$(jq -er '.data.results[0].evidence_dir' "$root/cancel.stdout") || return 1
            if [[ "$mode" == promotion-no-push ]]; then
                assert_file_not_exists "$evidence/publication-recovery.json" 'Interrupted --no-push promotion cannot authorize publication'
                assert_success 'Interrupted --no-push receipt retains the explicit publication refusal' jq -e \
                    '.data.results[0].publication | .no_push==true and .status=="not_requested"' "$root/cancel.stdout"
            else
                assert_file_exists "$evidence/publication-recovery.json" "$mode preserves recovery intent for previously verified work"
            fi
            if [[ "$mode" == second-agent-timeout || "$mode" == promotion-interrupt || "$mode" == promotion-no-push ]]; then
                assert_success 'Interrupted and unstarted dependencies retain explicit receipts' jq -e '
                    .data.results[0] | (.publication.status=="blocked" or .publication.no_push==true) and
                    [.dependencies[]|select(.status=="updated")|.name]==["alpha"] and
                    all(.dependencies[]|select(.name=="beta" or .name=="gamma"); .status=="unverified" and .error_code=="interrupted")' "$root/cancel.stdout"
            else
                assert_success 'Cancelled publication reports its transport uncertainty' jq -e \
                    '.data.results[0].publication.status=="uncertain"' "$root/cancel.stdout"
            fi
        fi
        if [[ "$mode" == promotion-* ]]; then
            evidence=$(jq -er '.data.results[0].evidence_dir' "$root/cancel.stdout") || return 1
            assert_equals "$after" "$(cat "$root/promotion.head")" "$mode observes the candidate actually installed before cancellation"
            assert_success "$mode reconciliation starts no package manager" cmp "$root/promotion.npm-calls" "$root/npm.calls"
            assert_success "$mode reconciliation runs no new tests" cmp "$root/promotion.tests-trace" "$root/tests.trace"
            assert_file_exists "$evidence/1/promotion-observation.json" "$mode retains its bounded Git observation"
            if [[ "$mode" == promotion-dirty ]]; then
                assert_success 'An altered checkout retains an explicit uncertain promotion receipt' jq -e --arg after "$after" --arg before "$before" '
                    .data.results[0] | .after_head==$after and .last_verified_head==$before and
                    (.dependencies[0] | .status=="unverified" and .error_code=="promotion_uncertain" and
                        .promotion.status=="uncertain" and .promotion.observed_head==$after and .promotion.approved_head==$after)' "$root/cancel.stdout"
                assert_file_not_exists "$evidence/publication-recovery.json" 'Uncertain promotion cannot authorize recovery publication'
            else
                assert_success 'The exact landed candidate retains its verified receipt and observed promotion' jq -e --arg after "$after" '
                    .data.results[0] | .after_head==$after and .last_verified_head==$after and
                    (.dependencies[0] | .status=="updated" and .commit==$after and .tests.verified_head==$after and
                        .promotion.status=="confirmed" and .promotion.observed_head==$after and .promotion.approved_head==$after)' "$root/cancel.stdout"
            fi
            assert_file_not_exists "$root/promotion.completed" "$mode leaves no promotion hook running after return"
        fi
        # Releasing the old receive barrier cannot allow delayed work to publish.
        printf 'released after cancellation\n' > "$root/publication.release"
        sleep 0.2
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode cannot publish after returning"
        assert_file_not_exists "$root/scan.completed" "$mode leaves no scanning child running after return"
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

# A deadline can stop Git's post-merge hook after the verified commit has
# already landed. Exercise the actual CLI timer and native merge, including
# the boundary between safe retention and concurrent user work.
test_dep_cli_promotion_timeout() {
    local failures_before=$TF_ASSERTIONS_FAILED mode root repo before after rc evidence child child_state expected_updates
    local TX_ROOT TX_MODE TX_NATIVE_NPM=false NPM_CONFIG_CACHE PATH="$TX_ORIGINAL_PATH"
    local -a options=()
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE PATH
    for mode in promotion-deadline promotion-deadline-no-push promotion-deadline-dirty; do
        root=$(tx_create_fixture "$mode" '["alpha","beta"]') || return 1
        TX_ROOT="$root"; TX_MODE="$mode"; repo="$root/project"; NPM_CONFIG_CACHE="$root/npm-cache"
        printf 'Retained dependency promotion deadline fixture %s: %s\n' "$mode" "$root" >&2
        mkdir -p "$root/config/ru/repos.d" "$root/state/ru" "$root/cache/ru" "$root/retry-bin" || return 1
        tx_plan '["alpha","beta"]' > "$root/plan.json" || return 1
        before=$(git -C "$repo" rev-parse HEAD) || return 1
        cat > "$repo/.git/hooks/post-merge" <<'HOOK'
#!/usr/bin/env bash
set -uo pipefail
git rev-parse HEAD > "$TX_ROOT/promotion.head" || exit 2
cp "$TX_ROOT/npm.calls" "$TX_ROOT/promotion.npm-calls" || exit 2
cp "$TX_ROOT/tests.trace" "$TX_ROOT/promotion.tests-trace" || exit 2
if [[ "$TX_MODE" == promotion-deadline-dirty ]]; then
    printf 'Concurrent user work after promotion\n' >> base.txt
fi
sleep 30 & child=$!
printf '%s\n' "$child" > "$TX_ROOT/timeout.child"
wait "$child" || exit "$?"
printf 'promotion hook completed after timeout\n' > "$TX_ROOT/promotion.completed"
HOOK
        chmod +x "$repo/.git/hooks/post-merge" || return 1
        options=()
        [[ "$mode" != promotion-deadline-no-push ]] || options+=(--no-push)
        rc=0
        env PATH="$root/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
            RU_CONFIG_DIR="$root/config/ru" RU_STATE_DIR="$root/state/ru" RU_CACHE_DIR="$root/cache/ru" \
            TX_SCAN_PLAN="$root/plan.json" \
            bash "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --agent=codex --timeout=10 --json --non-interactive \
            ${options[@]+"${options[@]}"} "--test-cmd=bash $root/project-test.sh" > "$root/deadline.stdout" 2> "$root/deadline.stderr" || rc=$?
        assert_equals 1 "$rc" "$mode preserves the timeout exit code"
        assert_file_exists "$root/timeout.child" "$mode reaches the real blocking post-merge hook"
        if [[ ! -f "$root/timeout.child" ]]; then cat "$root/deadline.stderr" >&2; return 1; fi
        child=$(cat "$root/timeout.child")
        child_state=$(ps -o stat= -p "$child" 2>/dev/null || true)
        assert_true "[[ -z '$child_state' || '$child_state' == Z* ]]" "$mode drains its owned hook child before returning"
        assert_file_not_exists "$root/promotion.completed" "$mode leaves no hook running after return"
        assert_success "$mode reports timeout rather than converting reconciliation into success" jq -e '
            ._meta.exit_code==1 and .data.failed==1 and .data.updated==0 and (.data.results|length)==1 and
            (.data.results[0] | .status=="timeout" and .exit_code==1)' "$root/deadline.stdout"
        assert_equals 1 "$(cat "$root/agent.count")" "$mode starts no later dependency agent"
        assert_success "$mode starts no package inspection after the expired promotion" cmp "$root/promotion.npm-calls" "$root/npm.calls"
        assert_success "$mode runs no tests after the expired promotion" cmp "$root/promotion.tests-trace" "$root/tests.trace"
        assert_file_not_exists "$root/received-updates" "$mode does not attempt publication with an expired budget"
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode leaves the receiving branch unchanged"
        after=$(git -C "$repo" rev-parse HEAD) || return 1
        assert_equals "$after" "$(cat "$root/promotion.head")" "$mode observes the candidate actually installed by native Git"
        assert_equals 1 "$(git -C "$repo" rev-list --count "$before..$after")" "$mode retains the one landed commit"
        evidence=$(jq -er '.data.results[0].evidence_dir' "$root/deadline.stdout") || return 1
        assert_file_exists "$evidence/1/promotion-observation.json" "$mode retains bounded local Git observation evidence"
        assert_dir_not_exists "$repo/.git/ru-dep-update.lock" "$mode releases transaction ownership"
        expected_updates=1
        [[ "$mode" != promotion-deadline-dirty ]] || expected_updates=0
        assert_success "$mode counts only confirmed landed updates and leaves the next dependency unstarted" jq -e --argjson expected "$expected_updates" '
            .data.results[0] | .deps_updated==$expected and
            ([.dependencies[] | select(.status=="updated")] | length)==$expected and
            (.dependencies[1] | .name=="beta" and .status=="unverified" and .error_code=="deadline_expired")' "$root/deadline.stdout"
        if [[ "$mode" == promotion-deadline-dirty ]]; then
            assert_file_contains "$repo/base.txt" 'Concurrent user work after promotion' 'Timed-out promotion never discards concurrent user content'
            assert_equals ' M base.txt' "$(git -C "$repo" status --porcelain)" 'Concurrent work remains exactly in the original checkout'
            assert_success 'Unsafe landed candidate stays unverified with the previous retained HEAD' jq -e --arg after "$after" --arg before "$before" '
                .data.results[0] | .after_head==$after and .last_verified_head==$before and
                (.dependencies[0] | .status=="unverified" and .error_code=="promotion_uncertain" and
                    .promotion.status=="uncertain" and .promotion.observed_head==$after)' "$root/deadline.stdout"
            assert_file_not_exists "$evidence/publication-recovery.json" 'Uncertain timed-out promotion cannot authorize publication recovery'
        else
            assert_equals "" "$(git -C "$repo" status --porcelain)" "$mode leaves a clean original checkout"
            assert_success "$mode binds retained work to the exact tested and observed candidate" jq -e --arg after "$after" '
                .data.results[0] | .after_head==$after and .last_verified_head==$after and
                (.dependencies[0] | .status=="updated" and .commit==$after and .verified_head==$after and
                    .tests.verified_head==$after and .promotion.status=="confirmed" and .promotion.observed_head==$after)' "$root/deadline.stdout"
            if [[ "$mode" == promotion-deadline-no-push ]]; then
                assert_file_not_exists "$evidence/publication-recovery.json" 'Timed-out --no-push update cannot create publication authorization'
                assert_success 'Timed-out --no-push result retains the original publication refusal' jq -e \
                    '.data.results[0].publication | .no_push==true and .status=="not_requested"' "$root/deadline.stdout"
                rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                assert_equals 1 "$rc" 'Publication retry refuses a timed-out --no-push run'
                assert_file_not_exists "$root/received-updates" 'Refused --no-push retry cannot reach the receiving hook'
            else
                assert_file_exists "$evidence/publication-recovery.json" 'Confirmed timeout retains the originally authorized publication intent'
                assert_success 'Saved timeout receipt retains only the landed tested commit and one unresolved dependency' jq -e --arg after "$after" '
                    .after_head==$after and .unresolved_dependencies==1 and (.updates|length)==1 and
                    .updates[0].commit==$after and .updates[0].tests.verified_head==$after' "$evidence/publication-recovery.json"
                rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                assert_equals 0 "$rc" 'Explicit retry can publish the verified commit retained after timeout'
                assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Retry publishes exactly the previously tested commit'
                assert_success 'Retry reports publication separately from new updates' jq -e '
                    .data.updated==0 and .data.published==1 and (.data.results[0] |
                        .deps_updated==0 and .deps_published==1 and .unresolved_dependencies==1)' "$root/retry.stdout"
                assert_equals 1 "$(cat "$root/agent.count")" 'Transport-only retry starts no new dependency agent'
                assert_success 'Transport-only retry invokes no package tools' cmp "$root/promotion.npm-calls" "$root/npm.calls"
                assert_success 'Transport-only retry does not rerun tests' cmp "$root/promotion.tests-trace" "$root/tests.trace"
            fi
        fi
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

tx_retry_cli() {
    env PATH="$TX_ROOT/retry-bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$TX_ROOT/config/ru" RU_STATE_DIR="$TX_ROOT/state/ru" RU_PROJECTS_DIR="$TX_ROOT/projects" \
        bash "$TX_PROJECT_DIR/ru" dep-update --timeout=20 --json "$@" > "$TX_ROOT/retry.stdout" 2> "$TX_ROOT/retry.stderr"
}

tx_configured_fixture() {
    local mode="$1" root repo
    root=$(tx_create_fixture "$mode" '["alpha"]') || return 1
    repo="$root/project"
    mkdir -p "$root/config/ru/repos.d" "$root/state/ru" "$root/cache/ru" "$root/retry-bin" || return 1
    printf 'owner/project@main\n' > "$root/config/ru/repos.d/public.txt"
    tx_plan '["alpha"]' > "$root/plan.json" || return 1
    git -C "$repo" remote set-url origin https://github.com/owner/project.git || return 1
    git -C "$repo" config "url.$root/receiver.git.insteadOf" https://github.com/owner/project.git || return 1
    printf '%s\n' "$root"
}

tx_selected_cli() {
    env PATH="$TX_ROOT/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false \
        RU_CONFIG_DIR="$TX_ROOT/config/ru" RU_STATE_DIR="$TX_ROOT/state/ru" RU_CACHE_DIR="$TX_ROOT/cache/ru" \
        RU_PROJECTS_DIR="$TX_ROOT" RU_LAYOUT=flat TX_SCAN_PLAN="$TX_ROOT/plan.json" \
        bash "$TX_PROJECT_DIR/ru" dep-update --agent=codex --timeout=45 --json --non-interactive \
        "--test-cmd=bash $TX_ROOT/project-test.sh" "$@" > "$TX_ROOT/selected.stdout" 2> "$TX_ROOT/selected.stderr"
}

test_dep_cli_selected_checkout_identity() {
    local failures_before=$TF_ASSERTIONS_FAILED root repo mode before index_before config_before rc expected_code
    local TX_ROOT TX_MODE TX_NATIVE_NPM=false NPM_CONFIG_CACHE PATH="$TX_ORIGINAL_PATH"
    local -a options=()
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE PATH
    root=$(tx_configured_fixture success) || return 1
    TX_ROOT="$root"; TX_MODE=success; NPM_CONFIG_CACHE="$root/npm-cache"
    rc=0; tx_selected_cli --dry-run --repo= || rc=$?
    assert_equals 4 "$rc" 'An empty explicit repository cannot select every configured project'
    assert_file_not_exists "$root/npm.calls" 'Empty repository selection starts no package manager'
    assert_equals 0 "$(cat "$root/agent.count")" 'Empty repository selection starts no provider'
    for mode in wrong-origin wrong-pin tag-on-branch nested collision scanner-remote scanner-ref scanner-replaced; do
        root=$(tx_configured_fixture "$mode") || return 1
        TX_ROOT="$root"; TX_MODE="$mode"; repo="$root/project"; NPM_CONFIG_CACHE="$root/npm-cache"
        printf 'Retained selected checkout fixture %s: %s\n' "$mode" "$root" >&2
        options=(--dry-run)
        expected_code=repository_identity_mismatch
        case "$mode" in
            wrong-origin) git -C "$repo" remote set-url origin https://github.com/other/project.git || return 1 ;;
            wrong-pin)
                git -C "$repo" branch release || return 1
                printf 'owner/project@release\n' > "$root/config/ru/repos.d/public.txt" ;;
            tag-on-branch)
                git -C "$repo" tag v1.0.0 || return 1
                printf 'owner/project@v1.0.0\n' > "$root/config/ru/repos.d/public.txt" ;;
            nested)
                mkdir "$repo/nested" || return 1
                cp "$repo/package.json" "$repo/nested/package.json" || return 1
                options+=("--repo=$repo/nested") ;;
            collision)
                printf 'owner/project@main\nowner/project@release\n' > "$root/config/ru/repos.d/public.txt"
                expected_code=repository_collision ;;
            scanner-ref) git -C "$repo" branch release || return 1 ;;
        esac
        before=$(git -C "$repo" rev-parse HEAD) || return 1
        index_before=$(git -C "$repo" hash-object .git/index) || return 1
        config_before=$(git -C "$repo" hash-object .git/config) || return 1
        rc=0; tx_selected_cli "${options[@]}" || rc=$?
        assert_equals 1 "$rc" "$mode cannot become a successful dependency preview"
        assert_success "$mode retains an explicit identity or collision failure" jq -e --arg code "$expected_code" \
            '.data.updated==0 and .data.failed>0 and all(.data.results[]; .status=="failed" and .error_code==$code)' "$root/selected.stdout"
        assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "$mode preserves the original commit"
        assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" "$mode preserves the original index"
        assert_equals 0 "$(cat "$root/agent.count")" "$mode starts no provider"
        case "$mode" in
            scanner-*) assert_file_contains "$root/npm.calls" 'view --json' "$mode revalidates after the controlled scan" ;;
            *)
                assert_file_not_exists "$root/npm.calls" "$mode is refused before package-manager discovery"
                assert_equals "$config_before" "$(git -C "$repo" hash-object .git/config)" "$mode preserves the user's Git configuration"
                assert_equals refs/heads/main "$(git -C "$repo" symbolic-ref HEAD)" "$mode does not switch branches" ;;
        esac
        if [[ "$mode" == collision ]]; then
            assert_success 'Both conflicting configured claims retain their destination' jq -e --arg repo "$repo" \
                '.data.failed==2 and (.data.results|length)==2 and ([.data.results[].spec]|unique|length)==2 and all(.data.results[]; .repo==$repo)' "$root/selected.stdout"
        fi
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_cli_selected_checkout_promotion_and_recovery() {
    local failures_before=$TF_ASSERTIONS_FAILED root repo before after mode rc evidence received_count args_hash tests_hash receipt_filter
    local TX_ROOT TX_MODE TX_NATIVE_NPM=false NPM_CONFIG_CACHE PATH="$TX_ORIGINAL_PATH"
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE PATH
    for mode in success original-remote push-rejected; do
        root=$(tx_configured_fixture "$mode") || return 1
        TX_ROOT="$root"; TX_MODE="$mode"; repo="$root/project"; NPM_CONFIG_CACHE="$root/npm-cache"
        printf 'Retained selected transaction fixture %s: %s\n' "$mode" "$root" >&2
        before=$(git -C "$repo" rev-parse HEAD) || return 1
        rc=0
        if [[ "$mode" == push-rejected ]]; then
            # A stable push URL alone cannot establish the configured repo's
            # identity after origin is replaced with an unrelated repository.
            git -C "$repo" remote set-url --push origin "$root/receiver.git" || return 1
            tx_selected_cli || rc=$?
        else
            tx_selected_cli --no-push || rc=$?
        fi
        after=$(git -C "$repo" rev-parse HEAD) || return 1
        case "$mode" in
            success)
                assert_equals 0 "$rc" 'Matching configured identity reaches the real update transaction'
                assert_not_equals "$before" "$after" 'Matching configured identity promotes its tested dependency commit'
                assert_success 'Configured success preserves the native evidence and receipt' jq -e \
                    '.data.updated==1 and .data.results[0].deps_updated==1 and .data.results[0].dependencies[0].tests.ok' "$root/selected.stdout" ;;
            original-remote)
                assert_equals 1 "$rc" 'Changing configured origin during an agent session refuses promotion even with --no-push'
                assert_equals "$before" "$after" 'Changed configured origin retains the original local branch'
                assert_file_exists "$root/tested" 'The changed-origin candidate actually reached host tests'
                assert_success 'The fully tested but misdirected candidate is retained as unverified' jq -e \
                    '.data.results[0].deps_updated==0 and .data.results[0].dependencies[0].error_code=="promotion_failed"' "$root/selected.stdout" ;;
            push-rejected)
                assert_equals 1 "$rc" 'Configured update retains partial success after receiver rejection'
                assert_not_equals "$before" "$after" 'Rejected publication preserves the verified local commit'
                evidence=$(jq -er '.data.results[0].evidence_dir' "$root/selected.stdout") || return 1
                # parse_repo_spec preserves the configured shorthand; remote
                # identity comparison normalizes it when checking the checkout.
                assert_success 'Publication receipt binds the original configured repository and pin' jq -e \
                    '.checkout.expected_url=="owner/project" and .checkout.requested_ref=="main"' "$evidence/publication-recovery.json"
                args_hash=$(git hash-object "$root/ntm.args") || return 1
                tests_hash=$(git hash-object "$root/tests.trace") || return 1
                received_count=$(wc -l < "$root/received-updates")
                git -C "$repo" remote set-url origin https://github.com/other/project.git || return 1
                TX_MODE=success
                cp "$evidence/publication-recovery.json" "$root/publication-original.json" || return 1
                for receipt_filter in 'del(.checkout)' '.checkout=null'; do
                    jq "$receipt_filter" "$root/publication-original.json" > "$evidence/publication-recovery.json" || return 1
                    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                    assert_equals 1 "$rc" 'Recovery requires retained checkout identity metadata'
                    assert_equals "$received_count" "$(wc -l < "$root/received-updates")" 'Missing identity metadata cannot authorize publication'
                done
                cp "$root/publication-original.json" "$evidence/publication-recovery.json" || return 1
                rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                assert_equals 1 "$rc" 'Retry refuses a changed configured origin despite an unchanged push URL'
                assert_equals "$received_count" "$(wc -l < "$root/received-updates")" 'Identity refusal never contacts the receiver'
                git -C "$repo" remote set-url origin https://github.com/owner/project.git || return 1
                mv "$repo" "$root/retained-checkout" && cp -a "$root/retained-checkout" "$repo" || return 1
                rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                assert_equals 1 "$rc" 'Exact checkout copy cannot publish the original transaction'
                assert_equals "$received_count" "$(wc -l < "$root/received-updates")" 'Replacement checkout leaves the real receiver untouched'
                mv "$repo" "$root/replacement" && mv "$root/retained-checkout" "$repo" || return 1
                jq 'del(.checkout.nodes)' "$root/publication-original.json" > "$evidence/publication-recovery.json" || return 1
                rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                assert_equals 1 "$rc" 'New receipts require the recorded physical checkout'
                cp "$root/publication-original.json" "$evidence/publication-recovery.json" || return 1
                rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                assert_equals 0 "$rc" 'Restoring the configured origin permits exact-commit publication recovery'
                assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Recovery publishes exactly the tested original commit'
                jq '.schema=1 | del(.checkout.nodes)' "$root/publication-original.json" > "$evidence/publication-recovery.json" || return 1
                rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
                assert_equals 0 "$rc" 'A legacy receipt verifies the matching checkout and existing published commit'
                assert_equals "$args_hash" "$(git hash-object "$root/ntm.args")" 'Identity recovery runs no additional agent'
                assert_equals "$tests_hash" "$(git hash-object "$root/tests.trace")" 'Identity recovery preserves the original test evidence' ;;
        esac
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_publication_recovery() {
    local failures_before=$TF_ASSERTIONS_FAILED root repo before after plan command result evidence rc=0
    local agent_hash native_hash tests_hash receiver_hash receipt_hash option mode barrier pid started elapsed hook_pid hook_state
    local TX_ROOT TX_MODE=push-rejected TX_NATIVE_NPM=false NPM_CONFIG_CACHE PATH="$TX_ORIGINAL_PATH"
    root=$(tx_create_fixture push-rejected '["alpha","beta"]') || return 1
    TX_ROOT="$root"; repo="$root/project"; PATH="$root/bin:$TX_ORIGINAL_PATH"; NPM_CONFIG_CACHE="$root/npm-cache"
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE PATH
    export CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block
    printf 'Retained publication recovery fixture: %s\n' "$root" >&2
    plan=$(tx_plan '["alpha","beta"]') || return 1
    printf '%s\n' "$plan" > "$root/plan.json"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    printf -v command 'bash %q' "$root/project-test.sh"
    result=$(run_dep_update_transactions "$repo" "$plan" "$command" 45 codex false 1) 2> "$root/transaction.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    assert_equals 1 "$rc" 'Rejected dependency push returns partial failure'
    tx_json_assert "$result" '.status=="partial" and .deps_updated==2 and .publication.status=="failed"' 'Failed transport retains two independently verified local updates'
    evidence=$(jq -er '.evidence_dir' <<< "$result") || return 1
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Rejected receiver did not move'
    assert_file_exists "$evidence/publication-recovery.json" 'Publication intent survives a rejected push'
    [[ -f "$evidence/publication-recovery.json" ]] || return 1
    cp "$evidence/publication-recovery.json" "$root/original-receipt.json" || return 1
    agent_hash=$(sha256sum "$root/ntm.args"); native_hash=$(sha256sum "$root/npm.calls")
    tests_hash=$(sha256sum "$root/tests.trace"); receiver_hash=$(sha256sum "$root/received-updates")
    receipt_hash=$(sha256sum "$evidence/publication-recovery.json")
    mkdir -p "$root/retry-bin" "$root/config/ru" "$root/state/ru" "$root/projects" || return 1
    for option in ntm tmux claude codex npm pnpm yarn cargo go composer pip; do
        printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "$0" "$*" >> "$TX_ROOT/unexpected-retry-tool"\nexit 99\n' > "$root/retry-bin/$option"
        chmod +x "$root/retry-bin/$option" || return 1
    done
    TX_MODE=success
    rc=0; tx_retry_cli "--retry-push=$evidence" --dry-run || rc=$?
    cp "$root/retry.stdout" "$root/dry-run.stdout" || return 1
    cp "$root/retry.stderr" "$root/dry-run.stderr" || return 1
    assert_equals 0 "$rc" 'CLI can preview saved publication without package tools or agents'
    tx_json_assert "$(cat "$root/retry.stdout")" '.data.mode=="retry-push" and .data.updated==0 and .data.results[0].status=="pending" and .data.results[0].deps_updated==0 and .data.results[0].deps_published==0 and (.data.results[0].retained_updates|length)==2' 'Retry preview distinguishes prior verified work from new updates'
    assert_equals "$receiver_hash" "$(sha256sum "$root/received-updates")" 'Retry preview does not contact the push receiver'

    mkdir "$repo/.git/ru-dep-update.lock" || return 1
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" 'Publication retry respects the normal dependency transaction lock'
    assert_dir_exists "$repo/.git/ru-dep-update.lock" 'Retry preserves an existing ownership lock'
    mv "$repo/.git/ru-dep-update.lock" "$root/held-lock" || return 1
    cp "$repo/base.txt" "$root/base.saved" || return 1
    git -C "$repo" update-index --skip-worktree base.txt || return 1
    printf 'later hidden user work\n' >> "$repo/base.txt"
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" 'Hidden tracked changes cannot bypass publication recovery checks'
    assert_file_contains "$repo/base.txt" 'later hidden user work' 'Refusal preserves hidden user work'
    git -C "$repo" update-index --no-skip-worktree base.txt || return 1
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" 'A dirty checkout cannot replay a saved publication'
    assert_file_contains "$repo/base.txt" 'later hidden user work' 'Refusal preserves visible user work'
    cp "$root/base.saved" "$repo/base.txt" || return 1
    git -C "$repo" remote set-url origin "$root/other.git" || return 1
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" 'A changed destination cannot receive the recorded commits'
    assert_equals "$before" "$(git -C "$root/other.git" rev-parse refs/heads/main)" 'Changed destination stays unchanged'
    git -C "$repo" remote set-url origin "$root/receiver.git" || return 1
    git -C "$repo" switch -qc later-work || return 1
    git -C "$repo" commit --allow-empty -qm 'Later user commit' || return 1
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" 'Changed branch and HEAD cannot replay prior authorization'
    assert_equals refs/heads/later-work "$(git -C "$repo" symbolic-ref HEAD)" 'Refusal preserves the current branch'
    git -C "$repo" switch -q main || return 1
    mkdir "$root/copied-evidence" || return 1
    cp "$root/original-receipt.json" "$root/copied-evidence/publication-recovery.json" || return 1
    rc=0; tx_retry_cli "--retry-push=$root/copied-evidence" || rc=$?
    assert_equals 1 "$rc" 'Receipt from another evidence directory cannot be substituted'
    jq --arg before "$before" '.updates[0].tests.verified_head=$before' "$root/original-receipt.json" > "$evidence/publication-recovery.json" || return 1
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 1 "$rc" 'A receipt whose tests do not bind the commit is refused'
    cp "$root/original-receipt.json" "$evidence/publication-recovery.json" || return 1
    for option in --no-push --manager=npm --include=alpha --exclude=beta --major --test-cmd=true --max-fix-attempts=1 --agent=codex "--repo=$repo"; do
        rc=0; tx_retry_cli "--retry-push=$evidence" "$option" || rc=$?
        assert_equals 4 "$rc" "Publication recovery rejects conflicting $option"
    done
    assert_equals "$receiver_hash" "$(sha256sum "$root/received-updates")" 'All failed ownership and receipt checks precede receiver mutation'

    for mode in timeout interrupt; do
        barrier="$root/$mode-barrier"; started=$SECONDS
        env PATH="$root/retry-bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false TX_RETRY_BARRIER="$barrier" \
            RU_CONFIG_DIR="$root/config/ru" RU_STATE_DIR="$root/state/ru" RU_PROJECTS_DIR="$root/projects" \
            bash "$TX_PROJECT_DIR/ru" dep-update --json "--retry-push=$evidence" --timeout=5 \
            > "$root/$mode.stdout" 2> "$root/$mode.stderr" &
        pid=$!
        while [[ ! -f "$barrier.entered" ]] && kill -0 "$pid" 2>/dev/null && (( SECONDS - started < 7 )); do sleep 0.05; done
        assert_file_exists "$barrier.entered" "$mode reaches the real blocking receiver"
        if [[ "$mode" == interrupt ]]; then kill -TERM "$pid" 2>/dev/null || true; fi
        rc=0; wait "$pid" || rc=$?
        elapsed=$((SECONDS - started))
        if [[ "$mode" == timeout ]]; then
            assert_equals 1 "$rc" 'Expired publication retry returns partial failure'
            tx_json_assert "$(cat "$root/$mode.stdout")" '._meta.exit_code==1 and .data.results[0].status=="timeout" and .data.results[0].publication.status=="uncertain" and .data.results[0].deps_updated==0' 'Deadline reports uncertain transport without claiming new updates'
        else
            assert_equals 5 "$rc" 'Interrupted publication retry returns the interruption exit code'
            tx_json_assert "$(cat "$root/$mode.stdout")" '._meta.exit_code==5 and .data.results[0].status=="interrupted" and .data.results[0].publication.status=="uncertain" and .data.results[0].deps_updated==0' 'Cancellation retains a typed uncertain publication result'
        fi
        assert_true "[[ $elapsed -lt 10 ]]" "$mode returns within the transport deadline and cleanup allowance"
        if [[ -f "$barrier.entered" ]]; then
            hook_pid=$(cat "$barrier.entered")
            hook_state=$(ps -o stat= -p "$hook_pid" 2>/dev/null || true)
            assert_true "[[ -z '$hook_state' || '$hook_state' == Z* ]]" "$mode stops the actual owned receive hook"
        fi
        printf 'release\n' > "$barrier.release"
        sleep 0.2
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode cannot publish later after returning"
        assert_equals "$after" "$(git -C "$repo" rev-parse HEAD)" "$mode preserves the verified local commits"
    done

    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 0 "$rc" 'Retry publishes retained verified work after the receiver recovers'
    tx_json_assert "$(cat "$root/retry.stdout")" '.data.updated==0 and .data.published==1 and .data.failed==0 and .data.results[0].status=="success" and .data.results[0].deps_updated==0 and .data.results[0].deps_published==2 and .data.results[0].publication.status=="success"' 'Successful recovery reports publication separately from updates'
    assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'The real receiver reaches exactly the retained tested HEAD'
    receiver_hash=$(sha256sum "$root/received-updates")
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 0 "$rc" 'Repeated recovery confirms an already published HEAD'
    assert_equals "$receiver_hash" "$(sha256sum "$root/received-updates")" 'Idempotent recovery sends no additional receiver update'
    assert_equals "$after" "$(git -C "$repo" rev-parse HEAD)" 'Retries create no new local commit'
    assert_equals "$agent_hash" "$(sha256sum "$root/ntm.args")" 'Retries start no agent session'
    assert_equals "$native_hash" "$(sha256sum "$root/npm.calls")" 'Retries do not rerun package discovery or installation'
    assert_equals "$tests_hash" "$(sha256sum "$root/tests.trace")" 'Retries do not invent new test execution'
    assert_equals "$receipt_hash" "$(sha256sum "$evidence/publication-recovery.json")" 'All retries preserve the original immutable publication receipt'
    assert_file_not_exists "$root/unexpected-retry-tool" 'The real retry CLI never invokes package managers or agent tools'
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_recovery_after_partial_timeout() {
    local failures_before=$TF_ASSERTIONS_FAILED root repo before after plan command result evidence rc=0 agent_hash tests_hash
    local TX_ROOT TX_MODE=second-agent-timeout TX_NATIVE_NPM=false NPM_CONFIG_CACHE PATH="$TX_ORIGINAL_PATH"
    root=$(tx_create_fixture second-agent-timeout '["alpha","beta"]') || return 1
    TX_ROOT="$root"; repo="$root/project"; PATH="$root/bin:$TX_ORIGINAL_PATH"; NPM_CONFIG_CACHE="$root/npm-cache"
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE PATH
    export CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block
    printf 'Retained partial deadline recovery fixture: %s\n' "$root" >&2
    plan=$(tx_plan '["alpha","beta"]') || return 1
    printf '%s\n' "$plan" > "$root/plan.json"
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    printf -v command 'bash %q' "$root/project-test.sh"
    result=$(run_dep_update_transactions "$repo" "$plan" "$command" 15 codex false 1) 2> "$root/transaction.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    assert_equals 1 "$rc" 'Later dependency deadline returns partial failure'
    tx_json_assert "$result" '.status=="timeout" and .deps_updated==1 and [.dependencies[]|select(.status=="updated")|.name]==["alpha"]' 'Deadline preserves only the earlier independently verified update'
    evidence=$(jq -er '.evidence_dir' <<< "$result") || return 1
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_file_exists "$evidence/publication-recovery.json" 'Earlier verified work retains publication intent even when the deadline prevents the first push'
    [[ -f "$evidence/publication-recovery.json" ]] || return 1
    assert_file_not_exists "$root/received-updates" 'Expired update deadline performs no initial publication'
    assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Receiver remains at its original HEAD before recovery'
    assert_equals 1 "$(git -C "$repo" rev-list --count "$before..$after")" 'Timed-out dependency creates no retained extra commit'
    tx_json_assert "$(cat "$evidence/publication-recovery.json")" '.unresolved_dependencies==1 and (.updates|length)==1 and .updates[0].name=="alpha"' 'Recovery intent retains the unresolved request separately'
    agent_hash=$(sha256sum "$root/ntm.args"); tests_hash=$(sha256sum "$root/tests.trace")
    mkdir -p "$root/retry-bin" "$root/config/ru" "$root/state/ru" "$root/projects" || return 1
    TX_MODE=success
    rc=0; tx_retry_cli "--retry-push=$evidence" || rc=$?
    assert_equals 0 "$rc" 'Verified earlier work can be published after a later dependency timed out'
    tx_json_assert "$(cat "$root/retry.stdout")" '.data.updated==0 and .data.published==1 and .data.results[0].deps_updated==0 and .data.results[0].deps_published==1 and .data.results[0].unresolved_dependencies==1' 'Successful publication does not claim the timed-out dependency was updated'
    assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Recovery publishes exactly the earlier tested HEAD'
    assert_equals 1.0.0 "$(git -C "$root/receiver.git" show refs/heads/main:package-lock.json | jq -r '.packages["node_modules/beta"].version')" 'Timed-out dependency remains unchanged at the receiver'
    assert_equals "$agent_hash" "$(sha256sum "$root/ntm.args")" 'Recovery never restarts the timed-out agent'
    assert_equals "$tests_hash" "$(sha256sum "$root/tests.trace")" 'Recovery preserves the original test execution evidence'
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_git_environment() {
    local root repo twin before plan command result rc=0 variable evidence repository
    local failures_before=$TF_ASSERTIONS_FAILED TX_ROOT TX_MODE=success PATH="$TX_ORIGINAL_PATH"
    root=$(tx_create_fixture success) || return 1
    TX_ROOT="$root"; repo="$root/project"; twin="$root/twin"; PATH="$root/bin:$TX_ORIGINAL_PATH"
    export TX_ROOT TX_MODE PATH TX_REAL_NPM
    git clone -q --no-hardlinks -- "$repo" "$twin" || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_equals "$before" "$(git -C "$twin" rev-parse HEAD)" 'Distinct Git ownership fixtures share exactly the same HEAD'
    for repository in project twin; do
        sha256sum "$root/$repository/.git/config" "$root/$repository/.git/index" "$root/$repository/.git/HEAD" > "$root/$repository.before" || return 1
        git -C "$root/$repository" for-each-ref --format='%(refname) %(objectname)' > "$root/$repository.refs" || return 1
    done
    plan=$(tx_plan '["alpha"]') || return 1
    printf -v command 'bash %q' "$root/project-test.sh"
    result=$(export GIT_DIR="$twin/.git"; run_dep_update_transactions "$repo" "$plan" "$command" 30 codex false 1) 2> "$root/environment.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/environment.json"
    assert_not_equals 0 "$rc" 'Git routing override cannot report successful work'
    tx_json_assert "$result" '.deps_updated==0 and .dependencies[0].status=="unverified" and .dependencies[0].error_code=="unsafe_git_environment"' 'Git routing override has a typed unverified receipt'
    assert_equals 0 "$(cat "$root/agent.count")" 'Git routing override starts no provider'
    evidence=$(jq -er '.evidence_dir' <<< "$result") || return 1
    assert_dir_not_exists "$evidence/1" 'Git routing override is refused before cloning'
    tx_with_git_environment() (
        export "$1=$2"
        shift 2
        "$@"
    )
    for variable in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE; do
        assert_exit_code 1 "$variable is refused before inspecting Git" tx_with_git_environment "$variable" "$twin/.git" git_routing_environment_safe
        assert_exit_code 1 "$variable cannot redirect repository ownership" tx_with_git_environment "$variable" "$twin/.git" dep_update_repo_matches "$repo" "$before" refs/heads/main
        assert_exit_code 1 "$variable cannot redirect clone configuration" tx_with_git_environment "$variable" "$twin/.git" dep_update_clone_attempt "$repo" "$before" refs/heads/main "$root/attempt-$variable"
        assert_dir_not_exists "$root/attempt-$variable" "$variable fails before a clone is created"
    done
    for repository in project twin; do
        assert_equals "$(cat "$root/$repository.before")" "$(sha256sum "$root/$repository/.git/config" "$root/$repository/.git/index" "$root/$repository/.git/HEAD")" "$repository config, index and symbolic HEAD remain byte-identical"
        assert_equals "$(cat "$root/$repository.refs")" "$(git -C "$root/$repository" for-each-ref --format='%(refname) %(objectname)')" "$repository refs are unchanged"
    done
    assert_file_not_exists "$root/received-updates" 'Refused Git environments never invoke publication'
    assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Git routing refusal preserves the actual receiver'
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_promotion_refuses_hidden_changes() {
    local root repo candidate before next flag rc index_before
    local failures_before=$TF_ASSERTIONS_FAILED
    root=$(mktemp -d) || return 1
    repo="$root/original"; candidate="$root/candidate"
    git init -qb main "$repo" || return 1
    git -C "$repo" config user.name "RU test"
    git -C "$repo" config user.email fixture@example.invalid
    printf 'tested suite\n' > "$repo/tests"
    printf 'old version\n' > "$repo/manifest"
    git -C "$repo" add tests manifest && git -C "$repo" commit -qm baseline || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    dep_update_clone_attempt "$repo" "$before" refs/heads/main "$candidate" || return 1
    printf 'new version\n' > "$candidate/manifest"
    git -C "$candidate" commit -qam candidate || return 1
    next=$(git -C "$candidate" rev-parse HEAD) || return 1
    printf 'uncommitted local suite\n' > "$repo/tests"
    for flag in assume-unchanged skip-worktree; do
        git -C "$repo" update-index "--$flag" -- tests || return 1
        index_before=$(git -C "$repo" hash-object .git/index)
        assert_success "Ordinary diff misses $flag work" git -C "$repo" diff --quiet
        rc=0; dep_update_promote_candidate "$repo" "$before" refs/heads/main "$candidate" "$next" || rc=$?
        assert_not_equals 0 "$rc" "Dependency promotion detects $flag"
        assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" "No candidate enters the original branch under $flag"
        assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" "Promotion preserves the $flag index"
        assert_equals "uncommitted local suite" "$(cat "$repo/tests")" "The hidden local test survives"
        git -C "$repo" update-index "--no-$flag" -- tests || return 1
    done
    printf 'tested suite\n' > "$repo/tests"
    assert_success 'An identical, fully visible checkout receives the verified commit' dep_update_promote_candidate "$repo" "$before" refs/heads/main "$candidate" "$next"
    local child="$root/sub" smbefore
    git init -qb main "$child" && git -C "$child" config user.name "RU test" &&
        git -C "$child" config user.email fixture@example.invalid || return 1
    printf 'baseline\n' > "$child/input"
    git -C "$child" add input && git -C "$child" commit -qm baseline || return 1
    git -c protocol.file.allow=always -C "$repo" submodule add -q "$child" module || return 1
    git -C "$repo" commit -qm 'Tracked submodule' || return 1
    smbefore=$(git -C "$repo" rev-parse HEAD)
    git -C "$repo" config submodule.module.ignore all
    assert_success 'A clean submodule with a local ignore preference can be verified' dep_update_repo_matches "$repo" "$smbefore" refs/heads/main
    printf 'local submodule changes\n' > "$repo/module/input"
    assert_success 'Configured Git diff hides a dirty submodule' git -C "$repo" diff --quiet
    assert_exit_code 1 'Dependency verification detects locally ignored submodule changes' dep_update_repo_matches "$repo" "$smbefore" refs/heads/main
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

tx_native_npm_case() (
    local mode="$1" root repo version package server_pid before after plan command result rc=0 attempt registry_port
    local failures_before=$TF_ASSERTIONS_FAILED
    root=$(tx_create_fixture "$mode" '["alpha"]') || return 1
    repo="$root/project"
    export TX_ROOT="$root" TX_MODE="$mode" TX_NATIVE_NPM=true TX_REAL_NPM
    export PATH="$root/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block
    export NPM_CONFIG_CACHE="$root/install-cache"
    printf 'Retained native npm fixture %s: %s\n' "$mode" "$root" >&2
    mkdir "$root/registry" || return 1
    for version in 1.0.0 1.1.0; do
        package="$root/package-$version"
        mkdir "$package" || return 1
        jq -cn --arg version "$version" '{name:"alpha",version:$version,main:"index.js"}' > "$package/package.json" || return 1
        printf 'module.exports = "%s";\n' "$version" > "$package/index.js"
        (cd "$package" && "$TX_REAL_NPM" pack --json --pack-destination "$root/registry" --ignore-scripts --cache="$root/pack-cache") > "$root/pack-$version.json" 2> "$root/pack-$version.stderr" || return 1
    done
    cat > "$root/registry.py" <<'REGISTRY'
import http.server
import json
import pathlib
import sys
root = pathlib.Path(sys.argv[1])
def load_pack(p):
    d = json.loads(p.read_text())
    if isinstance(d, list):
        return d[0]
    if isinstance(d, dict) and len(d) == 1:
        return next(iter(d.values()))
    raise ValueError(f"Unexpected npm pack --json shape in {p}: {type(d)}")
packs = {v: load_pack(root / ("pack-" + v + ".json")) for v in ("1.0.0", "1.1.0")}
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass
    def do_GET(self):
        with (root / "registry.requests").open("a") as log:
            log.write(self.path + "\n")
        if self.path.rstrip("/") == "/alpha":
            base = "http://127.0.0.1:" + str(self.server.server_port)
            versions = {}
            for version, pack in packs.items():
                versions[version] = {"name": "alpha", "version": version, "dist": {
                    "tarball": base + "/alpha/-/" + pack["filename"],
                    "integrity": pack["integrity"], "shasum": pack["shasum"]}}
            latest = "1.0.0" if (root / "old-latest").exists() else "1.1.0"
            payload = json.dumps({"name": "alpha", "dist-tags": {"latest": latest, "previous": "1.0.0"}, "versions": versions}).encode()
            mime = "application/json"
        elif self.path.startswith("/alpha/-/") and self.path.rsplit("/", 1)[-1] in {p["filename"] for p in packs.values()}:
            payload = (root / "registry" / self.path.rsplit("/", 1)[-1]).read_bytes()
            mime = "application/octet-stream"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(root / "registry.port").write_text(str(server.server_port))
server.serve_forever()
REGISTRY
    python3 "$root/registry.py" "$root" > "$root/registry.stdout" 2> "$root/registry.stderr" &
    server_pid=$!
    trap 'kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true' EXIT
    for _ in {1..100}; do
        [[ ! -s "$root/registry.port" ]] || break
        kill -0 "$server_pid" 2>/dev/null || { cat "$root/registry.stderr" >&2; return 1; }
        sleep 0.05
    done
    registry_port=$(cat "$root/registry.port") || return 1
    export TX_REGISTRY="http://127.0.0.1:$registry_port" NPM_CONFIG_REGISTRY="http://127.0.0.1:$registry_port"
    # Replace the synthetic initial lock with one resolved by native npm.
    # Retain the original fixture file rather than discarding evidence.
    mv "$repo/package-lock.json" "$root/synthetic-initial-lock.json" || return 1
    (cd "$repo" && npm install --package-lock-only --ignore-scripts --no-audit --no-fund --cache="$root/baseline-cache") > "$root/baseline.stdout" 2> "$root/baseline.stderr" || return 1
    git -C "$repo" add package-lock.json || return 1
    git -C "$repo" commit -qm 'Native npm baseline lock' || return 1
    git -C "$root/receiver.git" fetch -q "$repo" refs/heads/main:refs/heads/main || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_dir_not_exists "$repo/node_modules" 'Standalone discovery starts from a clean lock-only checkout'
    if [[ "$mode" == native-success ]]; then
        local manifest_only="$root/manifest-only" missing_lock missing_lock_rc=0
        mkdir "$manifest_only" || return 1
        cp "$repo/package.json" "$manifest_only/package.json" || return 1
        printf 'registry=%s/missing/\nfetch-retries=0\n' "$TX_REGISTRY" > "$manifest_only/.npmrc"
        git -C "$manifest_only" init -q -b main || return 1
        git -C "$manifest_only" config user.name 'RU manifest fixture' || return 1
        git -C "$manifest_only" config user.email fixture@example.invalid || return 1
        git -C "$manifest_only" add package.json .npmrc || return 1
        git -C "$manifest_only" commit -qm 'Tracked manifest without a lock' || return 1
        missing_lock=$(NPM_CONFIG_REGISTRY="$TX_REGISTRY/missing/" check_outdated_deps "$manifest_only" npm) || missing_lock_rc=$?
        assert_equals 3 "$missing_lock_rc" 'A manifest without a lock cannot report a failed registry lookup as current'
        tx_json_assert "$missing_lock" '.status=="error" and .failed_managers==1 and .total_outdated==0 and .results[0].error_code=="unsupported_scan"' 'Missing locked versions are an explicit discovery failure'
        missing_lock_rc=0
        missing_lock=$(RU_CONFIG_DIR="$root/manifest-config" RU_STATE_DIR="$root/manifest-state" RU_CACHE_DIR="$root/manifest-cache" \
            NPM_CONFIG_REGISTRY="$TX_REGISTRY/missing/" bash "$TX_PROJECT_DIR/ru" dep-update --dry-run --major --json "--repo=$manifest_only") || missing_lock_rc=$?
        assert_equals 1 "$missing_lock_rc" 'The actual dry-run CLI propagates the unsupported lockless scan'
        tx_json_assert "$missing_lock" '.data.failed==1 and .data.skipped==0 and .data.processed==0 and .data.results[0].scan.results[0].error_code=="unsupported_scan"' 'The dry-run CLI never counts an unverifiable project as current'
        assert_dir_not_exists "$manifest_only/node_modules" 'Refused manifest-only discovery leaves the checkout uninstalled'
        assert_equals '' "$(git -C "$manifest_only" status --porcelain)" 'Refused manifest-only discovery preserves the clean checkout'
    fi
    plan=$(check_outdated_deps "$repo" npm) || return 1
    tx_json_assert "$plan" '.total_outdated==1 and .results[0].outdated==[{name:"alpha",project:".",current:"1.0.0",latest:"1.1.0"}]' 'Discovery uses the locked version and the registry latest'
    if [[ "$mode" == native-success ]]; then
        local tagged_plan tagged_rc=0
        tagged_plan=$(NPM_CONFIG_TAG=previous check_outdated_deps "$repo" npm) || tagged_rc=$?
        assert_equals 0 "$tagged_rc" 'A different default installation tag does not hide a registry update'
        assert_equals "$plan" "$tagged_plan" 'The scan reports the registry latest tag with a custom npm default'

        # Simulate an existing installation which already contains the new
        # release. The checkout and its authoritative lock are still unchanged.
        mkdir -p "$repo/node_modules" || return 1
        cp -R "$root/package-1.1.0" "$repo/node_modules/alpha" || return 1
        local stale_plan malformed malformed_rc=0
        stale_plan=$(check_outdated_deps "$repo" npm) || return 1
        assert_equals "$plan" "$stale_plan" 'An installed newer copy cannot hide a pending lock update'
        malformed=$(
            npm() {
                command npm "$@" || return "$?"
                if [[ "$1" == ls ]]; then printf '{"error":"incomplete inventory"}\n'; fi
            }
            check_outdated_deps "$repo" npm
        ) || malformed_rc=$?
        assert_equals 3 "$malformed_rc" 'A second native inventory result makes the scan incomplete'
        tx_json_assert "$malformed" '.failed_managers==1 and .total_outdated==0' 'Ambiguous native output cannot authorize an update'
    fi
    printf '%s\n' "$plan" > "$root/plan.json"
    printf -v command 'bash %q' "$root/project-test.sh"
    result=$(run_dep_update_transactions "$repo" "$plan" "$command" 60 codex false 1) 2> "$root/transaction.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    printf '%s\n' "$rc" > "$root/result.exit"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    tx_json_assert "$result" '.deps_outdated_before==1 and (.dependencies|length)==1' "$mode accounts for the native requested dependency"
    attempt="$(jq -er '.evidence_dir' <<< "$result")/1/repository"
    if [[ "$mode" == native-success ]]; then
        assert_equals 0 "$rc" 'Native npm resolution, install, host test and real publication succeed'
        tx_json_assert "$result" '.deps_updated==1 and .dependencies[0].before_version=="1.0.0" and .dependencies[0].actual_version=="1.1.0" and .dependencies[0].installed.actual_version=="1.1.0" and .publication.status=="success"' 'Native npm receipt records actual resolved and installed versions'
        assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Native npm publishes the tested commit to the actual local receiver'
        assert_file_contains "$root/registry.requests" '/alpha/-/alpha-1.1.0.tgz' 'Native host installation really downloads the new packed payload'
        assert_file_contains "$root/tested" "$after" 'Native npm loaded-package test binds the actual accepted commit'
        assert_equals 1.1.0 "$(jq -r '.version' "$attempt/node_modules/alpha/package.json")" 'Native installed package bytes contain the requested version'
        local scan_rc=0 subsequent
        touch "$root/old-latest" || return 1
        subsequent=$(NPM_CONFIG_CACHE="$root/old-tag-cache" check_outdated_deps "$repo" npm) || scan_rc=$?
        assert_equals 1 "$scan_rc" 'A registry tag behind the new lock does not propose a downgrade'
        tx_json_assert "$subsequent" '.status=="ok" and .failed_managers==0 and .total_outdated==0' 'Older latest is a complete current scan'
        scan_rc=0
        subsequent=$(NPM_CONFIG_REGISTRY="$TX_REGISTRY/missing/" NPM_CONFIG_CACHE="$root/missing-cache" check_outdated_deps "$repo" npm) || scan_rc=$?
        assert_equals 3 "$scan_rc" 'A registry lookup failure is an incomplete scan'
        tx_json_assert "$subsequent" '.status=="error" and .failed_managers==1 and .results[0].error_code=="command_failed"' 'An inaccessible registry cannot yield all dependencies current'
    else
        assert_not_equals 0 "$rc" 'Native forged-lock installation cannot report success'
        tx_json_assert "$result" '.deps_updated==0 and .dependencies[0].status=="unverified" and .dependencies[0].error_code=="installed_version_unverified"' 'Forged native package receives an explicit installed-version refusal'
        assert_equals "$before" "$after" 'Native forged-lock failure preserves the original branch'
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Native forged-lock failure preserves the actual receiver'
        assert_file_not_exists "$root/tests.trace" 'Forged installed payload is rejected before any project test claim'
        assert_equals 1.0.0 "$(jq -r '.version' "$attempt/node_modules/alpha/package.json")" 'Native npm really materialized the stale tarball identified by its forged lock'
        assert_file_contains "$root/registry.requests" '/alpha/-/alpha-1.0.0.tgz' 'Forged-lock regression uses an actual tarball download'
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
)

tx_maven_registry() {
    local seed="$1" root
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-maven-registry.XXXXXX") || return 1
    mkdir "$root/registry" || return 1
    cp -a "$seed/." "$root/registry/" || return 1
    python3 -I - "$root" <<'PY' || return 1
from pathlib import Path
from zipfile import ZipFile
import hashlib
import subprocess
import sys
root = Path(sys.argv[1])
registry = root / "registry"
def checksums(path):
    for algorithm in ("sha1", "sha256", "sha512"):
        path.with_name(path.name + "." + algorithm).write_text(hashlib.new(algorithm, path.read_bytes()).hexdigest())
def metadata(group, artifact, versions):
    base = registry.joinpath(*group.split("."), artifact)
    base.mkdir(parents=True, exist_ok=True)
    value = "<metadata><groupId>" + group + "</groupId><artifactId>" + artifact + "</artifactId><versioning><release>" + versions[-1] + "</release><versions>"
    value += "".join("<version>" + version + "</version>" for version in versions) + "</versions></versioning></metadata>"
    (base / "maven-metadata.xml").write_text(value)
    checksums(base / "maven-metadata.xml")
for artifact, clazz in (("transitive", "Transitive"), ("alpha", "Alpha"), ("beta", "Beta")):
    versions = ("1.0.0", "1.1.0", "1.2.0") if artifact == "alpha" else ("1.0.0", "1.1.0")
    for version in versions:
        source = root / (artifact + "-" + version)
        source.mkdir()
        classes = source / "classes"
        classes.mkdir()
        declaration = "package dev.fixture; public final class " + clazz + " { public static String version() { return \"" + version + "\"; }"
        if artifact == "alpha":
            declaration += " public static String transitive() { return Transitive.version(); }"
            if version != "1.0.0":
                declaration += " public static String newFeature() { return \"new-api\"; }"
        declaration += " }"
        (source / (clazz + ".java")).write_text(declaration)
        command = ["java", "--module", "jdk.compiler/com.sun.tools.javac.Main", "-proc:none", "-d", str(classes)]
        dep_version = "1.1.0" if version == "1.2.0" else version
        if artifact == "alpha":
            command += ["-classpath", str(registry / ("dev/fixture/transitive/" + dep_version + "/transitive-" + dep_version + ".jar"))]
        subprocess.run(command + [str(source / (clazz + ".java"))], check=True)
        destination = registry / "dev/fixture" / artifact / version
        destination.mkdir(parents=True)
        pom = "<project><modelVersion>4.0.0</modelVersion><groupId>dev.fixture</groupId><artifactId>" + artifact + "</artifactId><version>" + version + "</version>"
        if artifact == "alpha":
            pom += "<dependencies><dependency><groupId>dev.fixture</groupId><artifactId>transitive</artifactId><version>" + dep_version + "</version></dependency></dependencies>"
        pom += "</project>"
        (destination / (artifact + "-" + version + ".pom")).write_text(pom)
        with ZipFile(destination / (artifact + "-" + version + ".jar"), "x") as jar:
            for path in classes.rglob("*.class"):
                jar.write(path, path.relative_to(classes))
            jar.writestr("META-INF/maven/dev.fixture/" + artifact + "/pom.properties", "groupId=dev.fixture\nartifactId=" + artifact + "\nversion=" + version + "\n")
        if artifact == "alpha":
            (source / "AlphaTestSupport.java").write_text(declaration.replace("class Alpha", "class AlphaTestSupport"))
            subprocess.run(command + [str(source / "AlphaTestSupport.java")], check=True)
            with ZipFile(destination / (artifact + "-" + version + "-tests.jar"), "x") as jar:
                jar.write(classes / "dev/fixture/AlphaTestSupport.class", "dev/fixture/AlphaTestSupport.class")
        for path in destination.iterdir():
            if path.suffix in (".jar", ".pom"):
                checksums(path)
    metadata("dev.fixture", artifact, ["1.0.0"] if artifact == "beta" else ["1.0.0", "1.1.0"])
metadata("junit", "junit", ["4.13.2"])
print(registry)
PY
}

tx_assert_maven_receipts() {
    local evidence="$1" session receipt request repo command mutation changed failures_before=$TF_ASSERTIONS_FAILED
    session=$(cat "$evidence/1/session.stdout") || return 1
    receipt=$(cat "$evidence/publication-recovery.json") || return 1
    request=$(jq -c '.[0]' "$evidence/requests.json") || return 1
    repo=$(jq -er '.repo' <<< "$session") || return 1
    command=$(jq -er '.tests.command' <<< "$session") || return 1
    assert_success 'The actual native Maven session satisfies the success contract' \
        validate_ai_session_result "$session" 0 "$repo" "$command" "$request"
    assert_success 'The actual native Maven recovery receipt retains publication authority' \
        run_with_input "$receipt" dep_update_publication_receipt "$evidence"
    for mutation in \
        'del(.installed.artifacts_sha256,.installed_after_tests.artifacts_sha256)' \
        '.installed.artifacts_sha256="invalid" | .installed_after_tests.artifacts_sha256="invalid"' \
        '.installed_after_tests.artifacts_sha256=("0" * 64)' \
        '.installed_after_tests.native_tests_executed="not-a-count"' \
        '.installed_after_tests.native_tests_executed=0' \
        '.installed_after_tests.native_tests_executed=1.5' \
        '.installed_after_tests.native_test_invocations="1"' \
        '.installed_after_tests.native_test_invocations=0' \
        '.installed_after_tests.native_test_invocations=1.5' \
        '.installed.manager="npm"' \
        '.installed_after_tests.manager="npm"' \
        '.installed.name="dev.fixture:wrong"' \
        '.installed_after_tests.name="dev.fixture:wrong"' \
        '.installed.actual_version="9.9.0"' \
        '.installed_after_tests.actual_version="9.9.0"' \
        '.actual_version="v1.1.0"' \
        '.requested_version="v1.1.0"' \
        '.installed.actual_version="v1.1.0"' \
        '.installed_after_tests.actual_version="v1.1.0"'; do
        changed=$(jq -c ".dependency |= ($mutation)" <<< "$session") || return 1
        assert_fails "Malformed Maven session evidence is rejected: $mutation" \
            validate_ai_session_result "$changed" 0 "$repo" "$command" "$request"
        changed=$(jq -c ".updates[0] |= ($mutation)" <<< "$receipt") || return 1
        assert_fails "Malformed Maven recovery evidence is rejected: $mutation" \
            run_with_input "$changed" dep_update_publication_receipt "$evidence"
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

tx_assert_maven_scenario() {
    local registry="$1" mode="$2" root repo before after evidence rc=0 expected=0 agents=1 name=dev.fixture:alpha
    local failures_before=$TF_ASSERTIONS_FAILED command="" real_mvn
    local TX_ROOT TX_MODE="$mode" TX_NATIVE_NPM=false NPM_CONFIG_CACHE MAVEN_ARGS PATH="$TX_ORIGINAL_PATH"
    export TX_ROOT TX_MODE TX_NATIVE_NPM TX_REAL_NPM NPM_CONFIG_CACHE MAVEN_ARGS PATH
    real_mvn=$(command -v mvn) || return 1
    root=$(tx_create_fixture "$mode" '["alpha"]') || return 1
    TX_ROOT="$root"; repo="$root/project"; NPM_CONFIG_CACHE="$root/npm-cache"
    printf 'Retained native Maven transaction %s: %s\n' "$mode" "$root" >&2
    mkdir "$root/registry" || return 1
    cp -a "$registry/." "$root/registry/" || return 1
    if [[ "$mode" == maven-relocation ]]; then
        python3 -I - "$root/registry" <<'PY' || return 1
from pathlib import Path
import hashlib
import sys
import xml.etree.ElementTree as ET
pom = Path(sys.argv[1]) / "dev/fixture/alpha/1.1.0/alpha-1.1.0.pom"
project = ET.fromstring(pom.read_bytes())
relocation = ET.SubElement(ET.SubElement(project, "distributionManagement"), "relocation")
ET.SubElement(relocation, "version").text = "1.0.0"
ET.ElementTree(project).write(pom, encoding="utf-8", xml_declaration=True)
for algorithm in ("sha1", "sha256", "sha512"):
    pom.with_name(pom.name + "." + algorithm).write_text(hashlib.new(algorithm, pom.read_bytes()).hexdigest())
PY
    fi
    printf '<settings><mirrors><mirror><id>fixture</id><mirrorOf>*</mirrorOf><url>file://%s/registry/</url></mirror></mirrors></settings>\n' "$root" > "$root/settings.xml"
    MAVEN_ARGS="--settings $root/settings.xml"
    [[ "$mode" != maven-classifier ]] || name=dev.fixture:alpha:jar:tests
    printf 'target/\n' >> "$repo/.gitignore"
    mkdir -p "$repo/src/main/java/app" "$repo/src/test/java/app" || return 1
    python3 -I - "$repo" "$mode" <<'PY' || return 1
from pathlib import Path
import re
import subprocess
import sys
root, mode = Path(sys.argv[1]), sys.argv[2]
details = subprocess.run(["java", "-XshowSettings:properties", "-version"], check=True, text=True, capture_output=True)
release = re.search(r"java.specification.version\s*=\s*(\d+)", details.stderr)[1]
if int(release) < 11:
    raise ValueError("The native fixture requires a JDK 11 or later")
target = "<version>1.0.0</version>" if mode == "maven-literal" else "<version>${alpha.version}</version>"
managed = ""
if mode == "maven-managed":
    target = ""
    managed = "<dependencyManagement><dependencies><dependency><groupId>dev.fixture</groupId><artifactId>alpha</artifactId><version>${alpha.version}</version></dependency></dependencies></dependencyManagement>"
classifier = "<classifier>tests</classifier>" if mode == "maven-classifier" else ""
peer = "${alpha.version}" if mode == "maven-shared-property" else "${beta.version}"
pom = """<project xmlns="http://maven.apache.org/POM/4.0.0"><modelVersion>4.0.0</modelVersion>
<groupId>app</groupId><artifactId>native-maven-fixture</artifactId><version>1</version><packaging>jar</packaging>
<properties><alpha.version>1.0.0</alpha.version><beta.version>1.0.0</beta.version>
<maven.compiler.source>JAVA_RELEASE</maven.compiler.source><maven.compiler.target>JAVA_RELEASE</maven.compiler.target>
<project.build.sourceEncoding>UTF-8</project.build.sourceEncoding></properties>""" + managed + """<dependencies>
<dependency><groupId>dev.fixture</groupId><artifactId>alpha</artifactId>""" + target + classifier + """</dependency>
<dependency><groupId>dev.fixture</groupId><artifactId>beta</artifactId><version>""" + peer + """</version></dependency>
<dependency><groupId>junit</groupId><artifactId>junit</artifactId><version>4.13.2</version><scope>test</scope></dependency>
</dependencies><build><plugins>
<plugin><groupId>org.apache.maven.plugins</groupId><artifactId>maven-resources-plugin</artifactId><version>3.3.1</version></plugin>
<plugin><groupId>org.apache.maven.plugins</groupId><artifactId>maven-compiler-plugin</artifactId><version>3.14.1</version></plugin>
<plugin><groupId>org.apache.maven.plugins</groupId><artifactId>maven-surefire-plugin</artifactId><version>3.5.4</version></plugin>
</plugins></build></project>"""
(root / "pom.xml").write_text(pom.replace("JAVA_RELEASE", release))
clazz = "AlphaTestSupport" if mode == "maven-classifier" else "Alpha"
(root / "src/main/java/app/UsingAlpha.java").write_text("package app; import dev.fixture." + clazz + "; public class UsingAlpha { public String feature() { return " + clazz + ".newFeature(); } }")
test = r"""package app;
import dev.fixture.ALPHA;
import dev.fixture.Beta;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import org.junit.Test;
import static org.junit.Assert.*;
public class NativeDependencyTest {
  @Test public void usesTheRequestedArtifacts() throws Exception {
    assertEquals("new-api", new UsingAlpha().feature());
    assertEquals("1.1.0", ALPHA.version());
    assertEquals("1.1.0", ALPHA.transitive());
    assertEquals("1.0.0", Beta.version());
    assertFalse("deliberate native test failure", "maven-test-failure".equals(System.getenv("TX_MODE")));
    Path root = Paths.get(System.getenv("TX_ROOT"));
    assertEquals(Files.readString(root.resolve("ntm.state")), Files.readString(root.resolve("ntm.stopped")));
    String head = new String(new ProcessBuilder("git", "rev-parse", "HEAD").start().getInputStream().readAllBytes(), StandardCharsets.UTF_8).trim();
    String tree = new String(new ProcessBuilder("git", "rev-parse", "HEAD^{tree}").start().getInputStream().readAllBytes(), StandardCharsets.UTF_8).trim();
    Files.writeString(root.resolve("tested"), head + " " + tree + "\n", StandardOpenOption.CREATE, StandardOpenOption.APPEND);
    Files.writeString(root.resolve("native-test-executed"), ALPHA.version() + " " + ALPHA.transitive() + "\n", StandardOpenOption.CREATE, StandardOpenOption.APPEND);
  }
}
""".replace("ALPHA", clazz)
if mode != "maven-no-tests":
    (root / "src/test/java/app/NativeDependencyTest.java").write_text(test)
PY
    git -C "$repo" add pom.xml src .gitignore || return 1
    git -C "$repo" commit -qm 'Native Maven project and JUnit suite' || return 1
    git -C "$root/receiver.git" fetch -q "$repo" refs/heads/main:refs/heads/main || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -uo pipefail
repo=$(cat "$TX_ROOT/ntm.repo") || exit 2
python3 -I - "$repo" "$TX_MODE" <<'PY' || exit 2
from pathlib import Path
import sys
import xml.etree.ElementTree as ET
repo, mode = Path(sys.argv[1]), sys.argv[2]
pom = repo / "pom.xml"
project = ET.fromstring(pom.read_bytes())
ns = "{http://maven.apache.org/POM/4.0.0}"
ET.register_namespace("", ns[1:-1])
if mode == "maven-literal":
    node = project.find(ns + "dependencies/" + ns + "dependency/" + ns + "version")
else:
    node = project.find(ns + "properties/" + ns + ("beta.version" if mode == "maven-wrong-dependency" else "alpha.version"))
node.text = "1.2.0" if mode == "maven-wrong-version" else "1.1.0"
if mode == "maven-plugin-change":
    plugin = project.findall(ns + "build/" + ns + "plugins/" + ns + "plugin")[-1]
    ET.SubElement(ET.SubElement(plugin, ns + "configuration"), ns + "skipTests").text = "true"
ET.ElementTree(project).write(pom, encoding="utf-8", xml_declaration=True)
PY
if [[ "$TX_MODE" == maven-settings-change ]]; then printf '\n<!-- changed after native selection -->\n' >> "$TX_ROOT/settings.xml"; fi
if [[ "$TX_MODE" == maven-registry-change ]]; then
    cp "$TX_ROOT/registry/dev/fixture/alpha/1.0.0/alpha-1.0.0.jar" "$TX_ROOT/registry/dev/fixture/alpha/1.1.0/alpha-1.1.0.jar" || exit 2
fi
git -C "$repo" add pom.xml || exit 2
git -C "$repo" commit -qm 'Provider proposes a Maven version update' || exit 2
AGENT
    case "$mode" in
        maven-literal|maven-property|maven-managed|maven-classifier|maven-registry-change) expected=1 ;;
        maven-shared-property|maven-relocation) agents=0 ;;
        maven-skip-tests) command='mvn -q -DskipTests test' ;;
        maven-bypass-tests) printf -v command '%q -B -q -Dmaven.repo.local=%q test' "$real_mvn" "$root/bypassed-repository" ;;
        maven-define-bypass) printf -v command 'mvn --define=maven.repo.local=%q test || true' "$root/bypassed-repository" ;;
        maven-artifact-mutation|maven-transitive-mutation)
            cat > "$root/mutate-artifact.py" <<'PY'
from pathlib import Path
from zipfile import ZipFile
import os, shutil
repository = Path(shutil.which("mvn")).parent.parent / "repository"
name = "transitive" if os.environ["TX_MODE"] == "maven-transitive-mutation" else "alpha"
with ZipFile(repository / ("dev/fixture/" + name + "/1.1.0/" + name + "-1.1.0.jar"), "a") as jar:
    jar.writestr("changed-after-tests.txt", "unapproved installed bytes")
PY
            printf -v command 'mvn -q test && python3 %q' "$root/mutate-artifact.py"
            ;;
    esac
    local -a options=()
    [[ -z "$command" ]] || options+=("--test-cmd=$command")
    [[ "$mode" != maven-managed ]] || options+=(--no-push)
    PATH="$root/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block \
        RU_CONFIG_DIR="$root/config/ru" RU_STATE_DIR="$root/state/ru" RU_CACHE_DIR="$root/cache/ru" \
        bash "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --manager=maven --agent=codex --timeout=180 \
        --json --non-interactive ${options[@]+"${options[@]}"} > "$root/maven.stdout" 2> "$root/maven.stderr" || rc=$?
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_equals "$agents" "$(cat "$root/agent.count")" "$mode has the expected real provider boundary count"
    assert_success "$mode returns a typed native Maven transaction" jq -e --argjson expected "$expected" \
        '.data.results[0].deps_updated==$expected and (.data.results[0].dependencies|type)=="array"' "$root/maven.stdout"
    assert_equals "$expected" "$(git -C "$repo" rev-list --count "$before..$after")" "$mode retains only verified native commits"
    assert_equals "" "$(git -C "$repo" status --porcelain)" "$mode preserves a clean original checkout"
    evidence=$(jq -er '.data.results[0].evidence_dir' "$root/maven.stdout") || return 1
    if [[ "$expected" -eq 1 ]]; then
        assert_equals 0 "$rc" "$mode completes the actual Maven lifecycle and transaction" || cat "$root/maven.stderr" >&2
        assert_success "$mode binds artifact hashes and executed native tests to the retained commit" jq -e --arg head "$after" --arg name "$name" '
            .data.results[0] | .last_verified_head==$head and
            (.dependencies[0] | .status=="updated" and .name==$name and .actual_version=="1.1.0" and
             .version_evidence=="maven-resolver-artifacts" and .transitive_lock==false and .lockfile_changed==false and
             .tests.ran==true and .tests.ok==true and .tests.verified_head==$head and
             .installed_after_tests.native_tests_executed==1 and .installed_after_tests.native_test_invocations==1 and
             .installed.artifacts_sha256==.installed_after_tests.artifacts_sha256 and
             .resolution_after.artifacts["dev.fixture:transitive"].version=="1.1.0")' "$root/maven.stdout"
        assert_file_contains "$root/native-test-executed" '1.1.0 1.1.0' "$mode actually loads the requested direct and transitive JAR classes"
        if [[ "$mode" == maven-managed ]]; then
            assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'Maven --no-push retains the original receiver'
            assert_file_not_exists "$evidence/publication-recovery.json" 'Maven --no-push grants no publication authorization'
        else
            assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode publishes exactly the tested native commit"
            assert_file_exists "$evidence/publication-recovery.json" "$mode retains immutable publication evidence"
        fi
        if [[ "$mode" == maven-registry-change ]]; then
            assert_not_equals "$(sha256sum "$root/registry/dev/fixture/alpha/1.1.0/alpha-1.1.0.jar" | cut -d' ' -f1)" \
                "$(jq -r '.data.results[0].dependencies[0].resolution_after.artifacts["dev.fixture:alpha"].sha256' "$root/maven.stdout")" \
                'A changed registry cannot replace the independently approved artifact bytes'
        fi
        if [[ "$mode" == maven-literal ]]; then tx_assert_maven_receipts "$evidence" || return 1; fi
    else
        assert_not_equals 0 "$rc" "$mode refuses unverified native work"
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode never publishes unverified work"
        assert_file_not_exists "$evidence/publication-recovery.json" "$mode grants no recovery publication for refused work"
        case "$mode" in
            maven-artifact-mutation|maven-transitive-mutation|maven-bypass-tests|maven-define-bypass)
                assert_success "$mode fails the physical or bound test evidence check" jq -e \
                    '.data.results[0].dependencies[0].error_code=="post_test_dependency_changed"' "$root/maven.stdout" ;;
        esac
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_native_maven() {
    local seed="${RU_MAVEN_TEST_REPOSITORY:-$HOME/.m2/repository}" registry mode failures=0
    if ! command -v mvn >/dev/null || ! command -v java >/dev/null || ! command -v python3 >/dev/null; then
        skip_test 'Native Maven transactions require Maven 3.9 and a JDK'
        return
    fi
    if [[ ! -f "$seed/org/apache/maven/plugins/maven-surefire-plugin/3.5.4/maven-surefire-plugin-3.5.4.jar" ]]; then
        if [[ -n "${RU_MAVEN_TEST_REPOSITORY:-}" ]]; then fail 'The explicitly selected native Maven test repository is incomplete'; return 1; fi
        skip_test 'Native Maven fixture needs warmed compiler3.14.1/resources3.3.1/Surefire3.5.4/JUnit4.13.2; set RU_MAVEN_TEST_REPOSITORY'
        return
    fi
    registry=$(tx_maven_registry "$seed") || return 1
    for mode in maven-literal maven-property maven-managed maven-classifier maven-wrong-dependency maven-wrong-version \
        maven-plugin-change maven-shared-property maven-relocation maven-settings-change maven-test-failure maven-no-tests maven-skip-tests \
        maven-bypass-tests maven-define-bypass maven-artifact-mutation maven-transitive-mutation maven-registry-change; do
        tx_assert_maven_scenario "$registry" "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

test_dep_transaction_native_npm() {
    local failures=0 mode
    for mode in native-success native-forged; do
        tx_native_npm_case "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

tx_go_build_cache() {
    local cache="${RU_TEST_GO_BUILD_CACHE:-${1:-}}"
    if [[ -z "$cache" ]]; then
        cache=$(mktemp -d "${TMPDIR:-/tmp}/ru-go-workspace-build-cache.XXXXXX") || return 1
    fi
    mkdir -p -- "$cache" || return 1
    [[ -d "$cache" && -w "$cache" ]] || return 1
    (cd -P -- "$cache" && pwd -P)
}

tx_go_registry_fixture() {
    python3 - "$1/proxy" <<'PY'
import json
import pathlib
import sys
import zipfile

root = pathlib.Path(sys.argv[1])
for package in ("dep", "stable"):
    module = "example.test/" + package
    destination = root / module / "@v"
    destination.mkdir(parents=True)
    versions = ("v1.0.0", "v1.1.0")
    (destination / "list").write_text("\n".join(versions) + "\n")
    manifest = "module " + module + "\n\ngo 1.20\n"
    for version in versions:
        (destination / (version + ".mod")).write_text(manifest)
        (destination / (version + ".info")).write_text(json.dumps({"Version": version, "Time": "2024-01-01T00:00:00Z"}))
        with zipfile.ZipFile(destination / (version + ".zip"), "w", zipfile.ZIP_DEFLATED) as archive:
            prefix = module + "@" + version + "/"
            archive.writestr(prefix + "go.mod", manifest)
            archive.writestr(prefix + package + ".go", "package " + package + '\n\nfunc Version() string { return "' + version + '" }\n')
# Native `go list -m -u all` may read the historical go.mod of a locally
# resolved member. Supply metadata but no ZIP: its source must come from
# the active workspace, never an accidental standalone download.
member = root / "example.test/a/@v"
member.mkdir(parents=True)
(member / "list").write_text("v0.0.0\n")
(member / "v0.0.0.info").write_text(json.dumps({"Version": "v0.0.0", "Time": "2024-01-01T00:00:00Z"}))
(member / "v0.0.0.mod").write_text("module example.test/a\n\ngo 1.20\n\nrequire (\n\texample.test/dep v1.0.0\n\texample.test/stable v1.0.0\n)\n")
PY
}

tx_native_go_checksum_case() {
    local root repo request before after result rc=0 original_sum
    local failures_before=$TF_ASSERTIONS_FAILED
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-go-checksum-evidence.XXXXXX") || return 1
    repo="$root/project"
    mkdir "$repo" || return 1
    printf 'Retained native Go checksum fixture: %s\n' "$root" >&2
    tx_go_registry_fixture "$root" || return 1
    local GOPROXY="file://$root/proxy" GOSUMDB=off GOMODCACHE="$root/modules" GOCACHE
    GOCACHE=$(tx_go_build_cache "$root/build-cache") || return 1
    local GOWORK=off GOENV=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on GONOPROXY='' GOPRIVATE='' GOMAXPROCS=2
    export GOPROXY GOSUMDB GOMODCACHE GOCACHE GOWORK GOENV GOTOOLCHAIN GOFLAGS GO111MODULE GONOPROXY GOPRIVATE GOMAXPROCS
    printf 'module example.test/checksums\n\ngo 1.20\n\nrequire (\n\texample.test/dep v1.0.0\n\texample.test/stable v1.0.0\n)\n' > "$repo/go.mod"
    cat > "$repo/versions_test.go" <<'GO'
package checksums

import (
    "os"
    "testing"
    "example.test/dep"
    "example.test/stable"
)

func TestNativeDependencyVersions(t *testing.T) {
    if dep.Version() != os.Getenv("TX_GO_EXPECTED") {
        t.Fatalf("actual dependency %s, expected %s", dep.Version(), os.Getenv("TX_GO_EXPECTED"))
    }
    if stable.Version() != "v1.0.0" { t.Fatalf("unselected direct dependency changed: %s", stable.Version()) }
}
GO
    # A real checksum set can retain both versions from earlier native builds.
    # Download all required archives at each version; explicit unused downloads
    # need not add their archive checksums to go.sum on current Go releases.
    (cd "$repo" && go mod download all &&
        go mod edit -require=example.test/dep@v1.1.0 -require=example.test/stable@v1.1.0 && go mod download all &&
        go mod edit -require=example.test/dep@v1.0.0 -require=example.test/stable@v1.0.0 && go mod download all) \
        > "$root/download.stdout" 2> "$root/download.stderr" || { cat "$root/download.stderr" >&2; return 1; }
    git -C "$repo" init -qb main && git -C "$repo" config user.name 'RU native Go fixture' &&
        git -C "$repo" config user.email fixture@example.invalid && git -C "$repo" add --all &&
        git -C "$repo" commit -qm 'Native Go baseline with retained checksums' || return 1
    assert_success 'The native baseline loads the original direct module' \
        env TX_GO_EXPECTED=v1.0.0 go -C "$repo" test -count=1 ./...
    request='{"manager":"go","name":"example.test/dep","current":"v1.0.0","latest":"v1.1.0"}'
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    printf '%s\n' "$before" > "$root/before.json"
    original_sum=$(git -C "$repo" hash-object go.sum) || return 1
    (cd "$repo" && go mod edit -require=example.test/dep@v1.1.0) || return 1
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    printf '%s\n' "$after" > "$root/after.json"
    assert_equals "$original_sum" "$(git -C "$repo" hash-object go.sum)" 'A legitimate Go upgrade can leave the checksum file byte-identical'
    assert_success 'Native Go tests actually load the newly requested module' \
        env TX_GO_EXPECTED=v1.1.0 go -C "$repo" test -count=1 ./...
    result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    assert_equals 0 "$rc" 'The verifier accepts a native upgrade with already-present checksums'
    tx_json_assert "$result" '.status=="success" and .actual_version=="v1.1.0" and .manifest_changed and
        .dependency_scope=="go-modules" and .transitive_lock==false and .version_evidence=="go-mvs-checksums" and
        .lockfile_changed==false and .checksum_files_changed==false' 'Go evidence describes the changed native graph without inventing a changed lockfile'
    rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
    assert_equals 0 "$rc" 'Native installed Go evidence agrees with the requested module graph'
    (cd "$repo" && go mod edit -require=example.test/stable@v1.1.0) || return 1
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Unchanged checksums do not authorize another direct dependency change'
    tx_json_assert "$result" '.error_code=="unexpected_dependency_change"' 'The unrelated direct dependency change remains an explicit refusal'
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_evidence_native_go_checksums() {
    if ! go version 2>/dev/null | grep -q '^go version go1\.' || ! command -v python3 >/dev/null; then
        skip_test 'Native Go checksum evidence requires the Go toolchain and Python 3'
        return
    fi
    tx_native_go_checksum_case
}

tx_native_go_workspace_case() {
    local mode="$1" root repo member plan command before after result rc=0 evidence index_before candidate expected=0 no_push=true
    local failures_before=$TF_ASSERTIONS_FAILED
    local TX_ROOT TX_MODE="$mode" PATH="$TX_ORIGINAL_PATH"
    root=$(tx_create_fixture "$mode" '["example.test/dep"]') || return 1
    repo="$root/project"; TX_ROOT="$root"; PATH="$root/bin:$TX_ORIGINAL_PATH"
    local GOPROXY="file://$root/proxy" GOSUMDB=off GOMODCACHE="$root/modules" GOCACHE="${TX_GO_BUILD_CACHE:-$root/build-cache}"
    local GOWORK='' GOENV=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on GONOPROXY='' GOPRIVATE='' GOMAXPROCS=2
    local TX_GO_EXPECTED=v1.1.0 TX_GO_RECORD=true CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block
    export TX_ROOT TX_MODE PATH GOPROXY GOSUMDB GOMODCACHE GOCACHE GOWORK GOENV GOTOOLCHAIN GOFLAGS GO111MODULE GONOPROXY GOPRIVATE GOMAXPROCS
    export TX_GO_EXPECTED TX_GO_RECORD CI RU_CHECK_UPDATES AGENT_SWEEP_SECRET_SCAN
    printf 'Retained native Go workspace fixture %s: %s\n' "$mode" "$root" >&2
    tx_go_registry_fixture "$root" || return 1
    mv "$repo/package.json" "$root/synthetic-manifest.json" || return 1
    mv "$repo/package-lock.json" "$root/synthetic-lock.json" || return 1
    mkdir "$repo/a" "$repo/b" || return 1
    printf 'go 1.20\n\nuse (\n\t./a\n\t./b\n)\n' > "$repo/go.work"
    for member in a b; do
        printf 'module example.test/%s\n\ngo 1.20\n\nrequire (\n\texample.test/dep v1.0.0\n\texample.test/stable v1.0.0\n' "$member" > "$repo/$member/go.mod"
        [[ "$member" != b ]] || printf '\texample.test/a v0.0.0\n' >> "$repo/$member/go.mod"
        printf ')\n' >> "$repo/$member/go.mod"
        printf 'package %s\n' "$member" > "$repo/$member/member_test.go"
        cat >> "$repo/$member/member_test.go" <<'GO'

import (
    "fmt"
    "os"
    "os/exec"
    "path/filepath"
    "strings"
    "testing"
    "example.test/dep"
    "example.test/stable"
)

func TestWholeWorkspaceUsesRequestedDependency(t *testing.T) {
    cwd, err := os.Getwd()
    if err != nil { t.Fatal(err) }
    member := filepath.Base(cwd)
    if dep.Version() != os.Getenv("TX_GO_EXPECTED") || Value() != dep.Version() {
        t.Fatalf("%s loaded %s and linked %s, expected %s", member, dep.Version(), Value(), os.Getenv("TX_GO_EXPECTED"))
    }
    if stable.Version() != "v1.0.0" { t.Fatalf("unselected direct dependency changed: %s", stable.Version()) }
    if os.Getenv("TX_GO_RECORD") != "true" { return }
    root := os.Getenv("TX_ROOT")
    running, err := os.ReadFile(filepath.Join(root, "ntm.state"))
    if err != nil { t.Fatal(err) }
    stopped, err := os.ReadFile(filepath.Join(root, "ntm.stopped"))
    if err != nil || string(running) != string(stopped) { t.Fatal("provider is not stopped before host tests") }
    gitOutput := func(args ...string) string {
        output, err := exec.Command("git", args...).Output()
        if err != nil { t.Fatal(err) }
        return strings.TrimSpace(string(output))
    }
    workspace, err := exec.Command("go", "env", "GOWORK").Output()
    if err != nil || strings.TrimSpace(string(workspace)) != filepath.Join(gitOutput("rev-parse", "--show-toplevel"), "go.work") {
        t.Fatalf("host test selected a different Go workspace: %s (%v)", workspace, err)
    }
    trace, err := os.OpenFile(filepath.Join(root, "workspace-tests"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
    if err != nil { t.Fatal(err) }
    if _, err = fmt.Fprintf(trace, "%s %s\n", member, dep.Version()); err != nil { t.Fatal(err) }
    if err = trace.Close(); err != nil { t.Fatal(err) }
    if os.Getenv("TX_MODE") == "go-workspace-sibling-test-failure" && member == "b" {
        t.Fatal("sibling module rejects the requested dependency API")
    }
    if os.Getenv("TX_MODE") == "go-workspace-cache-mutation" && member == "b" {
        source := filepath.Join(os.Getenv("GOMODCACHE"), "example.test", "dep@v1.1.0", "dep.go")
        if err := os.Chmod(source, 0600); err != nil { t.Fatal(err) }
        if err := os.WriteFile(source, []byte("package dep\n\nfunc Version() string { return \"changed-after-tests\" }\n"), 0600); err != nil {
            t.Fatal(err)
        }
    }
    tested, err := os.OpenFile(filepath.Join(root, "tested"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
    if err != nil { t.Fatal(err) }
    if _, err = fmt.Fprintf(tested, "%s %s\n", gitOutput("rev-parse", "HEAD"), gitOutput("rev-parse", "HEAD^{tree}")); err != nil { t.Fatal(err) }
    if err = tested.Close(); err != nil { t.Fatal(err) }
}
GO
    done
    printf 'package a\n\nimport "example.test/dep"\n\nfunc Value() string { return dep.Version() }\n' > "$repo/a/member.go"
    printf 'package b\n\nimport "example.test/a"\n\nfunc Value() string { return a.Value() }\n' > "$repo/b/member.go"
    (cd "$repo" && go mod download all && TX_GO_EXPECTED=v1.0.0 TX_GO_RECORD=false go test -count=1 ./a/... ./b/...) \
        > "$root/baseline.stdout" 2> "$root/baseline.stderr" || { cat "$root/baseline.stderr" >&2; return 1; }
    if [[ "$mode" == go-workspace-new-sum || "$mode" == go-workspace-ignored-sum ]]; then
        # All original checksums can already live in the member files. A
        # verified update may then create the first workspace-only checksum.
        cp "$repo/go.work.sum" "$repo/a/go.sum" && cp "$repo/go.work.sum" "$repo/b/go.sum" || return 1
        mv "$repo/go.work.sum" "$root/original-workspace-sums" || return 1
        (cd "$repo" && TX_GO_EXPECTED=v1.0.0 TX_GO_RECORD=false go test -count=1 ./a/... ./b/...) \
            > "$root/member-sums.stdout" 2> "$root/member-sums.stderr" || return 1
        assert_file_not_exists "$repo/go.work.sum" 'Collective member checksums are sufficient before the update'
        [[ "$mode" != go-workspace-ignored-sum ]] || printf 'go.work.sum\n' >> "$repo/.gitignore"
    fi
    git -C "$repo" add --all && git -C "$repo" commit -qm 'Native Go workspace baseline' || return 1
    git -C "$root/receiver.git" fetch -q "$repo" refs/heads/main:refs/heads/main || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    index_before=$(git -C "$repo" hash-object .git/index) || return 1
    plan=$(check_outdated_deps "$repo" go) || return 1
    printf '%s\n' "$plan" > "$root/discovery.json"
    tx_json_assert "$plan" '.status=="ok" and .total_outdated==2 and all(.results[0].outdated[];
        .workspace==true and .projects==["a","b"] and .current=="v1.0.0" and .latest=="v1.1.0")' \
        'Native discovery groups each shared direct dependency once across both workspace modules'
    tx_json_assert "$plan" 'all(.results[0].outdated[]; .name!="example.test/a")' 'The native internal member edge never becomes an external update'
    assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" 'Native workspace discovery preserves the original index bytes'
    assert_equals '' "$(git -C "$repo" status --porcelain)" 'Discovery does not add checksum files or change the original workspace'
    plan=$(_filter_outdated_deps "$plan" example.test/dep '') || return 1
    printf '%s\n' "$plan" > "$root/plan.json"
    command=$(detect_dep_update_test_command "$repo" "$plan") || return 1
    printf '%s\n' "$command" > "$root/selected-test-command"
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -uo pipefail
repo=$(cat "$TX_ROOT/ntm.repo") || exit 2
for member in a b; do
    if [[ "$TX_MODE" == go-workspace-partial-declaration && "$member" == b ]]; then continue; fi
    (cd "$repo/$member" && go mod edit -require=example.test/dep@v1.1.0) || exit 2
done
case "$TX_MODE" in
    go-workspace-other-direct) (cd "$repo/a" && go mod edit -require=example.test/stable@v1.1.0) || exit 2 ;;
    go-workspace-member-identity) (cd "$repo/b" && go mod edit -module=example.test/changed-member) || exit 2 ;;
esac
(cd "$repo" && go mod download all) || exit 2
git -C "$repo" add --all && git -C "$repo" commit -qm 'Provider proposes one shared Go dependency update' || exit 2
AGENT
    case "$mode" in go-workspace-success) expected=1; no_push=false ;; go-workspace-no-push|go-workspace-new-sum) expected=1 ;; esac
    result=$(run_dep_update_transactions "$repo" "$plan" "$command" 180 codex "$no_push" 1) 2> "$root/transaction.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    tx_json_assert "$result" '.deps_outdated_before==1 and (.dependencies|length)==1 and .dependencies[0].name=="example.test/dep"' \
        'One shared-module request produces one transaction receipt'
    assert_equals 1 "$(cat "$root/agent.count")" 'A shared-module update needs only one provider attempt'
    assert_equals "$expected" "$(jq -r .deps_updated <<< "$result")" "$mode counts exactly the verified native update"
    assert_equals "$expected" "$(git -C "$repo" rev-list --count "$before..$after")" "$mode retains exactly the permitted commit"
    assert_equals '' "$(git -C "$repo" status --porcelain)" "$mode leaves the original workspace clean"
    evidence=$(jq -er .evidence_dir <<< "$result") || return 1
    if [[ "$expected" -eq 1 ]]; then
        assert_equals 0 "$rc" "$mode completes native graph verification, every member test and promotion" || cat "$root/transaction.stderr" >&2
        tx_json_assert "$result" '.dependencies[0] | .status=="updated" and .actual_version=="v1.1.0" and
            .tests.ran==true and .tests.ok==true and .installed.actual_version=="v1.1.0" and
            .installed_after_tests.actual_version=="v1.1.0" and .transitive_lock==false' \
            'The promoted workspace receipt contains native installed and host-test evidence'
        assert_file_contains "$root/workspace-tests" 'a v1.1.0' 'Automatic tests executed the first member against the requested module'
        assert_file_contains "$root/workspace-tests" 'b v1.1.0' 'Automatic tests also executed the sibling and its internal workspace link'
        assert_success 'The exact promoted commit was exercised by native host tests' \
            grep -F "$after $(git -C "$repo" rev-parse 'HEAD^{tree}')" "$root/tested"
        for member in a b; do
            assert_file_contains "$repo/$member/go.mod" 'example.test/dep v1.1.0' 'Every declaring member reaches the selected requirement'
        done
        if [[ "$mode" == go-workspace-new-sum ]]; then
            assert_file_contains "$repo/go.work.sum" 'example.test/dep v1.1.0 h1:' 'The new workspace checksum belongs to the requested native resolution'
            assert_equals go.work.sum "$(git -C "$repo" ls-files -- go.work.sum)" 'Promotion includes the newly verified workspace checksum file'
        fi
    else
        assert_not_equals 0 "$rc" "$mode fails the transaction"
        assert_equals "$before" "$after" "$mode preserves the original branch"
        assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" "$mode preserves the original index bytes"
        assert_file_not_exists "$evidence/publication-recovery.json" "$mode grants no publication authorization"
        for member in a b; do
            assert_file_contains "$repo/$member/go.mod" 'example.test/dep v1.0.0' "$mode preserves the original member requirement"
        done
        if [[ "$mode" == go-workspace-sibling-test-failure ]]; then
            assert_file_contains "$root/workspace-tests" 'b v1.1.0' 'A real sibling test executes and rejects the candidate'
            tx_json_assert "$result" '.dependencies[0].tests.ran==true and .dependencies[0].tests.ok==false' \
                'The failed native sibling suite remains visible in the refusal receipt'
        elif [[ "$mode" == go-workspace-ignored-sum ]]; then
            candidate=$(cat "$root/ntm.repo") || return 1
            assert_file_contains "$candidate/go.work.sum" 'example.test/dep v1.1.0 h1:' 'The native candidate really generated the new checksum file'
            assert_equals '' "$(git -C "$candidate" ls-files -- go.work.sum)" 'The provider commit omitted its ignored checksum evidence'
        elif [[ "$mode" == go-workspace-cache-mutation ]]; then
            candidate=$(cat "$root/ntm.repo") || return 1
            assert_file_contains "$root/modules/example.test/dep@v1.1.0/dep.go" 'changed-after-tests' 'The real host test changed extracted dependency bytes'
            tx_json_assert "$result" '.dependencies[0].tests.ran==true and .dependencies[0].tests.ok==true' \
                'Successful host tests cannot authorize the subsequently changed native dependency bytes'
            assert_exit_code 1 'The native Go verifier detects the retained module-cache corruption' \
                env GOWORK="$candidate/go.work" go -C "$candidate" mod verify
        fi
    fi
    if [[ "$no_push" == true ]]; then
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'No-push preserves the real receiver branch'
        assert_file_not_exists "$root/received-updates" 'No-push sends no receiver update'
        assert_file_not_exists "$evidence/publication-recovery.json" 'No-push creates no later publication authorization'
    else
        assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'The real receiver contains exactly the tested workspace commit'
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

tx_native_cargo_workspace_case() {
    local mode="$1" root repo layout=virtual plan discovered command before after index_before result rc=0 evidence expected=0 no_push=false manifest
    local failures_before=$TF_ASSERTIONS_FAILED TX_ROOT TX_MODE="$mode" TX_CARGO_LAYOUT PATH="$TX_ORIGINAL_PATH"
    local CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS=2 CARGO_NET_OFFLINE=true RU_CARGO_EXPECTED=2.0.0 RU_CARGO_RECORD=true
    local CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block
    root=$(tx_create_fixture "$mode" '["alpha"]') || return 1
    repo="$root/project"; TX_ROOT="$root"; PATH="$root/bin:$TX_ORIGINAL_PATH"
    [[ "$mode" != cargo-workspace-no-push ]] || layout=rooted
    TX_CARGO_LAYOUT="$layout"; CARGO_HOME="$root/cargo-home"; CARGO_TARGET_DIR="$root/build"
    export TX_ROOT TX_MODE TX_CARGO_LAYOUT PATH CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS CARGO_NET_OFFLINE
    export RU_CARGO_EXPECTED RU_CARGO_RECORD CI RU_CHECK_UPDATES AGENT_SWEEP_SECRET_SCAN
    printf 'Retained native Cargo workspace transaction %s: %s\n' "$mode" "$root" >&2
    mv "$repo/package.json" "$root/synthetic-manifest.json" || return 1
    mv "$repo/package-lock.json" "$root/synthetic-lock.json" || return 1
    evidence_cargo_shared_files "$repo" "$layout" || return 1
    (cd "$repo" && RU_CARGO_EXPECTED=1.0.0 RU_CARGO_RECORD=false cargo test --workspace --locked --offline) \
        > "$root/baseline.stdout" 2> "$root/baseline.stderr" || { cat "$root/baseline.stderr" >&2; return 1; }
    git -C "$repo" add --all && git -C "$repo" commit -qm 'Native shared Cargo workspace baseline' || return 1
    git -C "$root/receiver.git" fetch -q "$repo" refs/heads/main:refs/heads/main || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    index_before=$(git -C "$repo" hash-object .git/index) || return 1
    discovered=$(check_outdated_deps "$repo" cargo) || return 1
    printf '%s\n' "$discovered" > "$root/discovery.json"
    tx_json_assert "$discovered" '.status=="ok" and ([.results[].outdated[] | select(.workspace==true and .workspace_key=="shared")]|length)==1' \
        'Real cargo-outdated discovery produces one request for the shared root declaration'
    plan=$(jq -ce '[.results[].outdated[] | select(.workspace==true and .workspace_key=="shared")] as $selected |
        if ($selected|length)!=1 then error("one shared owner required") else
        {status:"ok",failed_managers:0,total_outdated:1,results:[{manager:"cargo",status:"ok",outdated:$selected}]} end' <<< "$discovered") || return 1
    manifest=$(evidence_cargo_shared_request "$layout" | jq -Sc .workspace_members) || return 1
    assert_equals "$manifest" "$(jq -Sc '.results[0].outdated[0].workspace_members' <<< "$plan")" \
        'Discovery expands collapsed native rows into every member, alias, kind and platform consumer'
    assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" 'Native Cargo discovery preserves the original index bytes'
    assert_equals '' "$(git -C "$repo" status --porcelain)" 'Native Cargo discovery preserves tracked inputs and the original lock'
    printf '%s\n' "$plan" > "$root/plan.json"
    command=$(detect_dep_update_test_command "$repo" "$plan") || return 1
    assert_equals 'cargo test --workspace' "$command" 'Automatic Cargo test selection includes every native workspace member'
    {
        printf '#!/usr/bin/env bash\nset -uo pipefail\n'
        declare -f evidence_cargo_shared_manifest
        cat <<'AGENT'
repo=$(cat "$TX_ROOT/ntm.repo") || exit 2
variation=''
case "$TX_MODE" in
    cargo-workspace-other-root) variation=other-root ;;
    cargo-workspace-source) variation=source ;;
esac
evidence_cargo_shared_manifest "$repo" "$TX_CARGO_LAYOUT" 2.0.0 "$variation" || exit 2
if [[ "$TX_MODE" == cargo-workspace-member-identity ]]; then
    manifest=$(cat "$repo/b/Cargo.toml") || exit 2
    printf '%s\n' "${manifest/name = \"b\"/name = \"changed-b\"}" > "$repo/b/Cargo.toml"
fi
(cd "$repo" && cargo update -p alpha@1.0.0 --precise 2.0.0 --offline) || exit 2
if [[ "$TX_MODE" == cargo-workspace-independent-resolution ]]; then
    (cd "$repo" && cargo update -p alpha@0.9.0 --precise 0.9.1 --offline) || exit 2
fi
git -C "$repo" add --all && git -C "$repo" commit -qm 'Provider proposes one inherited Cargo requirement update' || exit 2
AGENT
    } > "$root/agent.sh"
    case "$mode" in cargo-workspace-success) expected=1 ;; cargo-workspace-no-push) expected=1; no_push=true ;; esac
    result=$(run_dep_update_transactions "$repo" "$plan" "$command" 180 codex "$no_push" 1) 2> "$root/transaction.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    tx_json_assert "$result" '.deps_outdated_before==1 and (.dependencies|length)==1 and .dependencies[0].name=="alpha"' \
        'One shared root declaration produces exactly one transaction receipt'
    assert_equals 1 "$(cat "$root/agent.count")" 'The coordinated Cargo update needs only one provider attempt'
    assert_equals "$expected" "$(jq -r .deps_updated <<< "$result")" "$mode counts exactly the verified shared update"
    assert_equals "$expected" "$(git -C "$repo" rev-list --count "$before..$after")" "$mode retains exactly the permitted commit"
    assert_equals '' "$(git -C "$repo" status --porcelain)" "$mode leaves the original workspace clean"
    evidence=$(jq -er .evidence_dir <<< "$result") || return 1
    if [[ "$expected" -eq 1 ]]; then
        assert_equals 0 "$rc" "$mode verifies native resolution, every member test and exact candidate promotion" || cat "$root/transaction.stderr" >&2
        tx_json_assert "$result" '.dependencies[0] | .status=="updated" and .actual_version=="2.0.0" and
            .tests.ran==true and .tests.ok==true and .installed.actual_version=="2.0.0" and
            .installed_after_tests.actual_version=="2.0.0"' 'The promoted receipt retains native installed and host-test evidence'
        assert_file_contains "$root/workspace-tests" 'a 2.0.0' 'Native host tests execute the first inherited consumer'
        assert_file_contains "$root/workspace-tests" 'b 2.0.0' 'Native host tests execute the development, build and platform consumer'
        assert_file_contains "$root/workspace-tests" 'independent 0.9.0' 'The independent declaration of the same package retains its original version'
        [[ "$layout" != rooted ]] || assert_file_contains "$root/workspace-tests" 'workspace-root 2.0.0' 'A rooted workspace also executes its root package tests'
        assert_success 'The exact promoted commit and tree were exercised by native host tests' \
            grep -F "$after $(git -C "$repo" rev-parse 'HEAD^{tree}')" "$root/tested"
        assert_equals $'Cargo.lock\nCargo.toml' "$(git -C "$repo" diff --name-only "$before" "$after" | sort)" 'Promotion changes only the shared root declaration and Cargo lock'
        assert_file_contains "$repo/Cargo.toml" 'version = "=2.0.0"' 'The tracked root declaration reaches the requested major version'
    else
        assert_not_equals 0 "$rc" "$mode fails the transaction"
        assert_equals "$before" "$after" "$mode preserves the original branch"
        assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" "$mode preserves the original index bytes"
        assert_file_not_exists "$evidence/publication-recovery.json" "$mode grants no publication authorization"
        assert_file_contains "$repo/Cargo.toml" 'version = "=1.0.0"' "$mode preserves the original shared requirement"
        if [[ "$mode" == cargo-workspace-sibling-failure ]]; then
            assert_file_contains "$root/workspace-tests" 'b 2.0.0' 'A real compiled sibling test executes and rejects the candidate'
            tx_json_assert "$result" '.dependencies[0].tests.ran==true and .dependencies[0].tests.ok==false' 'The failed native sibling remains visible in the refusal receipt'
        fi
    fi
    if [[ "$no_push" == true || "$expected" -eq 0 ]]; then
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode preserves the real receiver branch"
        assert_file_not_exists "$root/received-updates" "$mode sends no receiver update"
        assert_file_not_exists "$evidence/publication-recovery.json" "$mode creates no later publication authorization"
    else
        assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'The real receiver contains exactly the tested Cargo workspace commit'
        assert_file_exists "$root/received-updates" 'The real receiver hook accepted the host-tested commit and tree'
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_native_cargo_workspaces() {
    local mode failures=0
    if ! command -v cargo >/dev/null || ! command -v cargo-outdated >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native shared Cargo transactions require Cargo, cargo-outdated and Python 3.11+'
        return
    fi
    for mode in cargo-workspace-success cargo-workspace-no-push cargo-workspace-sibling-failure cargo-workspace-other-root \
        cargo-workspace-member-identity cargo-workspace-source cargo-workspace-independent-resolution; do
        tx_native_cargo_workspace_case "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

test_dep_transaction_native_go_workspaces() {
    local mode failures=0 TX_GO_BUILD_CACHE
    if ! go version 2>/dev/null | grep -q '^go version go1\.' || ! command -v python3 >/dev/null; then
        skip_test 'Native Go workspace transactions require the Go toolchain and Python 3'
        return
    fi
    TX_GO_BUILD_CACHE=$(tx_go_build_cache) || return 1
    printf 'Native Go workspace build cache: %s\n' "$TX_GO_BUILD_CACHE" >&2
    for mode in go-workspace-success go-workspace-no-push go-workspace-new-sum go-workspace-ignored-sum go-workspace-sibling-test-failure go-workspace-cache-mutation \
        go-workspace-other-direct go-workspace-member-identity go-workspace-partial-declaration; do
        tx_native_go_workspace_case "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

tx_native_npm_workspace_case() (
    local mode="$1" root repo server_pid port before after plan command result rc=0 member lock_version=3
    local failures_before=$TF_ASSERTIONS_FAILED
    root=$(tx_create_fixture "$mode" '["alpha"]') || return 1
    repo="$root/project"
    export TX_ROOT="$root" TX_MODE="$mode" TX_NATIVE_NPM=true TX_REAL_NPM
    export PATH="$root/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false AGENT_SWEEP_SECRET_SCAN=block
    export NPM_CONFIG_CACHE="$root/npm-cache"
    printf 'Retained native npm workspace fixture %s: %s\n' "$mode" "$root" >&2
    tx_yarn_registry_fixture "$root" || return 1
    python3 "$root/registry.py" "$root" > "$root/registry.stdout" 2> "$root/registry.stderr" &
    server_pid=$!
    trap 'kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true' EXIT
    for _ in {1..100}; do
        [[ ! -s "$root/registry.port" ]] || break
        kill -0 "$server_pid" 2>/dev/null || return 1
        sleep 0.05
    done
    port=$(cat "$root/registry.port") || return 1
    export NPM_CONFIG_REGISTRY="http://127.0.0.1:$port"
    printf 'registry=http://127.0.0.1:%s\n' "$port" > "$repo/.npmrc"
    printf '%s\n' '{"name":"workspace-root","version":"1.0.0","private":true,"workspaces":["packages/*"],"dependencies":{"beta":"1.0.0"}}' > "$repo/package.json"
    for member in a b; do
        mkdir -p "$repo/packages/$member" || return 1
        jq -cn --arg name "@ru/$member" '{name:$name,version:"1.0.0",private:true,scripts:{test:"node test.js"},
            dependencies:({alpha:"1.0.0"} + if $name == "@ru/b" then {"@ru/a":"1.0.0"} else {} end)}' > "$repo/packages/$member/package.json"
        cat > "$repo/packages/$member/test.js" <<'TEST'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const cp = require('node:child_process');
const manifest = require('./package.json');
const root = process.env.TX_ROOT;
assert.equal(fs.readFileSync(root + '/ntm.stopped', 'utf8'), fs.readFileSync(root + '/ntm.state', 'utf8'));
assert.equal(require('alpha'), manifest.dependencies.alpha);
if (process.env.TX_MODE === 'workspace-second-test-failure' && manifest.name === '@ru/b') {
  assert.equal(require('alpha'), '1.0.0', 'the second update fails its real member suite');
}
const head = cp.execFileSync('git', ['rev-parse', 'HEAD'], {encoding:'utf8'}).trim();
const tree = cp.execFileSync('git', ['rev-parse', 'HEAD^{tree}'], {encoding:'utf8'}).trim();
fs.appendFileSync(root + '/tested', head + ' ' + tree + '\n');
fs.appendFileSync(root + '/workspace-tests', manifest.name + ' ' + require('alpha') + '\n');
TEST
    done
    mv "$repo/package-lock.json" "$root/synthetic-initial-lock.json" || return 1
    [[ "$mode" != workspace-no-push ]] || lock_version=2
    (cd "$repo" && npm install --lockfile-version="$lock_version" --package-lock-only --ignore-scripts --no-audit --no-fund) > "$root/baseline.stdout" 2> "$root/baseline.stderr" || return 1
    assert_file_not_exists "$repo/node_modules" 'Workspace discovery starts with only native lock evidence'
    git -C "$repo" add . || return 1
    git -C "$repo" commit -qm 'Native shared-lock npm workspace' || return 1
    git -C "$root/receiver.git" fetch -q "$repo" refs/heads/main:refs/heads/main || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    printf 'new versions available\n' > "$root/publish-new"
    if [[ "$mode" == workspace-success ]]; then
        local refused refusal_rc=0
        mkdir "$repo/packages/ignored" || return 1
        printf '%s\n' '{"name":"@ru/ignored","version":"1.0.0","private":true}' > "$repo/packages/ignored/package.json"
        printf 'packages/ignored/\n' >> "$repo/.git/info/exclude"
        assert_equals "" "$(git -C "$repo" status --porcelain)" 'Ignored workspace is invisible to the ordinary clean-checkout guard'
        refused=$(dep_update_snapshot "$repo" '{"manager":"npm","name":"alpha","project":"packages/a","current":"1.0.0","latest":"1.1.0"}') || refusal_rc=$?
        assert_not_equals 0 "$refusal_rc" 'An ignored workspace missing from the shared lock refuses update evidence'
        tx_json_assert "$refused" '.error_code=="unsupported_update"' 'Native workspace inventories must agree before an isolated update'
        mv "$repo/packages/ignored" "$root/ignored-member-evidence" || return 1
    fi
    plan=$(check_outdated_deps "$repo" npm) || return 1
    printf '%s\n' "$plan" > "$root/discovery.json"
    tx_json_assert "$plan" '.total_outdated==3 and ([.results[0].outdated[] | select(.name=="alpha") | .project] | sort)==["packages/a","packages/b"]' 'Native discovery retains both workspace instances of the same package without node_modules'
    tx_json_assert "$plan" 'all(.results[0].outdated[]; .name != "@ru/a")' 'Internal workspace links are never treated as registry updates'
    tx_json_assert "$plan" 'all(.results[0].outdated[]; .current=="1.0.0" and .latest=="1.1.0")' 'Discovery compares registry latest versions with the actual shared lock'
    plan=$(_filter_outdated_deps "$plan" alpha '') || return 1
    printf '%s\n' "$plan" > "$root/plan.json"
    command=$(detect_dep_update_test_command "$repo" "$plan") || return 1
    assert_equals 'npm --workspace=packages/a test && npm --workspace=packages/b test' "$command" 'Both selected importer suites are explicit and reproducible in the clone'
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -uo pipefail
repo=$(cat "$TX_ROOT/ntm.repo") || exit 2
ordinal=$(cat "$TX_ROOT/agent.count") || exit 2
project=$(jq -er --argjson ordinal "$ordinal" '.results[0].outdated[$ordinal-1].project' "$TX_ROOT/plan.json") || exit 2
if [[ "$TX_MODE" == workspace-wrong-member && "$project" == packages/a ]]; then project=packages/b; fi
(cd "$repo" && npm install alpha@1.1.0 --workspace="$project" --lockfile-version="$(jq -r .lockfileVersion package-lock.json)" --save-exact --package-lock-only --ignore-scripts --no-audit --no-fund) || exit 2
git -C "$repo" add . || exit 2
git -C "$repo" commit -qm "Provider updates alpha in $project" || exit 2
AGENT
    local no_push=false
    [[ "$mode" != workspace-no-push ]] || no_push=true
    result=$(run_dep_update_transactions "$repo" "$plan" "$command" 600 codex "$no_push" 1) 2> "$root/transaction.stderr" || rc=$?
    printf '%s\n' "$result" > "$root/result.json"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    tx_json_assert "$result" '.deps_outdated_before==2 and (.dependencies|length)==2 and [.dependencies[].project]==["packages/a","packages/b"]' 'Transaction receipts account for each workspace dependency separately'
    if [[ "$mode" == workspace-second-test-failure ]]; then
        assert_not_equals 0 "$rc" 'A member test failure fails the run after retaining the earlier verified update'
        tx_json_assert "$result" '.deps_updated==1 and .status=="partial" and .dependencies[0].status=="updated" and .dependencies[1].status=="reverted"' 'Only the passing workspace update is promoted'
        assert_equals 1.0.0 "$(jq -r '.dependencies.alpha' "$repo/packages/b/package.json")" 'Failed second importer update cannot enter the original checkout'
    elif [[ "$mode" == workspace-wrong-member ]]; then
        assert_not_equals 0 "$rc" 'Updating a sibling importer cannot satisfy the selected request'
        tx_json_assert "$result" '.deps_updated==1 and .dependencies[0].status!="updated" and .dependencies[1].status=="updated"' 'Wrong-member attempt is refused while a later legitimate request can succeed'
        assert_equals 1.0.0 "$(jq -r '.dependencies.alpha' "$repo/packages/a/package.json")" 'Wrong-member attempt preserves the selected manifest'
    else
        assert_equals 0 "$rc" 'Real npm workspace install, per-member tests and promotion succeed'
        tx_json_assert "$result" '.deps_updated==2 and all(.dependencies[]; .status=="updated" and .actual_version=="1.1.0" and .installed.actual_version=="1.1.0")' 'Each counted update has actual installed-version and host-test evidence'
        assert_equals 1.1.0 "$(jq -r '.dependencies.alpha' "$repo/packages/a/package.json")" 'First importer reaches the requested version'
        assert_equals 1.1.0 "$(jq -r '.dependencies.alpha' "$repo/packages/b/package.json")" 'Second importer reaches the requested version'
    fi
    assert_equals 1.0.0 "$(jq -r '.dependencies.beta' "$repo/package.json")" 'Unselected root dependency remains fixed'
    assert_equals "" "$(git -C "$repo" status --porcelain)" 'Original workspace remains clean'
    if [[ "$no_push" == true ]]; then
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse main)" 'No-push leaves the real receiver untouched'
        assert_file_not_exists "$root/received-updates" 'No-push sends no publication attempt'
        tx_json_assert "$result" '.publication.status=="not_requested"' 'No-push receipt distinguishes local updates from publication'
    else
        assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse main)" 'Only host-tested commits reach the real local receiver'
    fi
    if [[ "$mode" == workspace-success ]]; then
        local current_plan scan_rc=0
        mv "$root/publish-new" "$root/new-versions-withheld" || return 1
        current_plan=$(check_outdated_deps "$repo" npm) || scan_rc=$?
        assert_equals 1 "$scan_rc" 'A registry latest tag behind the locked version is not an upgrade'
        tx_json_assert "$current_plan" '.status=="ok" and .total_outdated==0 and .failed_managers==0' 'Native semver comparison never offers a downgrade'
        scan_rc=0
        current_plan=$(NPM_CONFIG_REGISTRY="$NPM_CONFIG_REGISTRY/missing" check_outdated_deps "$repo" npm) || scan_rc=$?
        assert_equals 3 "$scan_rc" 'A registry failure cannot be reported as all dependencies current'
        tx_json_assert "$current_plan" '.status=="error" and .failed_managers==1 and .results[0].error_code=="command_failed"' 'Failed registry lookup produces a typed incomplete scan'
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
)

test_dep_transaction_native_npm_workspaces() {
    local mode failures=0
    for mode in workspace-success workspace-no-push workspace-second-test-failure workspace-wrong-member; do
        tx_native_npm_workspace_case "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

tx_yarn_registry_fixture() {
    local root="$1" package name version
    mkdir "$root/registry" || return 1
    for name in alpha beta; do
        for version in 1.0.0 1.1.0; do
            package="$root/$name-$version"
            mkdir "$package" || return 1
            jq -cn --arg name "$name" --arg version "$version" '{name:$name,version:$version,main:"index.js"} |
                if $name == "beta" then .dependencies={alpha:"~1.0.0"} else . end' > "$package/package.json" || return 1
            if [[ "$name" == alpha ]]; then printf 'module.exports = "%s";\n' "$version" > "$package/index.js";
            else printf 'module.exports = require("alpha");\n' > "$package/index.js"; fi
            (cd "$package" && "$TX_REAL_NPM" pack --json --pack-destination "$root/registry" --ignore-scripts) \
                > "$root/pack-$name-$version.json" 2> "$root/pack-$name-$version.stderr" || return 1
        done
    done
    cat > "$root/registry.py" <<'REGISTRY'
import http.server
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
packs = {}
for name in ("alpha", "beta"):
    for version in ("1.0.0", "1.1.0"):
        data = json.loads((root / ("pack-" + name + "-" + version + ".json")).read_text())
        packs[(name, version)] = data[0] if isinstance(data, list) else next(iter(data.values()))

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_GET(self):
        with (root / "registry.requests").open("a") as log:
            log.write(self.path + "\n")
        name = self.path.strip("/")
        if name in ("alpha", "beta"):
            base = "http://127.0.0.1:" + str(self.server.server_port)
            versions = {}
            for version in (("1.0.0", "1.1.0") if (root / "publish-new").exists() else ("1.0.0",)):
                pack = packs[(name, version)]
                versions[version] = {"name": name, "version": version, "dist": {
                    "tarball": base + "/" + name + "/-/" + pack["filename"],
                    "integrity": pack["integrity"], "shasum": pack["shasum"]}}
                if name == "beta":
                    versions[version]["dependencies"] = {"alpha": "~1.0.0"}
            payload = json.dumps({"name": name, "dist-tags": {"latest": max(versions)}, "versions": versions}).encode()
            mime = "application/json"
        elif self.path.rsplit("/", 1)[-1] in {pack["filename"] for pack in packs.values()}:
            payload = (root / "registry" / self.path.rsplit("/", 1)[-1]).read_bytes()
            mime = "application/octet-stream"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
(root / "registry.port").write_text(str(server.server_port))
server.serve_forever()
REGISTRY
}

tx_yarn_evidence_refusals() {
    local root="$1" repo="$2" request="$3" before after result rc=0 original_context selector
    before=$(cat "$root/before-evidence.json") || return 1
    (cd "$repo" && yarn upgrade beta@1.1.0 --ignore-scripts --production=false --non-interactive --no-progress) \
        > "$root/unrequested.stdout" 2> "$root/unrequested.stderr" || return 1
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Native Yarn refuses an additional direct dependency change'
    tx_json_assert "$result" '.error_code=="unexpected_dependency_change"' 'Yarn identifies the unrequested direct package change'

    cp "$repo/yarn.lock" "$root/valid.lock" || return 1
    selector=$(jq -r '.resolution | keys[0]' <<< "$after") || return 1
    printf '\n"%s":\n  version "1.1.0"\n' "$selector" >> "$repo/yarn.lock"
    rc=0
    result=$(dep_update_snapshot "$repo" "$request") 2> "$root/duplicate.stderr" || rc=$?
    assert_equals 3 "$rc" 'Yarn refuses an ambiguous repeated lock selector'
    tx_json_assert "$result" '.status=="unverified"' 'Repeated lock selectors produce a typed refusal'
    cp "$root/valid.lock" "$repo/yarn.lock" || return 1

    printf '\n.npmrc\n' >> "$repo/.git/info/exclude"
    printf 'ignore-scripts=true\n' > "$repo/.npmrc"
    rc=0
    result=$(dep_update_snapshot "$repo" "$request") 2> "$root/untracked-config.stderr" || rc=$?
    assert_equals 3 "$rc" 'Yarn refuses root configuration that cannot survive the clone'
    tx_json_assert "$result" '.error_code=="unsupported_update"' 'Untracked Yarn inputs receive an explicit unsupported-context refusal'
    mv "$repo/.npmrc" "$root/untracked.npmrc" || return 1

    original_context="$root/bound-yarn-inputs.json"
    (unset dep_update_yarn_context; _dep_update_yarn_inputs "$repo") > "$original_context" || return 1
    rc=0
    (local dep_update_yarn_context="$original_context"; export YARN_REGISTRY=http://127.0.0.1:1; _dep_update_yarn_inputs "$repo") \
        > "$root/changed-config.json" 2> "$root/changed-config.stderr" || rc=$?
    assert_not_equals 0 "$rc" 'Yarn refuses an effective native registry change after context binding'
}

tx_native_yarn_case() (
    local mode="$1" root repo server_pid registry_port before after request snapshot result attempt rc=0
    local failures_before=$TF_ASSERTIONS_FAILED
    root=$(tx_create_fixture "$mode" '["alpha"]') || return 1
    repo="$root/project"
    export TX_ROOT="$root" TX_MODE="$mode" TX_NATIVE_NPM=true TX_REAL_NPM
    export PATH="$root/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false
    export NPM_CONFIG_CACHE="$root/npm-cache" YARN_CACHE_FOLDER="$root/yarn-cache"
    # Yarn's explicit proxy option overrides NO_PROXY. These archives belong to
    # this fixture's loopback registry rather than a public package endpoint.
    export YARN_PROXY=false YARN_HTTPS_PROXY=false
    printf 'Retained native Yarn fixture %s: %s\n' "$mode" "$root" >&2
    tx_yarn_registry_fixture "$root" || return 1
    python3 "$root/registry.py" "$root" > "$root/registry.stdout" 2> "$root/registry.stderr" &
    server_pid=$!
    trap 'kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true' EXIT
    for _ in {1..100}; do
        [[ ! -s "$root/registry.port" ]] || break
        kill -0 "$server_pid" 2>/dev/null || { cat "$root/registry.stderr" >&2; return 1; }
        sleep 0.05
    done
    registry_port=$(cat "$root/registry.port") || return 1
    printf 'registry "http://127.0.0.1:%s"\n' "$registry_port" > "$repo/.yarnrc"
    mv "$repo/package-lock.json" "$root/synthetic-initial-lock.json" || return 1
    printf '%s\n' '{"name":"ru-yarn-fixture","version":"1.0.0","private":true,"scripts":{"test":"node test.js"},"dependencies":{"alpha":"^1.0.0"},"devDependencies":{"beta":"1.0.0"}}' > "$repo/package.json"
    cat > "$repo/test.js" <<'TEST'
const assert = require('assert');
const fs = require('fs');
const cp = require('child_process');
assert.strictEqual(require('alpha'), '1.1.0');
assert.strictEqual(require('beta'), '1.0.0');
fs.writeFileSync(process.env.TX_ROOT + '/yarn-tested', cp.execFileSync('git', ['rev-parse', 'HEAD']));
if (process.env.TX_MODE === 'yarn-test-failure') process.exit(17);
if (process.env.TX_MODE === 'yarn-test-tamper') {
    fs.writeFileSync('node_modules/alpha/package.json', JSON.stringify({name: 'alpha', version: '1.0.0'}));
}
TEST
    (cd "$repo" && yarn install --ignore-scripts --production=false --non-interactive --no-progress) \
        > "$root/baseline.stdout" 2> "$root/baseline.stderr" || return 1
    git -C "$repo" add -A || return 1
    git -C "$repo" commit -qm 'Native Yarn grouped-selector baseline' || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    request='{"manager":"yarn","name":"alpha","current":"1.0.0","latest":"1.1.0","dependencyType":"dependencies"}'
    snapshot=$(dep_update_snapshot "$repo" "$request") 2> "$root/before-evidence.stderr" || return 1
    printf '%s\n' "$snapshot" > "$root/before-evidence.json"
    tx_json_assert "$snapshot" '.actual_version=="1.0.0" and .direct_versions.beta.version=="1.0.0" and .resolution["alpha@^1.0.0"]==.resolution["alpha@~1.0.0"]' 'Native Yarn binds the grouped direct and transitive selectors to the baseline lock'
    printf 'publish new versions\n' > "$root/publish-new"
    printf '%s\n' '{"results":[{"outdated":[{"name":"alpha"}]}]}' > "$root/plan.json"
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -uo pipefail
repo=$(cat "$TX_ROOT/ntm.repo") || exit 2
(cd "$repo" && yarn upgrade alpha@1.1.0 --ignore-scripts --production=false --non-interactive --no-progress) || exit 2
git -C "$repo" add package.json yarn.lock || exit 2
git -C "$repo" commit -qm 'Update only the requested Yarn package' || exit 2
AGENT
    bash "$TX_PROJECT_DIR/ru" dep-update --repo="$repo" --manager=yarn --include=alpha --agent=codex \
        --timeout=120 --no-push --json > "$root/cli.json" 2> "$root/cli.stderr" || rc=$?
    result=$(jq -ce '.data.results[0]' "$root/cli.json") || return 1
    printf '%s\n' "$result" > "$root/result.json"
    printf '%s\n' "$rc" > "$root/result.exit"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    tx_json_assert "$result" '.deps_outdated_before==1 and (.dependencies|length)==1' "$mode accounts for the natively discovered direct dependency"
    attempt="$(jq -er '.evidence_dir' <<< "$result")/1/repository"
    if [[ "$mode" == yarn-success ]]; then
        assert_equals 0 "$rc" 'Yarn CLI discovery, native update, frozen installation and automatically selected host test succeed'
        tx_json_assert "$result" '.deps_updated==1 and .dependencies[0].actual_version=="1.1.0" and .dependencies[0].installed.installed==true and .dependencies[0].installed_after_tests.installed==true and .dependencies[0].tests.command=="yarn test"' 'Yarn receipt records the verified version and manager-correct project test'
        assert_equals "$before" "$(git -C "$repo" rev-parse HEAD^)" 'Yarn promotes exactly the verified dependency commit'
        assert_file_contains "$root/yarn-tested" "$after" 'The Yarn test loads real packages and binds the accepted commit'
        assert_equals $'package.json\nyarn.lock' "$(git -C "$repo" diff --name-only "$before" "$after")" 'Yarn promotion changes only the requested manifest and lock'
        assert_equals 1.0.0 "$(jq -r '.version' "$attempt/node_modules/beta/node_modules/alpha/package.json")" 'The original grouped transitive selector keeps its required old version'
        assert_file_contains "$root/registry.requests" '/alpha/-/alpha-1.1.0.tgz' 'Native Yarn fetches the new real archive payload'
        tx_yarn_evidence_refusals "$root" "$repo" "$request" || return 1
    else
        assert_not_equals 0 "$rc" 'Yarn cannot report a successful update after a failed verification gate'
        tx_json_assert "$result" '.deps_updated==0 and .dependencies[0].status!="success"' 'Yarn failures do not increment verified update accounting'
        assert_equals "$before" "$after" 'A failed Yarn attempt preserves the original branch'
        assert_equals "" "$(git -C "$repo" status --porcelain)" 'A failed Yarn attempt preserves the clean original checkout'
        if [[ "$mode" == yarn-test-failure ]]; then
            tx_json_assert "$result" '.dependencies[0].error_code=="tests_failed"' 'A real Yarn test failure receives the test-gate error'
        else
            tx_json_assert "$result" '.dependencies[0].error_code=="post_test_dependency_changed"' 'Post-test physical package tampering receives an explicit refusal'
        fi
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
)

test_dep_transaction_native_yarn() {
    local mode failures=0 version
    version=$(yarn --version 2>/dev/null) || { skip_test 'Yarn Classic is not installed'; return 0; }
    [[ "$version" == 1.* ]] || { skip_test 'Yarn Classic is required for native Yarn fixtures'; return 0; }
    for mode in yarn-success yarn-test-failure yarn-test-tamper; do
        tx_native_yarn_case "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}

tx_python_wheels() {
    python3 -I - "$1" "${2:-}" <<'PY'
import base64
import csv
import hashlib
import io
from pathlib import Path
import sys
import zipfile

directory = Path(sys.argv[1])
directory.mkdir()
packages = [
    ("ru-fixture-alpha", "1.0.0", ['ru-fixture-leaf==1.0.0; extra == "feature"']),
    ("ru-fixture-alpha", "1.1.0", ['ru-fixture-leaf==1.0.0; extra == "feature"']),
    ("ru-fixture-aux", "0.5.0", []),
    ("ru-fixture-leaf", "1.0.0", []),
]
if sys.argv[2] == "python-success":
    packages.append(("ru-fixture-alpha", "2.0.0", ['ru-fixture-leaf==1.0.0; extra == "feature"']))
for name, version, dependencies in packages:
    module = name.replace("-", "_")
    metadata = module + "-" + version + ".dist-info"
    files = {
        module + "/__init__.py": ('__version__ = "' + version + '"\n').encode(),
        metadata + "/METADATA": ("Metadata-Version: 2.1\nName: " + name + "\nVersion: " + version + "\n"
            + ("Provides-Extra: feature\n" if dependencies else "")
            + "".join("Requires-Dist: " + item + "\n" for item in dependencies)).encode(),
        metadata + "/WHEEL": b"Wheel-Version: 1.0\nGenerator: ru-native-fixture\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
    }
    record = io.StringIO()
    writer = csv.writer(record, lineterminator="\n")
    for path, content in files.items():
        digest = base64.urlsafe_b64encode(hashlib.sha256(content).digest()).rstrip(b"=").decode()
        writer.writerow([path, "sha256=" + digest, len(content)])
    writer.writerow([metadata + "/RECORD", "", ""])
    files[metadata + "/RECORD"] = record.getvalue().encode()
    with zipfile.ZipFile(directory / (module + "-" + version + "-py3-none-any.whl"), "w") as archive:
        for path, content in files.items():
            archive.writestr(path, content)
PY
}

tx_pipenv_seed_lock() {
    local root="$1" repo="$2" index="$1/simple" file name
    mkdir -p "$repo" "$index" || return 1
    tx_python_wheels "$root/wheelhouse" python-success || return 1
    for file in "$root"/wheelhouse/*.whl; do
        name=${file##*/}; name=${name%%-*}; name=${name//_/-}
        mkdir -p "$index/$name" || return 1
        case "$file" in *alpha-1.1.0*|*alpha-2.0.0*) continue ;; esac
        printf '<a href="../../wheelhouse/%s">%s</a>\n' "${file##*/}" "${file##*/}" >> "$index/$name/index.html"
    done
    printf '[[source]]\nname="fixture"\nurl="file://%s/"\nverify_ssl=true\n' "$index" > "$repo/Pipfile"
    printf '%s\n' '[packages]' 'ru-fixture-alpha={version="<2", extras=["feature"]}' \
        '[dev-packages]' 'ru-fixture-aux="*"' >> "$repo/Pipfile"
    mkdir "$root/seed" && cp "$repo/Pipfile" "$root/seed/Pipfile" || return 1
    python3 -I -m venv --without-pip "$root/seed/.venv" || return 1
    (cd "$root/seed" && PIPENV_VENV_IN_PROJECT=1 pipenv lock --dev) > "$root/lock.log" 2>&1 || { cat "$root/lock.log" >&2; return 1; }
    cp "$root/seed/Pipfile.lock" "$repo/Pipfile.lock" || return 1
}

tx_pipenv_offer_updates() {
    local root="$1" index="$1/simple" file
    for file in "$root"/wheelhouse/*alpha-1.1.0* "$root"/wheelhouse/*alpha-2.0.0*; do
        printf '<a href="../../wheelhouse/%s">%s</a>\n' "${file##*/}" "${file##*/}" >> "$index/ru-fixture-alpha/index.html"
    done
}

test_dep_discovery_native_pipenv() {
    if ! command -v pipenv >/dev/null || ! python3 -I -c 'import tomllib, pip' 2>/dev/null; then
        skip_test "Pipenv and Python 3.11+ with pip are required for the native resolver fixture"
        return 0
    fi
    local root repo before rc=0 result
    local VIRTUAL_ENV PIPENV_ACTIVE PIPENV_PYPI_MIRROR PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_NO_INDEX PIP_FIND_LINKS
    local PIP_CONFIG_FILE PIPENV_IGNORE_VIRTUALENVS PIPENV_NOSPIN PIPENV_VENV_IN_PROJECT WORKON_HOME PIPENV_CACHE_DIR
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-pipenv-test.XXXXXX") || return 1
    repo="$root/project"
    unset VIRTUAL_ENV PIPENV_ACTIVE PIPENV_PYPI_MIRROR PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_NO_INDEX PIP_FIND_LINKS
    export PIP_CONFIG_FILE=/dev/null PIPENV_IGNORE_VIRTUALENVS=1 PIPENV_NOSPIN=1
    export PIPENV_VENV_IN_PROJECT=0 WORKON_HOME="$root/envs" PIPENV_CACHE_DIR="$root/cache"
    tx_pipenv_seed_lock "$root" "$repo" || return 1
    git -C "$repo" init -q || return 1
    git -C "$repo" add Pipfile Pipfile.lock || return 1
    git -C "$repo" -c user.name=fixture -c user.email=fixture@example.invalid commit -qm baseline || return 1
    before=$(git -C "$repo" write-tree) || return 1
    CI=true RU_CHECK_UPDATES=false "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --dry-run --json > "$root/current.json" || return 1
    tx_json_assert "$(cat "$root/current.json")" '.data.skipped==1 and .data.failed==0' 'Fresh native resolution confirms the recorded project is current'
    tx_pipenv_offer_updates "$root" || return 1
    CI=true RU_CHECK_UPDATES=false "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --dry-run --manager=pipenv --json > "$root/outdated.json" || return 1
    result=$(jq -c '.data.results[0].outdated' "$root/outdated.json") || return 1
    tx_json_assert "$result" '.total_outdated==1 and .results[0].outdated==[{name:"ru-fixture-alpha",current:"1.0.0",latest:"1.1.0",category:"default",major_update:false}]' 'Native Pipenv selects the newest compatible direct release from the project source'
    assert_equals "$before" "$(git -C "$repo" write-tree)" 'Preview leaves the index intact'
    assert_equals "" "$(git -C "$repo" status --porcelain --untracked-files=all)" 'No project lock, environment or manifest is changed'
    printf 'other-package==1.0\n' > "$repo/requirements.txt"
    CI=true RU_CHECK_UPDATES=false "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --dry-run --json > "$root/mixed.json" || rc=$?
    assert_not_equals 0 "$rc" 'An independent requirements file prevents a partial project scan'
    tx_json_assert "$(cat "$root/mixed.json")" '.data.results[0].scan.results[0].error_code=="unsupported_scan"' 'Competing Python inputs require an explicit workflow'
    mv "$repo/requirements.txt" "$root/competing-requirements.txt" || return 1
    rc=0
    printf '\n[requires]\npython_version="%s"\n' "$(python3 -I -c 'import sys; print("%d.%d" % sys.version_info[:2])')" >> "$repo/Pipfile"
    CI=true RU_CHECK_UPDATES=false "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --dry-run --json > "$root/stale.json" || rc=$?
    assert_not_equals 0 "$rc" 'Stale lock fails the CLI'
    tx_json_assert "$(cat "$root/stale.json")" '.data.failed==1 and .data.results[0].scan.results[0].error_code=="command_failed"' 'A stale Pipfile.lock cannot certify the project as current'
}

tx_native_bundler_case() {
    local mode="$1" root repo registry before after result approved_digest rc=0 failures_before=$TF_ASSERTIONS_FAILED
    local TX_ROOT TX_MODE HOME PATH="$TX_ORIGINAL_PATH" GIT_CONFIG_NOSYSTEM CI RU_CHECK_UPDATES RU_FIXTURE_INCLUDE_RAKE=0
    local -a publication=() tests=('--test-cmd=bundle exec ruby runtime_check.rb')
    root=$(tx_create_fixture "$mode" '["ru-app"]') || return 1
    repo="$root/project"; registry="$root/registry"
    export TX_ROOT="$root" TX_MODE="$mode" PATH="$root/bin:$TX_ORIGINAL_PATH" CI=true RU_CHECK_UPDATES=false
    export HOME="$root/home" GIT_CONFIG_NOSYSTEM=1
    mkdir -p "$HOME" "$registry" "$root/resolver" || return 1
    printf 'Retained native Bundler fixture %s: %s\n' "$mode" "$root" >&2
    if [[ "$mode" == bundler-push ]] && ruby -rrake -e "" 2>/dev/null; then
        export RU_FIXTURE_INCLUDE_RAKE=1
        tests=()
    fi
    ruby "$TX_SCRIPT_DIR/fixtures/bundler_registry.rb" "$registry" current > "$root/registry.log" || return 1
    git -C "$repo" rm -q package.json package-lock.json || return 1
    printf 'source "file://%s/"\ngem "ru-app", "< 2"\ngroup :development do\n  gem "ru-development"\nend\n' "$registry" > "$repo/Gemfile"
    if [[ "$RU_FIXTURE_INCLUDE_RAKE" == 1 ]]; then
        printf 'gem "rake"\n' >> "$repo/Gemfile"
        printf 'task :test do\n  load "runtime_check.rb"\nend\n' > "$repo/Rakefile"
        git -C "$repo" add Rakefile || return 1
    fi
    (cd "$repo" && bundle lock) > "$root/lock.log" 2>&1 || { cat "$root/lock.log" >&2; return 1; }
    cat > "$repo/runtime_check.rb" <<'RUBY'
require "bundler"
require "json"
require "ru_app"
require "ru_development"
require "ru_leaf"

root = ENV.fetch("TX_ROOT")
mode = ENV.fetch("TX_MODE")
paths = %w[ru-app ru-development ru-leaf].map { |name| File.realpath(Gem.loaded_specs.fetch(name).full_gem_path) }
versions = [RuApp::VERSION, RuDevelopment::VERSION, RuLeaf::VERSION]
head = IO.popen(["git", "rev-parse", "HEAD"], &:read).strip
tree = IO.popen(["git", "rev-parse", "HEAD^{tree}"], &:read).strip
File.write("#{root}/runtime.json", JSON.generate(head: head, versions: versions, origin: RuApp::ORIGIN))
raise "Unexpected installed gems" unless versions == %w[1.5 1.0 1.0]
raise "A replaced registry archive reached test execution" unless RuApp::ORIGIN == "original"
raise "Resolved outside private bundle" unless paths.all? { |p| p.start_with?(Bundler.bundle_path.realpath.to_s + "/") }
raise "Installed in caller checkout" if paths.any? { |p| p.start_with?("#{root}/project/") }
exit 17 if mode == "bundler-test-failure"
if mode == "bundler-test-tamper"
  File.open("#{paths.first}/lib/ru_app.rb", "a") { |f| f.puts "# changed after import" }
end
File.write("#{root}/tested", "#{head} #{tree}\n")
RUBY
    git -C "$repo" add Gemfile Gemfile.lock runtime_check.rb || return 1
    git -C "$repo" commit -qm 'Seed locked Ruby application' || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    git -C "$root/receiver.git" fetch -q "$repo" refs/heads/main:refs/heads/main || return 1
    git -C "$repo" fetch -q origin || return 1
    printf '%s\n' '{"results":[{"outdated":[{"name":"ru-app"}]}]}' > "$root/plan.json"
    ruby "$TX_SCRIPT_DIR/fixtures/bundler_registry.rb" "$registry" app-update >> "$root/registry.log" || return 1
    approved_digest=$(ruby -rdigest -e 'puts Digest::SHA256.file(ARGV.fetch(0)).hexdigest' "$registry/gems/ru-app-1.5.gem") || return 1
    cp "$repo/Gemfile" "$repo/Gemfile.lock" "$root/resolver/" || return 1
    (cd "$root/resolver" && bundle lock --update ru-app --conservative) >> "$root/lock.log" 2>&1 || { cat "$root/lock.log" >&2; return 1; }
    cp "$root/resolver/Gemfile.lock" "$root/proposed.lock" || return 1
    assert_file_contains "$root/proposed.lock" 'ru-app (1.5)' "$mode has a native single-target resolution"
    case "$mode" in
        bundler-collateral)
            sed 's/ru-development (1.0)/ru-development (2.0)/' "$root/proposed.lock" > "$root/collateral.lock" || return 1
            cp "$root/collateral.lock" "$root/proposed.lock" || return 1 ;;
        bundler-registry-swap)
            ruby "$TX_SCRIPT_DIR/fixtures/bundler_registry.rb" "$root/alternate" replacement >> "$root/registry.log" || return 1
            assert_fails "Replacement archives have different bytes at the same version" cmp \
                "$registry/gems/ru-app-1.5.gem" "$root/alternate/gems/ru-app-1.5.gem" ;;
        bundler-no-push) publication+=(--no-push) ;;
    esac
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -eu
repo=$(cat "$TX_ROOT/ntm.repo")
if [[ "$TX_MODE" == bundler-registry-swap ]]; then
    cp "$TX_ROOT/alternate/gems/ru-app-1.5.gem" "$TX_ROOT/registry/gems/ru-app-1.5.gem"
fi
cp "$TX_ROOT/proposed.lock" "$repo/Gemfile.lock"
git -C "$repo" add Gemfile.lock
git -C "$repo" commit -qm 'Refresh the requested Ruby lock entry'
AGENT
    "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --manager=bundler --agent=codex --timeout=90 \
        "${publication[@]}" "${tests[@]}" --json > "$root/cli.json" 2> "$root/cli.stderr" || rc=$?
    result=$(jq -ce '.data.results[0]' "$root/cli.json") || return 1
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_equals 1 "$(cat "$root/agent.count")" "$mode launched the provider once"
    if [[ "$mode" == bundler-push || "$mode" == bundler-no-push || ( "$mode" == bundler-registry-swap && "$rc" == 0 ) ]]; then
        assert_equals 0 "$rc" "$mode succeeds in the update CLI"
        tx_json_assert "$result" '.deps_updated==1 and (.dependencies|length)==1 and (.dependencies[0] |
            .name=="ru-app" and .status=="updated" and .before_version=="1.0" and
            .installed.actual_version=="1.5" and .installed_after_tests.actual_version=="1.5" and
            (.installed.installed_tree_sha256 | length == 64) and
            .installed.installed_tree_sha256==.installed_after_tests.installed_tree_sha256 and .tests.ran and .tests.ok)' \
            "$mode records the baseline lock version and the installed tree verified before and after tests"
        if [[ "$RU_FIXTURE_INCLUDE_RAKE" == 1 ]]; then
            assert_equals 'bundle exec rake test' "$(jq -r '.dependencies[0].tests.command' <<< "$result")" \
                "Explicit Bundler selection detects and runs the default project Rake task"
        fi
        assert_equals "$approved_digest" "$(jq -r '.dependencies[0].installed.archive_sha256' <<< "$result")" \
            "$mode verified the original served gem archive"
        assert_equals Gemfile.lock "$(git -C "$repo" diff --name-only "$before" "$after")" "$mode only changed the lockfile"
        assert_success "$mode promoted the independent native lock bytes" cmp "$root/resolver/Gemfile.lock" "$repo/Gemfile.lock"
        assert_equals "$before" "$(git -C "$repo" rev-parse HEAD^)" "$mode promotes one commit"
        assert_equals "$after" "$(jq -r .head "$root/runtime.json")" "$mode promotes the commit the Ruby imports exercised"
        assert_success "$mode imported original bytes plus development and transitive gems" \
            jq -e '.versions==["1.5","1.0","1.0"] and .origin=="original"' "$root/runtime.json"
    else
        assert_not_equals 0 "$rc" "$mode fails the transaction"
        assert_equals "$before" "$after" "$mode preserves the caller branch"
        tx_json_assert "$result" '.deps_updated==0 and .dependencies[0].rollback.status=="isolated"' "$mode records isolated failure"
        case "$mode" in
            bundler-test-failure)
                tx_json_assert "$result" '.dependencies[0] | .error_code=="tests_failed" and .tests.ran and (.tests.ok==false)' \
                    "The project test failure is recorded"
                assert_file_exists "$root/runtime.json" "The failure followed actual Ruby imports" ;;
            bundler-test-tamper)
                tx_json_assert "$result" '.dependencies[0] | .error_code=="post_test_dependency_changed" and .tests.ok' \
                    "A passing test that changes installed Ruby code prevents promotion"
                assert_file_exists "$root/tested" "The project test completed after changing the installed module" ;;
            *) assert_file_not_exists "$root/runtime.json" "$mode is refused before project code executes" ;;
        esac
    fi
    if [[ "$rc" == 0 && "$mode" != bundler-no-push ]]; then
        assert_file_exists "$root/received-updates" "$mode is accepted by the tested-tree receiver"
        assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode publishes exactly the tested commit"
    else
        assert_file_not_exists "$root/received-updates" "$mode makes no publication attempt"
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode leaves the receiving branch unchanged"
    fi
    assert_equals "" "$(git -C "$repo" status --porcelain --untracked-files=all)" "$mode leaves the original checkout clean"
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_native_bundler() {
    if ! command -v bundle >/dev/null || ! ruby -rbundler -rrubygems/package -e "" 2>/dev/null; then
        skip_test "Ruby and Bundler are required for native dependency transactions"
        return 0
    fi
    local mode failures=0
    for mode in bundler-no-push bundler-push bundler-collateral bundler-test-failure bundler-test-tamper bundler-registry-swap; do
        tx_native_bundler_case "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}


tx_native_pipenv_case() {
    local seed="$1" mode="$2" root repo before after result expected_error rc=0
    local TX_ROOT TX_MODE="$mode" PATH="$TX_ORIGINAL_PATH" failures_before=$TF_ASSERTIONS_FAILED
    local command="python runtime_check.py"
    local -a publication=()
    root=$(tx_create_fixture "$mode" '["ru-fixture-alpha"]') || return 1
    TX_ROOT="$root"; repo="$root/project"; PATH="$root/bin:$TX_ORIGINAL_PATH"
    export TX_ROOT TX_MODE PATH
    cp "$seed/project/Pipfile" "$seed/project/Pipfile.lock" "$repo/" || return 1
    git -C "$repo" rm -q package.json package-lock.json || return 1
    cat > "$repo/runtime_check.py" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys

import ru_fixture_alpha
import ru_fixture_aux
import ru_fixture_leaf

root = Path(os.environ["TX_ROOT"])
versions = [p.__version__ for p in (ru_fixture_alpha, ru_fixture_aux, ru_fixture_leaf)]
assert versions == ["1.1.0", "0.5.0", "1.0.0"]
assert Path(sys.prefix).resolve() == Path(os.environ["VIRTUAL_ENV"]).resolve()
assert Path(sys.prefix).resolve() != (root / "project" / ".venv").resolve()
head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
tree = subprocess.check_output(["git", "rev-parse", "HEAD^{tree}"], text=True).strip()
(root / "runtime.json").write_text(json.dumps({"head": head, "environment": sys.prefix, "versions": versions}))
if os.environ["TX_MODE"] == "pipenv-test-failure":
    raise SystemExit(17)
if os.environ["TX_MODE"] == "pipenv-installed-drift":
    module = Path(ru_fixture_alpha.__file__)
    module.write_text(module.read_text() + "# Modified by test instrumentation\n")
(root / "tested").write_text(f"{head} {tree}\n")
PY
    git -C "$repo" add Pipfile Pipfile.lock runtime_check.py || return 1
    git -C "$repo" commit -qm 'Seed locked Pipenv application' || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    git -C "$root/receiver.git" fetch -q "$repo" refs/heads/main:refs/heads/main || return 1
    git -C "$repo" fetch -q origin || return 1
    printf '%s\n' '{"results":[{"outdated":[{"name":"ru-fixture-alpha"}]}]}' > "$root/plan.json"
    case "$mode" in
        pipenv-collateral)
            jq '.develop["ru-fixture-aux"].markers="python_version >= \"3\""' \
                "$seed/seed/Pipfile.lock" > "$root/proposed.lock" || return 1 ;;
        pipenv-forged-hash)
            # Keeping the authentic hash would still allow native installation.
            jq '.default["ru-fixture-alpha"].hashes += [("sha256:" + ("0"*64))]' \
                "$seed/seed/Pipfile.lock" > "$root/proposed.lock" || return 1 ;;
        *) cp "$seed/seed/Pipfile.lock" "$root/proposed.lock" || return 1 ;;
    esac
    if [[ "$mode" == pipenv-corrupt-wheel ]]; then
        local wheel="$seed/wheelhouse/ru_fixture_alpha-1.1.0-py3-none-any.whl"
        cp "$wheel" "$root/authentic.whl" || return 1
        printf '%s\n' "$wheel" > "$root/wheel.path"
    fi
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -eu
repo=$(cat "$TX_ROOT/ntm.repo")
cp "$TX_ROOT/proposed.lock" "$repo/Pipfile.lock"
git -C "$repo" add Pipfile.lock
git -C "$repo" commit -qm 'Refresh the selected Pipenv lock entry'
if [[ "$TX_MODE" == pipenv-corrupt-wheel ]]; then
    printf 'corrupted wheel contents' >> "$(cat "$TX_ROOT/wheel.path")"
fi
AGENT
    [[ "$mode" != pipenv-no-push ]] || publication+=(--no-push)
    [[ "$mode" != pipenv-push ]] || command="pipenv run python runtime_check.py"
    CI=true RU_CHECK_UPDATES=false "$TX_PROJECT_DIR/ru" dep-update "--repo=$repo" --manager=pipenv \
        --agent=codex --timeout=120 "${publication[@]}" "--test-cmd=$command" --json \
        > "$root/cli.json" 2> "$root/cli.stderr" || rc=$?
    if [[ "$mode" == pipenv-corrupt-wheel ]]; then
        assert_fails 'The available wheel actually changed after lock resolution' cmp -s "$root/authentic.whl" "$wheel"
        cp "$root/authentic.whl" "$wheel" || return 1
        local attempt session
        attempt=$(jq -er '.data.results[0].dependencies[0].evidence_dir' "$root/cli.json") || return 1
        session=$(jq -er '.evidence_dir' "$attempt/session.stdout") || return 1
        assert_file_contains "$session/dependency-install/test.stderr" "THESE PACKAGES DO NOT MATCH THE HASHES" \
            'Native pip refused the bytes served by the fixture index'
    fi
    result=$(jq -ce '.data.results[0]' "$root/cli.json") || return 1
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    assert_equals 1 "$(cat "$root/agent.count")" "$mode dispatched exactly one selected dependency"
    case "$mode" in
        pipenv-push|pipenv-no-push)
            assert_equals 0 "$rc" "$mode succeeds through the native CLI"
            tx_json_assert "$result" '.deps_updated==1 and (.dependencies|length)==1 and
                (.dependencies[0] | .name=="ru-fixture-alpha" and .status=="updated" and
                .installed_before_update.actual_version=="1.0.0" and .installed.actual_version=="1.1.0" and
                .installed_after_tests.actual_version=="1.1.0" and (.installed.environment_sha256 | test("^[0-9a-f]{64}$")) and
                .installed.environment_sha256==.installed_after_tests.environment_sha256 and .tests.ran and .tests.ok)' \
                "$mode binds baseline, candidate and post-test installed versions to one update"
            assert_success "$mode promoted the authentic native lock bytes" cmp "$seed/seed/Pipfile.lock" "$repo/Pipfile.lock"
            assert_equals Pipfile.lock "$(git -C "$repo" diff --name-only "$before" "$after")" "$mode changed only the lockfile"
            assert_equals "$before" "$(git -C "$repo" rev-parse HEAD^)" "$mode retained exactly one candidate commit"
            assert_equals "$after" "$(jq -r .head "$root/runtime.json")" "$mode promoted the commit exercised by the real Python imports"
            assert_equals "$(jq -r '.dependencies[0].installed.environment' <<< "$result")" \
                "$(jq -r .environment "$root/runtime.json")" "$mode ran tests in the host-verified Python environment"
            ;;
        *)
            assert_not_equals 0 "$rc" "$mode returns failure"
            tx_json_assert "$result" '.status=="failed" and .deps_updated==0 and (.dependencies|length)==1 and .dependencies[0].rollback.status=="isolated"' \
                "$mode records a failed request without claiming an update"
            assert_equals "$before" "$after" "$mode preserves the original branch"
            if [[ "$mode" == pipenv-test-failure ]]; then
                assert_file_exists "$root/runtime.json" 'The failing test actually imported the requested runtime and development packages'
                tx_json_assert "$result" '.dependencies[0].tests | .ran and (.ok==false)' 'The receipt records the real test failure'
            elif [[ "$mode" == pipenv-installed-drift ]]; then
                tx_json_assert "$result" '.dependencies[0] | .tests.ran and .tests.ok and .error_code=="post_test_dependency_changed"' \
                    'Passing tests cannot certify changed installed Python files at the same version'
                assert_file_exists "$root/runtime.json" 'The project tests completed in the live installed environment'
            else
                case "$mode" in
                    pipenv-corrupt-wheel) expected_error=dependency_install_failed ;;
                    pipenv-collateral) expected_error=unexpected_dependency_change ;;
                    pipenv-forged-hash) expected_error=native_resolution_mismatch ;;
                esac
                assert_equals "$expected_error" "$(jq -r '.dependencies[0].error_code' <<< "$result")" \
                    "$mode identifies the specific lock mismatch"
                assert_file_not_exists "$root/runtime.json" "$mode rejects the lock before the test command"
            fi
            ;;
    esac
    if [[ "$mode" == pipenv-push ]]; then
        assert_file_exists "$root/received-updates" 'The receiver accepted the tested commit and tree'
        assert_equals "$after" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" 'The receiver points at the exact tested commit'
    else
        assert_file_not_exists "$root/received-updates" "$mode made no publication attempt"
        assert_equals "$before" "$(git -C "$root/receiver.git" rev-parse refs/heads/main)" "$mode kept the receiving branch unchanged"
    fi
    assert_equals "" "$(git -C "$repo" status --porcelain --untracked-files=all)" "$mode leaves the original worktree clean"
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_native_pipenv() {
    if ! command -v pipenv >/dev/null || ! python3 -I -c 'import tomllib, pip' 2>/dev/null; then
        skip_test "Pipenv and Python 3.11+ with pip are required for native transactions"
        return 0
    fi
    local root mode failures=0
    local VIRTUAL_ENV PIPENV_ACTIVE PIPENV_PYPI_MIRROR PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_NO_INDEX PIP_FIND_LINKS
    local PIP_CONFIG_FILE PIPENV_IGNORE_VIRTUALENVS PIPENV_NOSPIN PIPENV_VENV_IN_PROJECT WORKON_HOME PIPENV_CACHE_DIR
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-pipenv-transactions.XXXXXX") || return 1
    unset VIRTUAL_ENV PIPENV_ACTIVE PIPENV_PYPI_MIRROR PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_NO_INDEX PIP_FIND_LINKS
    export PIP_CONFIG_FILE=/dev/null PIPENV_IGNORE_VIRTUALENVS=1 PIPENV_NOSPIN=1
    export PIPENV_VENV_IN_PROJECT=0 WORKON_HOME="$root/envs" PIPENV_CACHE_DIR="$root/cache"
    tx_pipenv_seed_lock "$root" "$root/project" || return 1
    tx_pipenv_offer_updates "$root" || return 1
    (cd "$root/seed" && PIPENV_VENV_IN_PROJECT=1 pipenv lock --dev --clear) > "$root/lock.log" 2>&1 || { cat "$root/lock.log" >&2; return 1; }
    tx_json_assert "$(cat "$root/seed/Pipfile.lock")" '.default["ru-fixture-alpha"].version=="==1.1.0" and
        .default["ru-fixture-leaf"].version=="==1.0.0" and .develop["ru-fixture-aux"].version=="==0.5.0"' \
        'The native resolver supplied the compatible target, its extra and the locked development dependency'
    for mode in pipenv-no-push pipenv-push pipenv-test-failure pipenv-collateral pipenv-forged-hash pipenv-corrupt-wheel pipenv-installed-drift; do
        tx_native_pipenv_case "$root" "$mode" || ((failures+=1))
    done
    [[ "$failures" -eq 0 ]]
}


tx_native_pip_case() {
    local mode="$1" root repo before result rc=0 command dependency environment after
    local failures_before=$TF_ASSERTIONS_FAILED
    local TX_ROOT TX_MODE="$mode" PATH="$TX_ORIGINAL_PATH" VIRTUAL_ENV="" PIP_CONFIG_FILE="" PIP_NO_INDEX=1
    local PIP_TARGET="" PIP_PREFIX="" PIP_USER=false PYTHONPATH="" PYTHONHOME=""
    unset PIP_CONFIG_FILE PIP_TARGET PIP_PREFIX
    root=$(tx_create_fixture "$mode" '["alpha"]') || return 1
    TX_ROOT="$root"; repo="$root/project"
    export TX_ROOT TX_MODE PATH TX_REAL_NPM PIP_NO_INDEX PIP_USER PYTHONPATH PYTHONHOME
    printf 'Retained native pip fixture %s: %s\n' "$mode" "$root" >&2
    tx_python_wheels "$repo/wheelhouse" "$mode" || return 1
    printf '\n.venv/\nwheelhouse/\n__pycache__/\n' >> "$repo/.gitignore"
    local TX_PIP_REQUIREMENTS=requirements.txt baseline=requirements.txt timeout=90
    if [[ "$mode" == python-project ]]; then
        TX_PIP_REQUIREMENTS=pyproject.toml
        baseline="$root/initial-pins.txt"
        timeout=900
        printf '%s\n' 'ru-fixture-alpha[feature]==1.0.0' 'ru-fixture-aux==0.5.0' > "$baseline"
    elif [[ "$mode" == python-success ]]; then
        TX_PIP_REQUIREMENTS=requirements/pins/runtime.txt
        mkdir -p "$repo/requirements/pins" || return 1
        printf '%s\n' '--requirement=requirements/shared.txt' > "$repo/requirements.txt"
        printf '%s\n' '--constraint=pins/runtime.txt' 'ru-fixture-alpha[feature]>=1,<2; python_version >= "3"' \
            'ru-fixture-aux==0.5.0' > "$repo/requirements/shared.txt"
        if python3 -I -c 'import tomllib' 2>/dev/null; then
            printf '%s\n' '[project]' 'name="fixture"' 'version="1"' \
                'dependencies=["ru-fixture-alpha[feature]>=1,<2"]' '[tool.ruff]' 'line-length=96' > "$repo/pyproject.toml"
            git -C "$repo" add pyproject.toml || return 1
        fi
    fi
    export TX_PIP_REQUIREMENTS
    if [[ "$mode" == python-project ]]; then
        printf '%s\n' '[project]' 'name="fixture"' 'version="1"' 'requires-python=">=3.11"' \
            'dependencies = [' '  "ru-fixture-alpha[feature]==1.0.0",  # keep this comment' \
            '  "ru-fixture-aux==0.5.0",' '  "absent==0.1.0; python_version < \"3\"",' ']' \
            '[build-system]' 'requires=["absent-build-tool==1"]' 'build-backend="absent"' \
            > "$repo/pyproject.toml"
    elif [[ "$mode" == python-success ]]; then
        printf '%s\n' 'ru-fixture-alpha==1.0.0  # keep this comment' 'ru-fixture-leaf==1.0.0' > "$repo/$TX_PIP_REQUIREMENTS"
        python3 -I - "$repo/requirements.txt" <<'PY'
from pathlib import Path
import sys
with Path(sys.argv[1]).open("a") as manifest:
    manifest.write("#" + " retain requirements comments" * 6000 + "\n")
PY
    else
        printf '# Pinned direct requirements\nru-fixture-alpha[feature]==1.0.0; python_version >= "3"  # keep this comment\nru-fixture-alpha==0.1.0; python_version < "3"\nru-fixture-aux==0.5.0\n' > "$repo/$TX_PIP_REQUIREMENTS"
    fi
    python3 -I -m venv "$repo/.venv" > "$root/venv.stdout" 2> "$root/venv.stderr" || return 1
    # Site configuration and its relative source must survive the fresh clone.
    printf '[global]\nno-index = true\nfind-links = wheelhouse\n' > "$repo/.venv/pip.conf"
    PATH="$root/bin:$repo/.venv/bin:$TX_ORIGINAL_PATH"; VIRTUAL_ENV="$repo/.venv"
    export PATH VIRTUAL_ENV
    (cd "$repo" && python3 -I -m pip --disable-pip-version-check --no-input install --no-cache-dir \
        -r "$baseline") > "$root/baseline.stdout" 2> "$root/baseline.stderr" || return 1
    cat > "$repo/runtime_check.py" <<'PY'
import importlib.metadata
import json
import os
from pathlib import Path
import subprocess
import sys

import ru_fixture_alpha
import ru_fixture_aux
import ru_fixture_leaf

root = Path(os.environ["TX_ROOT"])
assert ru_fixture_alpha.__version__ == "1.1.0"
assert ru_fixture_aux.__version__ == "0.5.0"
assert ru_fixture_leaf.__version__ == "1.0.0"
assert Path(sys.prefix) == Path(os.environ["VIRTUAL_ENV"])
assert Path(sys.prefix) != root / "project" / ".venv"
head = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
(root / "python-tested").write_text(json.dumps({"head": head, "python": sys.executable, "environment": sys.prefix}))
if os.environ["TX_MODE"] == "python-test-failure":
    raise SystemExit(17)
if os.environ["TX_MODE"] == "python-file-tamper":
    # Leave both pip inspect metadata and the report completely intact.
    Path(ru_fixture_leaf.__file__).write_text("__version__ = \"0.0.1\"\n")
if os.environ["TX_MODE"] == "python-test-tamper":
    distribution = importlib.metadata.distribution("ru-fixture-alpha")
    metadata = next(path for path in distribution.files if str(path).endswith(".dist-info/METADATA"))
    path = distribution.locate_file(metadata)
    path.write_text(path.read_text().replace("Version: 1.1.0", "Version: 1.0.0"))
PY
    cat > "$root/agent.sh" <<'AGENT'
#!/usr/bin/env bash
set -uo pipefail
repo=$(cat "$TX_ROOT/ntm.repo") || exit 2
python3 -I - "$repo/$TX_PIP_REQUIREMENTS" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
for name in ("ru-fixture-alpha", "ru-fixture-alpha[feature]"):
    text = text.replace(name + "==1.0.0", name + "==1.1.0")
path.write_text(text)
PY
git -C "$repo" add "$TX_PIP_REQUIREMENTS" || exit 2
git -C "$repo" commit -qm 'Update the selected Python pin' || exit 2
AGENT
    git -C "$repo" add .gitignore "$TX_PIP_REQUIREMENTS" runtime_check.py || return 1
    if [[ "$mode" == python-success ]]; then git -C "$repo" add requirements.txt requirements || return 1; fi
    git -C "$repo" commit -qm 'Standalone Python transaction fixture' || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    printf '%s\n' '{"results":[{"outdated":[{"name":"ru-fixture-alpha"}]}]}' > "$root/plan.json"
    printf -v command 'python %q' runtime_check.py
    CI=true RU_CHECK_UPDATES=false bash "$TX_PROJECT_DIR/ru" dep-update --repo="$repo" --manager=pip --agent=codex \
        --timeout="$timeout" --no-push "--test-cmd=$command" --json > "$root/cli.json" 2> "$root/cli.stderr" || rc=$?
    result=$(jq -ce '.data.results[0]' "$root/cli.json") || return 1
    printf '%s\n' "$result" > "$root/transaction.json"
    after=$(git -C "$repo" rev-parse HEAD) || return 1
    tx_json_assert "$result" '.deps_outdated_before==1 and (.dependencies|length)==1' "$mode uses actual pip discovery in the normal CLI"
    if [[ "$mode" == python-success || "$mode" == python-project ]]; then
        assert_equals 0 "$rc" 'Native Python discovery, install, tests and promotion complete'
        tx_json_assert "$result" '.dependencies[0] | (.installed.environment_sha256 | test("^[0-9a-f]{64}$")) and
            .installed.environment_sha256 == .installed_after_tests.environment_sha256' 'The entire installed Python environment survives project tests'
        tx_json_assert "$result" '.deps_updated==1 and .dependencies[0].dependency_scope=="direct-requirements" and .dependencies[0].transitive_lock==false and .dependencies[0].lockfile_changed==false' 'Python success describes requirements evidence without inventing a lockfile'
        tx_json_assert "$result" '.dependencies[0].installed.actual_version=="1.1.0" and .dependencies[0].installed.resolved_packages["ru-fixture-leaf"].version=="1.0.0" and .dependencies[0].version_evidence=="pip-install-report-and-installed-metadata"' 'Native report and installed metadata include the requested version and transitive resolution'
        assert_equals "$TX_PIP_REQUIREMENTS" "$(git -C "$repo" diff --name-only "$before" "$after")" 'Only the file declaring the selected pin enters the update commit'
        assert_equals "$before" "$(git -C "$repo" rev-parse HEAD^)" 'Python promotion retains exactly one validated commit'
        assert_equals "$after" "$(jq -r .head "$root/python-tested")" 'Host tests exercised the exact promoted commit'
        environment=$(jq -r '.dependencies[0].installed.environment' <<< "$result") || return 1
        if [[ "$mode" == python-project ]]; then
            assert_file_not_exists "$repo/requirements.txt" 'A project update leaves the checkout free of generated requirements'
            assert_file_contains "$repo/pyproject.toml" 'keep this comment' 'The selected dependency keeps its comment'
        else
            assert_success 'The native CLI streamed a requirements snapshot larger than one exec argument' test \
                "$(wc -c < "${environment%/*}/dependency-before.json")" -gt 131072
        fi
    else
        assert_not_equals 0 "$rc" "$mode returns a failed CLI result"
        assert_equals "$before" "$after" "$mode preserves the original branch"
        tx_json_assert "$result" '.deps_updated==0' "$mode cannot count an unverified Python update"
        if [[ "$mode" == python-test-tamper || "$mode" == python-file-tamper ]]; then
            assert_file_exists "$root/python-tested" 'The test reached the installed package before changing it'
            tx_json_assert "$result" '.dependencies[0].error_code=="post_test_dependency_changed"' 'Post-test package or metadata drift is detected independently'
        fi
    fi
    assert_equals 1.0.0 "$(python3 -I -c 'import ru_fixture_alpha; print(ru_fixture_alpha.__version__)')" 'The original activated project environment keeps its baseline package'
    assert_file_not_exists "$root/received-updates" 'The no-push Python CLI does not publish to its receiver'
    if [[ "$mode" == python-success ]]; then
        local dep_update_python_context dependency_python_env request installed
        dep_update_python_context="$(jq -r .evidence_dir <<< "$result")/python-context.json"
        ln -s "${environment%/*}" "$root/linked-artifacts" || return 1
        dependency_python_env="$root/linked-artifacts/python-environment"
        request=$(jq -c '.dependencies[0] | {manager,name,latest:.requested_version}' <<< "$result")
        rc=0
        installed=$(dep_update_verify_installed "$repo" "$request" "$(cat "${environment%/*}/dependency-after.json")") || rc=$?
        assert_equals 0 "$rc" 'Native Python validation accepts a logical TMPDIR parent and verifies its physical environment'
        printf '\n[install]\nno-deps = true\n' >> "$repo/.venv/pip.conf"
        rc=0; dep_update_repo_matches "$repo" "$after" refs/heads/main "" "$((SECONDS+10))" "${environment%/*}" || rc=$?
        assert_not_equals 0 "$rc" 'An ignored original pip configuration change blocks subsequent promotion checks'
        assert_file_contains "${environment%/*}/python-scope.stderr" 'Python updates cannot use pip installation override no-deps' 'Original configuration drift is checked by the native Python scope adapter'
    fi
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_python_scope_deadline() {
    local root repo candidate before index_before config_before requirements_before rc elapsed started child child_state
    local failures_before=$TF_ASSERTIONS_FAILED dep_update_python_context ai_session_worker_active=false
    local TX_SCOPE_ROOT TX_SCOPE_REAL_PYTHON PATH="$TX_ORIGINAL_PATH" PIP_CONFIG_FILE=/dev/null
    local PIP_TARGET="" PIP_PREFIX="" PIP_USER=false PYTHONPATH="" PYTHONHOME=""
    unset PIP_TARGET PIP_PREFIX
    TX_SCOPE_REAL_PYTHON=$(command -v python3) || return 1
    root=$(mktemp -d /tmp/ru-python-scope.XXXXXX) || return 1
    TX_SCOPE_ROOT="$root"; repo="$root/project"; candidate="$root/candidate"
    mkdir -p "$repo" "$root/bin" "$root/evidence" || return 1
    printf 'Retained Python scope deadline fixture: %s\n' "$root" >&2
    printf '# Preserve every requirements byte\nru-fixture-alpha==1.0.0\n' > "$repo/requirements.txt"
    git -C "$repo" init -q -b main || return 1
    git -C "$repo" config user.name 'RU Python scope fixture' || return 1
    git -C "$repo" config user.email fixture@example.invalid || return 1
    git -C "$repo" add requirements.txt || return 1
    git -C "$repo" commit -qm 'Python scope baseline' || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    git clone -q --local --no-hardlinks -- "$repo" "$candidate" || return 1
    # Run the actual Python adapter, changing only its executable identity so
    # its native pip config subprocess returns through this controlled shim.
    cat > "$root/bin/python3" <<'PYTHON'
#!/usr/bin/env bash
set -uo pipefail
if [[ "$#" -eq 5 && "$1" == -I && "$2" == -m && "$3" == pip && "$4" == config && "$5" == list ]]; then
    if [[ -f "$TX_SCOPE_ROOT/block-config" ]]; then
        printf '%s\n' "$PWD" > "$TX_SCOPE_ROOT/native-scope-entered"
        sleep 8 &
        child=$!
        printf '%s\n' "$child" > "$TX_SCOPE_ROOT/scope.child"
        trap 'wait "$child" 2>/dev/null; exit 143' TERM INT
        wait "$child" || exit "$?"
        printf 'Native config escaped its deadline\n' > "$TX_SCOPE_ROOT/native-scope-completed"
    fi
    exec "$TX_SCOPE_REAL_PYTHON" "$@"
fi
if [[ "$#" -ge 3 && "$1" == -I && "$2" == -c ]]; then
    exec "$TX_SCOPE_REAL_PYTHON" -I -c '
import sys
program = sys.argv[2]
sys.executable = sys.argv[1]
sys.argv = [sys.argv[1]] + sys.argv[3:]
exec(compile(program, "<ru-python-scope-fixture>", "exec"))
' "$0" "$3" "${@:4}"
fi
exec "$TX_SCOPE_REAL_PYTHON" "$@"
PYTHON
    chmod +x "$root/bin/python3" || return 1
    PATH="$root/bin:$TX_ORIGINAL_PATH"
    export TX_SCOPE_ROOT TX_SCOPE_REAL_PYTHON PATH PIP_CONFIG_FILE PIP_USER PYTHONPATH PYTHONHOME
    dep_update_python_context="$root/python-context.json"
    dep_update_pip_context "$repo" "$dep_update_python_context" > "$root/context.stdout" 2> "$root/context.stderr" || return 1
    assert_equals "$repo" "$(jq -r .repo "$dep_update_python_context")" 'Python scope context identifies the original physical checkout'
    rc=0
    dep_update_repo_matches "$repo" "$before" refs/heads/main "" "$((SECONDS+10))" "$root/evidence" || rc=$?
    assert_equals 0 "$rc" 'The actual original Python scope check passes before native config is blocked'
    index_before=$(git -C "$repo" hash-object .git/index) || return 1
    config_before=$(git -C "$repo" hash-object .git/config) || return 1
    requirements_before=$(git -C "$repo" hash-object requirements.txt) || return 1
    printf 'block native configuration\n' > "$root/block-config"
    rc=0
    dep_update_repo_matches "$candidate" "$before" refs/heads/main || rc=$?
    assert_equals 0 "$rc" 'Candidate Python scope checks do not require an original-configuration inspection budget'
    assert_file_not_exists "$root/native-scope-entered" 'Candidate checks do not re-query the original pip sources'
    rc=0; started=$SECONDS
    dep_update_repo_matches "$repo" "$before" refs/heads/main "" "$((SECONDS+2))" "$root/evidence" || rc=$?
    elapsed=$((SECONDS-started))
    assert_equals 124 "$rc" 'A hanging original Python source-config check propagates the total deadline'
    assert_true "[[ $elapsed -lt 6 ]]" 'The scope watchdog returns before the blocked native command can finish'
    assert_file_exists "$root/native-scope-entered" 'The actual Python scope helper reaches its native pip config subprocess'
    if [[ -f "$root/native-scope-entered" ]]; then
        assert_equals "$repo" "$(cat "$root/native-scope-entered")" 'Native source inspection runs in the original physical checkout'
    fi
    assert_file_exists "$root/scope.child" 'The native configuration fixture started its real owned child'
    if [[ -f "$root/scope.child" ]]; then
        child=$(cat "$root/scope.child")
        child_state=$(ps -o stat= -p "$child" 2>/dev/null || true)
        assert_true "[[ -z '$child_state' || '$child_state' == Z* ]]" 'The scope deadline stops its owned native child'
    fi
    assert_file_not_exists "$root/native-scope-completed" 'Expired native configuration cannot finish after refusal'
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" 'Scope timeout preserves the original HEAD'
    assert_equals refs/heads/main "$(git -C "$repo" symbolic-ref --quiet HEAD)" 'Scope timeout preserves the original branch'
    assert_equals "$index_before" "$(git -C "$repo" hash-object .git/index)" 'Scope timeout preserves the original index bytes'
    assert_equals "$config_before" "$(git -C "$repo" hash-object .git/config)" 'Scope timeout preserves the original Git configuration'
    assert_equals "$requirements_before" "$(git -C "$repo" hash-object requirements.txt)" 'Scope timeout preserves every original requirements byte'
    assert_equals "" "$(git -C "$repo" status --porcelain)" 'Scope timeout creates no original checkout changes'
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_transaction_native_pip() {
    local mode failures=0
    for mode in python-success python-test-failure python-test-tamper; do
        tx_native_pip_case "$mode" || ((failures+=1))
    done
    tx_native_pip_case python-file-tamper || ((failures+=1))
    if python3 -I -c 'import tomllib' 2>/dev/null; then
        tx_native_pip_case python-project || ((failures+=1))
    fi
    [[ "$failures" -eq 0 ]]
}

if [[ -z "$TX_REAL_NPM" ]] || ! command -v node >/dev/null 2>&1; then
    printf 'npm and node are required for dependency transaction tests\n' >&2
    exit 1
fi
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ $# -gt 0 ]]; then
        for tx_test in "$@"; do run_test "$tx_test"; done
    else
        run_test test_dep_transaction_success_and_partial
        run_test test_dep_transaction_refusals
        run_test test_dep_transaction_deadlines_and_rejected_publication
        run_test test_dep_cli_cancellation
        run_test test_dep_cli_promotion_timeout
        run_test test_dep_transaction_publication_recovery
        run_test test_dep_transaction_recovery_after_partial_timeout
        run_test test_dep_transaction_git_environment
        run_test test_dep_promotion_refuses_hidden_changes
        run_test test_dep_cli_selected_checkout_identity
        run_test test_dep_cli_selected_checkout_promotion_and_recovery
        run_test test_dep_transaction_native_npm
        run_test test_dep_transaction_native_maven
        run_test test_dep_evidence_native_go_checksums
        run_test test_dep_transaction_native_go_workspaces
        run_test test_dep_transaction_native_cargo_workspaces
        run_test test_dep_transaction_native_npm_workspaces
        run_test test_dep_transaction_native_yarn
        run_test test_dep_transaction_native_pip
        run_test test_dep_discovery_native_pipenv
        run_test test_dep_transaction_native_pipenv
        run_test test_dep_transaction_native_bundler
        run_test test_dep_transaction_python_scope_deadline
    fi
    print_results
fi

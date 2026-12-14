#!/usr/bin/env bash
# Native dependency evidence, with deterministic adapters for unavailable tools.
# Fixtures are retained for inspection. No external registry is contacted.
# shellcheck disable=SC1091,SC2034
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/test_framework.sh"
source "$PROJECT_DIR/ru"

evidence_json_assert() {
    local value="$1" predicate="$2" message="$3"
    if printf '%s\n' "$value" | jq -e "$predicate" >/dev/null; then
        _tf_pass "$message"
    else
        _tf_fail "$message" "$value"
    fi
}

evidence_git_init() {
    git -C "$1" init -q -b main &&
        git -C "$1" config user.name 'RU evidence fixture' &&
        git -C "$1" config user.email 'evidence@example.invalid' &&
        git -C "$1" add . && git -C "$1" commit -qm fixture
}

evidence_npm_files() {
    local repo="$1" alpha="$2" beta="${3:-1.0.0}"
    printf '%s\n' '{"name":"fixture","version":"1.0.0","scripts":{"test":"node test.js"},"dependencies":{"alpha":"^1.0.0","beta":"^1.0.0"}}' > "$repo/package.json"
    jq -cn --arg alpha "$alpha" --arg beta "$beta" '{name:"fixture",version:"1.0.0",lockfileVersion:3,requires:true,packages:{
        "":{name:"fixture",version:"1.0.0",dependencies:{alpha:"^1.0.0",beta:"^1.0.0"}},
        "node_modules/alpha":{version:$alpha,resolved:("https://registry.invalid/alpha/-/alpha-"+$alpha+".tgz")},
        "node_modules/beta":{version:$beta,resolved:("https://registry.invalid/beta/-/beta-"+$beta+".tgz")}}}' > "$repo/package-lock.json"
}

test_dep_evidence_npm() {
    local root repo request before after result rc
    root=$(mktemp -d /tmp/ru-dep-evidence-npm.XXXXXX) || return 1
    repo="$root/project"
    mkdir "$repo" || return 1
    printf 'Retained native npm evidence fixture: %s\n' "$root" >&2
    evidence_npm_files "$repo" 1.0.0
    evidence_git_init "$repo" || return 1
    request='{"manager":"npm","name":"alpha","current":"1.0.0","latest":"1.1.0"}'
    rc=0; before=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Native npm reads a consistent tracked baseline'
    evidence_json_assert "$before" '.actual_version == "1.0.0" and .file_hashes["package-lock.json"] != null' 'Baseline contains actual locked version and file hashes'
    evidence_npm_files "$repo" 1.1.0
    rc=0; after=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Native npm reads the updated lock resolution'
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_equals 0 "$rc" 'A compatible lock-only update is accepted'
    evidence_json_assert "$result" '.status == "success" and .before_version == "1.0.0" and .actual_version == "1.1.0" and .manifest_changed == false and .lockfile_changed == true' 'Receipt separates actual versions and changed file classes'
    rc=0; result=$(dep_update_verify "$after" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Already-current is not an update success'
    evidence_json_assert "$result" '.status == "skipped" and .error_code == "already_current"' 'Already-current outcome is explicit'
    evidence_npm_files "$repo" 1.1.0 1.1.0
    result=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$result" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Another direct dependency cannot accompany the target update'
    evidence_json_assert "$result" '.error_code == "unexpected_dependency_change"' 'Wrong-dependency update carries the specific refusal'
    evidence_npm_files "$repo" 1.2.0
    result=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$result" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Wrong target version is not accepted'
    evidence_json_assert "$result" '.error_code == "requested_version_not_reached"' 'Requested version must actually be reached'
    evidence_npm_files "$repo" 1.1.0
    jq '.scripts.test="true"' "$repo/package.json" > "$root/changed.json"
    cp "$root/changed.json" "$repo/package.json"
    result=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$result" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Changing the test command cannot validate an update'
    evidence_json_assert "$result" '.error_code == "unexpected_dependency_change"' 'Manifest settings are held fixed'
    evidence_npm_files "$repo" 1.1.0
    mkdir -p "$repo/node_modules/alpha" "$repo/node_modules/beta"
    printf '%s\n' '{"name":"alpha","version":"1.0.0"}' > "$repo/node_modules/alpha/package.json"
    printf '%s\n' '{"name":"beta","version":"1.0.0"}' > "$repo/node_modules/beta/package.json"
    rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
    assert_not_equals 0 "$rc" 'A stale installed package cannot pass locked-version validation'
    evidence_json_assert "$result" '.error_code == "installed_version_mismatch"' 'Physical installed package mismatch is explicit'
    printf '%s\n' '{"name":"alpha","version":"1.1.0"}' > "$repo/node_modules/alpha/package.json"
    rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
    assert_equals 0 "$rc" 'Matching physical package and native installed tree are accepted'
    evidence_json_assert "$result" '.installed == true and .actual_version == "1.1.0"' 'Installed evidence records the materialized version'
    rc=0; result=$(dep_update_verify '{}' "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Missing snapshot facts cannot be promoted to success'
    evidence_json_assert "$result" '.status == "unverified"' 'Malformed evidence stays unverified'
    rc=0; result=$(dep_update_snapshot "$repo" '{"manager":"yarn","name":"alpha","latest":"1.1.0"}') || rc=$?
    assert_not_equals 0 "$rc" 'Unsupported manager is not silently successful'
    evidence_json_assert "$result" '.error_code == "unsupported_update"' 'Unsupported manager has a typed result'
    assert_exit_code 1 'Literal path validation rejects traversal' _dep_update_evidence_file "$repo" '../project/package.json'
    ln -s "$repo/package.json" "$repo/manifest-link.json" || return 1
    assert_exit_code 1 'Manifest symlink is refused' _dep_update_evidence_file "$repo" manifest-link.json false
    printf '%s\n' "$before" > "$root/before.json"
    printf '%s\n' "$after" > "$root/after.json"
}

test_dep_evidence_npm_shrinkwrap() {
    local root version format repo request baseline before after result rc
    root=$(mktemp -d /tmp/ru-dep-shrinkwrap.XXXXXX) || return 1
    mkdir "$root/package" || return 1
    local npm_config_cache="$root/cache" npm_config_offline=true npm_config_audit=false npm_config_fund=false
    export npm_config_cache npm_config_offline npm_config_audit npm_config_fund
    for version in 1.0.0 1.1.0; do
        printf '{"name":"alpha","version":"%s"}\n' "$version" > "$root/package/package.json"
        (cd "$root/package" && npm pack --ignore-scripts --pack-destination "$root") >/dev/null || return 1
    done
    request='{"manager":"npm","name":"alpha","current":"1.0.0","latest":"1.1.0"}'
    for format in 2 3; do
        repo="$root/v$format"
        mkdir "$repo" || return 1
        printf '%s\n' '{"name":"consumer","version":"1.0.0","private":true}' > "$repo/package.json"
        (cd "$repo" && npm install --ignore-scripts --package-lock-only --lockfile-version="$format" ../alpha-1.0.0.tgz) >/dev/null || return 1
        evidence_git_init "$repo" || return 1
        baseline=$(dep_update_snapshot "$repo" "$request") || return 1
        cp "$repo/package-lock.json" "$repo/npm-shrinkwrap.json" || return 1
        rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
        assert_equals 3 "$rc" "v$format refuses untracked shrinkwrap shadowing a tracked package lock"
        git -C "$repo" add npm-shrinkwrap.json || return 1
        before=$(dep_update_snapshot "$repo" "$request") || return 1
        evidence_json_assert "$before" '.lockfile_path=="npm-shrinkwrap.json" and .files==["package.json","npm-shrinkwrap.json"] and .actual_version=="1.0.0"' "v$format shrinkwrap owns the update when both locks exist"
        (cd "$repo" && npm install --ignore-scripts --package-lock-only --lockfile-version="$format" ../alpha-1.1.0.tgz) >/dev/null || return 1
        assert_equals "$format" "$(jq -r .lockfileVersion "$repo/npm-shrinkwrap.json")" "npm produced the requested v$format shrinkwrap"
        assert_equals 1.0.0 "$(jq -r '.packages["node_modules/alpha"].version' "$repo/package-lock.json")" "The inactive v$format package lock still specifies the old version"
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        result=$(dep_update_verify "$before" "$after" "$request") || return 1
        evidence_json_assert "$result" '.status=="success" and .actual_version=="1.1.0" and .lockfile_changed and .after_files["npm-shrinkwrap.json"]!=null' "Native v$format resolution verifies the updated shrinkwrap"
        rc=0; result=$(dep_update_verify "$baseline" "$after" "$request") || rc=$?
        assert_not_equals 0 "$rc" "An update cannot migrate a package lock to a v$format shrinkwrap"
        evidence_json_assert "$result" '.error_code=="invalid_snapshot"' "Lock path migration invalidates the snapshot pair"
        (cd "$repo" && npm ci --ignore-scripts) >/dev/null || return 1
        result=$(dep_update_verify_installed "$repo" "$request" "$after") || return 1
        evidence_json_assert "$result" '.installed and .actual_version=="1.1.0"' "Offline npm ci physically installed the v$format shrinkwrap target"
        printf '%s\n' '{"name":"alpha","version":"1.0.0"}' > "$repo/node_modules/alpha/package.json"
        rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
        assert_equals 3 "$rc" "A stale installed package cannot satisfy the v$format shrinkwrap"
        printf '%s\n' 'competing lock' > "$repo/bun.lock"
        rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
        assert_equals 3 "$rc" "Competing manager evidence blocks npm shrinkwrap updates"
    done
}


evidence_pnpm_fixture() {
    local repo="$1" layout="${2:-root}" package version project=.
    package=$(mktemp -d /tmp/ru-pnpm-package.XXXXXX) || return 1
    mkdir -p "$repo/tarballs" || return 1
    for version in 1.0.0 1.1.0; do
        printf '{"name":"example-package","version":"%s","main":"index.js"}\n' "$version" > "$package/package.json"
        printf 'module.exports = require("./package.json").version;\n' > "$package/index.js"
        (cd "$package" && npm pack --ignore-scripts --pack-destination "$repo/tarballs") >/dev/null || return 1
    done
    printf 'node_modules/\n' > "$repo/.gitignore"
    if [[ "$layout" == workspace ]]; then
        project=packages/a
        mkdir -p "$repo/packages/a" "$repo/packages/b" || return 1
        printf '%s\n' 'packages:' '  - packages/*' > "$repo/pnpm-workspace.yaml"
        printf '%s\n' '{"name":"workspace-root","private":true}' > "$repo/package.json"
        printf '%s\n' '{"name":"member-b","private":true,"dependencies":{"example-package":"file:../../tarballs/example-package-1.0.0.tgz"}}' > "$repo/packages/b/package.json"
    fi
    local tarball=file:tarballs/example-package-1.0.0.tgz
    [[ "$project" == . ]] || tarball=file:../../tarballs/example-package-1.0.0.tgz
    jq -cn --arg spec "$tarball" '{name:"target-project",version:"1.0.0",private:true,
        scripts:{test:"node test.js"},dependencies:{"example-package":$spec}}' > "$repo/$project/package.json" || return 1
    cat > "$repo/$project/test.js" <<'TEST'
const assert = require('node:assert/strict');
assert.equal(require('example-package'), '1.1.0');
if (process.env.NTM_MOCK_STATE_FILE) {
  const head = require('node:child_process').execFileSync('git', ['rev-parse', 'HEAD'], {encoding:'utf8'});
  require('node:fs').writeFileSync(process.env.NTM_MOCK_STATE_FILE + '.tested', head);
}
TEST
    (cd "$repo" && pnpm install --offline --ignore-scripts --no-frozen-lockfile --prod=false) >/dev/null || return 1
}

test_dep_evidence_pnpm() {
    if ! command -v pnpm >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
        skip_test 'pnpm and npm are required for native packed-package evidence'
        return 0
    fi
    local root repo layout project request before after result rc
    for layout in root workspace; do
        root=$(mktemp -d /tmp/ru-pnpm-evidence.XXXXXX) || return 1
        repo="$root/project"; mkdir "$repo" || return 1
        evidence_pnpm_fixture "$repo" "$layout" || return 1
        evidence_git_init "$repo" || return 1
        project=.
        [[ "$layout" != workspace ]] || project=packages/a
        request=$(jq -cn --arg project "$project" '{manager:"pnpm",name:"example-package",current:"1.0.0",latest:"1.1.0",project:$project,dependencyType:"dependencies"}') || return 1
        before=$(dep_update_snapshot "$repo" "$request") || return 1
        evidence_json_assert "$before" '.actual_version=="1.0.0" and .lockfile_path=="pnpm-lock.yaml"' "Native pnpm records the locked $layout dependency"
        jq '.dependencies["example-package"] |= sub("1.0.0";"1.1.0")' "$repo/$project/package.json" > "$root/new-manifest" || return 1
        cp "$root/new-manifest" "$repo/$project/package.json" || return 1
        (cd "$repo" && pnpm install --offline --lockfile-only --ignore-scripts --no-frozen-lockfile) >/dev/null || return 1
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        result=$(dep_update_verify "$before" "$after" "$request") || return 1
        evidence_json_assert "$result" '.status=="success" and .actual_version=="1.1.0" and .lockfile_changed' "The $layout update reaches the requested native lock version"
        (cd "$repo" && pnpm install --offline --frozen-lockfile --ignore-scripts --prod=false) >/dev/null || return 1
        result=$(dep_update_verify_installed "$repo" "$request" "$after") || return 1
        evidence_json_assert "$result" '.installed and .actual_version=="1.1.0"' "Native pnpm physically installs the $layout package offline"
        jq '.version="1.0.0"' "$repo/$project/node_modules/example-package/package.json" > "$root/stale-package" || return 1
        mv "$root/stale-package" "$repo/$project/node_modules/example-package/package.json" || return 1
        rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
        assert_equals 3 "$rc" "A forged installed $layout package is refused"
        evidence_json_assert "$result" '.error_code=="installed_version_mismatch"' "The physical package mismatch is reported for $layout"
        if [[ "$layout" == workspace ]]; then
            jq '.dependencies["example-package"] |= sub("1.0.0";"1.1.0")' "$repo/packages/b/package.json" > "$root/other-manifest" || return 1
            cp "$root/other-manifest" "$repo/packages/b/package.json" || return 1
            (cd "$repo" && pnpm install --offline --lockfile-only --ignore-scripts --no-frozen-lockfile) >/dev/null || return 1
            after=$(dep_update_snapshot "$repo" "$request") || return 1
            rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
            assert_not_equals 0 "$rc" "The same package in another importer cannot change with the target"
            evidence_json_assert "$result" '.error_code=="unexpected_dependency_change"' "Unrequested workspace changes remain explicit failures"
        fi
    done
}

test_dep_evidence_reader_mutation() {
    local root repo request result rc
    root=$(mktemp -d /tmp/ru-dep-evidence-mutation.XXXXXX) || return 1
    repo="$root/project"; mkdir "$repo" || return 1
    evidence_npm_files "$repo" 1.0.0
    evidence_git_init "$repo" || return 1
    request='{"manager":"npm","name":"alpha","latest":"1.1.0"}'
    npm() { printf '\n' >> package.json; command npm "$@"; }
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    unset -f npm
    assert_not_equals 0 "$rc" 'A native reader cannot mutate files during snapshot inspection'
    evidence_json_assert "$result" '.status == "unverified" and .error_code == "validation_mutated_files"' 'Reader mutation is detected by pre/post hashes'
    printf 'Retained reader-mutation fixture: %s\n' "$root" >&2
}

test_dep_evidence_native_cargo() {
    if ! command -v cargo >/dev/null 2>&1 || ! command -v rustc >/dev/null 2>&1; then
        skip_test 'cargo and rustc are required for optional native Cargo verification'
        return 0
    fi
    local root repo request before after result rc version
    root=$(mktemp -d /tmp/ru-dep-evidence-cargo.XXXXXX) || return 1
    repo="$root/project"
    mkdir -p "$repo/src" "$repo/secondary/src" "$repo/.cargo" "$repo/vendor/alpha-1.0.0/src"
    printf 'Retained offline native Cargo fixture: %s\n' "$root" >&2
    printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' 'edition = "2021"' \
        '[dependencies]' 'alpha = "^1.0"' '[workspace]' 'members = ["secondary"]' 'default-members = ["."]' > "$repo/Cargo.toml"
    printf '%s\n' '#[test] fn target_is_updated() { assert_eq!(alpha::version(), "1.1.0"); }' > "$repo/src/lib.rs"
    printf '%s\n' '[package]' 'name = "secondary"' 'version = "0.1.0"' 'edition = "2021"' > "$repo/secondary/Cargo.toml"
    printf '%s\n' '#[test] fn non_default_member_runs() { assert_eq!(2 + 2, 4); }' > "$repo/secondary/src/lib.rs"
    printf '%s\n' '[source.crates-io]' 'replace-with = "vendored-sources"' '[source.vendored-sources]' 'directory = "vendor"' > "$repo/.cargo/config.toml"
    printf '%s\n' '/target/' > "$repo/.gitignore"
    version=1.0.0
    printf '%s\n' '[package]' 'name = "alpha"' "version = \"$version\"" 'edition = "2021"' > "$repo/vendor/alpha-$version/Cargo.toml"
    printf 'pub fn version() -> &\x27static str { "%s" }\n' "$version" > "$repo/vendor/alpha-$version/src/lib.rs"
    printf '%s\n' '{"files":{},"package":null}' > "$repo/vendor/alpha-$version/.cargo-checksum.json"
    (cd "$repo" && cargo generate-lockfile --offline) > "$root/initial.stdout" 2> "$root/initial.stderr" || return 1
    version=1.1.0
    mkdir -p "$repo/vendor/alpha-$version/src"
    printf '%s\n' '[package]' 'name = "alpha"' "version = \"$version\"" 'edition = "2021"' > "$repo/vendor/alpha-$version/Cargo.toml"
    printf 'pub fn version() -> &\x27static str { "%s" }\n' "$version" > "$repo/vendor/alpha-$version/src/lib.rs"
    printf '%s\n' '{"files":{},"package":null}' > "$repo/vendor/alpha-$version/.cargo-checksum.json"
    evidence_git_init "$repo" || return 1
    request='{"manager":"cargo","name":"alpha","crate_name":"fixture","kind":"Normal","platform":null,"current":"1.0.0","latest":"1.1.0"}'
    rc=0; before=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Native Cargo reads the old locked registry edge'
    if python3 -I -c 'import tomllib' 2>/dev/null; then
        evidence_json_assert "$before" '.actual_version == "1.0.0" and .files == ["Cargo.toml","Cargo.lock"]' 'Cargo baseline binds the selected manifest and lockfile'
    else
        evidence_json_assert "$before" '.actual_version == "1.0.0" and .files == ["Cargo.lock"]' 'Cargo without a full TOML reader remains lock-only'
    fi
    rc=0; (cd "$repo" && cargo update -p alpha --precise 1.1.0 --offline) > "$root/update.stdout" 2> "$root/update.stderr" || rc=$?
    assert_equals 0 "$rc" 'Real Cargo updates the vendored dependency'
    rc=0; after=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Native Cargo reads the new locked registry edge'
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_equals 0 "$rc" 'Cargo manifest hashes and unchanged unrelated edges validate'
    evidence_json_assert "$result" '.actual_version == "1.1.0" and .lockfile_changed == true and .manifest_changed == false' 'Cargo receipt records the actual lock-only version change'
    rc=0; (cd "$repo" && cargo fetch --locked --offline) > "$root/fetch.stdout" 2> "$root/fetch.stderr" || rc=$?
    assert_equals 0 "$rc" 'Real Cargo fetch materializes the locked graph'
    rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
    assert_equals 0 "$rc" 'Native installed Cargo graph matches its snapshot'
    rc=0; (cd "$repo" && cargo test --workspace --locked --offline) > "$root/tests.stdout" 2> "$root/tests.stderr" || rc=$?
    assert_equals 0 "$rc" 'Compiled tests pass in root and non-default workspace member'
    assert_equals Cargo.lock "$(git -C "$repo" diff --name-only)" 'Only Cargo.lock changed through native update, installation and tests'
    printf '%s\n' "$before" > "$root/before.json"
    printf '%s\n' "$after" > "$root/after.json"
}

evidence_cargo_requirement_manifest() {
    local repo="$1" scope="$2" version="$3" variation="${4:-}" manifest="$1/Cargo.toml"
    if [[ "$scope" == member ]]; then
        printf '%s\n' '[workspace]' 'members = ["member", "secondary"]' > "$repo/Cargo.toml"
        manifest="$repo/member/Cargo.toml"
    fi
    {
        printf '%s\n' '[package]' 'name = "fixture"' 'version = "0.1.0"' 'edition = "2021"'
        if [[ "$scope" != member ]]; then
            printf '%s\n' '[workspace]' 'members = ["secondary"]'
        fi
        if [[ "$scope" == inherited ]]; then
            printf '[workspace.dependencies]\nalpha = "=%s"\n' "$version"
        fi
        case "$scope" in
            development) printf '%s\n' '[dev-dependencies]' ;;
            build) printf '%s\n' '[build-dependencies]' ;;
            target)
                if [[ "$variation" == cfg_spacing ]]; then
                    printf '%s\n' '[target."cfg( unix )".dependencies]'
                else
                    printf '%s\n' '[target."cfg(unix)".dependencies]'
                fi
                ;;
            *) printf '%s\n' '[dependencies]' ;;
        esac
        if [[ "$scope" == inherited ]]; then
            printf '%s\n' 'alpha.workspace = true'
        elif [[ "$scope" == renamed ]]; then
            printf 'selected = { package = "alpha", version = "=%s", default-features = false }\n' "$version"
        elif [[ "$variation" == cfg_spacing ]]; then
            printf '%s\n' 'alpha = ">=1.0.0, <3.0.0"'
        elif [[ "$variation" == features ]]; then
            printf 'alpha = { version = "=%s", features = ["extra"] }\n' "$version"
        elif [[ "$variation" == source ]]; then
            printf 'alpha = { version = "=%s", path = "vendor/alpha-%s" }\n' "$version" "$version"
        else
            printf 'alpha = "=%s"\n' "$version"
        fi
        if [[ "$variation" == aliases_pinned ]]; then
            printf '%s\n' 'beta_old = { package = "beta", version = "=1.0.0" }' 'beta_new = { package = "beta", version = "=2.0.0" }'
        elif [[ "$variation" == aliases ]]; then
            printf '%s\n' 'beta_old = { package = "beta", version = "^1.0" }' 'beta_new = { package = "beta", version = "^2.0" }'
        fi
        printf '%s\n' '[package.metadata.ru]' 'retained = "metadata"'
        [[ "$variation" != metadata ]] || printf '%s\n' 'unexpected = true'
    } > "$manifest"
}

evidence_cargo_requirement_fixture() {
    local repo="$1" scope="$2" version code_path="$1/src/lib.rs"
    mkdir -p "$repo/src" "$repo/secondary/src" "$repo/.cargo" "$repo/member/src" || return 1
    printf '%s\n' '[package]' 'name = "secondary"' 'version = "0.1.0"' 'edition = "2021"' > "$repo/secondary/Cargo.toml"
    printf '%s\n' '#[test] fn other_member() { assert_eq!(2 + 2, 4); }' > "$repo/secondary/src/lib.rs"
    printf '%s\n' '[source.crates-io]' 'replace-with = "vendored-sources"' '[source.vendored-sources]' 'directory = "vendor"' > "$repo/.cargo/config.toml"
    printf '%s\n' '/target/' > "$repo/.gitignore"
    for version in 1.0.0 2.0.0; do
        mkdir -p "$repo/vendor/alpha-$version/src" || return 1
        printf '[package]\nname = "alpha"\nversion = "%s"\nedition = "2021"\n[features]\nextra = []\n' "$version" > "$repo/vendor/alpha-$version/Cargo.toml"
        printf 'pub fn version() -> &\x27static str { "%s" }\n' "$version" > "$repo/vendor/alpha-$version/src/lib.rs"
        printf '%s\n' '{"files":{},"package":null}' > "$repo/vendor/alpha-$version/.cargo-checksum.json"
    done
    [[ "$scope" != member ]] || code_path="$repo/member/src/lib.rs"
    if [[ "$scope" == build ]]; then
        printf '%s\n' 'fn main() { assert_eq!(alpha::version(), "2.0.0"); }' > "$repo/build.rs"
        printf '%s\n' '#[test] fn build_was_validated() { assert_eq!(2 + 2, 4); }' > "$code_path"
    elif [[ "$scope" == renamed ]]; then
        printf '%s\n' '#[test] fn new_major() { assert_eq!(selected::version(), "2.0.0"); }' > "$code_path"
    else
        printf '%s\n' '#[test] fn new_major() { assert_eq!(alpha::version(), "2.0.0"); }' > "$code_path"
    fi
    evidence_cargo_requirement_manifest "$repo" "$scope" 1.0.0
    (cd "$repo" && cargo generate-lockfile --offline) || return 1
    evidence_git_init "$repo"
}

# Native shared Cargo fixture helpers. Imported by discovery and transaction tests.
evidence_cargo_shared_crate() {
    local repo="$1" name="$2" version="$3"
    mkdir -p "$repo/vendor/$name-$version/src" || return 1
    printf '[package]\nname = "%s"\nversion = "%s"\nedition = "2021"\n[features]\nbase = []\nextra = []\nbuild = []\n' "$name" "$version" > "$repo/vendor/$name-$version/Cargo.toml"
    printf 'pub fn version() -> &\x27static str { "%s" }\n' "$version" > "$repo/vendor/$name-$version/src/lib.rs"
    printf '%s\n' '#[cfg(feature = "base")] pub fn base() -> bool { true }' '#[cfg(feature = "extra")] pub fn extra() -> bool { true }' '#[cfg(feature = "build")] pub fn build_feature() -> bool { true }' >> "$repo/vendor/$name-$version/src/lib.rs"
    printf '%s\n' '{"files":{},"package":null}' > "$repo/vendor/$name-$version/.cargo-checksum.json"
}

evidence_cargo_shared_manifest() {
    local repo="$1" layout="$2" version="$3" variation="${4:-}" stable='=1.0.0' features='["base"]' source='' metadata=retained root_name=workspace-root
    [[ "$variation" != other-root ]] || stable='^1.0.0'
    [[ "$variation" != features ]] || features='["base", "extra"]'
    [[ "$variation" != source ]] || source=", path = \"vendor/alpha-$version\""
    [[ "$variation" != metadata ]] || metadata=changed
    [[ "$variation" != root-identity ]] || root_name=changed-root
    {
        printf '[workspace]\nresolver = "2"\nmembers = ["a", "b", "independent"]\n'
        printf '[workspace.dependencies]\nshared = { package = "alpha", version = "=%s", default-features = false, features = %s%s }\n' "$version" "$features" "$source"
        printf 'stable = { package = "beta", version = "%s" }\n' "$stable"
        printf '[workspace.metadata.ru]\nretained = "%s"\n' "$metadata"
        if [[ "$layout" == rooted ]]; then
            printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nshared.workspace = true\nstable.workspace = true\n' "$root_name"
        fi
    } > "$repo/Cargo.toml"
}

evidence_cargo_shared_files() {
    local repo="$1" layout="${2:-virtual}" member name version code_path
    mkdir -p "$repo/.cargo" "$repo/a/src" "$repo/b/src" "$repo/independent/src" || return 1
    # cargo-outdated evaluates copied manifests, so its vendored source is absolute.
    printf '[source.crates-io]\nreplace-with = "vendored-sources"\n[source.vendored-sources]\ndirectory = "%s/vendor"\n' "$repo" > "$repo/.cargo/config.toml"
    printf '/target/\n' > "$repo/.gitignore"
    for version in 0.9.0 1.0.0 2.0.0; do
        evidence_cargo_shared_crate "$repo" alpha "$version" || return 1
    done
    evidence_cargo_shared_crate "$repo" beta 1.0.0 || return 1
    printf '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nshared.workspace = true\nstable.workspace = true\n' > "$repo/a/Cargo.toml"
    printf '[package]\nname = "b"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nstable.workspace = true\n[dev-dependencies]\nshared = { workspace = true, features = ["extra"] }\n[build-dependencies]\nshared = { workspace = true, features = ["build"] }\n[target."cfg(unix)".dependencies]\nshared.workspace = true\n' > "$repo/b/Cargo.toml"
    printf '[package]\nname = "independent"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nprivate_alpha = { package = "alpha", version = "^0.9" }\nstable.workspace = true\n' > "$repo/independent/Cargo.toml"
    for member in a b independent workspace-root; do
        [[ "$member" != workspace-root || "$layout" == rooted ]] || continue
        if [[ "$member" == workspace-root ]]; then
            mkdir -p "$repo/src" || return 1
            code_path="$repo/src/lib.rs"
        else
            code_path="$repo/$member/src/lib.rs"
        fi
        if [[ "$member" == independent ]]; then
            printf 'use private_alpha as selected;\nconst INHERITED: bool = false;\n' > "$code_path"
        else
            printf 'use shared as selected;\nconst INHERITED: bool = true;\n' > "$code_path"
        fi
        printf 'const MEMBER: &str = "%s";\n' "$member" >> "$code_path"
        cat >> "$code_path" <<'RUST'
    #[test]
    fn workspace_dependency_is_installed_and_tested() {
        use std::io::Write;
        use std::process::Command;
        let expected = if INHERITED {
            std::env::var("RU_CARGO_EXPECTED").unwrap_or_else(|_| "2.0.0".into())
        } else { std::env::var("RU_CARGO_INDEPENDENT_EXPECTED").unwrap_or_else(|_| "0.9.0".into()) };
        assert_eq!(selected::version(), expected);
        assert_eq!(stable::version(), "1.0.0");
        if std::env::var("RU_CARGO_RECORD").unwrap_or_default() != "true" { return; }
        let root = std::env::var("TX_ROOT").expect("transaction evidence root");
        let started = std::fs::read_to_string(format!("{root}/ntm.state")).unwrap();
        let stopped = std::fs::read_to_string(format!("{root}/ntm.stopped")).unwrap();
        assert_eq!(started, stopped, "host tests run after the owned provider stops");
        let git = |revision| {
            let output = Command::new("git").args(["rev-parse", revision]).output().unwrap();
            assert!(output.status.success());
            String::from_utf8(output.stdout).unwrap().trim().to_string()
        };
        let head = git("HEAD");
        let tree = git("HEAD^{tree}");
        let mut trace = std::fs::OpenOptions::new().create(true).append(true)
            .open(format!("{root}/workspace-tests")).unwrap();
        writeln!(trace, "{MEMBER} {} {head} {tree}", selected::version()).unwrap();
        assert!(!(MEMBER == "b" && std::env::var("TX_MODE").unwrap_or_default() == "cargo-workspace-sibling-failure"),
            "a failing sibling must prevent publication");
        let mut tested = std::fs::OpenOptions::new().create(true).append(true)
            .open(format!("{root}/tested")).unwrap();
        writeln!(tested, "{head} {tree}").unwrap();
    }
RUST
        if [[ "$member" == b ]]; then
            printf '%s\n' '#[test] fn inherited_development_features() { assert!(shared::base()); assert!(shared::extra()); }' >> "$code_path"
        elif [[ "$member" != independent ]]; then
            printf '%s\n' '#[test] fn inherited_normal_features() { assert!(shared::base()); }' >> "$code_path"
        fi
    done
    cat > "$repo/b/build.rs" <<'RUST'
    fn main() {
        println!("cargo:rerun-if-env-changed=RU_CARGO_EXPECTED");
        let expected = std::env::var("RU_CARGO_EXPECTED").unwrap_or_else(|_| "2.0.0".into());
        assert_eq!(shared::version(), expected);
        assert!(shared::base());
        assert!(shared::build_feature());
    }
RUST
    evidence_cargo_shared_manifest "$repo" "$layout" 1.0.0
    (cd "$repo" && cargo generate-lockfile --offline) || return 1
    # Keep the independent alias locked to 0.9.0 while a native patch update is available.
    evidence_cargo_shared_crate "$repo" alpha 0.9.1 || return 1
}

evidence_cargo_shared_secondary_owner() {
    local repo="$1"
    printf '\n[workspace.dependencies.private_alpha]\npackage = "alpha"\nversion = "=1.0.0"\n' >> "$repo/Cargo.toml"
    printf '[package]\nname = "independent"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nprivate_alpha.workspace = true\nstable.workspace = true\n' > "$repo/independent/Cargo.toml"
}

evidence_cargo_shared_request() {
    local layout="${1:-virtual}"
    jq -cn --arg layout "$layout" '{manager:"cargo",name:"alpha",current:"1.0.0",latest:"2.0.0",crate_name:"a",kind:"Normal",platform:null,workspace:true,workspace_key:"shared",workspace_members:(
      [{crate_name:"a",manifest_path:"a/Cargo.toml",key:"shared",kind:null,platform:null},
       {crate_name:"b",manifest_path:"b/Cargo.toml",key:"shared",kind:"build",platform:null},
       {crate_name:"b",manifest_path:"b/Cargo.toml",key:"shared",kind:"dev",platform:null},
       {crate_name:"b",manifest_path:"b/Cargo.toml",key:"shared",kind:null,platform:"cfg(unix)"}] +
      (if $layout=="rooted" then [{crate_name:"workspace-root",manifest_path:"Cargo.toml",key:"shared",kind:null,platform:null}] else [] end)
      | sort_by([.crate_name,.key,(.kind//"normal"),(.platform//"")]))}'
}
# End native shared Cargo fixture helpers.

test_dep_evidence_cargo_shared_workspaces() {
    if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native Cargo and Python 3.11+ are required for shared workspace evidence'
        return 0
    fi
    local root repo layout request before after result rc before_head work candidate tests expected
    local failures_before=$TF_ASSERTIONS_FAILED CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS=2 CARGO_NET_OFFLINE=true RU_CARGO_RECORD=false RU_CARGO_INDEPENDENT_EXPECTED
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-cargo-shared-evidence.XXXXXX") || return 1
    export CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS CARGO_NET_OFFLINE RU_CARGO_RECORD RU_CARGO_INDEPENDENT_EXPECTED
    printf 'Retained native shared Cargo evidence fixtures: %s\n' "$root" >&2
    for layout in virtual rooted split; do
        repo="$root/$layout"; CARGO_HOME="$root/$layout-home"; CARGO_TARGET_DIR="$root/$layout-build"
        RU_CARGO_INDEPENDENT_EXPECTED=0.9.0
        evidence_cargo_shared_files "$repo" "$layout" || return 1
        if [[ "$layout" == split ]]; then
            RU_CARGO_INDEPENDENT_EXPECTED=1.0.0
            evidence_cargo_shared_secondary_owner "$repo" || return 1
            (cd "$repo" && cargo generate-lockfile --offline) || return 1
        fi
        evidence_git_init "$repo" || return 1
        request=$(evidence_cargo_shared_request "$layout") || return 1
        before=$(dep_update_snapshot "$repo" "$request") || return 1
        expected=4; [[ "$layout" != rooted ]] || expected=5
        evidence_json_assert "$before" '.dependency_scope=="cargo-workspace" and .workspace==true and .workspace_key=="shared" and .files==["Cargo.toml","Cargo.lock"] and .target_requirements=={cargo:"=1.0.0"}' \
            "$layout binds one tracked root requirement to the shared Cargo scope"
        assert_equals "$expected" "$(jq '.dependency_keys|length' <<< "$before")" "$layout freezes every inherited member, alias, kind and platform edge"
        assert_success 'An independent declaration of the same package keeps separate locked-version evidence' \
            jq -e --arg expected "$RU_CARGO_INDEPENDENT_EXPECTED" '([.direct_versions[] | select(.requirement.rename=="private_alpha") | .resolved[0].version])==[$expected]' <<< "$before"
        before_head=$(git -C "$repo" rev-parse HEAD) || return 1
        evidence_cargo_shared_manifest "$repo" "$layout" 2.0.0
        if [[ "$layout" == split ]]; then
            evidence_cargo_shared_secondary_owner "$repo" || return 1
            (cd "$repo" && cargo update --offline) || return 1
        else
            (cd "$repo" && cargo update -p alpha@1.0.0 --precise 2.0.0 --offline) || return 1
        fi
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
        assert_equals 0 "$rc" "$layout accepts one native requirement update across every inherited consumer"
        evidence_json_assert "$result" '.actual_version=="2.0.0" and .manifest_changed and .lockfile_changed and .requirements_before.cargo=="=1.0.0" and .requirements_after.cargo=="=2.0.0"' \
            'The shared receipt records the real requirement and locked major-version transition'
        evidence_json_assert "$after" '. as $s | all(.dependency_keys[]; $s.direct_versions[.].resolved | length==1 and .[0].version=="2.0.0")' \
            'Every bound native consumer resolves the requested package version'
        assert_success 'A different direct declaration or shared root key cannot move with the selected root key' \
            jq -e --arg expected "$RU_CARGO_INDEPENDENT_EXPECTED" '([.direct_versions[] | select(.requirement.rename=="private_alpha") | .resolved[0].version])==[$expected]' <<< "$after"
        assert_equals $'Cargo.lock\nCargo.toml' "$(git -C "$repo" diff --name-only | sort)" 'The coordinated update changes only its root declaration and native lock'
        git -C "$repo" add Cargo.toml Cargo.lock && git -C "$repo" commit -qm 'Proposed shared Cargo requirement update' || return 1
        work=$(jq -cn --arg before "$before_head" --arg after "$(git -C "$repo" rev-parse HEAD)" --arg tree "$(git -C "$repo" rev-parse 'HEAD^{tree}')" \
            '{before_head:$before,after_head:$after,after_tree:$tree,before_ref:"refs/heads/main",after_ref:"refs/heads/main",requested_content:[],requested_content_policy:"edit",requested_tree:null}') || return 1
        mkdir -p "$root/$layout-verification" "$root/$layout-tests" || return 1
        candidate=$(prepare_dep_update_candidate "$repo" "$request" "$before" "$work" "$root/$layout-verification") || return 1
        assert_equals "$before_head" "$(git -C "$repo" rev-parse HEAD^)" 'The retained candidate has exactly the pre-update baseline parent'
        assert_equals "$(git -C "$repo" rev-parse HEAD)" "$(jq -r '.verified_head' <<< "$candidate")" 'Shared graph evidence identifies the normalized candidate commit'
        (cd "$repo" && cargo fetch --locked --offline) || return 1
        result=$(dep_update_verify_installed "$repo" "$request" "$after") || return 1
        evidence_json_assert "$result" '.installed and .actual_version=="2.0.0"' 'Native materialized Cargo resolution matches the coordinated request'
        work=$(jq -c --arg head "$(git -C "$repo" rev-parse HEAD)" '.after_head=$head' <<< "$work") || return 1
        rc=0; tests=$(verify_ai_session_tests "$repo" 'cargo test --workspace --locked --offline' 120 "$root/$layout-tests" "$work") || rc=$?
        assert_equals 0 "$rc" "$layout compiles and runs every actual workspace member against the retained candidate"
        evidence_json_assert "$tests" '.status=="success" and .ran and .ok and .work_unchanged and .verified_head!=null' \
            'The native whole-workspace test receipt binds the exact unchanged commit'
        printf '%s\n' "$before" > "$root/$layout-before.json"
        printf '%s\n' "$candidate" > "$root/$layout-candidate.json"
        printf '%s\n' "$tests" > "$root/$layout-tests.json"
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_evidence_cargo_shared_boundaries() {
    if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native Cargo and Python 3.11+ are required for shared workspace refusals'
        return 0
    fi
    local root repo variation layout request before after result rc manifest bad_request
    local failures_before=$TF_ASSERTIONS_FAILED CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS=2 CARGO_NET_OFFLINE=true
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-cargo-shared-boundaries.XXXXXX") || return 1
    CARGO_HOME="$root/cargo-home"; CARGO_TARGET_DIR="$root/build"
    export CARGO_HOME CARGO_TARGET_DIR CARGO_BUILD_JOBS CARGO_NET_OFFLINE
    printf 'Retained native shared Cargo refusal fixtures: %s\n' "$root" >&2
    request=$(evidence_cargo_shared_request virtual) || return 1
    for variation in metadata features other-root root-identity member-bytes member-identity source independent-declaration independent-resolution; do
        repo="$root/$variation"
        layout=virtual; [[ "$variation" != root-identity ]] || layout=rooted
        request=$(evidence_cargo_shared_request "$layout") || return 1
        evidence_cargo_shared_files "$repo" "$layout" || return 1
        evidence_git_init "$repo" || return 1
        before=$(dep_update_snapshot "$repo" "$request") || return 1
        evidence_cargo_shared_manifest "$repo" "$layout" 2.0.0 "$variation"
        case "$variation" in
            member-bytes) printf '\n# Unrelated member text remains protected\n' >> "$repo/b/Cargo.toml" ;;
            member-identity)
                manifest=$(cat "$repo/b/Cargo.toml") || return 1
                printf '%s\n' "${manifest/name = \"b\"/name = \"changed-b\"}" > "$repo/b/Cargo.toml" ;;
            independent-declaration)
                manifest=$(cat "$repo/independent/Cargo.toml") || return 1
                printf '%s\n' "${manifest/\"^0.9\"/\"=0.9.0\"}" > "$repo/independent/Cargo.toml" ;;
        esac
        (cd "$repo" && cargo update -p alpha@1.0.0 --precise 2.0.0 --offline) || return 1
        if [[ "$variation" == independent-resolution ]]; then
            (cd "$repo" && cargo update -p alpha@0.9.0 --precise 0.9.1 --offline) || return 1
        fi
        rc=0; after=$(dep_update_snapshot "$repo" "$request") || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
        else
            result=$after
        fi
        assert_not_equals 0 "$rc" "$variation cannot accompany an otherwise valid shared requirement update"
        evidence_json_assert "$result" '(.status=="failed" and .error_code=="unexpected_dependency_change") or (.status=="unverified" and .error_code=="unsupported_update")' \
            "$variation retains an explicit scope or unrelated-change refusal"
        printf '%s\n' "$result" > "$root/$variation-refusal.json"
    done
    repo="$root/bindings"
    request=$(evidence_cargo_shared_request virtual) || return 1
    evidence_cargo_shared_files "$repo" virtual || return 1
    evidence_git_init "$repo" || return 1
    for variation in omitted-owner wrong-alias wrong-member duplicate-owner inactive-optional; do
        bad_request=$request
        case "$variation" in
            omitted-owner) bad_request=$(jq -c '.workspace_members |= map(select(.kind!="dev"))' <<< "$request") ;;
            wrong-alias) bad_request=$(jq -c '.workspace_members[0].key="alpha"' <<< "$request") ;;
            wrong-member) bad_request=$(jq -c '.workspace_members[0].manifest_path="b/Cargo.toml"' <<< "$request") ;;
            duplicate-owner) bad_request=$(jq -c '.workspace_members += [.workspace_members[0]]' <<< "$request") ;;
            inactive-optional)
                printf '[package]\nname = "a"\nversion = "0.1.0"\nedition = "2021"\n[dependencies]\nshared = { workspace = true, optional = true }\nstable.workspace = true\n' > "$repo/a/Cargo.toml" ;;
        esac
        rc=0; result=$(dep_update_snapshot "$repo" "$bad_request") || rc=$?
        assert_not_equals 0 "$rc" "$variation cannot supply a complete native owner binding"
        evidence_json_assert "$result" '.status=="unverified" and .error_code=="unsupported_update"' \
            "$variation is rejected before a partial shared update can be authorized"
    done
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_evidence_cargo_requirement_updates() {
    if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native Cargo and Python 3.11+ are required for manifest requirement updates'
        return 0
    fi
    local root repo scope kind platform manifest request before after result rc before_head work candidate tests
    root=$(mktemp -d /tmp/ru-cargo-requirements.XXXXXX) || return 1
    printf 'Retained native Cargo requirement fixtures: %s\n' "$root" >&2
    for scope in normal member renamed development build target; do
        repo="$root/$scope"
        evidence_cargo_requirement_fixture "$repo" "$scope" || return 1
        kind=Normal; platform=null; manifest=Cargo.toml
        case "$scope" in
            member) manifest=member/Cargo.toml ;;
            development) kind=Development ;;
            build) kind=Build ;;
            target) platform='"cfg(unix)"' ;;
        esac
        request=$(jq -cn --arg kind "$kind" --argjson platform "$platform" \
            '{manager:"cargo",name:"alpha",crate_name:"fixture",kind:$kind,platform:$platform,current:"1.0.0",latest:"2.0.0"}') || return 1
        before=$(dep_update_snapshot "$repo" "$request") || return 1
        assert_equals "$manifest" "$(run_with_input "$before" jq -r '.manifest_path')" "$scope request selects the actual member manifest"
        before_head=$(git -C "$repo" rev-parse HEAD) || return 1
        evidence_cargo_requirement_manifest "$repo" "$scope" 2.0.0
        (cd "$repo" && cargo update -p alpha --precise 2.0.0 --offline) || return 1
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
        assert_equals 0 "$rc" "$scope native manifest and locked major update is accepted"
        evidence_json_assert "$result" '.actual_version=="2.0.0" and .manifest_changed and .lockfile_changed and .requirements_before.cargo=="=1.0.0" and .requirements_after.cargo=="=2.0.0"' "$scope receipt records the verified requirement and resolved version changes"
        git -C "$repo" add "$manifest" Cargo.lock && git -C "$repo" commit -qm 'candidate requirement update' || return 1
        work=$(jq -cn --arg before "$before_head" --arg after "$(git -C "$repo" rev-parse HEAD)" --arg tree "$(git -C "$repo" rev-parse 'HEAD^{tree}')" \
            '{before_head:$before,after_head:$after,after_tree:$tree,before_ref:"refs/heads/main",after_ref:"refs/heads/main",requested_content:[],requested_content_policy:"edit",requested_tree:null}') || return 1
        mkdir -p "$root/$scope-verification" "$root/$scope-tests" || return 1
        rc=0; candidate=$(prepare_dep_update_candidate "$repo" "$request" "$before" "$work" "$root/$scope-verification") || rc=$?
        assert_equals 0 "$rc" "$scope host accepts only the verified manifest and lockfile candidate"
        assert_equals "$before_head" "$(git -C "$repo" rev-parse HEAD^)" "$scope host-created commit has the original baseline as its parent"
        assert_equals "$(git -C "$repo" rev-parse HEAD)" "$(run_with_input "$candidate" jq -r '.verified_head')" "$scope receipt identifies the retained commit"
        (cd "$repo" && cargo fetch --locked --offline) || return 1
        result=$(dep_update_verify_installed "$repo" "$request" "$after") || return 1
        evidence_json_assert "$result" '.installed and .actual_version=="2.0.0"' "$scope installed graph matches the requested package"
        work=$(run_with_input "$work" jq -c --arg head "$(git -C "$repo" rev-parse HEAD)" '.after_head=$head') || return 1
        rc=0; tests=$(verify_ai_session_tests "$repo" 'cargo test --workspace --locked --offline' 60 "$root/$scope-tests" "$work") || rc=$?
        assert_equals 0 "$rc" "$scope real compiled workspace tests pass for the retained candidate"
        evidence_json_assert "$tests" '.status=="success" and .ran and .ok and .work_unchanged and .verified_head!=null' "$scope test receipt is bound to the exact unchanged commit"
        printf '%s\n' "$before" > "$root/$scope-before.json"
        printf '%s\n' "$candidate" > "$root/$scope-candidate.json"
    done
}

test_dep_evidence_cargo_requirement_boundaries() {
    if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native Cargo and Python 3.11+ are required for manifest refusal evidence'
        return 0
    fi
    local root repo request before after result rc variation
    root=$(mktemp -d /tmp/ru-cargo-boundaries.XXXXXX) || return 1
    repo="$root/project"
    evidence_cargo_requirement_fixture "$repo" normal || return 1
    request='{"manager":"cargo","name":"alpha","crate_name":"fixture","kind":"Normal","platform":null,"current":"1.0.0","latest":"2.0.0"}'
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    for variation in metadata features; do
        evidence_cargo_requirement_manifest "$repo" normal 2.0.0 "$variation"
        (cd "$repo" && cargo update -p alpha --precise 2.0.0 --offline) || return 1
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
        assert_not_equals 0 "$rc" "A version update cannot change unrelated $variation"
        evidence_json_assert "$result" '.error_code=="unexpected_dependency_change"' "The $variation change has an explicit refusal"
    done
    evidence_cargo_requirement_manifest "$repo" normal 2.0.0
    (cd "$repo" && cargo update -p alpha --precise 2.0.0 --offline) || return 1
    printf '\n# Preserve peer manifest bytes\n' >> "$repo/secondary/Cargo.toml"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Unrelated workspace manifest bytes remain protected'
    evidence_cargo_requirement_manifest "$repo" normal 2.0.0 source
    (cd "$repo" && cargo generate-lockfile --offline) || return 1
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Replacing the selected registry dependency with a local path is refused'
    evidence_json_assert "$result" '.status=="unverified"' 'A changed source cannot become verified resolution evidence'

    repo="$root/inherited"
    evidence_cargo_requirement_fixture "$repo" inherited || return 1
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    evidence_json_assert "$before" '.files==["Cargo.lock"]' 'Inherited requirements retain the existing lock-only boundary'
    evidence_cargo_requirement_manifest "$repo" inherited 2.0.0
    (cd "$repo" && cargo update -p alpha --precise 2.0.0 --offline) || return 1
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'A shared workspace requirement cannot be rewritten by a single-edge update'
    evidence_json_assert "$result" '.error_code=="unexpected_dependency_change"' 'Shared requirement edits remain an explicit refusal'
}

test_dep_evidence_cargo_alias_edges() {
    if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native Cargo and Python 3.11+ are required for aliased dependency evidence'
        return 0
    fi
    local root repo version request before after result rc alias
    root=$(mktemp -d /tmp/ru-cargo-alias-edges.XXXXXX) || return 1
    repo="$root/project"
    printf 'Retained native Cargo alias fixture: %s\n' "$root" >&2
    evidence_cargo_requirement_fixture "$repo" normal || return 1
    for version in 1.0.0 1.1.0 2.0.0 2.1.0; do
        mkdir -p "$repo/vendor/beta-$version/src" || return 1
        printf '[package]\nname = "beta"\nversion = "%s"\nedition = "2021"\n' "$version" > "$repo/vendor/beta-$version/Cargo.toml"
        printf 'pub fn version() -> &\x27static str { "%s" }\n' "$version" > "$repo/vendor/beta-$version/src/lib.rs"
        printf '%s\n' '{"files":{},"package":null}' > "$repo/vendor/beta-$version/.cargo-checksum.json"
    done
    evidence_cargo_requirement_manifest "$repo" normal 1.0.0 aliases_pinned
    (cd "$repo" && cargo generate-lockfile --offline) || return 1
    evidence_cargo_requirement_manifest "$repo" normal 1.0.0 aliases
    git -C "$repo" add . && git -C "$repo" commit -qm 'independent aliases baseline' || return 1
    request='{"manager":"cargo","name":"alpha","crate_name":"fixture","kind":"Normal","platform":null,"current":"1.0.0","latest":"2.0.0"}'
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    evidence_json_assert "$before" '([.direct_versions[] | select(.requirement.name=="beta")] | length)==2' 'Both aliases of one unrelated Cargo package have independent evidence'
    evidence_json_assert "$before" '([.direct_versions[] | select(.requirement.name=="beta") | {key:.requirement.rename,value:.resolved[0].version}] | from_entries)=={"beta_old":"1.0.0","beta_new":"2.0.0"}' 'Alias identities bind their distinct native locked versions'
    evidence_cargo_requirement_manifest "$repo" normal 2.0.0 aliases
    (cd "$repo" && cargo update -p alpha --precise 2.0.0 --offline) || return 1
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_equals 0 "$rc" 'A target update preserves both unrelated alias resolutions'
    cp "$repo/Cargo.lock" "$root/target-only.Cargo.lock" || return 1
    for alias in old new; do
        cp "$root/target-only.Cargo.lock" "$repo/Cargo.lock" || return 1
        if [[ "$alias" == old ]]; then
            (cd "$repo" && cargo update -p beta@1.0.0 --precise 1.1.0 --offline) || return 1
        else
            (cd "$repo" && cargo update -p beta@2.0.0 --precise 2.1.0 --offline) || return 1
        fi
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
        assert_not_equals 0 "$rc" "A target update cannot also change the beta_$alias alias resolution"
        evidence_json_assert "$result" '.error_code=="unexpected_dependency_change"' "The beta_$alias resolution drift has an explicit refusal"
    done
    printf '%s\n' "$before" > "$root/before.json"
}

test_dep_evidence_cargo_normalized_cfg() {
    if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null || ! python3 -I -c 'import tomllib' 2>/dev/null; then
        skip_test 'Native Cargo and Python 3.11+ are required for normalized target evidence'
        return 0
    fi
    local root repo request native before after result rc
    root=$(mktemp -d /tmp/ru-cargo-normalized-cfg.XXXXXX) || return 1
    repo="$root/project"
    printf 'Retained native Cargo target spelling fixture: %s\n' "$root" >&2
    evidence_cargo_requirement_fixture "$repo" target || return 1
    evidence_cargo_requirement_manifest "$repo" target 1.0.0 cfg_spacing
    git -C "$repo" add Cargo.toml Cargo.lock && git -C "$repo" commit -qm 'noncanonical cfg baseline' || return 1
    request='{"manager":"cargo","name":"alpha","crate_name":"fixture","kind":"Normal","platform":"cfg(unix)","current":"1.0.0","latest":"2.0.0"}'
    native=$(cd "$repo" && cargo metadata --format-version=1 --locked --offline) || return 1
    evidence_json_assert "$native" '[.packages[] | select(.name=="fixture") | .dependencies[] | select(.name=="alpha") | .target]==["cfg(unix)"]' 'Native Cargo normalizes the manifest target expression spelling'
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    evidence_json_assert "$before" '.actual_version=="1.0.0" and .files==["Cargo.lock"] and (.stable_manifest["Cargo.toml"] | type)=="string"' 'An unbound target spelling retains lock-only evidence and complete manifest hashes'
    (cd "$repo" && cargo update -p alpha --precise 2.0.0 --offline) || return 1
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_equals 0 "$rc" 'Existing lock-only updates still work for normalized target declarations'
    evidence_json_assert "$result" '.status=="success" and .actual_version=="2.0.0" and .manifest_changed==false and .lockfile_changed==true' 'Fallback receipt records a real locked update without a manifest change'
    assert_equals Cargo.lock "$(git -C "$repo" diff --name-only)" 'The normalized target update changes only Cargo.lock'
    printf '\n# A fallback must preserve these bytes too\n' >> "$repo/Cargo.toml"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Lock-only fallback cannot authorize any manifest rewrite'
    evidence_json_assert "$result" '.error_code=="unexpected_dependency_change"' 'Fallback manifest drift has an explicit refusal'
    printf '%s\n' "$before" > "$root/before.json"
}

test_dep_evidence_cargo_patched_registry() {
    if ! command -v cargo >/dev/null || ! command -v rustc >/dev/null; then
        skip_test 'Native Cargo is required for patched registry evidence'
        return 0
    fi
    local root repo patched request native result rc
    root=$(mktemp -d /tmp/ru-cargo-patched-registry.XXXXXX) || return 1
    repo="$root/project"; patched="$root/patched-alpha"
    printf 'Retained native Cargo patched-source fixture: %s\n' "$root" >&2
    evidence_cargo_requirement_fixture "$repo" normal || return 1
    mkdir -p "$patched/src" || return 1
    printf '%s\n' '[package]' 'name = "alpha"' 'version = "1.0.0"' 'edition = "2021"' > "$patched/Cargo.toml"
    printf 'pub fn version() -> &\x27static str { "1.0.0" }\n' > "$patched/src/lib.rs"
    printf '\n[patch.crates-io]\nalpha = { path = "../patched-alpha" }\n' >> "$repo/Cargo.toml"
    (cd "$repo" && cargo generate-lockfile --offline) || return 1
    git -C "$repo" add Cargo.toml Cargo.lock && git -C "$repo" commit -qm 'external patch baseline' || return 1
    native=$(cd "$repo" && cargo metadata --format-version=1 --locked --offline) || return 1
    evidence_json_assert "$native" 'any(.packages[] | select(.name=="fixture") | .dependencies[]; .name=="alpha" and (.source | startswith("registry+"))) and any(.packages[]; .name=="alpha" and .source==null)' 'Native metadata distinguishes a registry declaration from its external path resolution'
    request='{"manager":"cargo","name":"alpha","crate_name":"fixture","kind":"Normal","platform":null,"current":"1.0.0","latest":"2.0.0"}'
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'An external path patch cannot become verified registry dependency evidence'
    evidence_json_assert "$result" '.status=="unverified" and .error_code=="unsupported_update"' 'Patched registry resolution has an explicit unsupported refusal'
    assert_equals '' "$(git -C "$repo" status --porcelain)" 'Refused native source inspection leaves the tracked project unchanged'
}

test_dep_evidence_controlled_composer_go() {
    local root repo request before after result rc sum version
    local EVIDENCE_COMPOSER_FAIL=false EVIDENCE_GO_MANIFEST EVIDENCE_GO_GRAPH
    root=$(mktemp -d /tmp/ru-dep-evidence-controls.XXXXXX) || return 1
    printf 'Retained controlled Composer/Go adapter fixtures: %s\n' "$root" >&2
    repo="$root/composer"; mkdir "$repo" || return 1
    composer() { [[ "$EVIDENCE_COMPOSER_FAIL" == false && "$*" == *validate* ]]; }
    printf '%s\n' '{"name":"fixture/project","require":{"acme/lib":"^1.0"},"scripts":{"test":"php test.php"}}' > "$repo/composer.json"
    printf '%s\n' '{"content-hash":"old","packages":[{"name":"acme/lib","version":"1.0.0","type":"library"}],"packages-dev":[]}' > "$repo/composer.lock"
    evidence_git_init "$repo" || return 1
    request='{"manager":"composer","name":"acme/lib","current":"1.0.0","latest":"1.1.0"}'
    rc=0; before=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Controlled Composer validator permits a consistent baseline'
    printf '%s\n' '{"content-hash":"new","packages":[{"name":"acme/lib","version":"1.1.0","type":"library"}],"packages-dev":[]}' > "$repo/composer.lock"
    rc=0; after=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Controlled Composer snapshot reads the changed locked version'
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_equals 0 "$rc" 'Composer evidence accepts the requested direct package update'
    mkdir -p "$repo/vendor/composer" "$repo/vendor/acme/lib"
    printf '%s\n' '{"packages":[{"name":"acme/lib","version":"1.1.0"}]}' > "$repo/vendor/composer/installed.json"
    printf '%s\n' '{"name":"acme/lib"}' > "$repo/vendor/acme/lib/composer.json"
    rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
    assert_equals 0 "$rc" 'Composer installed metadata and physical manifest identify the target'
    printf '%s\n' '{"name":"wrong/package"}' > "$repo/vendor/acme/lib/composer.json"
    rc=0; result=$(dep_update_verify_installed "$repo" "$request" "$after") || rc=$?
    assert_not_equals 0 "$rc" 'Wrong physical Composer package cannot masquerade as the locked target'
    EVIDENCE_COMPOSER_FAIL=true
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Composer native validator refusal is not ignored'
    evidence_json_assert "$result" '.error_code == "manager_validation_failed"' 'Composer command failure remains typed unverified'
    unset -f composer

    repo="$root/go"; mkdir "$repo" || return 1
    EVIDENCE_GO_MANIFEST="$root/go-manifest.json"
    EVIDENCE_GO_GRAPH="$root/go-graph.json"
    go() {
        case "$1:${2:-}" in
            env:GOWORK) printf '%s\n' "${GOWORK:-}" ;;
            mod:edit) cat "$EVIDENCE_GO_MANIFEST" ;;
            mod:verify) return 0 ;;
            list:-mod=readonly) cat "$EVIDENCE_GO_GRAPH" ;;
            *) return 1 ;;
        esac
    }
    sum=$(printf '%043d' 0 | tr 0 A)
    version=v1.0.0
    printf 'module example.test/root\n\ngo 1.20\n\nrequire example.test/lib %s\n' "$version" > "$repo/go.mod"
    printf 'example.test/lib %s h1:%s=\nexample.test/lib %s/go.mod h1:%s=\n' "$version" "$sum" "$version" "$sum" > "$repo/go.sum"
    jq -cn --arg version "$version" '{Module:{Path:"example.test/root"},Go:"1.20",Require:[{Path:"example.test/lib",Version:$version,Indirect:false}]}' > "$EVIDENCE_GO_MANIFEST"
    jq -cn --arg version "$version" '{Path:"example.test/root",Main:true},{Path:"example.test/lib",Version:$version}' > "$EVIDENCE_GO_GRAPH"
    evidence_git_init "$repo" || return 1
    request='{"manager":"go","name":"example.test/lib","current":"v1.0.0","latest":"v1.1.0"}'
    rc=0; before=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Controlled Go graph and checksums establish the old direct version'
    version=v1.1.0
    printf 'module example.test/root\n\ngo 1.20\n\nrequire example.test/lib %s\n' "$version" > "$repo/go.mod"
    printf 'example.test/lib %s h1:%s=\nexample.test/lib %s/go.mod h1:%s=\n' "$version" "$sum" "$version" "$sum" > "$repo/go.sum"
    jq -cn --arg version "$version" '{Module:{Path:"example.test/root"},Go:"1.20",Require:[{Path:"example.test/lib",Version:$version,Indirect:false}]}' > "$EVIDENCE_GO_MANIFEST"
    jq -cn --arg version "$version" '{Path:"example.test/root",Main:true},{Path:"example.test/lib",Version:$version}' > "$EVIDENCE_GO_GRAPH"
    rc=0; after=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Controlled Go graph and checksums establish the new direct version'
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_equals 0 "$rc" 'Go evidence verifies actual manifest and checksum changes'
    evidence_json_assert "$result" '.actual_version == "v1.1.0" and .manifest_changed == true and .lockfile_changed == false and .checksum_files_changed == true and .transitive_lock == false' 'Go receipt records the updated version and checksum evidence without inventing a lockfile'
    printf 'example.test/lib %s h1:%s=\n' "$version" "$sum" > "$repo/go.sum"
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Missing target go.mod checksum is not accepted'
    printf 'example.test/lib %s h1:%s=\nexample.test/lib %s/go.mod h1:%s=\n' "$version" "$sum" "$version" "$sum" > "$repo/go.sum"
    printf 'go 1.20\nuse .\n' > "$repo/go.work"
    rc=0; result=$(GOWORK=off dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'GOWORK=off cannot hide a physical Go workspace'
    evidence_json_assert "$result" '.status == "unverified" and .error_code == "unsupported_update"' 'Unsupported Go workspace remains an explicit refusal'
    unset -f go
}

test_dep_evidence_native_go_workspace_checksums() {
    if ! command -v python3 >/dev/null 2>&1 || ! command -v go >/dev/null 2>&1 ||
       [[ "$(GOTOOLCHAIN=local go version 2>/dev/null)" != 'go version go1.'* ]]; then
        skip_test 'Native Go and Python are required for the workspace checksum fixture'
        return 0
    fi
    local root repo member request inputs before warm result rc archive_sum
    local failures_before=$TF_ASSERTIONS_FAILED
    root=$(mktemp -d /tmp/ru-go-workspace-checksums.XXXXXX) || return 1
    repo="$root/project"
    mkdir -p "$repo/a" "$repo/b" "$root/evidence" || return 1
    printf 'Retained native Go workspace checksum fixture: %s\n' "$root" >&2
    python3 -I - "$root/proxy" <<'PY'
from pathlib import Path
import json
import sys
import zipfile

module, version = "example.test/dep", "v1.0.0"
directory = Path(sys.argv[1]) / module / "@v"
directory.mkdir(parents=True)
manifest = "module " + module + "\n\ngo 1.20\n"
(directory / "list").write_text(version + "\n")
(directory / (version + ".mod")).write_text(manifest)
(directory / (version + ".info")).write_text(json.dumps({
    "Version": version, "Time": "2024-01-01T00:00:00Z"
}))
with zipfile.ZipFile(directory / (version + ".zip"), "w") as archive:
    archive.writestr(module + "@" + version + "/go.mod", manifest)
    archive.writestr(module + "@" + version + "/dep.go", "package dep\n")
PY
    [[ "$?" -eq 0 ]] || return 1
    local GOENV=off GOTOOLCHAIN=local GOFLAGS='' GO111MODULE=on GOSUMDB=off
    local GOPROXY="file://$root/proxy" GOMODCACHE="$root/populated-cache" GOCACHE="$root/build-cache"
    local GOWORK="$repo/go.work" artifact_dir="$root/evidence"
    export GOENV GOTOOLCHAIN GOFLAGS GO111MODULE GOSUMDB GOPROXY GOMODCACHE GOCACHE GOWORK
    printf 'go 1.20\nuse (\n ./a\n ./b\n)\n' > "$repo/go.work"
    for member in a b; do
        printf 'module example.test/%s\n\ngo 1.20\nrequire example.test/dep v1.0.0\n' "$member" > "$repo/$member/go.mod"
        (cd "$repo/$member" && GOWORK=off go mod download example.test/dep@v1.0.0) || return 1
    done
    evidence_git_init "$repo" || return 1
    cp "$repo/a/go.sum" "$root/source-checksums" || return 1
    request='{"manager":"go","name":"example.test/dep","current":"v1.0.0","latest":"v1.1.0","workspace":true,"projects":["a","b"]}'

    # Discovery fills metadata without necessarily caching an archive. Native
    # downloads must match source checksums captured before any private writes.
    GOMODCACHE="$root/metadata-only-cache"
    (cd "$repo" && go list -mod=readonly -m -json all) > "$root/metadata.json" || return 1
    assert_file_not_exists "$GOMODCACHE/cache/download/example.test/dep/@v/v1.0.0.zip" 'The snapshot starts without a cached target archive'
    inputs=$(dep_update_go_workspace_inputs "$repo") || return 1
    evidence_json_assert "$inputs" '.file_hashes["go.work.sum"] == null' 'An absent workspace checksum file remains an explicit input'
    rc=0; before=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'Native workspace snapshot fetches and verifies an uncached target archive'
    evidence_json_assert "$before" '.status=="success" and .actual_version=="v1.0.0" and .target_requirements=={"a":"v1.0.0","b":"v1.0.0"} and (.resolution.sums | length)==2' 'Identical checksum tuples from separate members agree and are deduplicated'
    assert_file_exists "$GOMODCACHE/cache/download/example.test/dep/@v/v1.0.0.zip" 'The configured file proxy supplies the missing archive'
    assert_equals "$inputs" "$(dep_update_go_workspace_inputs "$repo")" 'Archive verification preserves all source files and absent checksums'
    rc=0; warm=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_equals 0 "$rc" 'The same native snapshot also succeeds with a populated archive cache'
    assert_equals "$before" "$warm" 'Evidence is identical before and after archive cache population'

    archive_sum=$(printf '%043d' 0 | tr 0 A)
    printf 'example.test/dep v1.0.0 h1:%s=\n' "$archive_sum" >> "$repo/b/go.sum"
    inputs=$(dep_update_go_workspace_inputs "$repo") || return 1
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Conflicting source checksum tuples cannot authorize a workspace snapshot'
    evidence_json_assert "$result" '.status=="unverified" and .error_code=="manager_validation_failed"' 'A checksum conflict returns the native-validation refusal'
    assert_equals "$inputs" "$(dep_update_go_workspace_inputs "$repo")" 'Refusing conflicting checksums leaves source evidence unchanged'

    awk '$2 != "v1.0.0"' "$root/source-checksums" > "$root/missing-archive-checksum"
    for member in a b; do
        cp "$root/missing-archive-checksum" "$repo/$member/go.sum" || return 1
    done
    inputs=$(dep_update_go_workspace_inputs "$repo") || return 1
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'A cached archive cannot replace missing source checksum evidence'
    evidence_json_assert "$result" '.status=="unverified" and .error_code=="unsupported_update"' 'Missing source archive proof remains an explicit unsupported outcome'
    assert_equals "$inputs" "$(dep_update_go_workspace_inputs "$repo")" 'Native checksums generated in private copies never modify the source'
    printf '%s\n' "$before" > "$root/verified-snapshot.json"
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

test_dep_evidence_python_pins() {
    local root repo before after result request rc bad
    root=$(mktemp -d /tmp/ru-python-pins.XXXXXX) || return 1
    repo="$root/project"
    mkdir "$repo" || return 1
    printf '# Retain comments and whitespace\r\n  Demo_Pkg == 1.0.0  # selected\r\nother==2.0.0\r\n' > "$repo/requirements.txt"
    evidence_git_init "$repo" || return 1
    request='{"manager":"pip","name":"demo-pkg","current":"1.0.0","latest":"1.1.0"}'
    printf '[pytest]\n' > "$repo/pytest.ini"
    assert_equals 'python -m pytest' "$(detect_test_command "$repo" pip)" 'Automatic Python test detection selects the owned interpreter'
    result=$(jq -cn --argjson request "$request" '{status:"ok",failed_managers:0,results:[{manager:"pip",status:"ok",outdated:[$request]}]}')
    assert_equals 'python -m pytest' "$(detect_dep_update_test_command "$repo" "$result")" 'Dependency test selection admits the Python manager'
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    evidence_json_assert "$before" '.dependency_scope=="direct-requirements" and .transitive_lock==false and .lockfile_path==null and .resolution==null' 'Python baseline reports direct pin evidence without a transitive lock'
    printf '# Retain comments and whitespace\r\n  Demo_Pkg == 1.1.0  # selected\r\nother==2.0.0\r\n' > "$repo/requirements.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_equals 0 "$rc" 'The exact requested version can change while all other requirements bytes remain'
    evidence_json_assert "$result" '.actual_version=="1.1.0" and .manifest_changed and .lockfile_changed==false and .transitive_lock==false' 'Pin verification retains its narrow evidence scope'
    printf '# Changed unrelated comment\r\n  Demo_Pkg == 1.1.0  # selected\r\nother==2.0.0\r\n' > "$repo/requirements.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Changing unrelated requirements text is refused'
    printf '# Retain comments and whitespace\r\n  Demo_Pkg == 1.1.0  # selected\r\nother==3.0.0\r\n' > "$repo/requirements.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'Changing a second direct Python pin is refused'
    local active='Demo_Pkg[feature]==1.0.0; python_version >= "3"' inactive='demo-pkg==0.5; python_version < "3"'
    printf '%s\n' "$active" "$inactive" > "$repo/requirements.txt"
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    active=${active/1.0.0/1.1.0}
    printf '%s\n' "$active" "$inactive" > "$repo/requirements.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    assert_success 'An active pin can advance while preserving extras and markers' dep_update_verify "$before" "$after" "$request"
    local bad_active bad_inactive
    for bad in extra marker inactive; do
        bad_active=$active; bad_inactive=$inactive
        case "$bad" in
            extra) bad_active=${active/feature/other} ;;
            marker) bad_active=${active/>=/!=} ;;
            inactive) bad_inactive=${inactive/0.5/0.6} ;;
        esac
        printf '%s\n' "$bad_active" "$bad_inactive" > "$repo/requirements.txt"
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
        assert_not_equals 0 "$rc" "Changing the $bad declaration is refused"
    done
    for bad in 'demo-pkg>=1.0.0' 'demo-pkg[extra]>=1.0.0' 'demo-pkg==1.0.0; invalid_marker>="3.8"' '-e git+https://example.invalid/repo' '-r other.txt'; do
        printf '%s\n' "$bad" > "$repo/requirements.txt"
        rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
        assert_not_equals 0 "$rc" "Unsupported Python requirement is refused: $bad"
    done
    mkdir -p "$repo/reqs/nested"
    printf '%s\n' '--requirement reqs/nested/runtime.txt' '-r reqs/common.txt' > "$repo/requirements.txt"
    printf '%s\n' '-r ../common.txt' 'demo-pkg==1.0.0' > "$repo/reqs/nested/runtime.txt"
    printf '%s\n' 'other==2.0.0' > "$repo/reqs/common.txt"
    git -C "$repo" add reqs || return 1
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    evidence_json_assert "$before" '.files==["reqs/nested/runtime.txt"] and (.file_hashes|length)==3 and .direct_versions.other=="2.0.0"' 'Nested and shared includes retain the full manifest graph and the exact editable path'
    printf '%s\n' '-r ../common.txt' 'demo-pkg==1.1.0' > "$repo/reqs/nested/runtime.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    assert_success 'The selected nested version can advance' dep_update_verify "$before" "$after" "$request"
    printf '%s\n' 'other==3.0.0' > "$repo/reqs/common.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; result=$(dep_update_verify "$before" "$after" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'An unrelated update in a shared include invalidates the candidate'
    printf '%s\n' 'demo-pkg==1.0.0' > "$repo/reqs/common.txt"
    printf '%s\n' '-r ../common.txt' 'demo-pkg==1.0.0' > "$repo/reqs/nested/runtime.txt"
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    evidence_json_assert "$before" '.files==["reqs/common.txt","reqs/nested/runtime.txt"]' 'Every active declaration of the selected pin is bound'
    printf '%s\n' 'demo-pkg==1.1.0' > "$repo/reqs/common.txt"
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'An update of only one conflicting declaration fails'
    printf '%s\n' '-r ../common.txt' 'demo-pkg==1.1.0' > "$repo/reqs/nested/runtime.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    assert_success 'All equivalent direct pins may advance together' dep_update_verify "$before" "$after" "$request"
    printf '%s\n' '-c reqs/common.txt' 'demo-pkg[extra]>=1,<2' > "$repo/requirements.txt"
    printf '%s\n' 'demo-pkg==1.0.0' 'transitive==9.1.0' > "$repo/reqs/common.txt"
    before=$(dep_update_snapshot "$repo" "$request") || return 1
    evidence_json_assert "$before" '.files==["reqs/common.txt"] and .direct_versions=={"demo-pkg":"1.0.0"}' 'A constraint supplies the version only for an actual direct requirement'
    printf '%s\n' 'demo-pkg==1.1.0' 'transitive==9.1.0' > "$repo/reqs/common.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    assert_success 'An in-range constraint update preserves the direct declaration' dep_update_verify "$before" "$after" "$request"
    printf '%s\n' 'demo-pkg==1.1.0' 'transitive==9.2.0' > "$repo/reqs/common.txt"
    after=$(dep_update_snapshot "$repo" "$request") || return 1
    rc=0; dep_update_verify "$before" "$after" "$request" >/dev/null || rc=$?
    assert_not_equals 0 "$rc" 'A transitive-only constraint remains immutable'
    printf '%s\n' 'demo-pkg==2.0.0' > "$repo/reqs/common.txt"
    rc=0; dep_update_snapshot "$repo" "$request" >/dev/null || rc=$?
    assert_not_equals 0 "$rc" 'The pin must satisfy the unchanged direct range'
    printf '%s\n' '-r reqs/nested/runtime.txt' > "$repo/requirements.txt"
    printf '%s\n' '-r nested/runtime.txt' > "$repo/reqs/common.txt"
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'An indirect include cycle fails verification'
    printf '%s\n' 'demo-pkg==1.0.0' > "$repo/untracked.txt"
    printf '%s\n' 'demo-pkg==1.0.0' > "$root/external.txt"
    ln -s reqs/nested "$repo/linked"
    for bad in 'untracked.txt' '../external.txt' 'linked/runtime.txt' 'https://invalid.example/requirements.txt'; do
        printf '%s\n' "-r $bad" 'demo-pkg==1.0.0' > "$repo/requirements.txt"
        rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
        assert_not_equals 0 "$rc" "Refuse an include outside the verified manifest graph: $bad"
    done
    printf 'demo-pkg==1.0.0\n' > "$repo/requirements.txt"
    printf '[project]\nname="competing"\n' > "$repo/pyproject.toml"
    rc=0; result=$(dep_update_snapshot "$repo" "$request") || rc=$?
    assert_not_equals 0 "$rc" 'An ignored competing manifest cannot gain standalone pin ownership'
    if python3 -I -c 'import tomllib' 2>/dev/null; then
        printf '%s\n' '[project]' 'name="fixture"' 'version="1"' 'dependencies=["demo-pkg>=1,<2"]' > "$repo/pyproject.toml"
        git -C "$repo" add pyproject.toml || return 1
        before=$(dep_update_snapshot "$repo" "$request") || return 1
        printf 'demo-pkg==1.1.0\n' > "$repo/requirements.txt"
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        assert_success 'A pin can advance within the static project requirement' dep_update_verify "$before" "$after" "$request"
        printf '\n# A concurrent metadata change\n' >> "$repo/pyproject.toml"
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        rc=0; dep_update_verify "$before" "$after" "$request" >/dev/null || rc=$?
        assert_not_equals 0 "$rc" 'The entire pyproject is bound to the candidate'
        for bad in 'missing' 'demo-pkg<1' 'demo-pkg[uninstalled]' 'demo-pkg @ https://example.invalid/demo.whl'; do
            printf '[project]\ndependencies=["%s"]\n' "$bad" > "$repo/pyproject.toml"
            rc=0; dep_update_snapshot "$repo" "$request" >/dev/null || rc=$?
            assert_not_equals 0 "$rc" "Project declaration must be covered by the requirements pins: $bad"
        done
        printf '[tool.poetry.dependencies]\nother="*"\n' > "$repo/pyproject.toml"
        rc=0; dep_update_snapshot "$repo" "$request" >/dev/null || rc=$?
        assert_not_equals 0 "$rc" 'Tool-owned dependency declarations are refused'
    fi
}

test_dep_evidence_pyproject_pins() {
    if ! python3 -I -c 'import tomllib, pip' 2>/dev/null; then
        skip_test "Standalone project pins require Python 3.11+ with pip"
        return 0
    fi
    local repo request before after change rc failures_before=$TF_ASSERTIONS_FAILED
    repo=$(mktemp -d /tmp/ru-dep-evidence-project.XXXXXX) || return 1
    request='{"manager":"pip","name":"demo-pkg","current":"1.0","latest":"1.1"}'
    for change in baseline update comment marker other tool inactive; do
        local version=1.1 comment=1.0 marker=3 other=2 tool=96 inactive=1.0
        case "$change" in
            baseline) version=1.0 ;;
            comment) comment=1.1 ;;
            marker) marker=2 ;;
            other) other=3 ;;
            tool) tool=88 ;;
            inactive) inactive=1.1 ;;
        esac
        printf '%s\r\n' '[project]' 'name="example"' 'version="1.0"' \
            "# Demo_Pkg[feat] == $comment" 'dependencies = [' \
            "  'Demo_Pkg[feat] == $inactive; python_version < \"3\"'," \
            "  'Demo_Pkg[feat] == $version; python_version >= \"$marker\"'," \
            "  'other==$other'," ']' '[tool.ruff]' "line-length=$tool" > "$repo/pyproject.toml"
        if [[ "$change" == baseline ]]; then
            rc=0; dep_update_snapshot "$repo" "$request" >/dev/null 2>&1 || rc=$?
            assert_not_equals 0 "$rc" 'A standalone untracked pyproject cannot supply update evidence'
            evidence_git_init "$repo" || return 1
            before=$(dep_update_snapshot "$repo" "$request") || return 1
            evidence_json_assert "$before" '.manifest_path=="pyproject.toml" and .files==["pyproject.toml"] and
                .direct_versions=={"demo-pkg":"1.0","other":"2"}' 'Project evidence selects the active normalized pin'
            continue
        fi
        after=$(dep_update_snapshot "$repo" "$request") || return 1
        rc=0; dep_update_verify "$before" "$after" "$request" >/dev/null || rc=$?
        if [[ "$change" == update ]]; then
            assert_equals 0 "$rc" 'Exactly the active version can change beside identical text and an inactive pin'
        else
            assert_not_equals 0 "$rc" "Reject collateral project change to $change"
        fi
    done
    for change in 'dependencies=["demo-pkg>=1"]' 'dependencies=["demo-pkg==1.*"]' \
        'dependencies=["demo-pkg==1","demo_pkg==2"]' 'dependencies=["demo-pkg @ file:///tmp/demo"]' \
        'dynamic=["dependencies"]' 'dependencies=["demo-pkg==1"]'\\n'requires-python=">=99"' \
        'dependencies=["demo-pkg==1"]'\\n'[project.optional-dependencies]'\\n'dev=["pytest==8"]'; do
        printf '[project]\nname="example"\nversion="1"\n%b\n' "$change" > "$repo/pyproject.toml"
        rc=0; python3 -I -c "$(dep_update_pip_code)" manifest "$repo" >/dev/null 2>&1 || rc=$?
        assert_not_equals 0 "$rc" "Unsupported project fails before a registry query: $change"
    done
    printf '%s\n' '[project]' 'name="example"' 'dependencies=["demo-pkg==1"]' > "$repo/pyproject.toml"
    printf 'version = 1\n' > "$repo/uv.lock"
    rc=0; dep_update_snapshot "$repo" "$request" >/dev/null 2>&1 || rc=$?
    assert_not_equals 0 "$rc" 'A competing project lock requires its own manager'
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

main() {
    log_suite_start 'Dependency update evidence'
    run_test test_dep_evidence_npm
    run_test test_dep_evidence_npm_shrinkwrap
    run_test test_dep_evidence_pnpm
    run_test test_dep_evidence_reader_mutation
    run_test test_dep_evidence_native_cargo
    run_test test_dep_evidence_cargo_requirement_updates
    run_test test_dep_evidence_cargo_requirement_boundaries
    run_test test_dep_evidence_cargo_shared_workspaces
    run_test test_dep_evidence_cargo_shared_boundaries
    run_test test_dep_evidence_cargo_alias_edges
    run_test test_dep_evidence_cargo_normalized_cfg
    run_test test_dep_evidence_cargo_patched_registry
    run_test test_dep_evidence_controlled_composer_go
    run_test test_dep_evidence_native_go_workspace_checksums
    run_test test_dep_evidence_python_pins
    run_test test_dep_evidence_pyproject_pins
    print_results
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi

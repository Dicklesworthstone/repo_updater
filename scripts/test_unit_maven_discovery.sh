#!/usr/bin/env bash
# Native Maven discovery, using only a disposable file repository and real JARs.
set -uo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/test_framework.sh"
ru_cli="$script_dir/../ru"

test_maven_native_discovery() {
    if ! command -v mvn >/dev/null || ! command -v python3 >/dev/null; then
        skip_test "Maven 3.8/3.9 and a JDK are required for the native fixture"
        return
    fi
    local root repo registry before snapshot rc=0 failures_before=$TF_ASSERTIONS_FAILED
    root=$(mktemp -d "${TMPDIR:-/tmp}/ru-maven-test.XXXXXX") || return 1
    repo="$root/project"; registry="$root/registry"
    mkdir -p "$repo" "$registry" "$root/bin" || return 1
    export CI=true RU_CHECK_UPDATES=false XDG_STATE_HOME="$root/state" XDG_CONFIG_HOME="$root/config" XDG_CACHE_HOME="$root/cache"
    export MAVEN_ARGS="--settings '$root/settings.xml'"
    cat > "$root/settings.xml" <<EOF
<settings><mirrors><mirror><id>fixture</id><mirrorOf>*</mirrorOf><url>file://$registry/</url></mirror></mirrors></settings>
EOF
    python3 -I - "$registry" <<'PY' || return 1
from pathlib import Path
from zipfile import ZipFile
import sys
registry = Path(sys.argv[1])
for group, artifact, versions in (("dev.one", "shared", ["1.0", "1.4", "2.0-SNAPSHOT"]),
                                  ("dev.two", "shared", ["1.0", "2.1"]),
                                  ("dev.test", "fixture", ["3.1"])):
    base = registry.joinpath(*group.split("."), artifact)
    base.mkdir(parents=True)
    items = "".join("<version>" + v + "</version>" for v in versions)
    (base / "maven-metadata.xml").write_text("<metadata><groupId>" + group + "</groupId><artifactId>" +
        artifact + "</artifactId><versioning><versions>" + items + "</versions></versioning></metadata>")
    for version in versions:
        directory = base / version
        directory.mkdir()
        suffix = "-tests" if group == "dev.test" else ""
        with ZipFile(directory / (artifact + "-" + version + suffix + ".jar"), "w") as jar:
            jar.writestr("fixture.txt", group + ":" + artifact + ":" + version)
PY
    cat > "$repo/pom.xml" <<'POM'
<project xmlns="http://maven.apache.org/POM/4.0.0"><modelVersion>4.0.0</modelVersion>
<groupId>app</groupId><artifactId>example</artifactId><version>1</version>
<properties><shared.version>1.0</shared.version></properties>
<dependencyManagement><dependencies>
<dependency><groupId>dev.two</groupId><artifactId>shared</artifactId><version>1.0</version></dependency>
</dependencies></dependencyManagement>
<dependencies>
<dependency><groupId>dev.one</groupId><artifactId>shared</artifactId><version>${shared.version}</version></dependency>
<dependency><groupId>dev.two</groupId><artifactId>shared</artifactId><scope>runtime</scope></dependency>
<dependency><groupId>dev.test</groupId><artifactId>fixture</artifactId><version>3.1</version><classifier>tests</classifier><scope>test</scope></dependency>
</dependencies>
<build><plugins><plugin><groupId>never.load</groupId><artifactId>project-plugin</artifactId><version>1-SNAPSHOT</version>
<executions><execution><phase>validate</phase><goals><goal>unsafe-during-preview</goal></goals></execution></executions>
</plugin></plugins></build></project>
POM
    git -C "$repo" init -q && git -C "$repo" add pom.xml &&
        git -C "$repo" -c user.name=fixture -c user.email=fixture@invalid commit -qm fixture || return 1
    before=$(git -C "$repo" rev-parse HEAD) || return 1
    snapshot=$(git -C "$repo" hash-object pom.xml) || return 1
    run_scan() {
        rc=0
        "$ru_cli" dep-update "--repo=$repo" --manager=maven --json "$@" > "$root/result.json" 2> "$root/stderr" || rc=$?
    }
    run_scan --dry-run --major
    assert_equals 0 "$rc" 'A standalone project resolves in the ordinary CLI' || cat "$root/stderr" >&2
    assert_success 'Maven resolves same-named artifacts by full coordinate, including locally managed versions' jq -e '
      .data.results[0].outdated.results[0].outdated as $rows |
      ($rows | length)==2 and ([$rows[] | [.name,.current,.latest,.scope,.major_update]] | sort) ==
      [["dev.one:shared","1.0","1.4","compile",false],["dev.two:shared","1.0","2.1","runtime",true]]' "$root/result.json"
    run_scan --dry-run
    assert_equals 0 "$rc" 'Two-part Maven versions support default major filtering'
    assert_success 'Default preview retains the compatible release' jq -e '
      [.data.results[0].outdated.results[0].outdated[].name] == ["dev.one:shared"]' "$root/result.json"
    run_scan --dry-run --major '--include=dev.two:*'
    assert_success 'An include pattern selects the intended group and artifact' jq -e '
      [.data.results[0].outdated.results[0].outdated[].name] == ["dev.two:shared"]' "$root/result.json"
    for name in ntm claude; do
        printf '#!/usr/bin/env bash\ntouch "%s"\nexit 90\n' "$root/provider-started" > "$root/bin/$name"
        chmod +x "$root/bin/$name"
    done
    PATH="$root/bin:$PATH" run_scan --no-push
    assert_not_equals 0 "$rc" 'An unpinned build plugin cannot authorize a verified Maven update'
    assert_success 'A write request accounts for the scan and refuses every unverified dependency' jq -e '
      .data.results[0] | .status=="failed" and .deps_updated==0 and .deps_outdated_before==1 and
      (.dependencies|length)==1 and all(.dependencies[]; .status=="unverified" and .error_code=="unsupported_update")' "$root/result.json"
    assert_file_not_exists "$root/provider-started" 'An unsupported Maven build starts no provider'
    for group in one two; do
        cp "$registry/dev/$group/shared/maven-metadata.xml" "$root/$group.metadata" || return 1
        sed -E 's@<version>(1.4|2.1|2.0-SNAPSHOT)</version>@@g' "$root/$group.metadata" > "$registry/dev/$group/shared/maven-metadata.xml"
    done
    run_scan --dry-run --major
    assert_equals 0 "$rc" 'A current Maven project exits successfully'
    assert_success 'Fresh metadata and artifacts confirm all direct dependencies are current' jq -e '
      .data.skipped == 1 and .data.failed == 0' "$root/result.json"
    for group in one two; do
        mv "$root/$group.metadata" "$registry/dev/$group/shared/maven-metadata.xml" || return 1
    done
    mv "$registry/dev/test/fixture/3.1/fixture-3.1-tests.jar" "$root/classified.jar" || return 1
    run_scan --dry-run --major
    assert_not_equals 0 "$rc" 'A missing classified artifact fails the entire scan'
    assert_success 'A failed lookup returns no partial success' jq -e '
      .data.results[0].scan.results[0] | .status=="error" and .error_code=="command_failed" and (.outdated|length)==0' "$root/result.json"
    mv "$root/classified.jar" "$registry/dev/test/fixture/3.1/fixture-3.1-tests.jar" || return 1
    rm "$registry/dev/one/shared/maven-metadata.xml"
    run_scan --dry-run --major
    assert_not_equals 0 "$rc" 'Missing repository metadata cannot become a current result'
    assert_success 'An unavailable coordinate is a typed failure' jq -e '.data.failed==1' "$root/result.json"
    assert_equals "$before" "$(git -C "$repo" rev-parse HEAD)" 'Preview preserves the original commit'
    assert_equals "$snapshot" "$(git -C "$repo" hash-object pom.xml)" 'Preview preserves all original POM bytes'
    assert_equals "" "$(git -C "$repo" status --porcelain --untracked-files=all)" 'No generated reports, build outputs or repository metadata enter the checkout'
    mkdir "$repo/.mvn"
    run_scan --dry-run --major
    assert_success 'Project-specific Maven configuration remains explicit' jq -e '
      .data.results[0].scan.results[0] | .status=="error" and .error_code=="unsupported_scan"' "$root/result.json"
    rm -rf -- "$root"
    [[ "$TF_ASSERTIONS_FAILED" -eq "$failures_before" ]]
}

run_test test_maven_native_discovery
print_results
exit "$(get_exit_code)"

#!/usr/bin/env bash
# Clones React Native at <ref>, builds Fantom's tester as its CI does, and runs one case inside the image the
# Dockerfile beside this script defines. Usage: run-case.sh <case> <ref>
# runs outside Git Bash: in the Linux container reproduce.sh starts
set -euo pipefail
case_name="$1"
ref="$2"

git clone --quiet --depth 1 --branch "$ref" https://github.com/react/react-native /react-native
cd /react-native
head_commit=$(git rev-parse HEAD)
committed=$(git log -1 --format=%cI)
echo "react-native $head_commit, committed $committed"
clang --version | head -n 1
yarn install --frozen-lockfile --non-interactive --silent

# Prints the summary line and exits with the verdict: 1 while the defect shows, 0 once it is gone, 2 for anything else.
verdict() {
  echo "SUMMARY: $2"
  exit "$1"
}

# Clang 23 declares no __builtin_ia32_vcvtph2ps256, which the AVX2 path of the skcms in the tester's pinned Skia calls.
skip_skcms_runtime_cpu_detection() {
  local skia=private/react-native-fantom/tester/third-party/skia/CMakeLists.txt
  [ -f "$skia" ] || return 0
  sed -i 's#\\"-ffp-contract=off\\"#&,\\"-DSKCMS_NO_RUNTIME_CPU_DETECTION\\"#' "$skia"
  grep -q SKCMS_NO_RUNTIME_CPU_DETECTION "$skia" || verdict 2 "the Skia build arguments changed, so skcms keeps its AVX2 path"
}

# Gradle writes the tester's compiler output to its reports, so a failed build prints the errors there.
build() {
  skip_skcms_runtime_cpu_detection
  if ! yarn workspace @react-native/fantom build; then
    grep --no-filename --extended-regexp 'error:|undefined (symbol|reference)' private/react-native-fantom/build/reports/*.log | head -n 40
    return 1
  fi
}

# Runs one Fantom test with the arguments given, printing its output into fantom_output and its exit status into
# fantom_status.
run_fantom() {
  fantom_status=0
  fantom_output=$(yarn fantom "$@" 2>&1) || fantom_status=$?
  echo "$fantom_output"
  echo "yarn fantom exited with status $fantom_status"
}

# folly's leak annotations, which AddressSanitizer builds of folly call, are defined in SanitizeLeak.cpp.
add_folly_sanitize_leak() {
  sed -i 's#^\( *\)folly/memory/SanitizeAddress.cpp$#&\n\1folly/memory/SanitizeLeak.cpp#' \
    private/react-native-fantom/tester/third-party/folly/CMakeLists.txt
}

# Starts <count> testers at once on <bundle>, with the arguments yarn fantom gives a test without flags, <rounds> times,
# and prints each tester that exits non-zero, with how much it printed.
run_testers_at_once() {
  local bundle="$1" rounds="$2" count="$3" round slot status printed failures=0
  local output=/tmp/testers
  mkdir -p "$output"
  for ((round = 1; round <= rounds; round++)); do
    for ((slot = 1; slot <= count; slot++)); do
      (
        status=0
        private/react-native-fantom/build/tester/fantom_tester --bundlePath "$bundle" --featureFlags '{}' \
          --minLogLevel error > "$output/$slot.log" 2>&1 || status=$?
        echo "$status" > "$output/$slot.status"
      ) &
    done
    wait
    for ((slot = 1; slot <= count; slot++)); do
      status=$(cat "$output/$slot.status")
      if [[ $status != 0 ]]; then
        failures=$((failures + 1))
        printed=$(wc -c < "$output/$slot.log")
        echo "round $round, tester $slot: exit status $status, $printed bytes on stdout and stderr"
      fi
    done
  done
  echo "$((rounds * count)) testers, $failures exited non-zero"
}

# Prints <line> after the time it is printed at.
stamp_line() {
  local stamp
  stamp=$(date +%T.%3N)
  echo "$stamp $1"
}

# Prefixes each line read with the time it was read.
stamp_lines() {
  local line
  while IFS= read -r line; do
    stamp_line "$line"
  done
}

asan_flags=(
  "CFLAGS=-fsanitize=address -fno-omit-frame-pointer"
  "CXXFLAGS=-fsanitize=address -fno-omit-frame-pointer -Wno-error=deprecated-literal-operator"
  "LDFLAGS=-fuse-ld=lld -fsanitize=address"
)

case "$case_name" in
  build)
    # Fantom's CI build, with the latest Clang.
    build || exit 1
    ;;
  hermes-source-tarball)
    # Hermes's source tarball downloaded, unpacked and configured as Fantom's build does before it builds Hermes from
    # source; enableHermesBuild is the task through which Fantom's build turns the Hermes tasks on.
    trap 'verdict 2 "a step failed: $BASH_COMMAND"' ERR
    hermes_task=:packages:react-native:ReactAndroid:hermes-engine:configureBuildForHermesWithDebugger
    hermes_status=0
    hermes_output=$(./gradlew --console=plain :private:react-native-fantom:enableHermesBuild "$hermes_task" 2>&1) ||
      hermes_status=$?
    grep -E '^> Task :packages:react-native:ReactAndroid:hermes-engine:|CMake Error|^BUILD (SUCCESSFUL|FAILED)' <<<"$hermes_output" || true
    hermes_dir=packages/react-native/sdks/hermes
    echo "== the CMakeLists.txt files in $hermes_dir, two levels deep"
    find "$hermes_dir" -maxdepth 2 -name CMakeLists.txt
    [ "$hermes_status" -eq 0 ] && verdict 0 "configureBuildForHermesWithDebugger finds Hermes's CMakeLists.txt in $hermes_dir"
    if grep -q 'does not appear to contain CMakeLists.txt' <<<"$hermes_output"; then
      nested=$(find "$hermes_dir" -mindepth 2 -maxdepth 2 -name CMakeLists.txt)
      verdict 1 "configureBuildForHermesWithDebugger finds no CMakeLists.txt in $hermes_dir: the tarball's top folder was not stripped, so the sources are in ${nested%/CMakeLists.txt}"
    fi
    tail -n 30 <<<"$hermes_output"
    verdict 2 "configureBuildForHermesWithDebugger failed another way"
    ;;
  asan-folly-sanitize-leak)
    # The same build under AddressSanitizer, with nlohmann_json's warning kept from being an error.
    export "${asan_flags[@]}"
    build || exit 1
    ;;
  asan-jsi-twice)
    # The AddressSanitizer build of Hermes and the tester, with folly's SanitizeLeak.cpp added, then one stock Fantom test.
    add_folly_sanitize_leak
    export "${asan_flags[@]}"
    build || verdict 2 "the tester did not build"
    run_fantom packages/react-native/Libraries/Components/View/__tests__/View-itest.js
    [ "$fantom_status" -eq 0 ] && verdict 0 "View-itest.js passes under AddressSanitizer: one copy of jsi"
    if grep -q 'AddressSanitizer: odr-violation' <<<"$fantom_output" && grep -q 'jsi\.cpp in .*/libhermesvm\.so' <<<"$fantom_output" &&
      grep -q 'jsi\.cpp in .*/ReactCommon/jsi/libjsi\.so' <<<"$fantom_output"; then
      verdict 1 "odr-violation: libhermesvm.so and the tester's libjsi.so each define jsi's globals"
    fi
    verdict 2 "View-itest.js failed another way"
    ;;
  asan-jsi-duplicates-folly)
    # Hermes built first without the sanitizer, then the tester under AddressSanitizer with folly's SanitizeLeak.cpp
    # added, then one stock Fantom test.
    add_folly_sanitize_leak
    ./gradlew --quiet :private:react-native-fantom:prepareHermesDependencies || verdict 2 "Hermes did not build"
    export "${asan_flags[@]}"
    build || verdict 2 "the tester did not build"
    run_fantom packages/react-native/Libraries/Components/View/__tests__/View-itest.js
    [ "$fantom_status" -eq 0 ] && verdict 0 "View-itest.js passes under AddressSanitizer: one copy of folly and double-conversion"
    if grep -q 'AddressSanitizer: odr-violation' <<<"$fantom_output" &&
      grep -Eq "'(double_conversion|folly)::.* in .*/fantom_tester$" <<<"$fantom_output" &&
      grep -Eq "'(double_conversion|folly)::.* in .*/ReactCommon/jsi/libjsi\.so$" <<<"$fantom_output"; then
      verdict 1 "odr-violation: fantom_tester and libjsi.so each define folly's or double-conversion's globals"
    fi
    verdict 2 "View-itest.js failed another way"
    ;;
  tsan-mount-inside-locked-commit)
    # The ThreadSanitizer build of Hermes and the tester, the tester with a commit hook that lands a commit of the same
    # tree from a thread of its own inside each of the first attempts of a commit that mounts synchronously, then a test
    # that stops a surface under preventShadowTreeCommitExhaustion.
    git apply /reproducer/fantom/contending-commit-hook.patch
    cp /reproducer/fantom/LockedCommitMount-itest.js packages/react-native/Libraries/Components/View/__tests__/
    export "CFLAGS=-fsanitize=thread" "CXXFLAGS=-fsanitize=thread -Wno-error=deprecated-literal-operator" \
      "LDFLAGS=-fuse-ld=lld -fsanitize=thread"
    build || verdict 2 "the tester did not build"
    run_fantom packages/react-native/Libraries/Components/View/__tests__/LockedCommitMount-itest.js
    if grep -q 'ThreadSanitizer: lock-order-inversion' <<<"$fantom_output" && grep -q 'UIManager::reportMount' <<<"$fantom_output"; then
      verdict 1 "lock-order-inversion: the tester reports the mount, taking ShadowTreeRegistry's lock, inside the locked commit"
    fi
    [ "$fantom_status" -eq 0 ] && ! grep -q 'WARNING: ThreadSanitizer' <<<"$fantom_output" &&
      verdict 0 "LockedCommitMount-itest.js passes with no ThreadSanitizer report"
    verdict 2 "LockedCommitMount-itest.js failed another way"
    ;;
  skia-clang-23)
    # Fantom's CI build with Clang 23 and the Skia revision the tester pins, nlohmann_json's warning kept from being an
    # error (#59667); no SKCMS_NO_RUNTIME_CPU_DETECTION here.
    skia=private/react-native-fantom/tester/third-party/skia/CMakeLists.txt
    [ -f "$skia" ] || verdict 2 "this React Native builds no Skia into the tester"
    skia_version=$(grep --only-matching --perl-regexp '(?<=val skiaVersion = ")[0-9a-f]+' private/react-native-fantom/build.gradle.kts || true)
    echo "Skia $skia_version"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    yarn workspace @react-native/fantom build && verdict 0 "the tester builds with Clang 23, its Skia included"
    errors=$(grep --no-filename 'error:' private/react-native-fantom/build/reports/*.log || true)
    head -n 20 <<<"$errors"
    if grep -q "skcms/src/Transform_inl.h:[0-9]*:[0-9]*: error: use of undeclared identifier '__builtin_ia32_vcvtph2ps256'" <<<"$errors"; then
      verdict 1 "the skcms of the tester's Skia calls __builtin_ia32_vcvtph2ps256, which Clang 23 does not declare"
    fi
    verdict 2 "the tester failed to build another way"
    ;;
  cxx-turbomodule-per-lookup)
    # A Fantom test that looks one TurboModule up twice.
    mkdir -p packages/react-native/Libraries/TurboModule/__tests__
    cp /reproducer/fantom/TurboModuleLookup-itest.js packages/react-native/Libraries/TurboModule/__tests__/
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    run_fantom packages/react-native/Libraries/TurboModule/__tests__/TurboModuleLookup-itest.js
    [ "$fantom_status" -eq 0 ] && verdict 0 "both lookups of SourceCode answer the one module"
    if grep -q 'answers the same module for every lookup of one name' <<<"$fantom_output" &&
      grep -q 'Expected true but received false' <<<"$fantom_output"; then
      verdict 1 "two lookups of SourceCode answer two different modules on the cxx platform"
    fi
    verdict 2 "TurboModuleLookup-itest.js failed another way"
    ;;
  has-view-manager-config)
    # A Fantom test that renders View, then asks UIManager.hasViewManagerConfig('View').
    mkdir -p packages/react-native/Libraries/ReactNative/__tests__
    cp /reproducer/fantom/HasViewManagerConfig-itest.js packages/react-native/Libraries/ReactNative/__tests__/
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    run_fantom packages/react-native/Libraries/ReactNative/__tests__/HasViewManagerConfig-itest.js
    [ "$fantom_status" -eq 0 ] && verdict 0 "View renders and UIManager.hasViewManagerConfig('View') answers true"
    if grep -q '✓ renders View' <<<"$fantom_output" && grep -q '✕ answers true for View' <<<"$fantom_output" &&
      grep -q 'Expected true but received false' <<<"$fantom_output"; then
      verdict 1 "View renders, but UIManager.hasViewManagerConfig('View') answers false"
    fi
    verdict 2 "HasViewManagerConfig-itest.js failed another way"
    ;;
  test-each)
    # A test.each table of two rows and a describe.each of two objects, in a Fantom test.
    cp /reproducer/fantom/TestEach-itest.js private/react-native-fantom/src/__tests__/
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    run_fantom private/react-native-fantom/src/__tests__/TestEach-itest.js
    [ "$fantom_status" -eq 0 ] && verdict 0 "test.each and describe.each declare a test for each row, and every one passes"
    if grep -q 'Test suite failed to run' <<<"$fantom_output" &&
      grep -q 'TypeError: undefined is not a function' <<<"$fantom_output" &&
      grep -qE '> +[0-9]+ \| test\.each\(\[' <<<"$fantom_output"; then
      verdict 1 "test.each is undefined in Fantom's runtime, so the suite fails at it before any test runs"
    fi
    verdict 2 "TestEach-itest.js failed another way"
    ;;
  haste-collisions)
    # One stock Fantom test once the tester is built, with each jest-haste-map collision it prints; then the same test
    # with Fantom's Jest config ignoring the module paths the root config ignores and the tester's build tree.
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    view_test=packages/react-native/Libraries/Components/View/__tests__/View-itest.js
    collision='jest-haste-map: Haste module naming collision'
    run_fantom "$view_test"
    stock_status=$fantom_status
    stock_collisions=$(grep -c "$collision" <<<"$fantom_output" || true)
    stock_files=$(grep -oE '<rootDir>/[^ ]+/package\.json' <<<"$fantom_output" || true)
    echo "== Haste module naming collisions: $stock_collisions, between these files:"
    echo "$stock_files"
    fantom_config=private/react-native-fantom/config/jest.config.js
    ignored="  modulePathIgnorePatterns: [...baseConfig.modulePathIgnorePatterns, '<rootDir>/private/react-native-fantom/build/'],"
    sed -i "s#^  testPathIgnorePatterns: baseConfig.testPathIgnorePatterns,\$#&\n$ignored#" "$fantom_config"
    grep -qF "$ignored" "$fantom_config" || verdict 2 "Fantom's Jest config changed, so its modulePathIgnorePatterns could not be set"
    echo "== $view_test again, with this line added to $fantom_config:"
    echo "$ignored"
    run_fantom "$view_test"
    ignored_collisions=$(grep -c "$collision" <<<"$fantom_output" || true)
    [ "$stock_status" -eq 0 ] || verdict 2 "View-itest.js failed"
    [ "$stock_collisions" -eq 0 ] && verdict 0 "yarn fantom prints no Haste module naming collision once the tester is built"
    outside=$(grep -vE '^<rootDir>/(private/react-native-fantom/build|packages/react-native/sdks/hermes)/' <<<"$stock_files" || true)
    if [ -n "$stock_files" ] && [ -z "$outside" ]; then
      ignored_result="with the tester's build tree and the root config's module paths ignored: $ignored_collisions"
      [ "$fantom_status" -eq 0 ] || ignored_result="$ignored_result, though View-itest.js then failed"
      verdict 1 "Haste module naming collisions yarn fantom prints, each between package.json files in the tester's build tree or Hermes's checkout, which Fantom's Jest config does not ignore: $stock_collisions; $ignored_result"
    fi
    verdict 2 "yarn fantom printed a Haste module naming collision outside the tester's build tree and Hermes's checkout"
    ;;
  function-title)
    # describe(add, ...) holding it(add, ...), the title of each a function, as Jest's types allow; the test's title,
    # ancestorTitles and fullName read from the JSON report Jest writes with --json.
    fantom_tests=private/react-native-fantom/src/__tests__
    cp /reproducer/fantom/FunctionTitle-itest.js "$fantom_tests/"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    report=/tmp/FunctionTitle-report.json
    run_fantom "$fantom_tests/FunctionTitle-itest.js" --json --outputFile="$report"
    [ -f "$report" ] || verdict 2 "yarn fantom wrote no JSON report"
    echo "== the test's result in $report"
    # shellcheck disable=SC2016 # the single quotes hold JavaScript, which the shell is not to expand.
    titles=$(node -e '
      const report = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
      const result = report.testResults[0].assertionResults[0];
      for (const key of ["title", "ancestorTitles", "fullName", "status"]) {
        console.log(`${key}: ${key in result ? JSON.stringify(result[key]) : "(no such key)"}`);
      }' "$report") || verdict 2 "the JSON report holds no test result"
    echo "$titles"
    grep -qx 'status: "passed"' <<<"$titles" || verdict 2 "FunctionTitle-itest.js failed"
    # Fantom puts a describe block of its own, named after the file, before the test file's.
    if grep -qx 'title: "add"' <<<"$titles" && grep -qE '^ancestorTitles: \[(.*,)?"add"\]$' <<<"$titles" &&
      grep -qE '^fullName: "(.* )?add add"$' <<<"$titles"; then
      verdict 0 "a function's name is the title of the test and of its describe block, as in Jest"
    fi
    if grep -qx 'title: (no such key)' <<<"$titles" && grep -qE '^ancestorTitles: \[(.*,)?null\]$' <<<"$titles" &&
      grep -qE '^fullName: "function add\(.*function add\(' <<<"$titles"; then
      verdict 1 "the test's result has no title, the describe block's title in its ancestorTitles is null, and its fullName is the function's text twice"
    fi
    verdict 2 "FunctionTitle-itest.js reported its titles another way"
    ;;
  snapshot-keys)
    # Two tests with the same title, each matching a snapshot of its own value: run once to write the snapshots, then
    # again to check them.
    fantom_tests=private/react-native-fantom/src/__tests__
    cp /reproducer/fantom/SnapshotKeys-itest.js "$fantom_tests/"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    snapshot_file="$fantom_tests/__snapshots__/SnapshotKeys-itest.js.snap"
    echo "== the first run, which writes the snapshots"
    run_fantom "$fantom_tests/SnapshotKeys-itest.js" --ci=false
    [ -f "$snapshot_file" ] || verdict 2 "the first run wrote no $snapshot_file"
    echo "== $snapshot_file"
    cat "$snapshot_file"
    # shellcheck disable=SC2016 # the backticks are the snapshot's own, not a command substitution.
    keys=$(grep -oE '^exports\[`[^`]+`\]' "$snapshot_file" || true)
    echo "== the second run"
    run_fantom "$fantom_tests/SnapshotKeys-itest.js" --ci=false
    if [ "$keys" = $'exports[`same 1`]\nexports[`same 2`]' ] && [ "$fantom_status" -eq 0 ]; then
      verdict 0 "the two tests' snapshots are written as same 1 and same 2, and the second run passes"
    fi
    # shellcheck disable=SC2016 # the backticks are the snapshot's own, not a command substitution.
    if [ "$keys" = 'exports[`same 1`]' ] && grep -qF 'Expected to match snapshot.' <<<"$fantom_output" &&
      grep -qF 'Tests:       1 failed, 1 passed, 2 total' <<<"$fantom_output"; then
      verdict 1 "both tests' snapshots are keyed same 1, so the file holds one of them and the second run fails the other test"
    fi
    verdict 2 "SnapshotKeys-itest.js failed another way"
    ;;
  inline-snapshot-shared)
    # One toMatchInlineSnapshot() in a helper that two tests call with different values: run once to write it, again to
    # check it, then with -u.
    fantom_tests=private/react-native-fantom/src/__tests__
    test_file="$fantom_tests/InlineSnapshotShared-itest.js"
    cp /reproducer/fantom/InlineSnapshotShared-itest.js "$fantom_tests/"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    echo "== the first run"
    run_fantom "$test_file" --ci=false
    first_status=$fantom_status
    first_call=$(grep -F 'toMatchInlineSnapshot(' "$test_file" || true)
    echo "== the call after the first run:$first_call"
    echo "== the second run"
    run_fantom "$test_file" --ci=false
    second_output=$fantom_output
    echo "== the third run, with -u"
    run_fantom "$test_file" --ci=false -u
    third_call=$(grep -F 'toMatchInlineSnapshot(' "$test_file" || true)
    echo "== the call after the third run:$third_call"
    if [ "$first_status" -ne 0 ] && grep -qE '^ +expect\(value\)\.toMatchInlineSnapshot\(\);$' <<<"$first_call"; then
      verdict 0 "the first run fails and leaves the call unwritten, as Jest does for one inline snapshot reached with two values"
    fi
    # shellcheck disable=SC2016 # the backticks are the snapshot's own, not a command substitution.
    if [ "$first_status" -eq 0 ] && grep -qE 'toMatchInlineSnapshot\(`[^`]*b[^`]*`\)' <<<"$first_call" &&
      grep -qF 'Expected to match inline snapshot.' <<<"$second_output" &&
      grep -qF 'Tests:       1 failed, 1 passed, 2 total' <<<"$second_output"; then
      verdict 1 "the first run passes and writes test b's value into the call, so the second run fails test a; -u then writes:$third_call"
    fi
    verdict 2 "InlineSnapshotShared-itest.js failed another way"
    ;;
  infinite-viewport)
    # A View rendered in a root of the default viewport, then in a root created with viewportHeight: Infinity, then in
    # one created with viewportWidth: Infinity, each test in a file of its own, since an abort fails every test of its
    # file.
    view_tests=packages/react-native/Libraries/Components/View/__tests__
    cp /reproducer/fantom/FiniteViewport-itest.js /reproducer/fantom/InfiniteViewportHeight-itest.js \
      /reproducer/fantom/InfiniteViewportWidth-itest.js "$view_tests/"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    run_fantom "$view_tests/FiniteViewport-itest.js"
    [ "$fantom_status" -eq 0 ] || verdict 2 "FiniteViewport-itest.js failed, so the tester lays out no root at all"
    # Prints how the last test, of a root created with {<option>: Infinity}, ended for its infinite <side>: it passed,
    # createRoot threw an error naming the option, the tester aborted at the assertion on that side's minimum size, or
    # it failed another way.
    infinite_side_outcome() {
      if [ "$fantom_status" -eq 0 ]; then
        echo passes
      elif grep -q 'signal: SIGABRT' <<<"$fantom_output"; then
        if grep -qF "react_native_assert failure: !std::isinf(minimumSize.$1)" <<<"$fantom_output"; then
          echo aborts
        else
          echo fails
        fi
      elif grep -q "Error: .*$2" <<<"$fantom_output" && grep -q 'at .*createRoot' <<<"$fantom_output"; then
        echo refuses
      else
        echo fails
      fi
    }
    # Prints what <outcome> means for the root created with {<option>: Infinity}, <side> being its infinite size.
    infinite_side_summary() {
      case "$1" in
        passes) echo "createRoot({$2: Infinity}) lays out its View" ;;
        refuses) echo "createRoot({$2: Infinity}) throws an error naming $2" ;;
        aborts) echo "createRoot({$2: Infinity}) aborts the tester with SIGABRT at !std::isinf(minimumSize.$3)" ;;
        fails) echo "createRoot({$2: Infinity}) fails another way" ;;
      esac
    }
    run_fantom "$view_tests/InfiniteViewportHeight-itest.js"
    height=$(infinite_side_outcome height viewportHeight)
    run_fantom "$view_tests/InfiniteViewportWidth-itest.js"
    width=$(infinite_side_outcome width viewportWidth)
    height_summary=$(infinite_side_summary "$height" viewportHeight height)
    width_summary=$(infinite_side_summary "$width" viewportWidth width)
    summary="$height_summary; $width_summary"
    [[ $height =~ ^(passes|refuses)$ && $width =~ ^(passes|refuses)$ ]] && verdict 0 "$summary"
    [ "$height" = aborts ] || [ "$width" = aborts ] && verdict 1 "$summary"
    verdict 2 "$summary"
    ;;
  hit-slop-content-bounds)
    # A 100x100 View holding a 40x40 View, then a 40x40 ScrollView, each with hitSlop={{right: 80}}, and the View's
    # layoutMetrics-overflowInset read from the rendered output.
    view_tests=packages/react-native/Libraries/Components/View/__tests__
    cp /reproducer/fantom/HitSlopContentBounds-itest.js "$view_tests/"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    run_fantom "$view_tests/HitSlopContentBounds-itest.js"
    view_widens="a View child's hitSlop widens its parent's overflowInset to right:-20"
    [ "$fantom_status" -eq 0 ] && verdict 0 "$view_widens, and so does a ScrollView child's"
    view_passed="✓ widens the parent's overflowInset for a View child"
    scroll_view_failed="✕ widens the parent's overflowInset for a ScrollView child"
    scroll_view_narrow='Expected {top:0,right:-20,bottom:-0,left:0} but received {top:0,right:-0,bottom:-0,left:0}.'
    if grep -qF "$view_passed" <<<"$fantom_output" && grep -qF "$scroll_view_failed" <<<"$fantom_output" &&
      grep -qF "$scroll_view_narrow" <<<"$fantom_output"; then
      verdict 1 "$view_widens; a ScrollView child's with the same hitSlop leaves it at right:-0"
    fi
    verdict 2 "HitSlopContentBounds-itest.js failed another way"
    ;;
  rendered-text-children)
    # A paragraph holding a nested Text, read through getRenderedOutput({props: []}).toJSONObject(): its JSON, then the
    # nested Text's children joined as the list FantomJsonObject declares them.
    text_tests=packages/react-native/Libraries/Text/__tests__
    cp /reproducer/fantom/RenderedTextChildren-itest.js "$text_tests/"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    declared=$(grep --max-count 1 --extended-regexp '^ +children: ' private/react-native-fantom/src/getFantomRenderedOutput.js || true)
    echo "FantomJsonObject's children in getFantomRenderedOutput.js:$declared"
    run_fantom "$text_tests/RenderedTextChildren-itest.js"
    [ "$fantom_status" -eq 0 ] && verdict 0 "the nested Text's children are the list [\"bc\"], and joining them gives bc"
    string_json='{"type":"Paragraph","props":{},"children":["a",{"type":"Text","props":{},"children":"bc"}]}'
    if grep -qF "but received $string_json." <<<"$fantom_output"; then
      if grep -qE '^ +children: ReadonlyArray<FantomJsonObject \| string>,$' <<<"$declared" &&
        grep -qF "✕ joins the nested Text's children" <<<"$fantom_output" &&
        grep -qE 'TypeError: (undefined|.*join) is not a function' <<<"$fantom_output"; then
        verdict 1 "the nested Text's children are the string \"bc\", which FantomJsonObject types as ReadonlyArray<FantomJsonObject | string>, so joining them throws a TypeError"
      fi
      if grep -qE '(> *\| *string|: *string *\|)' <<<"$declared"; then
        verdict 0 "the nested Text's children are the string \"bc\", which FantomJsonObject's type now admits"
      fi
    fi
    verdict 2 "RenderedTextChildren-itest.js failed another way"
    ;;
  translate-three-values)
    # A View rendered with transform [{translate: [10, 20, 0]}], then with 'rotate(90deg) translate3d(10px, 20px, 0px)',
    # each beside the same transform whose translate has two values, and the View's transform read from the rendered
    # output.
    view_tests=packages/react-native/Libraries/Components/View/__tests__
    cp /reproducer/fantom/TranslateThreeValues-itest.js "$view_tests/"
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || verdict 2 "the tester did not build"
    run_fantom "$view_tests/TranslateThreeValues-itest.js"
    [ "$fantom_status" -eq 0 ] &&
      verdict 0 "a translate of three values whose z is 0 renders the transform a translate of two values renders, and a string's translate3d() keeps the rotation before it"
    alone_failed='✕ moves the View as the same translate of two values does'
    beside_failed="✕ keeps a string transform's translate3d() and the rotation before it"
    alone_dropped='Expected \[\{"translate": \[[^]]*\]\}\] but received undefined\.'
    beside_dropped='Expected \[\{"rotateZ": "[^"]*"\}, \{"translate": \[[^]]*\]\}\] but received undefined\.'
    if grep -qF "$alone_failed" <<<"$fantom_output" && grep -qF "$beside_failed" <<<"$fantom_output" &&
      grep -qE "$alone_dropped" <<<"$fantom_output" && grep -qE "$beside_dropped" <<<"$fantom_output"; then
      verdict 1 "translate: [10, 20, 0] and 'rotate(90deg) translate3d(10px, 20px, 0px)' each leave the View with no transform, where translate: [10, 20] and 'rotate(90deg) translate(10px, 20px)' render one"
    fi
    verdict 2 "TranslateThreeValues-itest.js failed another way"
    ;;
  concurrent-testers-null-runtime)
    # The stock Debug tester runs View-itest.js once through yarn fantom, which leaves the test's bundle in .out, then
    # 16 testers at a time on that bundle, as yarn fantom starts them; then the same with the inspector off.
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || exit 1
    yarn fantom packages/react-native/Libraries/Components/View/__tests__/View-itest.js
    bundle=$(find private/react-native-fantom/.out/js-builds -path '*/run-*/*-View-itest.js.bundle.js' -print -quit)
    echo "bundle $bundle"
    echo "== the stock tester"
    run_testers_at_once "$bundle" 200 16
    git apply /reproducer/fantom/tester-inspector-off.patch
    build || exit 1
    echo "== the tester with enableInspector = false"
    run_testers_at_once "$bundle" 200 16
    ;;
  jest-does-not-exit)
    # One stock Fantom test, each line of its output stamped with the time it was printed, then the same run with
    # Jest's --detectOpenHandles.
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    build || exit 1
    yarn fantom packages/react-native/Libraries/Components/View/__tests__/View-itest.js 2>&1 | stamp_lines
    stamp_line "yarn fantom exited"
    yarn fantom packages/react-native/Libraries/Components/View/__tests__/View-itest.js --detectOpenHandles 2>&1 |
      stamp_lines
    stamp_line "yarn fantom --detectOpenHandles exited"
    ;;
  crash-prints-no-stack)
    # A Fantom test whose native call writes through a null pointer in faultOnNullWrite, run on the stock tester, then
    # with InstallFailureSignalHandler in main, then with HAVE_SIGACTION defined in glog's config.h, then with OS_LINUX
    # kept there as well. The verdict reads the stock tester's report.
    trap 'verdict 2 "a step failed: $BASH_COMMAND"' ERR
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    git apply /reproducer/fantom/null-write-in-clear-all-images.patch
    cp /reproducer/fantom/NativeCrash-itest.js private/react-native-fantom/src/__tests__/
    crash_test=private/react-native-fantom/src/__tests__/NativeCrash-itest.js
    # buildFantomTester's only input is the tester's CMake build tree, so Gradle calls it up to date after a change to
    # glog's config.h; --rerun has CMake decide what to rebuild.
    stage() {
      build || verdict 2 "the tester did not build"
      ./gradlew --quiet :private:react-native-fantom:buildFantomTester --rerun
      echo "== $1"
      run_fantom "$crash_test"
    }
    stage "the stock tester"
    stock_output=$fantom_output
    git apply /reproducer/fantom/install-failure-signal-handler.patch
    stage "InstallFailureSignalHandler in main"
    git apply /reproducer/fantom/glog-config-sigaction.patch
    stage "and HAVE_SIGACTION in glog's config.h"
    git apply /reproducer/fantom/glog-config-keep-os-linux.patch
    stage "and OS_LINUX kept in glog's config.h"
    patched_names_frame=no
    grep -q 'faultOnNullWrite()' <<<"$fantom_output" && patched_names_frame=yes
    grep -q 'faultOnNullWrite()' <<<"$stock_output" && verdict 0 "the stock tester's crash report names faultOnNullWrite()"
    if grep -q 'signal: SIGSEGV' <<<"$stock_output" && ! grep -qF '*** SIGSEGV' <<<"$stock_output"; then
      verdict 1 "the stock tester dies of SIGSEGV and prints no stack; with the three patches, the report names faultOnNullWrite(): $patched_names_frame"
    fi
    verdict 2 "the stock tester's run ended another way"
    ;;
  stale-tester-after-react-common-change)
    # View-itest.js on the stock tester; then a write through a null pointer added to ReactInstance::loadScript in
    # ReactCommon, the tester built again as CI builds it, and View-itest.js again; then buildFantomTester rerun and
    # View-itest.js once more.
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    view_test=packages/react-native/Libraries/Components/View/__tests__/View-itest.js
    build || exit 1
    echo "== the stock tester"
    sha256sum private/react-native-fantom/build/tester/fantom_tester
    yarn fantom "$view_test" 2>&1 | grep --extended-regexp '^(PASS|FAIL)|Command failed|^Tests:' || true
    git apply /reproducer/fantom/null-write-in-load-script.patch
    echo "== ReactInstance::loadScript writes through a null pointer; yarn workspace @react-native/fantom build"
    yarn workspace @react-native/fantom build 2>&1 | grep --extended-regexp 'FantomTester|BUILD' || true
    sha256sum private/react-native-fantom/build/tester/fantom_tester
    yarn fantom "$view_test" 2>&1 | grep --extended-regexp '^(PASS|FAIL)|Command failed|^Tests:' || true
    echo "== ./gradlew :private:react-native-fantom:buildFantomTester --rerun"
    ./gradlew :private:react-native-fantom:buildFantomTester --rerun 2>&1 | grep --extended-regexp 'FantomTester|BUILD' || true
    sha256sum private/react-native-fantom/build/tester/fantom_tester
    yarn fantom "$view_test" 2>&1 | grep --extended-regexp '^(PASS|FAIL)|Command failed|^Tests:' || true
    ;;
  raw-props-out-of-order-read)
    # fantom/RawPropsOrder.cpp, built in the tester's CMake tree against the tester's libraries, with
    # raw-props-parser-compared-keys.patch counting what RawPropsParser::at does: it parses one set of raw props through
    # View's props alone, through a props struct that reads a key of its own after them and through one that reads
    # width again after them.
    export CXXFLAGS=-Wno-error=deprecated-literal-operator
    git apply /reproducer/fantom/raw-props-parser-compared-keys.patch
    cat >> private/react-native-fantom/tester/CMakeLists.txt <<'CMAKE'

add_executable(raw_props_order /reproducer/fantom/RawPropsOrder.cpp)
get_target_property(fantom_tester_libraries fantom_tester LINK_LIBRARIES)
target_link_libraries(raw_props_order PRIVATE ${fantom_tester_libraries})
CMAKE
    build || exit 1
    tester_cache=$(find private/react-native-fantom/build -name CMakeCache.txt \
      -exec grep -l '^CMAKE_PROJECT_NAME:STATIC=fantom_tester$' {} +)
    tree=$(dirname "$tester_cache")
    if ! cmake --build "$tree" --target raw_props_order > /tmp/raw_props_order-build.log 2>&1; then
      grep --extended-regexp 'error:|undefined' /tmp/raw_props_order-build.log | head -n 40
      tail -n 20 /tmp/raw_props_order-build.log
      exit 1
    fi
    "$tree/raw_props_order"
    ;;
  *)
    echo "unknown case $case_name" >&2
    exit 2
    ;;
esac

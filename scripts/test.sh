#!/usr/bin/env bash
# Runs every automated check of the project and reports each one separately:
#
#   1. Python checks (string catalogs, SQL migration, mock semantics)
#   2. XCTest (BarkerTests) on an iOS simulator, including the integration tests
#      against the bundled mock JMAP server (started here, so port 8099 has to be free)
#   3. Mac Catalyst build of the app and both extensions
#
# Usage: scripts/test.sh [--skip-catalyst] [--tsan]
#
# Environment:
#   BARKER_SIMULATOR_ID   simulator UDID to test on (default: an iPhone that isn't running)
#   DERIVED_DATA          derived data path (default: build/DerivedData)
#
# Builds run unsigned (CODE_SIGNING_ALLOWED=NO): no Keychain entitlement, no push. Test
# those on a signed device build.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
DERIVED="${DERIVED_DATA:-$ROOT/build/DerivedData}"
LOGS="$ROOT/build/test-logs"
mkdir -p "$LOGS"

SKIP_CATALYST=0
TSAN_ARGS=()
for arg in "$@"; do
    case "$arg" in
        --skip-catalyst) SKIP_CATALYST=1 ;;
        --tsan) TSAN_ARGS=(-enableThreadSanitizer YES) ;;
        *) echo "unknown argument: $arg" >&2; exit 2 ;;
    esac
done

# README suggests MOCK_* settings for manual runs; exported ones would fail the tests.
unset ${!MOCK_@}
MOCK_HOST="127.0.0.1:8099"
MOCK_PORT="${MOCK_HOST##*:}"
MOCK_PID=""
MOCK_PROBLEM=""
BOOTED_SIMULATOR=""
declare -a RESULTS=()
FAILED=0

record() {
    RESULTS+=("$1: $2")
    case "$2" in
        passed|"not run"*) ;;
        *) FAILED=1 ;;
    esac
}

cleanup() {
    if [ -n "$MOCK_PID" ]; then kill "$MOCK_PID" 2>/dev/null; fi
    # Otherwise every run would leave one more simulator running, since the next one picks
    # a simulator that isn't.
    if [ -n "$BOOTED_SIMULATOR" ]; then xcrun simctl shutdown "$BOOTED_SIMULATOR" 2>/dev/null; fi
}
trap cleanup EXIT

mock_up() {
    [ "$(curl -s --max-time 2 -o /dev/null -w '%{http_code}' -u demo@barker.app:demo "http://$MOCK_HOST/.well-known/jmap")" = "200" ]
}

# 1. Python checks
if python3 -m unittest discover -s Tests -p 'test_*.py' > "$LOGS/python.log" 2>&1; then
    record "Python checks" passed
else
    record "Python checks" failed
fi

# Mock server: always our own. One that already runs may come from an older checkout or
# carry MOCK_* settings, and new tests then fail for no visible reason.
if (exec 3<> "/dev/tcp/${MOCK_HOST%:*}/$MOCK_PORT") 2>/dev/null; then
    owner="$(lsof -nP -t -iTCP:"$MOCK_PORT" -sTCP:LISTEN 2>/dev/null | head -1)"
    MOCK_PROBLEM="port $MOCK_PORT is in use${owner:+ by process $owner}; stop it and run again"
else
    (cd MockServer && exec python3 -m mock_jmap_server) > "$LOGS/mock-server.log" 2>&1 &
    MOCK_PID=$!
    for _ in $(seq 1 20); do mock_up && break; sleep 0.5; done
    mock_up || MOCK_PROBLEM="mock server did not start, see $LOGS/mock-server.log"
fi
if [ -n "$MOCK_PROBLEM" ]; then echo "$MOCK_PROBLEM" >&2; fi

# 2. XCTest on a simulator. Booted up front: a simulator xcodebuild boots itself is shut
# down again afterwards, which can stall the run for minutes after a failure.
# Runtimes older than the app's deployment target can't run it.
MINIMUM_IOS="$(sed -n 's/.*IPHONEOS_DEPLOYMENT_TARGET = \([0-9]*\).*/\1/p' Barker.xcodeproj/project.pbxproj | sort -n | tail -1)"
SIMULATOR_ID="${BARKER_SIMULATOR_ID:-$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
devices = json.load(sys.stdin)["devices"]
phones = []
for runtime, entries in devices.items():
    version = re.search(r"[.]iOS-([0-9]+)", runtime)
    if version and int(version[1]) >= int(sys.argv[1]):
        phones += [d for d in entries if d["name"].startswith("iPhone")]
# A simulator nobody is using first: the test host replaces an installed Barker there.
phones.sort(key=lambda d: d["state"] != "Shutdown")
print(phones[0]["udid"] if phones else "")
' "${MINIMUM_IOS:-0}")}"
if [ -n "$MOCK_PROBLEM" ]; then
    record "XCTest (iOS simulator)" "blocked ($MOCK_PROBLEM)"
elif [ -z "$SIMULATOR_ID" ]; then
    record "XCTest (iOS simulator)" "blocked (no iPhone simulator with iOS $MINIMUM_IOS or later)"
else
    # Fails for one that is already running, which then stays up afterwards.
    if xcrun simctl boot "$SIMULATOR_ID" 2>/dev/null; then BOOTED_SIMULATOR="$SIMULATOR_ID"; fi
    xcrun simctl bootstatus "$SIMULATOR_ID" -b > /dev/null 2>&1
    if TEST_RUNNER_BARKER_MOCK_JMAP="$MOCK_HOST" xcodebuild test \
        -project Barker.xcodeproj -scheme Barker \
        -destination "platform=iOS Simulator,id=$SIMULATOR_ID" \
        -derivedDataPath "$DERIVED" -collect-test-diagnostics never CODE_SIGNING_ALLOWED=NO ${TSAN_ARGS[@]+"${TSAN_ARGS[@]}"} \
        > "$LOGS/xctest.log" 2>&1; then
        record "XCTest (iOS simulator)" passed
    else
        record "XCTest (iOS simulator)" failed
    fi
    grep -E "Executed [0-9]+ tests?" "$LOGS/xctest.log" | tail -1
    grep -E "' skipped \(" "$LOGS/xctest.log" | sed 's/^/  skipped: /'
fi

# 3. Mac Catalyst build
if [ "$SKIP_CATALYST" = 1 ]; then
    record "Mac Catalyst build" "not run (--skip-catalyst)"
elif xcodebuild build -project Barker.xcodeproj -scheme Barker \
    -destination 'generic/platform=macOS,variant=Mac Catalyst' \
    -derivedDataPath "$DERIVED-catalyst" CODE_SIGNING_ALLOWED=NO \
    > "$LOGS/catalyst.log" 2>&1; then
    record "Mac Catalyst build" passed
else
    record "Mac Catalyst build" failed
fi

echo
echo "Results (logs in $LOGS):"
for line in "${RESULTS[@]}"; do echo "  $line"; done
exit "$FAILED"

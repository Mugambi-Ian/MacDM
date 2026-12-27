#!/bin/zsh
# Runs the tests. Tests start and stop the range server themselves.
#   scripts/test.sh            everything
#   scripts/test.sh Engine     one module (MacDMEngineTests)
#   MACDM_SKIP_UI_TESTS=1      skip the UI tests, which take over the screen
set -euo pipefail
cd "${0:A:h}/.."
package=Packages/MacDMCore

# The tests of RAR need a 7-Zip that can decompress it. Where it cannot be had they are skipped.
if [[ -z ${MACDM_TEST_RAR_7ZZ:-} ]]; then
    if tool=$(scripts/build-7zz.sh | tail -1) && [[ -x $tool ]]; then
        export MACDM_TEST_RAR_7ZZ=$tool
    else
        print -u2 "No 7-Zip with RAR support: the tests that need one are skipped."
    fi
fi

if (( $# > 1 )); then print -u2 "usage: scripts/test.sh [module]"; exit 64; fi
if (( $# == 1 )); then
    module=MacDM${1#MacDM}
    if [[ ! -d $package/Tests/${module}Tests ]]; then print -u2 "No tests for \"$1\""; exit 64; fi
    exec swift test --package-path $package --parallel --filter "^${module}Tests\."
fi

print "== Range server"
python3 Tools/rangeserver/test_rangeserver.py
print "== Web extension"
Extensions/WebExtension/tests/run.sh
print "== BitTorrent tracker"
python3 Tools/bttracker/test_tracker.py
print "== Stream encryption reference"
python3 Tools/mse/test_mse.py
print "== Version 1 torrent reference"
python3 Tools/bep3/test_bep3.py
print "== Version 2 torrent reference"
python3 Tools/bep52/test_bep52.py
print "== uTP reference"
python3 Tools/utp/test_utp.py
print "== Package"
swift test --package-path $package --parallel

print "== UI smoke tests"
if grep -q "^  MacDMUITests:" project.yml; then
    scripts/build.sh >/dev/null
    only=()
    if [[ ${MACDM_SKIP_UI_TESTS:-0} == 1 ]]; then
        print "UI tests skipped (MACDM_SKIP_UI_TESTS=1); running app unit tests only"
        only=(-only-testing:MacDMTests)
    fi
    xcodebuild -project MacDM.xcodeproj -scheme MacDM -destination "platform=macOS,arch=$(uname -m)" \
        -derivedDataPath build/DerivedData -quiet test $only
else
    print "skipped: no MacDMUITests target yet"
fi
print "All tests passed."

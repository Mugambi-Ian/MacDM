#!/bin/zsh
# Runs the tests. Tests start and stop the range server themselves.
#   scripts/test.sh            everything
#   scripts/test.sh Engine     one module (MacDMEngineTests)
set -euo pipefail
cd "${0:A:h}/.."
package=Packages/MacDMCore

if (( $# > 1 )); then print -u2 "usage: scripts/test.sh [module]"; exit 64; fi
if (( $# == 1 )); then
    module=MacDM${1#MacDM}
    if [[ ! -d $package/Tests/${module}Tests ]]; then print -u2 "No tests for \"$1\""; exit 64; fi
    exec swift test --package-path $package --parallel --filter "^${module}Tests\."
fi

print "== Range server"
python3 Tools/rangeserver/test_rangeserver.py
print "== Package"
swift test --package-path $package --parallel

print "== UI smoke tests"
if grep -q "^  MacDMUITests:" project.yml; then
    scripts/build.sh >/dev/null
    xcodebuild -project MacDM.xcodeproj -scheme MacDM -destination "platform=macOS,arch=$(uname -m)" \
        -derivedDataPath build/DerivedData -quiet test
else
    print "skipped: no MacDMUITests target yet"
fi
print "All tests passed."

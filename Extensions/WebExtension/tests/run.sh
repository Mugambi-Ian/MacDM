#!/bin/zsh
# Runs the extension's tests in the JavaScript shell that ships with macOS.
set -euo pipefail
cd "${0:A:h}"
jsc=/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc
# The summary line is checked too: a run that stalls on a promise would otherwise exit with 0.
output=$($jsc -m run.js) || { print -r -- "$output"; exit 1; }
print -r -- "$output"
print -r -- "$output" | grep -q "^[1-9][0-9]* passed, 0 failed$"
# The packaging step, including the Safari manifest variant.
python3 ../../SafariContainer/test_package_extension.py

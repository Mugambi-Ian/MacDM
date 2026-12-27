#!/bin/zsh
# Builds MacDM.app into build/ and prints its path.
#   scripts/build.sh [--release] [--install]
# MACDM_ADHOC=1 signs ad-hoc; so does a Mac without an "Apple Development" identity.
set -euo pipefail
cd "${0:A:h}/.."
root=$PWD

configuration=Debug
install=0
for argument in "$@"; do
    case $argument in
        --release) configuration=Release ;;
        --install) install=1 ;;
        *) print -u2 "usage: scripts/build.sh [--release] [--install]"; exit 64 ;;
    esac
done

if ! command -v xcodegen >/dev/null; then
    print -u2 "XcodeGen is missing. Install it with: brew install xcodegen"
    exit 1
fi

# Signing (spec/12 section 3). Identity and team are read here and never stored in tracked files.
export MACDM_SIGN_IDENTITY="-" MACDM_TEAM_ID=""
if [[ ${MACDM_ADHOC:-0} != 1 ]]; then
    hash=$(security find-identity -v -p codesigning | awk '/"Apple Development/ { print $2; exit }')
    if [[ -n $hash ]]; then
        # The team is the certificate's organisational unit.
        team=$(security find-certificate -a -c "Apple Development" -Z -p \
            | awk -v hash="$hash" '/^SHA-1 hash:/ { found = ($3 == hash) } found && !/^SHA-/' \
            | openssl x509 -noout -subject -nameopt multiline \
            | awk -F' = ' '/organizationalUnitName/ { print $2; exit }')
        if [[ -n $team ]]; then
            MACDM_SIGN_IDENTITY="Apple Development"
            MACDM_TEAM_ID=$team
        fi
    fi
fi
if [[ $MACDM_SIGN_IDENTITY == "-" ]]; then print "Signing: ad-hoc"; else print "Signing: Apple Development"; fi

mkdir -p build

# Web extension (spec/07 sections 5.1 and 5.2): the folder the app bundles for Chromium browsers,
# and the Safari variant that becomes the resources of the app extension.
for variant in chromium:WebExtension safari:Safari; do
    python3 -B Extensions/SafariContainer/package_extension.py ${variant%:*} \
        Extensions/WebExtension build/generated/${variant#*:}
done

# The archive tool the app carries (spec/08 section 5): Homebrew's 7-Zip cannot unpack RAR.
scripts/build-7zz.sh >/dev/null

xcodegen generate --quiet --spec project.yml --project "$root"

log=build/build.log
if ! xcodebuild -project MacDM.xcodeproj -scheme MacDM -configuration $configuration \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath build/DerivedData \
    build >$log 2>&1; then
    grep -E "(error|warning):" $log | sort -u >&2 || tail -40 $log >&2
    print -u2 "Build failed. Full log: $root/$log"
    exit 1
fi

# Compiler warnings are already errors; this catches the rest (asset catalog, plists, linker).
if warnings=$(grep -E "^($root/.*|ld|.*xcodeproj): warning:" $log | sort -u) && [[ -n $warnings ]]; then
    print -u2 "$warnings"
    print -u2 "Build has warnings in project code."
    exit 1
fi

app=$root/build/DerivedData/Build/Products/$configuration/MacDM.app
codesign --verify --deep --strict "$app"

if (( install )); then
    target=/Applications/MacDM.app
    if [[ -e $target ]]; then
        read -q "answer?Replace $target? [y/N] " || { print; print "Not installed."; exit 1; }
        print
        rm -rf "$target"
    fi
    ditto "$app" "$target"
    app=$target
fi
print "$app"

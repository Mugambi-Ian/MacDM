#!/bin/zsh
# Puts a 7-Zip that can unpack RAR into build/generated/Helpers/7zz, for the app to carry.
#
# Homebrew's 7-Zip is built without the RAR decoders, so it lists RAR archives and cannot unpack
# them. This builds 7-Zip from its author's source with them. The source is pinned by version and
# hash; it is downloaded once per Mac and the built tool is kept in a cache outside the checkout,
# so a second checkout or worktree needs no network.
#
# The RAR decoders carry the unRAR licence (unpacking only); it is bundled next to 7-Zip's own.
set -euo pipefail
cd "${0:A:h}/.."

version=26.06
sha256=63bbf0ede83e4286ec8a2905ed732a12acc36dd4771984d870b054240ce761fa
url=https://github.com/ip7z/7zip/archive/refs/tags/$version.tar.gz

cache=${MACDM_TOOL_CACHE:-$HOME/Library/Caches/local.macdm.build}/7zip-$version
helpers=build/generated/Helpers
licences=build/generated/ThirdParty/7-Zip

has_rar() { "$1" i 2>/dev/null | grep -Eq '^ +D? +[0-9A-F]+ +Rar5$' }

if [[ ! -x $cache/7zz ]] || ! has_rar $cache/7zz; then
    case $(uname -m) in
        arm64) makefile=cmpl_mac_arm64.mak ;;
        x86_64) makefile=cmpl_mac_x64.mak ;;
        *) print -u2 "7-Zip: no makefile for $(uname -m)"; exit 1 ;;
    esac
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    print "7-Zip $version: downloading the source"
    curl -sS -L --fail -m 600 -A curl -o $work/source.tar.gz $url
    if [[ $(shasum -a 256 $work/source.tar.gz | cut -d' ' -f1) != $sha256 ]]; then
        print -u2 "7-Zip: the downloaded source does not have the expected hash. Nothing was built."
        exit 1
    fi
    tar -xzf $work/source.tar.gz -C $work
    print "7-Zip $version: compiling"
    source=$work/7zip-$version
    if ! make -C $source/CPP/7zip/Bundles/Alone2 -f ../../$makefile O=_o -j$(sysctl -n hw.ncpu) >$work/build.log 2>&1; then
        tail -30 $work/build.log >&2
        print -u2 "7-Zip: the build failed."
        exit 1
    fi
    built=$source/CPP/7zip/Bundles/Alone2/_o/7zz
    if ! has_rar $built; then
        print -u2 "7-Zip: the built tool has no RAR decoder."
        exit 1
    fi
    mkdir -p $cache
    cp $source/DOC/License.txt $source/DOC/unRarLicense.txt $source/DOC/copying.txt $cache/
    # Last, and by rename: its presence says the cache is complete.
    cp $built $cache/7zz.new
    mv $cache/7zz.new $cache/7zz
fi

mkdir -p $helpers $licences
for file in License.txt unRarLicense.txt copying.txt; do
    cmp -s $cache/$file $licences/$file || cp $cache/$file $licences/$file
done
cmp -s $cache/7zz $helpers/7zz || { cp $cache/7zz $helpers/7zz.new && mv $helpers/7zz.new $helpers/7zz }
print $PWD/$helpers/7zz

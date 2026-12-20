#!/bin/sh
# Lossless add-ons (tweak/Sources/Shared/LosslessAddons) on the Mac: every file compiled as the tweak compiles it,
# check.m run against mock-addon.py on loopback, then the Lossless coordinator that calls the add-ons
# (harness/lossless/coordinator.sh, which needs Theos's Logos).
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
src="$here/../../tweak/Sources"
addons="$src/Shared/LosslessAddons"
out=$(mktemp -d)
server=
cleanup() {
    if [ -n "$server" ]; then kill "$server" 2>/dev/null || true; fi
    rm -rf "$out"
}
trap cleanup EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
target="$(uname -m)-apple-ios17.0-macabi"
frameworks="$sdk/System/iOSSupport/System/Library/Frameworks"

# The files the check doesn't link: the Keychain list and the settings page.
xcrun clang -target "$target" -fobjc-arc -fsyntax-only -Wall -Werror -Wno-deprecated-declarations \
    -isysroot "$sdk" -iframework "$frameworks" -I"$src" "$addons/SGAddonStore.m"
xcrun clang -target "$target" -fobjc-arc -fsyntax-only -Wall -Werror -Wno-deprecated-declarations \
    -isysroot "$sdk" -iframework "$frameworks" -I"$src" "$addons/SGLosslessAddonsSettings.m"

xcrun clang -target "$target" -fobjc-arc -g -fsanitize=address -Wall -Werror -Wno-deprecated-declarations \
    -isysroot "$sdk" -iframework "$frameworks" -I"$src" \
    "$here/check.m" "$addons/SGAddonText.m" "$addons/SGAddonMatcher.m" "$addons/SGAddonClient.m" \
    "$addons/SGAddonTransfers.m" "$addons/SGAddonFetcher.m" \
    -framework UIKit -framework Foundation -framework AudioToolbox -o "$out/lossless-addons-check"

python3 "$here/mock-addon.py" --make-flac "$out/song.flac"
python3 "$here/mock-addon.py" --serve "$out" --port-file "$out/port" &
server=$!
tries=0
while [ ! -s "$out/port" ]; do
    tries=$((tries + 1))
    if [ "$tries" -gt 100 ]; then echo "lossless add-ons: the mock add-on did not start" >&2; exit 1; fi
    sleep 0.1
done
mkdir -p "$out/home"
CFFIXED_USER_HOME="$out/home" LOSSLESS_ADDONS_MOCK="http://127.0.0.1:$(cat "$out/port")" LOSSLESS_ADDONS_TMP="$out" \
    "$out/lossless-addons-check"

sh "$here/../lossless/coordinator.sh"

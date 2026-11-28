#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Package the native macOS arm64 framework slices used by the native macOS
# targets of Kernarium and Andarium. All output is written under
# .build/kernarium-macos-xcframeworks by default.
set -eu

ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
OUTPUT=${KERNARIUM_MACOS_XCFRAMEWORK_OUTPUT:-"$ROOT_DIR/.build/kernarium-macos-xcframeworks"}

fail()
{
	printf '%s\n' "Kernarium/scripts/package-macos-frameworks.sh: $*" >&2
	exit 1
}

RUNTIMES=all
INCLUDE_X86_64=1
USAGE="usage: package-macos-frameworks.sh [--runtimes all|android] [--no-x86_64]"
while [ "$#" -gt 0 ]; do
	case "$1" in
	--runtimes)
		[ "$#" -ge 2 ] || fail "$USAGE"
		RUNTIMES=$2
		shift
		;;
	--no-x86_64)
		INCLUDE_X86_64=0
		;;
	-h|--help)
		printf '%s\n' "$USAGE"
		exit 0
		;;
	*) fail "$USAGE" ;;
	esac
	shift
done

case "$RUNTIMES" in
all|android) ;;
*) fail "--runtimes takes all or android: $RUNTIMES" ;;
esac

find_tool()
{
	variable=$1
	shift
	for candidate in "$@"; do
		tool_path=$(command -v "$candidate" 2>/dev/null || true)
		if [ -n "$tool_path" ]; then
			eval "$variable=\$tool_path"
			return
		fi
	done
	fail "required packaging tool is unavailable: $*"
}

find_tool XCODEBUILD xcodebuild
find_tool CMAKE cmake
find_tool OTOOL otool
find_tool STRIP strip
find_tool PYTHON python3

RUNTIME_4K="KRuntime_6_18_4K"
RUNTIME_X86_64_4K="KRuntime_x86_64_6_18_4K"
RUNTIME_ANDROID_4K="KRuntime_Android_6_18_4K"

MACOS_RUNTIME_4K="$ROOT_DIR/.build/kernarium-runtime-macos/Kernarium/Runtime/$RUNTIME_4K.framework"
MACOS_RUNTIME_X86_64="$ROOT_DIR/.build/kernarium-runtime-macos-x86_64/Kernarium/Runtime/$RUNTIME_X86_64_4K.framework"
MACOS_RUNTIME_ANDROID="$ROOT_DIR/.build/kernarium-runtime-macos-android-4k/Kernarium/Runtime/$RUNTIME_ANDROID_4K.framework"
MACOS_GPU_PREFIX=${KERNARIUM_MACOS_GPU_PREFIX:-"$ROOT_DIR/.build/dependencies/apple-gpu-vulkan-experiment/macos-arm64"}
MACOS_GPU="$MACOS_GPU_PREFIX/Frameworks"
GPU_FRAMEWORKS="MesaEGL MesaGallium KosmicKrisp"

"$ROOT_DIR/dependencies/build-apple-gpu.sh" --platform macos \
	--prefix "$MACOS_GPU_PREFIX" --verify-only

[ -d "$MACOS_RUNTIME_ANDROID" ] ||
	fail "missing macOS Android runtime framework: $MACOS_RUNTIME_ANDROID"
if [ "$RUNTIMES" = all ]; then
	[ -d "$MACOS_RUNTIME_4K" ] ||
		fail "missing macOS Linux arm64 runtime framework: $MACOS_RUNTIME_4K"
	if [ "$INCLUDE_X86_64" -eq 1 ]; then
		[ -d "$MACOS_RUNTIME_X86_64" ] ||
			fail "missing macOS Linux x86_64 runtime framework: $MACOS_RUNTIME_X86_64"
	fi
fi
for framework in $GPU_FRAMEWORKS; do
	[ -d "$MACOS_GPU/$framework.framework" ] ||
		fail "missing macOS GPU framework: $MACOS_GPU/$framework.framework"
done

OUTPUT_PARENT=$(dirname -- "$OUTPUT")
mkdir -p -- "$OUTPUT_PARENT"
OUTPUT_PARENT=$(CDPATH= cd -- "$OUTPUT_PARENT" && pwd -P)
OUTPUT="$OUTPUT_PARENT/$(basename -- "$OUTPUT")"
STAGE=$(mktemp -d "$OUTPUT_PARENT/.kernarium-macos-xcframeworks.XXXXXX")
DEEP_STAGE=$(mktemp -d "$OUTPUT_PARENT/.kernarium-macos-deep-frameworks.XXXXXX")
cleanup()
{
	for stage_dir in "$DEEP_STAGE" "$STAGE"; do
		if [ -n "${stage_dir:-}" ] && [ -d "$stage_dir" ]; then
			"$CMAKE" -E remove_directory "$stage_dir"
		fi
	done
}
trap cleanup EXIT HUP INT TERM

# The App Store requires every embedded framework to carry a privacy manifest
# naming its required-reason APIs. The runtime reaches stat, fstat and lstat
# (file times) and mach_absolute_time (the boot clock); Mesa adds statvfs (the
# free space it checks before writing). Declaring more than a slice uses is
# allowed, so all packaged frameworks share one manifest.
write_privacy_manifest()
{
	[ -d "$1" ] || return 0
	"$PYTHON" - "$1/PrivacyInfo.xcprivacy" <<'PY'
import plistlib, sys
manifest = {
    "NSPrivacyTracking": False,
    "NSPrivacyTrackingDomains": [],
    "NSPrivacyCollectedDataTypes": [],
    "NSPrivacyAccessedAPITypes": [
        {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryFileTimestamp",
         "NSPrivacyAccessedAPITypeReasons": ["C617.1"]},
        {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategorySystemBootTime",
         "NSPrivacyAccessedAPITypeReasons": ["35F9.1"]},
        {"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryDiskSpace",
         "NSPrivacyAccessedAPITypeReasons": ["85F4.1", "E174.1"]},
    ],
}
with open(sys.argv[1], "wb") as handle:
    plistlib.dump(manifest, handle)
PY
}

create_macos_xcframework()
{
	name=$1
	framework_path=$2
	dsym_path=$3
	set -- -create-xcframework -framework "$framework_path"
	if [ -d "$dsym_path" ]; then
		set -- "$@" -debug-symbols "$dsym_path"
	fi
	"$XCODEBUILD" "$@" -output "$STAGE/$name.xcframework"
	[ -f "$STAGE/$name.xcframework/Info.plist" ] ||
		fail "$name XCFramework was not created"
}

# macOS app validation rejects a shallow embedded framework, while the GPU
# prefix keeps every framework flat for the prefix verifier.  Rebuild one
# with the versioned (deep) layout Xcode embeds.
deep_macos_framework()
{
	name=$1
	source_framework=$2
	dest="$DEEP_STAGE/$name/$name.framework"
	rm -rf -- "$DEEP_STAGE/$name"
	mkdir -p "$dest/Versions/A/Resources"
	for entry in "$source_framework"/*; do
		entry_name=$(basename -- "$entry")
		if [ "$entry_name" = Info.plist ]; then
			cp "$entry" "$dest/Versions/A/Resources/Info.plist"
		else
			cp -R "$entry" "$dest/Versions/A/$entry_name"
		fi
	done
	ln -s A "$dest/Versions/Current"
	ln -s "Versions/Current/$name" "$dest/$name"
	ln -s Versions/Current/Resources "$dest/Resources"
	write_privacy_manifest "$dest/Versions/A/Resources"
	printf '%s\n' "$dest"
}

if [ "$RUNTIMES" = all ]; then
	write_privacy_manifest "$MACOS_RUNTIME_4K/Versions/A/Resources"
	create_macos_xcframework "$RUNTIME_4K" "$MACOS_RUNTIME_4K" "$MACOS_RUNTIME_4K.dSYM"
	if [ "$INCLUDE_X86_64" -eq 1 ]; then
		write_privacy_manifest "$MACOS_RUNTIME_X86_64/Versions/A/Resources"
		create_macos_xcframework "$RUNTIME_X86_64_4K" "$MACOS_RUNTIME_X86_64" "$MACOS_RUNTIME_X86_64.dSYM"
	fi
fi
write_privacy_manifest "$MACOS_RUNTIME_ANDROID/Versions/A/Resources"
create_macos_xcframework "$RUNTIME_ANDROID_4K" "$MACOS_RUNTIME_ANDROID" "$MACOS_RUNTIME_ANDROID.dSYM"

for framework in $GPU_FRAMEWORKS; do
	create_macos_xcframework "$framework" \
		"$(deep_macos_framework "$framework" \
			"$MACOS_GPU/$framework.framework")" \
		"$MACOS_GPU_PREFIX/dSYMs/$framework.framework.dSYM"
done

for optional_xcframework in \
	"$ROOT_DIR/.build/dependencies/ios-zstd/LibZstd.xcframework" \
	"$ROOT_DIR/.build/dependencies/ios-storage/GPTFDisk.xcframework"; do
	if [ -d "$optional_xcframework" ]; then
		cp -R "$optional_xcframework" "$STAGE/"
	fi
done

publish=0
"$PYTHON" "$ROOT_DIR/dependencies/publish-prefix.py" "$STAGE" "$OUTPUT" || publish=$?
case $publish in
0) STAGE= ;;
1)
	publish=0
	"$PYTHON" "$ROOT_DIR/dependencies/publish-prefix.py" --swap "$STAGE" "$OUTPUT" || publish=$?
	[ "$publish" -eq 0 ] || fail "could not replace published macOS XCFrameworks: $OUTPUT"
	if [ -L "$STAGE" ]; then
		rm -f -- "$STAGE"
		STAGE=
	fi
	;;
*) fail "could not publish macOS XCFrameworks: $OUTPUT" ;;
esac
printf '%s\n' "published native macOS XCFrameworks: $OUTPUT"

#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 DEPENDENCY_PREFIX [iphoneos|iphonesimulator|mac-designed-for-ipad] [additional CMake arguments...]" >&2
    exit 2
fi
prefix=$(cd "$1" && pwd)
destination=${2:-iphoneos}
sdk=$destination
if [[ "$destination" == mac-designed-for-ipad ]]; then
    sdk=iphoneos
fi
shift
if [[ $# -gt 0 ]]; then shift; fi
case "$sdk" in
    iphoneos|iphonesimulator) ;;
    *) echo "Unsupported SDK: $sdk" >&2; exit 2 ;;
esac
source_dir=$(cd "$(dirname "$0")/../.." && pwd)
build_dir=${OPENMW_IOS_BUILD_DIR:-"$source_dir/build-$destination"}
export PKG_CONFIG_LIBDIR="$prefix/lib/pkgconfig:$prefix/share/pkgconfig"
export PKG_CONFIG_PATH=
cmake -S "$source_dir" -B "$build_dir" -G Ninja \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sdk" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_PREFIX_PATH="$prefix" \
    -DCMAKE_FIND_ROOT_PATH="$prefix" \
    -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
    -DLUA_HAS_CUSTOM_ALLOCATOR=ON \
    -DOPENMW_USE_SYSTEM_YAML_CPP=OFF \
    "$@"
cmake --build "$build_dir" --target openmw --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-12}"

python3 "$source_dir/scripts/ios-bundle-libraries.py" "$build_dir/bin/openmw.app" "$prefix"

if [[ "$destination" == mac-designed-for-ipad ]]; then
    wrapper="$build_dir/OpenMW.app"
    mkdir -p "$wrapper/Wrapper"
    ditto "$build_dir/bin/openmw.app" "$wrapper/Wrapper/openmw.app"
    ln -sfn Wrapper/openmw.app "$wrapper/WrappedBundle"
    echo "Mac wrapper: $wrapper (sign the inner iOS app before launch)"
fi

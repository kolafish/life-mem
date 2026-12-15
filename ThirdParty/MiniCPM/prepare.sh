#!/bin/bash
# Build the text-only backend for iPhone. Nothing is downloaded by the app.
set -euo pipefail
revision=eefebf4e399a3cc99119cb097d6f4c9e8f329365
root="$HOME/Library/Developer/LifeMem/MiniCPM"
dest="$root/$revision"
if [[ -s "$dest/libMiniCPM.a" && -s "$dest/include/llama.h" ]]; then
    echo "MiniCPM $revision is installed."
    exit 0
fi
mkdir -p "$root"
work=$(mktemp -d "$root/build.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
src="$work/source"
build="$work/build"
install="$work/output"
git init -q "$src"
git -C "$src" fetch --depth=1 "${1:-https://github.com/tc-mb/llama.cpp-omni.git}" "$revision"
git -C "$src" checkout -q --detach "$revision"
cmp "$(dirname "$0")/llama-license.txt" "$src/LICENSE"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CC="$(xcrun --sdk iphoneos --find clang)"
export CXX="$(xcrun --sdk iphoneos --find clang++)"
export PATH="$(dirname "$CC"):$PATH"
cmake -S "$src" -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$(xcrun --sdk iphoneos --show-sdk-path)" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0 \
    -DGGML_CCACHE=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_BLAS=ON -DBUILD_SHARED_LIBS=OFF \
    -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_SERVER=OFF \
    "-DCMAKE_CXX_FLAGS=-I\"$src/common\" -DGGML_KQ_MASK_PAD=64" \
    "-DCMAKE_C_FLAGS=-I\"$src/common\" -DGGML_KQ_MASK_PAD=64"
cmake --build "$build" --target llama --parallel 4
mkdir -p "$install/include"
cp "$src/include/llama.h" "$src/ggml/include/"*.h "$install/include/"
xcrun --sdk iphoneos libtool -static -o "$install/libMiniCPM.a" \
    "$build/src/libllama.a" "$build/ggml/src/"libggml*.a \
    "$build/ggml/src/ggml-metal/libggml-metal.a" "$build/ggml/src/ggml-blas/libggml-blas.a"
mv "$install" "$dest"

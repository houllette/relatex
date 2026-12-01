#!/bin/sh
# Invoked by elixir_make. Only the NIF is installed into the OTP application.
set -eu

release=v1.5.0
os=$(uname -s)
case "$(uname -m)-$os" in
  arm64-Darwin) target=aarch64-apple-darwin; sha=cdf06dfb2fdeefff0fe5e9ddd3bf1c85ebf23153d49ca70adc270149045e69cf ;;
  x86_64-Darwin) target=x86_64-apple-darwin; sha=17a65321ec361a9dcd0ac064134e58d13d676199fffa29afa167ed8d5ad19174 ;;
  aarch64-Linux) target=aarch64-unknown-linux-gnu; sha=9c0491239ab8b410b585b2369d119f40ec95563b30358d34f2aaaa5c78b3e569 ;;
  x86_64-Linux) target=x86_64-unknown-linux-gnu; sha=4e4bebe971a9745ec262ffa410d54480631ed980195ebd0f6dcf68be06e0f398 ;;
  *) echo "Relatex requires a native macOS or glibc Linux build on arm64 or x86_64." >&2; exit 1 ;;
esac
if [ "$os" = Linux ] && ! getconf GNU_LIBC_VERSION >/dev/null 2>&1; then
  echo "The Relate Linux release requires glibc." >&2
  exit 1
fi

out="$MIX_APP_PATH/priv/relatex_nif.so"
mkdir -p "$MIX_APP_PATH/priv"
work=$(mktemp -d "$MIX_APP_PATH/.relatex-native.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
if [ -n "${RELATEX_FFI_DIR:-}" ]; then
  sdk=$(cd "$RELATEX_FFI_DIR" && pwd)
else
  sdk="${XDG_CACHE_HOME:-$HOME/.cache}/relatex/$release/$target/$sha"
  if [ ! -f "$sdk/librelate_ffi.a" ]; then
    mkdir -p "$sdk/include"
    # Stage on the cache filesystem so concurrent installers publish complete files atomically.
    stage=$(mktemp -d "$sdk/.download.XXXXXXXX")
    trap 'rm -rf "$work" "$stage"' EXIT
    url="https://github.com/relatedb/relate/releases/download/$release/relate-ffi-$target.tar.gz"
    echo "Fetching Relate $release for $target" >&2
    curl -fsSL --retry 2 --max-time 120 "$url" -o "$stage/ffi.tar.gz"
    (
      cd "$stage"
      if command -v sha256sum >/dev/null; then
        echo "$sha  ffi.tar.gz" | sha256sum -c -
      else
        echo "$sha  ffi.tar.gz" | shasum -a 256 -c -
      fi
      tar -xzf ffi.tar.gz ./include/relate.h ./librelate_ffi.a
      mv include/relate.h "$sdk/include/relate.h"
      mv librelate_ffi.a "$sdk/librelate_ffi.a"
    )
  fi
fi
archive="$sdk/librelate_ffi.a"
test -r "$archive" || { echo "Missing native archive: $archive" >&2; exit 1; }
cc=${CC:-cc}
# The stamp also detects a source removal, a toolchain switch, or an SDK override.
{
  printf '%s\n' "$target" "$cc" "$sdk" "$ERTS_INCLUDE_DIR"
  cksum scripts/build-native.sh c_src/*.c c_src/*.h "$sdk/include/relate.h" "$ERTS_INCLUDE_DIR/erl_nif.h"
} > "$work/build-key"
if [ -f "$out" ] && [ ! "$archive" -nt "$out" ] && cmp -s "$work/build-key" "$MIX_APP_PATH/.relatex-build"; then
  exit 0
fi
if [ "$os" = Darwin ]; then
  set -- -bundle -undefined dynamic_lookup -Wl,-exported_symbol,_nif_init -framework CoreFoundation
else
  set -- -shared -Wl,--exclude-libs,ALL -lm -ldl -lpthread
fi
"$cc" -std=c11 -O2 -fPIC -fvisibility=hidden -Wall -Wextra -Werror -I"$ERTS_INCLUDE_DIR" -I"$sdk/include" \
  c_src/*.c "$archive" "$@" -o "$work/relatex_nif.so"
mv "$work/relatex_nif.so" "$out"
mv "$work/build-key" "$MIX_APP_PATH/.relatex-build"

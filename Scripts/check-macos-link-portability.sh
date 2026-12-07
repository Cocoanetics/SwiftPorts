#!/bin/bash
# Checks that macOS release products link no Homebrew / /usr/local dylib
# (issue #320). Such a dylib is built for the build machine's macOS, not
# the package deployment target, and is absent on a user's Mac.
#
# Usage: Scripts/check-macos-link-portability.sh [--allow-known-321] [product…]
#
# Builds the products (default: zstd tar git gh) with `swift build -c
# release`, saves the log, and fails if
#   - the log has a "building for macOS-…, but linking with dylib … which
#     was built for newer version" linker warning, or
#   - `otool -L` on a product lists a dylib under /opt/homebrew or /usr/local.
#
# --allow-known-321  report-only mode for the dylibs issue #321 removes:
#   swift-archive's CArchive still links Homebrew liblzma / libzstd, so tar,
#   git and gh carry them until #321 lands. With this flag those two
#   libraries are listed as "known (#321)" and don't fail the check; any
#   other offending dylib still does. Drop the flag once #321 is merged.
#
# Extra `swift build` options go in SWIFT_BUILD_FLAGS (e.g. --scratch-path).
# The log is written to $LINK_LOG (default: <bin-path>/link-portability.log).
set -u
cd "$(dirname "$0")/.."

allow_known=0
products=()
for arg in "$@"; do
    case "$arg" in
        --allow-known-321) allow_known=1 ;;
        -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "error: unknown option $arg" >&2; exit 2 ;;
        *) products+=("$arg") ;;
    esac
done
[ ${#products[@]} -eq 0 ] && products=(zstd tar git gh)

# shellcheck disable=SC2206 # SWIFT_BUILD_FLAGS is a word list on purpose
flags=(-c release ${SWIFT_BUILD_FLAGS:-})
bin_path=$(swift build "${flags[@]}" --show-bin-path) || exit 2
log=${LINK_LOG:-$bin_path/link-portability.log}
mkdir -p "$(dirname "$log")"
: > "$log"

for product in "${products[@]}"; do
    # Remove the product so it is relinked and the linker warnings reach the log.
    rm -f "$bin_path/$product"
    echo "== swift build ${flags[*]} --product $product" | tee -a "$log"
    if ! swift build "${flags[@]}" --product "$product" >> "$log" 2>&1; then
        tail -40 "$log"
        echo "error: building $product failed (log: $log)" >&2
        exit 2
    fi
done

is_known_321() {
    [ "$allow_known" -eq 1 ] || return 1
    case "$(basename "$1")" in
        liblzma.*dylib|libzstd.*dylib) return 0 ;;
    esac
    return 1
}

failures=0
known=0

pattern='building for macOS-[^,]*, but linking with dylib .* which was built for newer version'
while IFS= read -r line; do
    dylib=$(printf '%s\n' "$line" | sed -n "s/.*linking with dylib '\{0,1\}\([^' ]*\).*/\1/p")
    if is_known_321 "$dylib"; then
        echo "known (#321): $line"
        known=$((known + 1))
    else
        echo "FAIL: $line"
        failures=$((failures + 1))
    fi
done < <(grep -E "$pattern" "$log" | sort -u)

for product in "${products[@]}"; do
    binary=$bin_path/$product
    if [ ! -f "$binary" ]; then
        echo "FAIL: $binary not found"
        failures=$((failures + 1))
        continue
    fi
    while IFS= read -r dylib; do
        if is_known_321 "$dylib"; then
            echo "known (#321): $product links $dylib"
            known=$((known + 1))
        else
            echo "FAIL: $product links $dylib"
            failures=$((failures + 1))
        fi
    done < <(otool -L "$binary" | awk 'NR > 1 { print $1 }' | grep -E '^(/opt/homebrew|/usr/local)/')
done

echo "checked: ${products[*]} (log: $log)"
if [ "$failures" -gt 0 ]; then
    echo "error: $failures non-portable link(s)" >&2
    exit 1
fi
[ "$known" -gt 0 ] && echo "ok, with $known known #321 link(s) reported" || echo "ok: no Homebrew or /usr/local dylibs"
exit 0

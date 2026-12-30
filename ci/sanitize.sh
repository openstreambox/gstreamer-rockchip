#!/usr/bin/env bash
# Run from a fresh source checkout. The ordinary matrix still runs the
# shell contracts, whose external gst-inspect is not sanitizer-linked.
set -euo pipefail

case "${1:-}" in
  asan)
    sanitize=address,undefined
    export ASAN_OPTIONS=halt_on_error=1:detect_leaks=1:exitcode=65
    export LSAN_OPTIONS=exitcode=65
    export UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=65
    ;;
  tsan)
    sanitize=thread
    workspace=${GITHUB_WORKSPACE:-$PWD}
    [[ "$workspace" = /* && -s "$workspace/ci/tsan.supp" ]] || {
      echo "Missing absolute TSan suppression file under $workspace" >&2
      exit 1
    }
    export TSAN_OPTIONS="halt_on_error=1:exitcode=66:suppressions=$workspace/ci/tsan.supp:print_suppressions=1"
    ;;
  *) echo 'usage: bash ci/sanitize.sh asan|tsan' >&2; exit 2 ;;
esac

build="$PWD/build-$1"
mkdir "$build" # Refuse an old Meson configuration or test inventory.
runtime=$(gcc -print-file-name="lib$1.so")
[[ -f "$runtime" ]] || { echo "Missing GCC runtime: $runtime" >&2; exit 1; }
export CC="${CC:-gcc}"
export CFLAGS="${CFLAGS:-} -fno-omit-frame-pointer -fno-sanitize-recover=all"
meson setup "$build" -Dbuildtype=debug -Db_ndebug=false \
  -Drkximage=disabled -Dkmssrc=disabled -Drockchipmpp=enabled -Drga=enabled \
  -Dglib-asserts=enabled -Dgobject-cast-checks=enabled \
  -Db_sanitize="$sanitize"
meson compile -C "$build"

# Meson replaces LD_PRELOAD for mock tests. Use its registered commands
# and environments, but put GCC's runtime before the instrumented mock.
cd "$build"
jq -ce '
  map(select(.name != "rockchipmpp plugin registration and properties" and
             .name != "rockchiprga d5 exact quality limits")) |
  if length < 15 or (unique_by(.name) | length) != length or
     any(.[]; (.cmd[0] | startswith(env.PWD + "/") | not))
  then error("missing or unexpected C test command") else .[] end
' meson-info/intro-tests.json > c-tests.jsonl

unset GST_CHECKS GST_CHECKS_IGNORE MPP_DECODER_SEAM_ACCOUNTING_ONLY
export GST_REGISTRY_FORK=no
while IFS= read -r test; do
  name=$(jq -er '.name' <<< "$test")
  printf '== %s: %s ==\n' "$1" "$name"
  limit=$(jq -er '.timeout | select(. > 0)' <<< "$test")
  jq --raw-output0 '.cmd[]' <<< "$test" > command.args
  jq --raw-output0 --arg runtime "$runtime" '
    .env | .LD_PRELOAD = ($runtime + (if .LD_PRELOAD then ":" + .LD_PRELOAD else "" end)) |
    to_entries[] | "\(.key)=\(.value)"
  ' <<< "$test" > test.env
  mapfile -d '' -t cmd < command.args
  mapfile -d '' -t vars < test.env
  export GST_REGISTRY_1_0="$build/${cmd[0]##*/}.registry"
  timeout --kill-after=5 "$limit" env "${vars[@]}" "${cmd[@]}" < /dev/null
done < c-tests.jsonl

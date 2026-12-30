#!/usr/bin/env bash
# Run from a fresh source checkout. The ordinary matrix still runs the
# shell contracts, whose external gst-inspect is not sanitizer-linked.
set -euo pipefail

# Each fork with live workers can spend a second in TSan finalization.
# Keep that window and Check isolation, but bound two serial groups separately.
run_tsan_harness() {
  local limit=$1 inventory group selected log executed
  shift
  local -a run=(timeout --kill-after=5 "$limit" "$@")
  "${run[@]}" --list-tests > harness.list
  inventory=$(jq -Rse '
    split("\n") |
    if .[-4] != "Running suite(s): rockchipmpp" or
       .[-3] != "100%: Checks: 0, Failures: 0, Errors: 0" or
       (.[-2] | test("^Check suite mpp_gstharness ran in [0-9]+[.][0-9]+s \\(tests failed: 0\\)$") | not) or
       .[-1] != ""
    then error("incomplete GstCheck listing") else .[:-4] end |
    if length < 44 or length != (unique | length) or
       any(.[]; test("^Test: test_[A-Za-z0-9_]+$") | not)
    then error("missing, duplicate or malformed GstHarness cases")
    else map(ltrimstr("Test: ")) end
  ' harness.list) || exit 1

  for group in 1 2; do
    selected=$(jq -er --argjson group "$group" '
      (if $group == 1 then .[:24] else .[24:] end) | join(",")
    ' <<< "$inventory")
    log="$PWD/harness-$group.log"
    [[ ! -e $log ]] || { echo "Stale Check log: $log" >&2; exit 1; }
    echo "== TSan GstHarness group $group =="
    GST_CHECKS="$selected" CK_LOG_FILE_NAME="$log" "${run[@]}"
    # Check writes one line per executed case. Compare in registration order,
    # including multiplicity, rather than trusting just its exit or count.
    executed=$(jq -Rse --arg selected "$selected" '
      ($selected | split(",")) as $expected |
      split("\n") |
      (.[1:-3] | map(
        if test("^(?:[^:]+/)?mpp_gstharness[.]c:[0-9]+:P:caps:test_[A-Za-z0-9_]+:0: Passed$")
        then split(":")[4] else null end
      )) as $actual |
      select(.[0] == "Running suite rockchipmpp" and
        .[-3:] == ["Results for all suites run:",
          "100%: Checks: \($expected | length), Failures: 0, Errors: 0", ""] and
        $actual == $expected) | $actual
    ' "$log") || {
      echo "Missing or unexpected GstHarness results in group $group" >&2
      exit 1
    }
    printf '%s\n' "$executed" >> harness.executed
    cat "$log"
  done
  jq -se --argjson inventory "$inventory" 'length == 2 and add == $inventory' \
    harness.executed > /dev/null || { echo 'Incomplete GstHarness coverage' >&2; exit 1; }
}

# The focused regression sources the same scheduler without building plugins.
if [[ ${BASH_SOURCE[0]} != "$0" ]]; then return; fi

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
glib=
if [[ $1 == tsan ]]; then
  # GLib's internal GMutex atomics order the pool-spawner queue. Stock
  # builds hide that handoff from TSan. Build only the matching core.
  version=$(pkg-config --modversion glib-2.0)
  [[ $version == 2.84.4 ]] || {
    echo "No verified TSan GLib source for $version" >&2
    exit 1
  }
  curl --fail --location --proto '=https' --max-time 60 -o glib.tar.xz \
    "https://download.gnome.org/sources/glib/2.84/glib-$version.tar.xz"
  echo '8a9ea10943c36fc117e253f80c91e477b673525ae45762942858aef57631bb90  glib.tar.xz' | sha256sum -c -
  tar xf glib.tar.xz
  meson setup glib-build "glib-$version" --wrap-mode=nodownload \
    -Dbuildtype=debug -Db_sanitize=thread -Dtests=false -Dinstalled_tests=false \
    -Dintrospection=disabled -Dman-pages=disabled -Ddocumentation=false \
    -Dnls=disabled -Dsysprof=disabled -Ddtrace=disabled -Dsystemtap=disabled
  ninja -C glib-build -j3 glib/libglib-2.0.so.0.8400.4
  glib="$build/glib-build/glib/libglib-2.0.so.0"
  bash "$workspace/ci/tsan-glib.test.sh" "$glib" "$version"
fi

jq -ce --arg mode "$1" '
  map(select(.name != "rockchipmpp plugin registration and properties" and
             .name != "rockchiprga d5 exact quality limits")) |
  if length < 15 or (unique_by(.name) | length) != length or
     ($mode == "tsan" and (map(select(.name == "rockchipmpp GstHarness factories and caps")) | length) != 1) or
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
  jq --raw-output0 --arg runtime "$runtime" --arg glib "$glib" '
    .env | .LD_PRELOAD = ($runtime + (if .LD_PRELOAD then ":" + .LD_PRELOAD else "" end)) |
    if $glib != "" then .LD_PRELOAD += ":" + $glib else . end |
    to_entries[] | "\(.key)=\(.value)"
  ' <<< "$test" > test.env
  mapfile -d '' -t cmd < command.args
  mapfile -d '' -t vars < test.env
  export GST_REGISTRY_1_0="$build/${cmd[0]##*/}.registry"
  if [[ $1 == tsan && $name == 'rockchipmpp GstHarness factories and caps' ]]; then
    run_tsan_harness "$limit" env "${vars[@]}" "${cmd[@]}" < /dev/null
  else
    timeout --kill-after=5 "$limit" env "${vars[@]}" "${cmd[@]}" < /dev/null
  fi
done < c-tests.jsonl

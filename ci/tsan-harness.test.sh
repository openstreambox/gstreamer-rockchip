#!/usr/bin/env bash
# Exercise the scheduler with Check's listing and result formats, including
# a new case beyond the original 44 and misleading successful exits.
set -euo pipefail

if [[ ${1:-} == fixture ]]; then
  if [[ ${2:-} == --list-tests ]]; then
    printf 'Test: test_%s\n' {1..24}
    case "$fault" in
      short) printf 'Test: test_%s\n' {25..43} ;;
      empty) ;;
      duplicate|malformed)
        printf 'Test: test_%s\n' {25..44}
        if [[ $fault == duplicate ]]; then echo 'Test: test_1'; else echo 'Test: test_*'; fi
        ;;
      list_error) exit 66 ;;
      *) printf 'Test: test_%s\n' {25..45} ;;
    esac
    echo 'Running suite(s): rockchipmpp'
    echo '100%: Checks: 0, Failures: 0, Errors: 0'
    echo 'Check suite mpp_gstharness ran in 0.000s (tests failed: 0)'
    exit 0
  fi

  [[ -n ${GST_CHECKS:-} ]] || { echo 'unsplit harness' >&2; exit 124; }
  printf '%s\n' "$GST_CHECKS" >> dispatched
  IFS=, read -ra names <<< "$GST_CHECKS"
  if [[ ${names[0]} == test_25 ]]; then
    case "$fault" in
      missing) unset 'names[20]' ;;
      overlap) names[0]=test_1 ;;
      repeated) names[0]=test_26 ;;
      bad_record) names[0]='test_25:unexpected' ;;
      no_log) exit 0 ;;
      empty_log) : > "$CK_LOG_FILE_NAME"; exit 0 ;;
      timeout) exec tail -f /dev/null ;;
    esac
  fi
  {
    echo 'Running suite rockchipmpp'
    printf '../tests/mpp_gstharness.c:123:P:caps:%s:0: Passed\n' "${names[@]}"
    echo 'Results for all suites run:'
    echo "100%: Checks: ${#names[@]}, Failures: 0, Errors: 0"
  } > "$CK_LOG_FILE_NAME"
  if [[ $fault == late_error ]]; then exit 66; fi
  exit 0
fi

here=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
cd "$scratch"
check() {
  local status=0
  export fault=$1
  mkdir "$fault"
  (cd "$fault" && bash -c '
    source "$1/sanitize.sh"
    run_tsan_harness 1 env bash "$1/tsan-harness.test.sh" fixture
  ' _ "$here") > "$fault/output" 2>&1 || status=$?
  if [[ $status != "$2" ]]; then
    cat "$fault/output" >&2
    echo "$fault: expected $2, got $status" >&2
    exit 1
  fi
}
check complete 0
{
  printf 'test_1'
  printf ',test_%s' {2..24}
  printf '\ntest_25'
  printf ',test_%s' {26..45}
  printf '\n'
} > expected
diff -u expected complete/dispatched
for fault in short empty duplicate malformed; do
  check "$fault" 1
  # A later rejection of a bad pass record is not listing validation.
  [[ ! -e $fault/dispatched ]] || { echo "$fault: dispatched invalid inventory" >&2; exit 1; }
done
for fault in missing overlap repeated bad_record no_log empty_log; do
  check "$fault" 1
done
check list_error 66
check late_error 66
check timeout 124
echo 'TSan harness scheduling checks passed'

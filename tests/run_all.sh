#!/usr/bin/env bash
# Run every LeVIX test file and aggregate the per-file totals.
# Exit code is non-zero when any file fails, crashes, or prints no summary.
#
# Usage: tests/run_all.sh [--verbose]

set -uo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root" || exit 1

verbose=0
[[ ${1:-} == "--verbose" ]] && verbose=1

mapfile -t files < <(find tests -name 'test_*.lua' -not -path '*/helpers/*' | sort)
if [[ ${#files[@]} -eq 0 ]]; then
	printf 'run_all: no test files found\n' >&2
	exit 1
fi

total_passed=0
total_failed=0
total_skipped=0
bad=0

for file in "${files[@]}"; do
	output=$(nvim --headless -u tests/minimal_init.lua -l "$file" 2>&1)
	code=$?
	[[ $verbose -eq 1 ]] && printf '%s\n' "$output"

	line=$(printf '%s\n' "$output" | grep -E '[0-9]+ passed, [0-9]+ failed, [0-9]+ skipped' | tail -1)
	if [[ ! $line =~ ([0-9]+)\ passed,\ ([0-9]+)\ failed,\ ([0-9]+)\ skipped ]]; then
		printf '%-52s NO SUMMARY (exit %d)\n' "$file" "$code"
		bad=1
		continue
	fi

	passed=${BASH_REMATCH[1]}
	failed=${BASH_REMATCH[2]}
	skipped=${BASH_REMATCH[3]}

	printf '%-52s %3d passed %3d failed %3d skipped\n' "$file" "$passed" "$failed" "$skipped"

	((total_passed += passed))
	((total_failed += failed))
	((total_skipped += skipped))
	if [[ $code -ne 0 || $failed -ne 0 ]]; then
		bad=1
	fi
done

printf '%-52s %3d passed %3d failed %3d skipped\n' "TOTAL" "$total_passed" "$total_failed" "$total_skipped"

if [[ $bad -ne 0 ]]; then
	printf 'run_all: FAILED\n' >&2
	exit 1
fi
printf 'run_all: OK\n'
exit 0

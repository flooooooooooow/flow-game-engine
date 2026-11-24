#!/bin/sh
# Runs the tests in tests/nature/. Each test is a program whose main returns 0 on success and prints a
# PASS line. Usage: tools/run_nature_tests.sh [name ...]   (names without .flow, for example nature_clear_roads)
# Programs whose name starts with nature_bench are measurements and are not run here.
cd "$(dirname "$0")/.." || exit 1
if [ $# -gt 0 ]; then
    tests=""
    for n in "$@"; do tests="$tests tests/nature/$n.flow"; done
else
    tests=$(ls tests/nature/nature_*.flow | grep -v nature_bench)
fi
pass=0
fail=0
for t in $tests; do
    name=$(basename "$t" .flow)
    out=$(nice -n 10 flow run "$t" 2>&1)
    if echo "$out" | grep -q "^PASS $name" && echo "$out" | grep -q "Exit code: 0"; then
        echo "PASS  $name"
        pass=$((pass + 1))
    else
        echo "FAIL  $name"
        echo "$out" | grep -E "^FAIL|error:|Exit code" | head -8
        fail=$((fail + 1))
    fi
done
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]

#!/bin/sh
# Runs every test in tests/fx/. Each test is a program whose main returns 0 on success and prints a PASS line.
# Usage: tools/run_fx_tests.sh [name ...]   (names without fx_test_ or .flow)
#        tools/run_fx_tests.sh bench        frame cost of every effect at 1440 x 900 and 2880 x 1800 (takes several minutes)
#        tools/run_fx_tests.sh scene        cost of the scene pass alone in seven states, with a pixel hash per state
cd "$(dirname "$0")/.." || exit 1
mkdir -p build scratch
if [ "$1" = "bench" ]; then
    exec flow run tests/fx/fx_bench.flow
fi
if [ "$1" = "scene" ]; then
    exec flow run tests/fx/fx_bench_scene.flow
fi
if [ $# -gt 0 ]; then
    tests=""
    for n in "$@"; do tests="$tests tests/fx/fx_test_$n.flow"; done
else
    tests=$(ls tests/fx/fx_test_*.flow)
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

#!/usr/bin/env bash
# run the test N times, 4 in parallel to emulate CI load
for i in 1 2 3 4 5 6 7 8; do
  ( bash .agents/scripts/tests/test-pulse-runner-health-helper.sh 2>&1 | grep -E "FAIL|Tests run" | sed "s/^/[$i] /" ) &
done
wait

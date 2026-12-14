#!/usr/bin/env bash
export HOME="$PWD/.agent-tmp-sh/home"; rm -rf "$HOME"; mkdir -p "$HOME"
export RUNNER_HEALTH_STATE_FILE="$HOME/state.json"
fail=0
for n in $(seq 1 15); do
  rm -rf "$HOME/state.json"*
  pids=()
  for i in $(seq 1 12); do bash .agents/scripts/pulse-runner-health-helper.sh record-outcome worker_runtime_missing "o/r#$i" >/dev/null 2>&1 & pids+=($!); done
  for p in "${pids[@]}"; do wait "$p" || true; done
  c=$(jq -r '.consecutive_zero_attempts' "$RUNNER_HEALTH_STATE_FILE"); l=$(jq -r '.last_outcomes|length' "$RUNNER_HEALTH_STATE_FILE")
  [[ "$c" == 12 && "$l" == 12 ]] || { echo "iter $n c=$c l=$l"; fail=$((fail+1)); }
done
echo fails=$fail

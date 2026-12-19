#!/usr/bin/env bats
# tests/unit/scrum-state/test_atomic-lib.bats — exercises atomic_write helper.

setup() {
  # Force jsonschema CLI for deterministic, sandbox-friendly runs.
  # ajv-cli (npx) needs network + npm cache write access not available in CI sandbox.
  export SCRUM_VALIDATOR_OVERRIDE=jsonschema-cli
  PROJECT_ROOT="$(cd "${BATS_TEST_DIRNAME}/../../.." && pwd)"
  TEST_TMP="$(mktemp -d /tmp/claude/atomic-lib-test.XXXXXX 2>/dev/null || mktemp -d "${TMPDIR:-/tmp}/atomic-lib-test.XXXXXX")"
  cd "$TEST_TMP" || exit 1
  mkdir -p .scrum docs/contracts/scrum-state
  cp "$PROJECT_ROOT/docs/contracts/scrum-state/backlog.schema.json" docs/contracts/scrum-state/
  # Minimal valid-shape backlog for the tests
  printf '{"items":[]}\n' > .scrum/backlog.json
}

teardown() {
  if [ -n "${TEST_TMP:-}" ] && [ -d "$TEST_TMP" ]; then
    rm -rf "$TEST_TMP"
  fi
}

@test "atomic_write writes file atomically and validates against schema" {
  run env SCRUM_VALIDATOR_OVERRIDE=jsonschema-cli bash -c "cd '$TEST_TMP' && source '$PROJECT_ROOT/scripts/scrum/lib/errors.sh' && source '$PROJECT_ROOT/scripts/scrum/lib/atomic.sh' && atomic_write .scrum/backlog.json '.items += [{\"id\":\"pbi-001\",\"title\":\"x\",\"status\":\"draft\"}]' docs/contracts/scrum-state/backlog.schema.json"
  [ "$status" -eq 0 ]
  run jq -r '.items[0].id' "$TEST_TMP/.scrum/backlog.json"
  [ "$output" = "pbi-001" ]
}

@test "atomic_write rejects schema-invalid result and leaves file untouched" {
  cp "$TEST_TMP/.scrum/backlog.json" "$TEST_TMP/before.json"
  run env SCRUM_VALIDATOR_OVERRIDE=jsonschema-cli bash -c "cd '$TEST_TMP' && source '$PROJECT_ROOT/scripts/scrum/lib/errors.sh' && source '$PROJECT_ROOT/scripts/scrum/lib/atomic.sh' && atomic_write .scrum/backlog.json '.items += [{\"id\":\"BAD-ID\",\"title\":\"x\",\"status\":\"draft\"}]' docs/contracts/scrum-state/backlog.schema.json"
  [ "$status" -ne 0 ]
  [[ "$output" == *"E_SCHEMA"* ]]
  run diff "$TEST_TMP/.scrum/backlog.json" "$TEST_TMP/before.json"
  [ "$status" -eq 0 ]
}

@test "atomic_write serializes concurrent writers via mkdir lock" {
  for i in 1 2 3 4 5; do
    env SCRUM_VALIDATOR_OVERRIDE=jsonschema-cli bash -c "cd '$TEST_TMP' && source '$PROJECT_ROOT/scripts/scrum/lib/errors.sh' && source '$PROJECT_ROOT/scripts/scrum/lib/atomic.sh' && atomic_write .scrum/backlog.json \".items += [{\\\"id\\\":\\\"pbi-00${i}\\\",\\\"title\\\":\\\"x\\\",\\\"status\\\":\\\"draft\\\"}]\" docs/contracts/scrum-state/backlog.schema.json" &
  done
  wait
  run jq '.items | length' "$TEST_TMP/.scrum/backlog.json"
  [ "$output" = "5" ]
}

@test "atomic_write fails clearly when file does not exist" {
  rm -f "$TEST_TMP/.scrum/backlog.json"
  run env SCRUM_VALIDATOR_OVERRIDE=jsonschema-cli bash -c "cd '$TEST_TMP' && source '$PROJECT_ROOT/scripts/scrum/lib/errors.sh' && source '$PROJECT_ROOT/scripts/scrum/lib/atomic.sh' && atomic_write .scrum/backlog.json '.items += []' docs/contracts/scrum-state/backlog.schema.json"
  [ "$status" -eq 67 ]
  [[ "$output" == *"E_FILE_MISSING"* ]]
}

@test "errors.sh fail emits stderr with code and fixed exit" {
  run bash -c "source '$PROJECT_ROOT/scripts/scrum/lib/errors.sh' && fail E_INVALID_ARG 'missing pbi-id'"
  [ "$status" -eq 64 ]
  [[ "$output" == *"E_INVALID_ARG"* ]]
  [[ "$output" == *"missing pbi-id"* ]]
}

# --- lock primitive: mkdir nominates, owner.pid decides ---------------------
# uutils coreutils < 0.11 (default mkdir on Ubuntu 25.10 / 26.04) exits 0 for
# the loser of a `mkdir <dir>` race, so a bare-mkdir lock admitted two writers
# and dropped an update (first seen as a flaky concurrency test on the
# ubuntu-26.04 runner). The shim below makes that outcome deterministic: it
# reports success whenever the directory already exists.

_use_lying_mkdir() {
  mkdir -p "$TEST_TMP/shim"
  cat > "$TEST_TMP/shim/mkdir" <<'SH'
#!/bin/sh
/bin/mkdir "$@" 2>/dev/null && exit 0
for last; do :; done
[ -d "$last" ]
SH
  chmod +x "$TEST_TMP/shim/mkdir"
}

# lock_lib <snippet> — evaluate <snippet> with errors.sh + atomic.sh sourced.
lock_lib() {
  bash -c "cd '$TEST_TMP' && source '$PROJECT_ROOT/scripts/scrum/lib/errors.sh' && source '$PROJECT_ROOT/scripts/scrum/lib/atomic.sh' && $1"
}

@test "_try_lock admits one holder, records owner.pid, and _release_lock frees it" {
  run lock_lib '_try_lock .scrum/a.lock.d && [ "$(cat .scrum/a.lock.d/owner.pid)" = "$$" ] && ! _try_lock .scrum/a.lock.d && _release_lock .scrum/a.lock.d && [ ! -e .scrum/a.lock.d ] && _try_lock .scrum/a.lock.d && echo OK'
  [ "$status" -eq 0 ]
  [ "$output" = "OK" ]
}

@test "a held lock is not handed out when mkdir falsely reports success" {
  _use_lying_mkdir
  run lock_lib '_try_lock .scrum/b.lock.d'
  [ "$status" -eq 0 ]
  # Sanity: the shim really does lie about the held directory.
  run "$TEST_TMP/shim/mkdir" .scrum/b.lock.d
  [ "$status" -eq 0 ]
  PATH="$TEST_TMP/shim:$PATH" SCRUM_LOCK_TIMEOUT=0.2 run lock_lib '_acquire_lock .scrum/b.lock.d'
  [ "$status" -eq 66 ]
  [[ "$output" == *"E_LOCK_TIMEOUT"* ]]
}

@test "a legacy lock dir without owner.pid still counts as held" {
  mkdir -p .scrum/c.lock.d
  SCRUM_LOCK_TIMEOUT=0.2 run lock_lib '_acquire_lock .scrum/c.lock.d'
  [ "$status" -eq 66 ]
}

@test "atomic_write loses no update when mkdir falsely reports success" {
  _use_lying_mkdir
  local target=".scrum/backlog.json"
  for i in 1 2 3 4 5 6 7 8; do
    PATH="$TEST_TMP/shim:$PATH" lock_lib "atomic_write $target \".items += [{\\\"id\\\":\\\"pbi-00${i}\\\",\\\"title\\\":\\\"x\\\",\\\"status\\\":\\\"draft\\\"}]\" docs/contracts/scrum-state/backlog.schema.json" &
  done
  wait
  run jq '.items | length' "$TEST_TMP/$target"
  [ "$output" = "8" ]
  [ ! -e "$TEST_TMP/.scrum/locks/backlog.json.lock.d" ]
}

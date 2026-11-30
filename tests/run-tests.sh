#!/usr/bin/env bash
# Integration tests for scripts/deploy-pterodactyl.sh with a mocked curl.
set -euo pipefail

# Git Bash on Windows rewrites arguments that look like absolute paths.
export MSYS_NO_PATHCONV=1

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/scripts/deploy-pterodactyl.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
cp "$ROOT/tests/fake-curl.sh" "$TMP/bin/curl"
chmod +x "$TMP/bin/curl"
printf 'fake jar content' >"$TMP/plugin.jar"

export PATH="$TMP/bin:$PATH"
export PTERODACTYL_URL="https://panel.test"
export PTERODACTYL_API_KEY="test-key"
export PTERODACTYL_SERVER_ID="abc123"
export CURL_LOG="$TMP/curl.log"
export GITHUB_OUTPUT="$TMP/github_output"

PASSED=0
FAILED=0

reset() {
  : >"$CURL_LOG"
  : >"$GITHUB_OUTPUT"
  unset LIST_PLUGINS_JSON LIST_UPDATE_JSON SIGNED_STATUS LEGACY_STATUS
  unset SIGNED_UPLOAD_STATUS WRITE_STATUS DOWNLOAD_FILE
  unset PTERODACTYL_TARGET PTERODACTYL_UPLOAD_METHOD PTERODACTYL_DRY_RUN
  unset PTERODACTYL_SKIP_IF_UNCHANGED PTERODACTYL_RESTART
}

fail() {
  echo "not ok - $*" >&2
  echo "--- curl log ---" >&2
  cat "$CURL_LOG" >&2 || true
  echo "--- outputs ---" >&2
  cat "$GITHUB_OUTPUT" >&2 || true
  FAILED=$((FAILED + 1))
}

ok() {
  echo "ok - $*"
  PASSED=$((PASSED + 1))
}

assert_output() {
  local name=$1 expected=$2
  local actual
  actual=$(sed -n "s/^${name}=//p" "$GITHUB_OUTPUT" | tail -n1)
  [[ $actual == "$expected" ]] || {
    fail "$name: expected '$expected', got '$actual'"
    return 1
  }
}

assert_log() {
  grep -qF -- "$1" "$CURL_LOG" || {
    fail "expected '$1' in curl log"
    return 1
  }
}

assert_no_post() {
  if grep -q '^POST' "$CURL_LOG"; then
    fail "expected no POST requests"
    return 1
  fi
}

run_deploy() {
  "$SCRIPT" --file "$TMP/plugin.jar" --plugin-name MyPlugin "$@"
}

# ---------------------------------------------------------------- first install
reset
export LIST_PLUGINS_JSON='{"data":[]}'
export SIGNED_STATUS=404
export LEGACY_STATUS=204
if run_deploy >/dev/null 2>&1 &&
  assert_output target plugins &&
  assert_output deployed-file /plugins/MyPlugin.jar &&
  assert_output method legacy &&
  assert_log "POST https://panel.test/api/client/servers/abc123/files/upload?directory=%2Fplugins"; then
  ok "first install goes directly to plugins/ via legacy upload"
fi

# ------------------------------------------------------- update with signed URL
reset
export LIST_PLUGINS_JSON='{"data":[{"attributes":{"is_file":true,"name":"MyPlugin-1.0.jar"}}]}'
export LIST_UPDATE_JSON='{"data":[{"attributes":{"is_file":true,"name":"MyPlugin-old.jar"}},{"attributes":{"is_file":true,"name":"MyPlugin.jar"}}]}'
export SIGNED_STATUS=200
if run_deploy >/dev/null 2>&1 &&
  assert_output target update &&
  assert_output deployed-file /plugins/update/MyPlugin.jar &&
  assert_output method signed &&
  assert_log "GET https://panel.test/api/client/servers/abc123/files/upload?directory=%2Fplugins%2Fupdate" &&
  assert_log "POST https://upload.test/signed?directory=%2Fplugins%2Fupdate" &&
  assert_log "MyPlugin-old.jar"; then
  ok "update folder is used, stale jars are deleted, signed upload works"
fi

# ------------------------------------------------- write fallback (old panels)
reset
export LIST_PLUGINS_JSON='{"data":[]}'
export SIGNED_STATUS=404
export LEGACY_STATUS=404
export WRITE_STATUS=204
if run_deploy >/dev/null 2>&1 &&
  assert_output method write &&
  assert_log "POST https://panel.test/api/client/servers/abc123/files/write?file=%2Fplugins%2FMyPlugin.jar"; then
  ok "falls back to raw files/write when upload endpoints are unavailable"
fi

# ---------------------------------------------------------------------- dry run
reset
export LIST_PLUGINS_JSON='{"data":[{"attributes":{"is_file":true,"name":"MyPlugin-1.0.jar"}}]}'
export SIGNED_STATUS=200
if run_deploy --dry-run >/dev/null 2>&1 &&
  assert_output method dry-run &&
  assert_output target update &&
  assert_no_post; then
  ok "dry run resolves the plan without writing"
fi

# ----------------------------------------------- update target on first install
reset
export LIST_PLUGINS_JSON='{"data":[]}'
if run_deploy --target update >/dev/null 2>&1; then
  fail "expected --target update to fail when the plugin is not installed"
else
  ok "--target update rejects a first install"
fi

# ---------------------------------------------------------------------- restart
reset
export LIST_PLUGINS_JSON='{"data":[{"attributes":{"is_file":true,"name":"MyPlugin-1.0.jar"}}]}'
export LIST_UPDATE_JSON='{"data":[]}'
export SIGNED_STATUS=200
if run_deploy --restart >/dev/null 2>&1 &&
  assert_output restarted true &&
  assert_log "POST https://panel.test/api/client/servers/abc123/power" &&
  assert_log 'DATA {"signal":"restart"}'; then
  ok "restart signal is sent after a successful upload"
fi

# ------------------------------------------------------------ skip if unchanged
reset
export LIST_PLUGINS_JSON='{"data":[{"attributes":{"is_file":true,"name":"MyPlugin-1.0.jar"}}]}'
export LIST_UPDATE_JSON='{"data":[]}'
export DOWNLOAD_FILE="$TMP/plugin.jar"
export SIGNED_STATUS=200
if run_deploy --skip-if-unchanged >/dev/null 2>&1 &&
  assert_output method skipped &&
  assert_output skipped true &&
  assert_no_post; then
  ok "skip-if-unchanged avoids a redundant upload"
fi

echo
echo "$PASSED passed, $FAILED failed"
((FAILED == 0))

#!/usr/bin/env bash
# Minimal curl stand-in used by tests/run-tests.sh.
set -euo pipefail

out=""
url=""
method=GET
data=""
write_status=false

while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    -w) write_status=true; shift 2 ;;
    -X) method=$2; shift 2 ;;
    -H) shift 2 ;;
    -F) shift 2 ;;
    --data-binary) data=$2; shift 2 ;;
    -s | -S | -sS | -sSL | -L | --fail) shift ;;
    *) url=$1; shift ;;
  esac
done

printf '%s %s\n' "$method" "$url" >>"$CURL_LOG"
if [[ -n $data && ${#data} -lt 1000 ]]; then
  printf 'DATA %s\n' "$data" >>"$CURL_LOG"
fi

[[ -n $out ]] || out=/dev/stdout
status=200
body=""

case "$method $url" in
  GET*"/files/list?directory="*)
    if [[ $url == *update* ]]; then
      body=${LIST_UPDATE_JSON:-'{"data":[]}'}
    else
      body=${LIST_PLUGINS_JSON:-'{"data":[]}'}
    fi
    ;;
  GET*"/files/upload?directory="*)
    if [[ ${SIGNED_STATUS:-404} == 200 ]]; then
      body='{"object":"signed_url","attributes":{"url":"https://upload.test/signed"}}'
      status=200
    else
      status=${SIGNED_STATUS:-404}
    fi
    ;;
  POST*"/files/upload?directory="*)
    status=${LEGACY_STATUS:-204}
    ;;
  POST*"upload.test"*)
    status=${SIGNED_UPLOAD_STATUS:-204}
    ;;
  POST*"/files/write?file="*)
    status=${WRITE_STATUS:-204}
    ;;
  POST*"/files/delete")
    status=204
    ;;
  POST*"/power")
    status=204
    ;;
  GET*"/files/download?file="*)
    if [[ -n ${DOWNLOAD_FILE:-} ]]; then
      body=$(cat "$DOWNLOAD_FILE")
    fi
    status=200
    ;;
  *)
    status=404
    ;;
esac

if [[ -n $body ]]; then
  printf '%s' "$body" >"$out"
else
  : >"$out"
fi

if $write_status; then
  printf '%s' "$status"
fi

#!/usr/bin/env bash
#
# Deploy a plugin jar to a Pterodactyl server through the Client API.
#
# The script works both inside GitHub Actions and locally. All options can be
# provided as environment variables or command line flags (flags win).
#
# Upload transports, in order of preference:
#   1. signed upload URL      (Pterodactyl with GET /files/upload, 1.12+)
#   2. legacy multipart upload (POST /files/upload, older 1.x)
#   3. raw file write          (POST /files/write, works on every 1.x)
#
set -euo pipefail

PANEL_URL=${PTERODACTYL_URL:-}
API_KEY=${PTERODACTYL_API_KEY:-}
SERVER_ID=${PTERODACTYL_SERVER_ID:-}
PLUGIN_FILE=${PTERODACTYL_FILE:-}
PLUGIN_NAME=${PTERODACTYL_PLUGIN_NAME:-}
INSTALLED_JAR=${PTERODACTYL_INSTALLED_JAR:-}
TARGET=${PTERODACTYL_TARGET:-auto}
PLUGINS_DIR=${PTERODACTYL_PLUGINS_DIR:-plugins}
UPDATE_DIR=${PTERODACTYL_UPDATE_DIR:-}
TARGET_NAME=${PTERODACTYL_TARGET_NAME:-}
RESTART=${PTERODACTYL_RESTART:-false}
SKIP_IF_UNCHANGED=${PTERODACTYL_SKIP_IF_UNCHANGED:-false}
UPLOAD_METHOD=${PTERODACTYL_UPLOAD_METHOD:-auto}
DRY_RUN=${PTERODACTYL_DRY_RUN:-false}
VERBOSE=${PTERODACTYL_VERBOSE:-false}

HTTP_STATUS=000
METHOD=""
API_BASE=""

usage() {
  cat <<'EOF'
Usage: deploy-pterodactyl.sh [options]

Uploads a plugin jar to a Pterodactyl server using the Client API.

Required (environment variable or flag):
  --panel-url URL          Panel base URL          (PTERODACTYL_URL)
  --api-key KEY            Client API key          (PTERODACTYL_API_KEY)
  --server-id ID           Server short UUID       (PTERODACTYL_SERVER_ID)
  --file PATH              Plugin jar (glob ok)    (PTERODACTYL_FILE)
  --plugin-name NAME       Plugin name from plugin.yml (PTERODACTYL_PLUGIN_NAME)

Optional:
  --target MODE            auto|update|plugins     (PTERODACTYL_TARGET, default: auto)
  --installed-jar NAME     Existing jar name when it does not start with the
                           plugin name         (PTERODACTYL_INSTALLED_JAR)
  --plugins-dir DIR        Server plugins dir      (PTERODACTYL_PLUGINS_DIR, default: plugins)
  --update-dir DIR         Server update dir       (PTERODACTYL_UPDATE_DIR, default: <plugins-dir>/update)
  --target-name NAME       File name at destination (PTERODACTYL_TARGET_NAME, default: <plugin-name>.jar)
  --upload-method METHOD   auto|signed|legacy|write (PTERODACTYL_UPLOAD_METHOD, default: auto)
  --restart                Restart server after upload (PTERODACTYL_RESTART)
  --no-restart             Do not restart (default)
  --skip-if-unchanged      Skip upload if remote file has the same SHA-1
  --dry-run                Resolve everything, print the plan, do not write
  --verbose                Print debug details
  -h, --help               Show this help

Target modes:
  auto     update when the plugin is already installed, plugins for first install
  update   upload to the Paper update folder (applied on next restart)
  plugins  upload directly into the plugins folder (used for first install)

Examples:
  PTERODACTYL_URL=https://panel.example.com \
  PTERODACTYL_API_KEY=ptlc_... \
  PTERODACTYL_SERVER_ID=5f095019 \
  ./deploy-pterodactyl.sh --file build/libs/MyPlugin-1.0.jar --plugin-name MyPlugin

  ./deploy-pterodactyl.sh --file build/libs/MyPlugin-*.jar --plugin-name MyPlugin --dry-run
EOF
}

die() {
  if [[ ${GITHUB_ACTIONS:-} == "true" ]]; then
    echo "::error::$*"
  else
    echo "error: $*" >&2
  fi
  exit 1
}

warn() {
  if [[ ${GITHUB_ACTIONS:-} == "true" ]]; then
    echo "::warning::$*"
  else
    echo "warning: $*" >&2
  fi
}

info() { echo "$*"; }

debug() {
  if is_true "$VERBOSE"; then
    if [[ ${GITHUB_ACTIONS:-} == "true" ]]; then
      echo "::debug::$*"
    else
      echo "debug: $*" >&2
    fi
  fi
}

is_true() {
  case $(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]') in
    1 | true | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

need_value() {
  (($# >= 2)) || die "Missing value for $1"
}

parse_args() {
  while (($#)); do
    case $1 in
      --panel-url) need_value "$@"; PANEL_URL=$2; shift 2 ;;
      --api-key) need_value "$@"; API_KEY=$2; shift 2 ;;
      --server-id) need_value "$@"; SERVER_ID=$2; shift 2 ;;
      --file) need_value "$@"; PLUGIN_FILE=$2; shift 2 ;;
      --plugin-name) need_value "$@"; PLUGIN_NAME=$2; shift 2 ;;
      --target) need_value "$@"; TARGET=$2; shift 2 ;;
      --installed-jar) need_value "$@"; INSTALLED_JAR=$2; shift 2 ;;
      --plugins-dir) need_value "$@"; PLUGINS_DIR=$2; shift 2 ;;
      --update-dir) need_value "$@"; UPDATE_DIR=$2; shift 2 ;;
      --target-name) need_value "$@"; TARGET_NAME=$2; shift 2 ;;
      --upload-method) need_value "$@"; UPLOAD_METHOD=$2; shift 2 ;;
      --restart) RESTART=true; shift ;;
      --no-restart) RESTART=false; shift ;;
      --skip-if-unchanged) SKIP_IF_UNCHANGED=true; shift ;;
      --dry-run) DRY_RUN=true; shift ;;
      --verbose) VERBOSE=true; shift ;;
      -h | --help) usage; exit 0 ;;
      *) die "Unknown option: $1 (use --help)" ;;
    esac
  done
}

urlencode() {
  jq -rn --arg v "$1" '$v | @uri'
}

normalize_dir() {
  local dir=$1
  dir=${dir//\\//}
  while [[ $dir == /* ]]; do dir=${dir#/}; done
  while [[ $dir == */ ]]; do dir=${dir%/}; done
  printf '%s' "$dir"
}

validate() {
  command -v curl >/dev/null 2>&1 || die "curl is required"
  command -v jq >/dev/null 2>&1 || die "jq is required"

  [[ -n $PANEL_URL ]] || die "panel URL is required (--panel-url or PTERODACTYL_URL)"
  [[ -n $API_KEY ]] || die "API key is required (--api-key or PTERODACTYL_API_KEY)"
  [[ -n $SERVER_ID ]] || die "server id is required (--server-id or PTERODACTYL_SERVER_ID)"
  [[ -n $PLUGIN_FILE ]] || die "plugin file is required (--file or PTERODACTYL_FILE)"
  [[ -n $PLUGIN_NAME ]] || die "plugin name is required (--plugin-name or PTERODACTYL_PLUGIN_NAME)"

  [[ $PANEL_URL =~ ^https?:// ]] || die "panel URL must start with http:// or https://"
  while [[ $PANEL_URL == */ ]]; do PANEL_URL=${PANEL_URL%/}; done
  [[ $SERVER_ID =~ ^[A-Za-z0-9-]+$ ]] || die "server id contains unexpected characters: $SERVER_ID"
  [[ $INSTALLED_JAR != */* && $INSTALLED_JAR != *\\* ]] || die "installed jar name must be a plain file name: $INSTALLED_JAR"

  case $TARGET in
    auto | update | plugins) ;;
    *) die "--target must be one of: auto, update, plugins" ;;
  esac

  case $UPLOAD_METHOD in
    auto | signed | legacy | write) ;;
    *) die "--upload-method must be one of: auto, signed, legacy, write" ;;
  esac

  PLUGINS_DIR=$(normalize_dir "$PLUGINS_DIR")
  [[ -n $PLUGINS_DIR ]] || die "plugins directory must not be empty"
  [[ $PLUGINS_DIR != *..* ]] || die "plugins directory must not contain '..'"

  if [[ -z $UPDATE_DIR ]]; then
    UPDATE_DIR="$PLUGINS_DIR/update"
  fi
  UPDATE_DIR=$(normalize_dir "$UPDATE_DIR")
  [[ -n $UPDATE_DIR ]] || die "update directory must not be empty"
  [[ $UPDATE_DIR != *..* ]] || die "update directory must not contain '..'"

  API_BASE="$PANEL_URL/api/client/servers/$SERVER_ID"
}

resolve_plugin_file() {
  local -a matches=()
  while IFS= read -r match; do
    [[ -n $match ]] && matches+=("$match")
  done < <(compgen -G "$PLUGIN_FILE" || true)

  ((${#matches[@]} == 1)) || die "Expected exactly one file matching '$PLUGIN_FILE', found ${#matches[@]}"
  PLUGIN_FILE=${matches[0]}
  [[ -f $PLUGIN_FILE ]] || die "Plugin file is not a regular file: $PLUGIN_FILE"
}

request() {
  local method=$1 path=$2 data=${3-}
  local tmp code
  tmp=$(mktemp)
  local -a args
  args=(-sS -X "$method" -H "Authorization: Bearer $API_KEY" -H "Accept: application/json" -o "$tmp" -w '%{http_code}')
  if [[ -n $data ]]; then
    args+=(-H 'Content-Type: application/json' --data-binary "$data")
  fi
  if ! code=$(curl "${args[@]}" "${API_BASE}${path}"); then
    rm -f "$tmp"
    HTTP_STATUS=000
    return 1
  fi
  HTTP_STATUS=$code
  cat "$tmp"
  rm -f "$tmp"
  [[ $code =~ ^2 ]]
}

list_files() {
  local dir=$1 body
  if ! body=$(request GET "/files/list?directory=$(urlencode "/$dir")"); then
    debug "files/list '$dir' failed (HTTP $HTTP_STATUS)"
    return 1
  fi
  jq -r '.data[]? | select(.attributes.is_file == true) | .attributes.name' <<<"$body"
}

filter_plugin_jars() {
  local plugin=$1
  awk -v p="$plugin" '
    BEGIN { lp = tolower(p) }
    {
      n = tolower($0)
      if (substr(n, 1, length(lp)) != lp) next
      rest = substr(n, length(lp) + 1)
      if (rest ~ /^([._-].*)?\.jar$/) print
    }
  '
}

sha1_file() {
  if command -v sha1sum >/dev/null 2>&1; then
    sha1sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 1 "$1" | awk '{print $1}'
  else
    return 1
  fi
}

remote_sha1() {
  local path=$1 tmp
  tmp=$(mktemp)
  if ! curl -sSL --fail -H "Authorization: Bearer $API_KEY" -H "Accept: application/json" \
    -o "$tmp" "${API_BASE}/files/download?file=$(urlencode "/$path")"; then
    rm -f "$tmp"
    return 1
  fi
  sha1_file "$tmp"
  local status=$?
  rm -f "$tmp"
  return $status
}

upload_signed() {
  local dir=$1 file=$2 name=$3 body url code sep
  if ! body=$(request GET "/files/upload?directory=$(urlencode "/$dir")"); then
    debug "signed upload URL is not available (HTTP $HTTP_STATUS)"
    return 1
  fi
  url=$(jq -r '.attributes.url // empty' <<<"$body")
  [[ -n $url ]] || {
    debug "signed upload response does not contain attributes.url"
    return 1
  }

  sep='?'
  [[ $url == *\?* ]] && sep='&'
  if ! code=$(curl -sS -X POST -o /dev/null -w '%{http_code}' \
    -F "files=@${file};filename=${name}" \
    "${url}${sep}directory=$(urlencode "/$dir")"); then
    debug "signed upload request failed"
    return 1
  fi
  [[ $code =~ ^2 ]] || {
    debug "signed upload returned HTTP $code"
    return 1
  }
}

upload_legacy() {
  local dir=$1 file=$2 name=$3 code
  if ! code=$(curl -sS -X POST -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $API_KEY" -H 'Accept: application/json' \
    -F "files=@${file};filename=${name}" \
    "${API_BASE}/files/upload?directory=$(urlencode "/$dir")"); then
    debug "legacy upload request failed"
    return 1
  fi
  [[ $code =~ ^2 ]] || {
    debug "legacy upload returned HTTP $code"
    return 1
  }
}

upload_write() {
  local file=$1 remote_path=$2 code
  if ! code=$(curl -sS -X POST -o /dev/null -w '%{http_code}' \
    -H "Authorization: Bearer $API_KEY" -H 'Accept: application/json' \
    -H 'Content-Type: application/octet-stream' \
    --data-binary "@${file}" \
    "${API_BASE}/files/write?file=$(urlencode "/$remote_path")"); then
    debug "raw write request failed"
    return 1
  fi
  [[ $code =~ ^2 ]] || {
    debug "raw write returned HTTP $code"
    return 1
  }
}

upload() {
  local dir=$1 file=$2 name=$3 remote_path=$4
  case $UPLOAD_METHOD in
    signed)
      upload_signed "$dir" "$file" "$name" || die "Signed upload failed"
      METHOD="signed"
      ;;
    legacy)
      upload_legacy "$dir" "$file" "$name" || die "Legacy upload failed"
      METHOD="legacy"
      ;;
    write)
      upload_write "$file" "$remote_path" || die "Raw file write failed"
      METHOD="write"
      ;;
    auto)
      if upload_signed "$dir" "$file" "$name"; then
        METHOD="signed"
      elif upload_legacy "$dir" "$file" "$name"; then
        METHOD="legacy"
      elif upload_write "$file" "$remote_path"; then
        METHOD="write"
      else
        die "Upload failed with signed, legacy and raw write methods"
      fi
      ;;
  esac
}

set_output() {
  [[ -n ${GITHUB_OUTPUT:-} ]] || return 0
  printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
}

resolve_target() {
  local -a installed=()
  local names

  if names=$(list_files "$PLUGINS_DIR"); then
    if [[ -n $INSTALLED_JAR ]]; then
      printf '%s\n' "$names" | grep -Fxq -- "$INSTALLED_JAR" ||
        die "Installed jar '$INSTALLED_JAR' was not found in '$PLUGINS_DIR'"
      installed=("$INSTALLED_JAR")
    elif [[ -n $names ]]; then
      while IFS= read -r name; do
        [[ -n $name ]] && installed+=("$name")
      done < <(printf '%s\n' "$names" | filter_plugin_jars "$PLUGIN_NAME")
    fi
  else
    die "Could not list '$PLUGINS_DIR' on the server (HTTP $HTTP_STATUS). Check the API key permissions (file.read)."
  fi

  if [[ $TARGET == auto ]]; then
    if ((${#installed[@]})); then
      TARGET=update
      info "Plugin '$PLUGIN_NAME' is already installed, using the update folder"
    else
      TARGET=plugins
      info "Plugin '$PLUGIN_NAME' is not installed yet, first install goes to '$PLUGINS_DIR'"
    fi
  fi

  if [[ $TARGET == update ]]; then
    ((${#installed[@]})) || die "No installed '$PLUGIN_NAME' jar found in '$PLUGINS_DIR'. Use --target plugins for the first install."
    if ((${#installed[@]} > 1)); then
      warn "Multiple '$PLUGIN_NAME' jars are already installed: ${installed[*]}. Delete the duplicates manually."
    fi
    REMOTE_DIR=$UPDATE_DIR
    TARGET_NAME=${TARGET_NAME:-$PLUGIN_NAME.jar}
  else
    if ((${#installed[@]} > 1)); then
      die "Multiple '$PLUGIN_NAME' jars are already installed: ${installed[*]}. Delete the duplicates manually."
    fi
    if ((${#installed[@]} == 1)); then
      TARGET_NAME=${TARGET_NAME:-${installed[0]}}
      if [[ $TARGET_NAME != "${installed[0]}" ]]; then
        die "Plugin is already installed as '${installed[0]}'. Uploading '$TARGET_NAME' would create a duplicate. Use --target update instead."
      fi
      warn "Overwriting a loaded plugin jar directly can break the running server. Prefer --target update."
    else
      TARGET_NAME=${TARGET_NAME:-$PLUGIN_NAME.jar}
    fi
    REMOTE_DIR=$PLUGINS_DIR
  fi

  [[ $TARGET_NAME != */* && $TARGET_NAME != *\\* ]] || die "Target name must be a plain file name: $TARGET_NAME"
  [[ $TARGET_NAME == *.jar ]] || warn "Target name does not end with .jar: $TARGET_NAME"
}

cleanup_update_dir() {
  local names
  local -a stale=()

  if [[ $TARGET != update ]]; then
    return 0
  fi

  if ! names=$(list_files "$REMOTE_DIR"); then
    debug "Directory '$REMOTE_DIR' does not exist yet; it will be created during upload"
    return 0
  fi
  [[ -n $names ]] || return 0

  while IFS= read -r name; do
    [[ -z $name ]] && continue
    [[ $name == "$TARGET_NAME" ]] && continue
    stale+=("$name")
  done < <(printf '%s\n' "$names" | filter_plugin_jars "$PLUGIN_NAME")

  ((${#stale[@]})) || return 0

  info "Removing stale files from '$REMOTE_DIR': ${stale[*]}"
  if is_true "$DRY_RUN"; then
    return 0
  fi

  local payload
  payload=$(printf '%s\n' "${stale[@]}" | jq -R . | jq -s --arg root "/$REMOTE_DIR" '{root: $root, files: .}')
  request POST '/files/delete' "$payload" >/dev/null || die "Failed to delete stale files (HTTP $HTTP_STATUS)"
}

main() {
  parse_args "$@"
  validate
  resolve_plugin_file
  resolve_target

  REMOTE_PATH="$REMOTE_DIR/$TARGET_NAME"
  debug "Resolved remote path: /$REMOTE_PATH"

  cleanup_update_dir

  if is_true "$SKIP_IF_UNCHANGED"; then
    local local_sha remote_sha
    if local_sha=$(sha1_file "$PLUGIN_FILE") && remote_sha=$(remote_sha1 "$REMOTE_PATH"); then
      if [[ $local_sha == "$remote_sha" ]]; then
        info "Remote file already matches $local_sha, skipping upload"
        set_output deployed-file "/$REMOTE_PATH"
        set_output target "$TARGET"
        set_output method "skipped"
        set_output restarted "false"
        set_output skipped "true"
        return 0
      fi
      debug "Remote SHA-1 differs ($remote_sha), uploading"
    else
      debug "Could not compare SHA-1, uploading anyway"
    fi
  fi

  if is_true "$DRY_RUN"; then
    info "Dry run: would upload '$PLUGIN_FILE' to '/$REMOTE_PATH' (target: $TARGET, method: $UPLOAD_METHOD)"
    set_output deployed-file "/$REMOTE_PATH"
    set_output target "$TARGET"
    set_output method "dry-run"
    set_output restarted "false"
    set_output skipped "false"
    return 0
  fi

  info "Uploading '$PLUGIN_FILE' to '/$REMOTE_PATH' (target: $TARGET)"
  upload "$REMOTE_DIR" "$PLUGIN_FILE" "$TARGET_NAME" "$REMOTE_PATH"
  info "Upload finished with method: $METHOD"

  RESTARTED=false
  if is_true "$RESTART"; then
    info "Sending restart signal"
    request POST '/power' '{"signal":"restart"}' >/dev/null || die "Failed to restart the server (HTTP $HTTP_STATUS)"
    RESTARTED=true
  fi

  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    {
      echo "### Pterodactyl deploy"
      echo
      echo "| Field | Value |"
      echo "| --- | --- |"
      echo "| Server | \`$SERVER_ID\` |"
      echo "| File | \`/$REMOTE_PATH\` |"
      echo "| Target | \`$TARGET\` |"
      echo "| Method | \`$METHOD\` |"
      echo "| Restarted | \`$RESTARTED\` |"
    } >>"$GITHUB_STEP_SUMMARY"
  fi

  set_output deployed-file "/$REMOTE_PATH"
  set_output target "$TARGET"
  set_output method "$METHOD"
  set_output restarted "$RESTARTED"
  set_output skipped "false"
}

main "$@"

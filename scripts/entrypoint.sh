#!/usr/bin/env bash
# Bannerlord Co-op dedicated server — container entrypoint.
#
# 1. (root) maps the runtime user to PUID/PGID, fixes /data ownership, drops privileges
# 2. downloads the official server from the Co-op team on first start or version change,
#    verifies it against the release manifest (size + SHA-256), unpacks it
# 3. writes server-config.json from the environment
# 4. runs ServerTUI.exe (BannerlordCoopServer.exe on 0.1.8) under Wine with a console FIFO on stdin, so
#    `docker compose stop` sends the server's own `stop` command (it saves first)
set -euo pipefail

log()  { printf '[coop] %s\n' "$*"; }
warn() { printf '[coop] WARNING: %s\n' "$*" >&2; }
die()  { printf '[coop] ERROR: %s\n' "$1" >&2; exit "${2:-1}"; }
is_true() { case "${1,,}" in 1|true|yes|on) return 0 ;; *) return 1 ;; esac; }

# --- fixed layout inside the container ---------------------------------------
DATA_ROOT=/data
SERVER_DIR=$DATA_ROOT/server
SERVER_NEW=$DATA_ROOT/server.new
SERVER_OLD=$DATA_ROOT/server.old
DATA_DIR=$DATA_ROOT/CoopData/DedicatedServer
CACHE_DIR=$DATA_ROOT/.cache
BACKUP_DIR=$DATA_ROOT/backups
export WINEPREFIX=$DATA_ROOT/wine
CONSOLE_DIR=/run/coop
CONSOLE_FIFO=$CONSOLE_DIR/console
START_MARKER=$CONSOLE_DIR/started

MANIFEST_URL_FMT='https://github.com/Bannerlord-Coop-Team/BannerlordCoop/releases/download/v%s/manifest.json'
LATEST_URL='https://bannerlordcoop.com/download/server'

# --- settings (see .env.example) ---------------------------------------------
COOP_VERSION="${COOP_VERSION:-0.1.9}"
UPDATE_ON_START="${UPDATE_ON_START:-false}"
KEEP_ARCHIVE="${KEEP_ARCHIVE:-false}"
BACKUP_ON_UPDATE="${BACKUP_ON_UPDATE:-true}"
BACKUP_ON_START="${BACKUP_ON_START:-true}"
BACKUP_KEEP="${BACKUP_KEEP:-10}"
DS_ACCEPT_EULA="${DS_ACCEPT_EULA:-false}"
ALLOW_UNVERIFIED="${ALLOW_UNVERIFIED:-false}"
COOP_SHA256="${COOP_SHA256:-}"
COOP_URL_ALLOW="${COOP_URL_ALLOW:-github.com,pub-c80efa34191141fd803f8508e025f726.r2.dev}"
MIN_FREE_GB="${MIN_FREE_GB:-8}"

JOIN_PORT="${JOIN_PORT:-4200}"
JOIN_PORT_2="${JOIN_PORT_2:-4201}"
ENGINE_PORT="${ENGINE_PORT:-7210}"
REGION="${REGION:-US}"
SAVE_NAME="${SAVE_NAME:-saveauto1}"
SERVER_PASSWORD="${SERVER_PASSWORD:-}"
AUTOSAVE_MINUTES="${AUTOSAVE_MINUTES:-5}"
MODULES="${MODULES-__unset__}"
STOP_TIMEOUT="${STOP_TIMEOUT:-90}"
EXTRA_ARGS="${EXTRA_ARGS:-}"

PUID="${PUID:-1000}"
PGID="${PGID:-1000}"

# =============================================================================
# Phase 1 — root: user mapping, ownership, privilege drop
# =============================================================================
# With `tty: true`, an attached Ctrl-C would become SIGINT for the whole container
# (= stop the server). Turn the terminal's signal keys off so it is just a keystroke,
# and turn EOF off too: a stray Ctrl-D in `docker attach` would otherwise end the
# stdin forwarder for the rest of the container's life.
if [ -t 0 ]; then stty -isig -echoctl eof undef 2>/dev/null || true; fi

# Ownership is repaired only inside the directories this container owns, so a wrong
# DATA_PATH (e.g. $HOME) can never re-own an unrelated host tree.
OWNED_DIRS=(server server.new server.old CoopData wine .cache backups)

needs_ownership_fix() {
  [ "$(stat -c '%u:%g' "$DATA_ROOT")" != "$PUID:$PGID" ] && return 0
  # Depth 6 reaches server/engine/Modules/<mod>/<file> (5) and the save files (4).
  [ -n "$(find "$DATA_ROOT" -maxdepth 6 \( ! -uid "$PUID" -o ! -gid "$PGID" \) -print -quit 2>/dev/null)" ]
}

if [ "$(id -u)" = 0 ] && [ "$PUID" != 0 ]; then
  [[ $PUID =~ ^[0-9]+$ && $PGID =~ ^[0-9]+$ ]] || die "PUID/PGID must be numeric (got $PUID:$PGID)"
  other=$(getent passwd "$PUID" | cut -d: -f1 | grep -vx coop || true)
  [ -z "$other" ] || warn "PUID $PUID also belongs to '$other' — tools that look the user up by uid will report that name, not coop"
  groupmod -o -g "$PGID" coop
  usermod  -o -u "$PUID" -g "$PGID" coop >/dev/null
  mkdir -p "$DATA_ROOT" "$CONSOLE_DIR"
  chown coop:coop "$CONSOLE_DIR"
  chown -R coop:coop /home/coop
  # Full recursive chown only when ownership is actually wrong (the tree is ~7 GB).
  if needs_ownership_fix; then
    log "fixing ownership of /data for $PUID:$PGID (one-off, can take a minute)"
    chown "$PUID:$PGID" "$DATA_ROOT" || die "cannot chown /data (NFS root-squash? set PUID/PGID to the owner of DATA_PATH)"
    for d in "${OWNED_DIRS[@]}"; do
      [ -e "$DATA_ROOT/$d" ] || continue
      chown -R "$PUID:$PGID" "$DATA_ROOT/$d" || die "cannot chown /data/$d (NFS root-squash? set PUID/PGID to the owner of DATA_PATH)"
    done
    for extra in "$DATA_ROOT"/*; do
      [ -e "$extra" ] || continue
      case "${extra##*/}" in
        server|server.new|server.old|CoopData|wine|.cache|backups) ;;
        *) warn "left ${extra} in /data untouched (not part of the server layout)" ;;
      esac
    done
  fi
  export HOME=/home/coop
  # By name, not uid: `setpriv --init-groups` resolves the *first* passwd entry for a
  # uid, which is the wrong user when PUID collides with an existing system account.
  exec setpriv --reuid=coop --regid=coop --init-groups -- "$0" "$@"
fi
if [ "$(id -u)" = 0 ]; then
  warn "PUID=0 — the server and Wine will run as root inside the container"
fi
export HOME="${HOME:-/home/coop}"
mkdir -p "$DATA_ROOT" "$CONSOLE_DIR"
rm -f "$CONSOLE_FIFO"   # a FIFO left by a previous run has no reader until phase 6

# =============================================================================
# Phase 2 — validate settings
# =============================================================================
for v in JOIN_PORT JOIN_PORT_2 ENGINE_PORT AUTOSAVE_MINUTES STOP_TIMEOUT BACKUP_KEEP MIN_FREE_GB; do
  [[ ${!v} =~ ^[0-9]+$ ]] || die "$v must be a number (got '${!v}')"
done
# Normalise: bash arithmetic would read a leading zero as octal.
JOIN_PORT=$((10#$JOIN_PORT)); JOIN_PORT_2=$((10#$JOIN_PORT_2)); ENGINE_PORT=$((10#$ENGINE_PORT))
AUTOSAVE_MINUTES=$((10#$AUTOSAVE_MINUTES)); STOP_TIMEOUT=$((10#$STOP_TIMEOUT))
BACKUP_KEEP=$((10#$BACKUP_KEEP)); MIN_FREE_GB=$((10#$MIN_FREE_GB))
[ "$JOIN_PORT" -ge 1 ] && [ "$JOIN_PORT" -le 65534 ] || die "JOIN_PORT must be 1-65534 (got $JOIN_PORT)"
[ "$ENGINE_PORT" -ge 1 ] && [ "$ENGINE_PORT" -le 65535 ] || die "ENGINE_PORT must be 1-65535 (got $ENGINE_PORT)"
[ "$JOIN_PORT_2" -eq $((JOIN_PORT + 1)) ] \
  || die "JOIN_PORT_2 must be JOIN_PORT + 1 (got $JOIN_PORT and $JOIN_PORT_2) — the server always uses both"
[ "$ENGINE_PORT" != "$JOIN_PORT" ] && [ "$ENGINE_PORT" != "$JOIN_PORT_2" ] \
  || die "ENGINE_PORT ($ENGINE_PORT) must differ from JOIN_PORT and JOIN_PORT_2"
[ "$STOP_TIMEOUT" -ge 1 ] || die "STOP_TIMEOUT must be at least 1 second (got $STOP_TIMEOUT)"
[ "$BACKUP_KEEP" -ge 1 ] || die "BACKUP_KEEP must be at least 1 (got $BACKUP_KEEP)"
[ "${#SERVER_PASSWORD}" -le 128 ] || die "SERVER_PASSWORD is longer than 128 characters"
case "$SAVE_NAME" in ""|.|..|*/*|*\\*) die "SAVE_NAME must be a plain name without / or \\ (got '$SAVE_NAME')" ;; esac
[[ $COOP_VERSION =~ ^(latest|v?[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*)$ ]] \
  || die "COOP_VERSION is not a version or 'latest' (got '$COOP_VERSION')"
grace_secs() {
  case "$1" in
    *s) printf '%s' "${1%s}" ;;
    *m) printf '%s' $(( ${1%m} * 60 )) ;;
    *h) printf '%s' $(( ${1%h} * 3600 )) ;;
    *[0-9]) printf '%s' "$1" ;;
    *) printf '120' ;;
  esac
}
if [ "$STOP_TIMEOUT" -gt 100 ]; then
  need_grace=$(( STOP_TIMEOUT + 30 ))
  [ "$(grace_secs "${STOP_GRACE_PERIOD:-2m}")" -ge "$need_grace" ] \
    || warn "STOP_TIMEOUT=$STOP_TIMEOUT needs a stop_grace_period of at least ${need_grace}s (currently ${STOP_GRACE_PERIOD:-2m})"
fi

# =============================================================================
# Phase 3 — install / update the official server
# =============================================================================
installed_version() {
  # The file this script writes is authoritative; coop-pin.json (another project's
  # version string) is only a fallback for an install that predates it.
  if [ -s "$SERVER_DIR/.installed-version" ]; then
    head -n1 "$SERVER_DIR/.installed-version"
    return 0
  fi
  [ -f "$SERVER_DIR/coop-pin.json" ] || return 0
  python3 - "$SERVER_DIR/coop-pin.json" <<'PY' || true
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8-sig")).get("coopVersion", "").lstrip("v"))
PY
}

resolve_version() {
  if [ "${COOP_VERSION,,}" = latest ]; then
    local eff=""
    # Read the redirect target first: the final URL may be a CDN path whose shape is
    # not ours to rely on.
    eff=$(curl -fsS --retry 3 --max-time 60 -o /dev/null -w '%{redirect_url}' "$LATEST_URL" 2>/dev/null || true)
    if [ -z "$eff" ]; then
      eff=$(curl -fsSLI --retry 3 --max-time 60 -o /dev/null -w '%{url_effective}' "$LATEST_URL" 2>/dev/null || true)
    fi
    if [[ $eff =~ /v([0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*)(/|$) ]]; then
      COOP_VERSION=${BASH_REMATCH[1]}
      log "latest Co-op release is v$COOP_VERSION ($LATEST_URL)"
    elif [ -n "$INSTALLED" ]; then
      warn "cannot reach $LATEST_URL — keeping installed v$INSTALLED"
      COOP_VERSION=$INSTALLED
    else
      die "cannot resolve the latest release from $LATEST_URL and nothing is installed yet"
    fi
  fi
  COOP_VERSION=${COOP_VERSION#v}
  [[ $COOP_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*$ ]] \
    || die "COOP_VERSION is not a valid version: '$COOP_VERSION'"
}

manifest_get() {  # manifest_get <file> <key>   -> windows.<key>, exit 1 if missing or null
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    val = json.load(open(sys.argv[1]))["windows"][sys.argv[2]]
except (KeyError, TypeError, ValueError):
    sys.exit(1)
if val is None or val == "":
    sys.exit(1)
print(val)
PY
}

backup_saves() {  # backup_saves <label> [<marker>]
  local label=$1 marker=${2:-} out f files=("Game Saves")
  [ -d "$DATA_DIR/Game Saves" ] || return 0
  if [ -n "$marker" ] && [ -f "$BACKUP_DIR/.done-$marker" ] && [ -e "$BACKUP_DIR/$(cat "$BACKUP_DIR/.done-$marker")" ]; then
    log "backup for $marker already exists — skipping"
    return 0
  fi
  for f in "$DATA_DIR"/*.json "$DATA_DIR"/eula.txt; do [ -e "$f" ] && files+=("$(basename "$f")"); done
  mkdir -p "$BACKUP_DIR"
  out="$BACKUP_DIR/saves-${label}-$(date -u +%Y%m%d-%H%M%S).tar.gz"
  log "backing up saves and config to $out (the old build can't read saves once the new one re-saves them)"
  # Written to .partial and renamed, so a kill during tar never leaves a file that
  # looks like a good backup.
  if ! tar -C "$DATA_DIR" -czf "$out.partial" "${files[@]}"; then
    rm -f "$out.partial"
    warn "save backup failed — continuing without it"
    return 1
  fi
  mv "$out.partial" "$out"
  [ -n "$marker" ] && printf '%s\n' "$(basename "$out")" > "$BACKUP_DIR/.done-$marker"
  # Keep the newest BACKUP_KEEP archives.
  { ls -1t "$BACKUP_DIR"/saves-*.tar.gz 2>/dev/null || true; } | tail -n +$(( BACKUP_KEEP + 1 )) | xargs -r rm -f --
  return 0
}

install_server() {
  local manifest url sha bytes archive actual free_gb need host progress m name
  mkdir -p "$CACHE_DIR"
  manifest=$CACHE_DIR/manifest-v$COOP_VERSION.json
  archive=$CACHE_DIR/BannerlordCoop-DedicatedServer-Win64-v$COOP_VERSION.7z

  log "reading release manifest for Co-op v$COOP_VERSION"
  # shellcheck disable=SC2059
  curl -fsSL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 60 -o "$manifest" "$(printf "$MANIFEST_URL_FMT" "$COOP_VERSION")" \
    || die "cannot fetch the v$COOP_VERSION release manifest — is COOP_VERSION a published release?"
  url=$(manifest_get "$manifest" url)      || die "the v$COOP_VERSION manifest has no Windows server URL"
  sha=$(manifest_get "$manifest" sha256)   || sha=""
  bytes=$(manifest_get "$manifest" bytes)  || bytes=""

  # The manifest comes from the release over TLS; the archive URL inside it is only
  # followed over HTTPS and only on hosts on the allowlist.
  [[ $url == https://* ]] || die "manifest URL is not https: $url"
  host=${url#https://}; host=${host%%/*}
  case ",$COOP_URL_ALLOW," in
    *",$host,"*) ;;
    *) die "manifest URL host '$host' is not in COOP_URL_ALLOW ($COOP_URL_ALLOW) — add it if you trust it" ;;
  esac

  if ! is_true "$ALLOW_UNVERIFIED"; then
    [[ $sha =~ ^[0-9a-fA-F]{64}$ ]] \
      || die "the v$COOP_VERSION manifest has no valid SHA-256 — refusing to install unverified (ALLOW_UNVERIFIED=true to override)"
  else
    [ -n "$sha" ] || warn "ALLOW_UNVERIFIED=true — installing on a size check only (the manifest has no SHA-256)"
  fi
  if [ -n "$COOP_SHA256" ]; then
    [ "${COOP_SHA256,,}" = "${sha,,}" ] \
      || die "manifest SHA-256 ($sha) does not match the pinned COOP_SHA256 ($COOP_SHA256)"
  fi

  # Drop archives of other versions so a stale partial is never resumed against a new URL.
  find "$CACHE_DIR" -maxdepth 1 -name 'BannerlordCoop-DedicatedServer-Win64-*.7z' ! -path "$archive" -delete

  free_gb=$(( $(df -Pk "$DATA_ROOT" | awk 'NR==2{print $4}') / 1024 / 1024 ))
  need=$MIN_FREE_GB
  [ -f "$archive" ] && need=$(( need - 3 ))
  [ "$need" -ge 1 ] || need=1
  [ "$free_gb" -ge "$need" ] \
    || die "only ${free_gb} GB free under /data — an install needs about ${need} GB (set MIN_FREE_GB to override)"

  if [ -n "$bytes" ] && [ -f "$archive" ] && [ "$(stat -c %s "$archive")" -gt "$bytes" ]; then
    warn "cached archive is larger than the release ($(stat -c %s "$archive") > $bytes bytes) — deleting it"
    rm -f "$archive"
  fi

  if [ -n "$bytes" ] && [ -f "$archive" ] && [ "$(stat -c %s "$archive")" = "$bytes" ]; then
    log "archive already downloaded ($archive)"
  else
    if [ -n "$bytes" ]; then
      log "downloading $url ($(( bytes / 1024 / 1024 )) MB, resumes if interrupted)"
    else
      log "downloading $url (resumes if interrupted)"
    fi
    ( while sleep 30; do
        [ -f "$archive" ] || continue
        if [ -n "$bytes" ]; then
          log "  ... $(( $(stat -c %s "$archive") / 1024 / 1024 )) / $(( bytes / 1024 / 1024 )) MB"
        else
          log "  ... $(( $(stat -c %s "$archive") / 1024 / 1024 )) MB"
        fi
      done ) &
    progress=$!
    if ! curl -fL --no-progress-meter --retry 5 --retry-delay 5 --connect-timeout 15 \
         --speed-limit 10240 --speed-time 60 --proto '=https' --proto-redir '=https' \
         --continue-at - -o "$archive" "$url"; then
      kill "$progress" 2>/dev/null || true
      if [ -f "$archive" ] && { [ -z "$bytes" ] || [ "$(stat -c %s "$archive")" -ge "$bytes" ]; }; then
        rm -f "$archive"
        die "download failed and the cached partial was unusable (deleted) — restart to retry"
      fi
      die "download failed — restart the container to resume it"
    fi
    kill "$progress" 2>/dev/null || true
  fi

  if [ -n "$bytes" ]; then
    actual=$(stat -c %s "$archive")
    [ "$actual" = "$bytes" ] || { rm -f "$archive"; die "size mismatch: got $actual, expected $bytes (deleted, restart to retry)"; }
  fi
  if [ -n "$sha" ]; then
    log "verifying SHA-256"
    printf '%s  %s\n' "$sha" "$archive" | sha256sum -c --status - \
      || { rm -f "$archive"; die "SHA-256 mismatch — download corrupt (deleted, restart to retry)"; }
    log "archive matches the release manifest"
  fi

  log "unpacking into $SERVER_NEW"
  # Only the staging dir is removed here: server.old may hold the last working copy
  # during recovery (see the recovery block below), so it is never touched in place.
  rm -rf "$SERVER_NEW"
  mkdir -p "$SERVER_NEW/engine/Modules"
  7z x -y -bso0 -bsp0 -o"$SERVER_NEW" "$archive" || { rm -rf "$SERVER_NEW"; die "extraction failed"; }
  [ -f "$SERVER_NEW/ServerTUI.exe" ] || [ -f "$SERVER_NEW/BannerlordCoopServer.exe" ] \
    || { rm -rf "$SERVER_NEW"; die "the archive has no server executable (ServerTUI.exe or BannerlordCoopServer.exe)"; }

  # Record what this release ships, so a later update can tell operator mods from
  # official ones (an official module dropped by the new release must not be carried over).
  ( cd "$SERVER_NEW/engine/Modules" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' ) > "$SERVER_NEW/.shipped-modules"

  # Keep modules the operator added: a folder in the old engine/Modules that the old
  # release did not ship and the new archive does not ship. Copied, never moved: the
  # live tree stays intact until the swap, so an interrupted install loses nothing.
  if [ -d "$SERVER_DIR/engine/Modules" ]; then
    shopt -s nullglob
    for m in "$SERVER_DIR"/engine/Modules/*/; do
      name=$(basename "$m")
      [ -e "$SERVER_NEW/engine/Modules/$name" ] && continue
      if [ -f "$SERVER_DIR/.shipped-modules" ] && grep -qxF -- "$name" "$SERVER_DIR/.shipped-modules"; then
        log "dropping module $name (shipped by the old release, not by v$COOP_VERSION)"
        continue
      fi
      log "carrying over module $name"
      if ! cp -a --reflink=auto -- "$m" "$SERVER_NEW/engine/Modules/$name"; then
        shopt -u nullglob
        rm -rf "$SERVER_NEW"
        die "could not copy module $name — nothing was changed"
      fi
    done
    shopt -u nullglob
  fi

  printf '%s\n' "$COOP_VERSION" > "$SERVER_NEW/.installed-version"
  touch "$SERVER_NEW/.install-complete"
  sync -f "$SERVER_NEW" 2>/dev/null || true

  # The backup happens here — after the release verified and unpacked — so a bad
  # COOP_VERSION or an unreachable GitHub never means a backup on every restart.
  if [ -n "$INSTALLED" ] && [ "$INSTALLED" != "$COOP_VERSION" ] && is_true "$BACKUP_ON_UPDATE"; then
    backup_saves "v$INSTALLED" "v$INSTALLED-to-v$COOP_VERSION" || true
  fi

  rm -rf "$SERVER_OLD"
  [ -d "$SERVER_DIR" ] && mv "$SERVER_DIR" "$SERVER_OLD"
  mv "$SERVER_NEW" "$SERVER_DIR"
  rm -rf "$SERVER_OLD"
  # A repair (UPDATE_ON_START) keeps the archive, so the next start re-verifies it
  # instead of downloading 2.6 GB again.
  is_true "$KEEP_ARCHIVE" || is_true "$UPDATE_ON_START" || rm -f "$archive"
  log "installed Bannerlord Co-op dedicated server v$COOP_VERSION"
}

# The server executable was BannerlordCoopServer.exe up to 0.1.8 and is ServerTUI.exe from 0.1.9.
have_server_exe() { [ -f "$SERVER_DIR/ServerTUI.exe" ] || [ -f "$SERVER_DIR/BannerlordCoopServer.exe" ]; }

# Finish a swap that was interrupted last run before deciding what is installed.
if ! have_server_exe; then
  if [ -f "$SERVER_NEW/.install-complete" ]; then
    warn "finishing an interrupted install from a previous run"
    rm -rf "$SERVER_DIR"
    mv "$SERVER_NEW" "$SERVER_DIR"
  elif [ -d "$SERVER_OLD" ]; then
    warn "restoring the previous server after an interrupted install"
    rm -rf "$SERVER_DIR"
    mv "$SERVER_OLD" "$SERVER_DIR"
  fi
fi
# A working server with leftover staging directories: drop them (they are ours).
if have_server_exe && { [ -d "$SERVER_NEW" ] || [ -d "$SERVER_OLD" ]; }; then
  log "cleaning up leftover staging directories"
  rm -rf "$SERVER_NEW" "$SERVER_OLD"
fi

mkdir -p "$DATA_DIR" "$CACHE_DIR" "$WINEPREFIX"
HAVE_EXE=false
have_server_exe && HAVE_EXE=true
INSTALLED=""
if $HAVE_EXE; then INSTALLED=$(installed_version); fi
resolve_version

if ! $HAVE_EXE; then
  install_server
elif [ "$INSTALLED" != "$COOP_VERSION" ]; then
  # An installed server whose version is unknown counts as a switch, not a fresh install.
  if [ -n "$INSTALLED" ]; then installed_what="v$INSTALLED"; else installed_what="an unknown version"; fi
  warn "installed $installed_what, COOP_VERSION is v$COOP_VERSION — switching. Players must run the matching Co-op build."
  install_server
elif is_true "$UPDATE_ON_START"; then
  log "UPDATE_ON_START=true — reinstalling v$COOP_VERSION"
  install_server
else
  log "server v$INSTALLED already installed"
fi

# A cheap save backup on every start (at most one per day) while nothing is writing.
if is_true "$BACKUP_ON_START"; then
  if [ -z "$( { find "$BACKUP_DIR" -maxdepth 1 -name 'saves-*-start-*.tar.gz' -mtime -1 2>/dev/null || true; } | head -n1 )" ]; then
    backup_saves "v$COOP_VERSION-start" || true
  fi
fi

# =============================================================================
# Phase 4 — EULA (operator's decision; never implied)
# =============================================================================
EULA_ACCEPTED=false
if [ -f "$DATA_DIR/eula.txt" ]; then
  # The file may carry a UTF-8 BOM; strip it before matching.
  if sed '1s/^\xEF\xBB\xBF//' "$DATA_DIR/eula.txt" 2>/dev/null | grep -qi '^eula=true'; then
    EULA_ACCEPTED=true
  fi
fi
EULA_ARGS=()
if is_true "$DS_ACCEPT_EULA"; then
  log "DS_ACCEPT_EULA=true — passing --accept-eula (set it back to false after this start so changed terms ask again)"
  EULA_ARGS=(--accept-eula)
elif ! $EULA_ACCEPTED; then
  cat >&2 <<EOM

[coop] The Bannerlord Co-op EULA has not been accepted, so the server will not start.
[coop]   1. Read the terms (on the host): ./data/server/EULA.md and ./data/server/LICENSE.txt
[coop]   2. If you agree and are entitled to accept them, set DS_ACCEPT_EULA=true in .env
[coop]   3. docker compose up -d   — then set it back to false.
[coop] Waiting here instead of exiting, so nothing restart-loops while you read.

EOM
  log "waiting for DS_ACCEPT_EULA=true (change .env, then: docker compose up -d)"
  exec sleep infinity
fi

# =============================================================================
# Phase 5 — server-config.json (.env is authoritative for the keys it manages)
# =============================================================================
CFG=$DATA_DIR/server-config.json
CFG="$CFG" MODULES="$MODULES" SAVE_NAME="$SAVE_NAME" SERVER_PASSWORD="$SERVER_PASSWORD" \
AUTOSAVE_MINUTES="$AUTOSAVE_MINUTES" JOIN_PORT="$JOIN_PORT" python3 - <<'PY'
import json, os, sys
path = os.environ["CFG"]
try:
    with open(path, encoding="utf-8-sig") as fh:
        cfg = json.load(fh)
except FileNotFoundError:
    cfg = {}
except (json.JSONDecodeError, UnicodeDecodeError) as exc:
    sys.exit("[coop] ERROR: %s is not valid JSON (%s) — fix it or delete it, then restart" % (path, exc))
defaults = {"logFile": True, "steam": False, "traceTick": False,
            "tracePublish": False, "traceBandits": False, "modules": []}
for k, v in defaults.items():
    cfg.setdefault(k, v)
cfg.update({
    "saveName": os.environ["SAVE_NAME"],
    "autosaveMinutes": int(os.environ["AUTOSAVE_MINUTES"]),
    "password": os.environ["SERVER_PASSWORD"],
    "port": int(os.environ["JOIN_PORT"]),
    "steam": False,  # no Steam client in a container
})
mods = os.environ["MODULES"]
if mods != "__unset__":           # MODULES set (even empty) -> it owns the list
    cfg["modules"] = [m.strip() for m in mods.split(",") if m.strip()]
tmp = path + ".tmp"
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)  # holds the server password
with os.fdopen(fd, "w", encoding="utf-8") as fh:
    fh.write(json.dumps(cfg, indent=2) + "\n")
os.replace(tmp, path)
PY

# =============================================================================
# Phase 6 — run under Wine
# =============================================================================
# Do NOT disable mscoree: Wine loads the bundled .NET runtime's assemblies through it.
# (No Wine Mono is needed — the server ships its own .NET 8.) mshtml= skips the Gecko prompt.
export WINEARCH=win64 WINEDEBUG="${WINEDEBUG:--all}" WINEDLLOVERRIDES="${WINEDLLOVERRIDES-mshtml=}"
export XDG_RUNTIME_DIR="$CONSOLE_DIR/xdg"; mkdir -m 0700 "$XDG_RUNTIME_DIR" 2>/dev/null || true
if [ ! -f "$WINEPREFIX/.coop-prefix-ok" ]; then
  if [ -f "$WINEPREFIX/system.reg" ] && [ -d "$WINEPREFIX/drive_c" ]; then
    # Prefix created by an earlier run of this image: trust it.
    touch "$WINEPREFIX/.coop-prefix-ok"
  else
    log "creating the Wine prefix (first start only, ~30 s)"
    if timeout 300 wineboot -u >/dev/null 2>&1 && timeout 60 wineserver -w; then
      touch "$WINEPREFIX/.coop-prefix-ok"
    else
      warn "wineboot did not finish cleanly — will try again on the next start"
    fi
  fi
fi

# --- mod-config.json --------------------------------------------------------
# The server reads mod-config.json from the Windows Documents folder inside the
# Wine prefix. Link it to data/CoopData/DedicatedServer/mod-config.json (as the
# AMP template does) so it sits next to server-config.json. The file's contents
# are yours: this only creates it from the shipped defaults when it is missing.
if [ -f "$SERVER_DIR/ServerTUI.exe" ]; then
  MODCFG=$DATA_ROOT/CoopData/mod-config.json       # 0.1.9+ reads it one level up, in CoopData/
else
  MODCFG=$DATA_DIR/mod-config.json                 # 0.1.8 and older
fi
DOCS_DIR="$WINEPREFIX/drive_c/users/coop/Documents/Mount and Blade II Bannerlord/CoopData"
DOCS_CFG=$DOCS_DIR/mod-config.json
mkdir -p "$DOCS_DIR"
if [ -L "$DOCS_CFG" ] && [ ! -e "$DOCS_CFG" ]; then rm -f "$DOCS_CFG"; fi   # dangling link
if [ -f "$DOCS_CFG" ] && [ ! -L "$DOCS_CFG" ]; then
  if [ -f "$MODCFG" ]; then
    mv "$DOCS_CFG" "$DOCS_CFG.prefix-copy"
    warn "found a second mod-config.json inside the Wine prefix; using $MODCFG, kept the other as ${DOCS_CFG#"$DATA_ROOT"/}.prefix-copy"
  else
    log "moving mod-config.json out of the Wine prefix to $MODCFG"
    mv "$DOCS_CFG" "$MODCFG"
  fi
fi
if [ ! -f "$MODCFG" ]; then
  for src in "$SERVER_DIR/server-data/mod-config.json" "$SERVER_DIR/engine/Modules/Coop/mod-config.default.json"; do
    if [ -f "$src" ]; then log "creating $MODCFG from the shipped defaults"; cp "$src" "$MODCFG"; break; fi
  done
fi
if [ -f "$MODCFG" ]; then
  ln -sfn "$MODCFG" "$DOCS_CFG"
else
  warn "no shipped mod-config.json found — leaving the Documents path alone"
fi

win_path() { printf 'Z:%s' "${1//\//\\}"; }

# Console: a FIFO on the server's stdin. fd 3 keeps a writer open so the server
# never sees EOF; `console <cmd>` (docker compose exec) writes commands into it.
rm -f "$CONSOLE_FIFO"; mkfifo -m 0660 "$CONSOLE_FIFO"
exec 3<>"$CONSOLE_FIFO"

# Attached consoles (docker attach, Portainer/Dockge "Attach"): forward the
# container's stdin into the same FIFO. Needs `stdin_open: true` in compose.
# fd 4 is a copy of stdin because bash points background jobs' stdin at /dev/null.
# Control characters (a stray Ctrl-C, arrow keys) are dropped so they can't corrupt a command.
exec 4<&0
( while :; do
    sed -u -e 's/\x1b\[[0-9;?]*[A-Za-z~]//g' -e 's/\x1bO.//g' -e 's/\x1b.//g' -e 's/[[:cntrl:]]//g' <&4 >&3 2>/dev/null || true
    # EOF on a terminal (a stray Ctrl-D): keep the reader so later attaches still work.
    [ -t 4 ] || break
    sleep 1
  done ) &
STDIN_FWD=$!

ARGS=(--no-tui --data-dir "$(win_path "$DATA_DIR")" -p "$ENGINE_PORT" --region "$REGION" --no-watchdog)
ARGS+=("${EULA_ARGS[@]}")
if [ -n "$EXTRA_ARGS" ]; then
  # shlex.split: quotes and spaces work, and * or ? is not glob-expanded against /data.
  mapfile -d '' -t EXTRA_ARR < <(python3 -c 'import shlex,sys
for a in shlex.split(sys.argv[1]): sys.stdout.write(a + "\0")' "$EXTRA_ARGS")
  ARGS+=("${EXTRA_ARR[@]}")
fi

log "version  : v$COOP_VERSION"
log "save     : $SAVE_NAME   (autosave every ${AUTOSAVE_MINUTES} min)"
log "data     : $DATA_DIR"
log "ports    : $JOIN_PORT/udp + $JOIN_PORT_2/udp (players), engine $ENGINE_PORT (internal)"
SERVER_EXE=ServerTUI.exe
[ -f "$SERVER_DIR/$SERVER_EXE" ] || SERVER_EXE=BannerlordCoopServer.exe
log "starting : wine $SERVER_EXE ${ARGS[*]}"
log "ready when you see: [DedicatedServer] SERVING"

# Wine's output goes through a pipe, never straight to a TTY: on a TTY Wine's console
# adds cursor escape codes and wraps long lines at the terminal width.
exec 5> >(exec sed -u 's/\r$//')
LOG_FILTER=$!
: > "$START_MARKER"

PID=""
KILLER=""
# shellcheck disable=SC2329  # invoked via trap
on_signal() {
  [ -n "$KILLER" ] && return
  log "stop requested — sending 'stop' to the server (saves the world, up to ${STOP_TIMEOUT}s)"
  # The timeout watcher is armed first, so a blocked write below can never prevent it.
  ( sleep "$STOP_TIMEOUT"
    printf '[coop] server did not stop in %ss — terminating\n' "$STOP_TIMEOUT" >&2
    [ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null || true
    sleep 10
    wineserver -k 2>/dev/null || true ) 5>&- &
  KILLER=$!
  ( printf 'stop\n' >&3 ) 5>&- 2>/dev/null &
}
# Installed before Wine starts: a signal in the gap would otherwise kill bash outright.
trap on_signal TERM INT

cd "$SERVER_DIR"
wine "$SERVER_EXE" "${ARGS[@]}" <&3 4<&- >&5 2>&5 &
PID=$!
if [ -n "$KILLER" ]; then kill -TERM "$PID" 2>/dev/null || true; fi

# `wait` returns early when a trapped signal arrives; loop until the server really exits.
RC=0
while :; do
  if wait "$PID"; then RC=0; else RC=$?; fi
  kill -0 "$PID" 2>/dev/null || break
done
[ -n "$KILLER" ] && kill "$KILLER" 2>/dev/null || true
kill "$STDIN_FWD" 2>/dev/null || true
# Close the log filter's input and let it drain before reading the log, so the last
# crash lines are never lost. Bounded: a leftover Wine helper can hold the pipe open.
exec 5>&-
for _ in $(seq 1 50); do
  kill -0 "$LOG_FILTER" 2>/dev/null || break
  sleep 0.1
done
kill "$LOG_FILTER" 2>/dev/null || true
wait "$LOG_FILTER" 2>/dev/null || true
# Give wineserver a moment to exit on its own before forcing it.
timeout 5 wineserver -w 2>/dev/null || wineserver -k 2>/dev/null || true
exec 3>&-

# Wine truncates Windows exit codes to 8 bits (e.g. CLR fail-fast 0x80131506 -> 6),
# so explain the code from what the server actually logged, not from the number.
LAST_LOG=$( { find "$DATA_DIR/logs" -maxdepth 1 -name 'coop-server-*.log' -newer "$START_MARKER" 2>/dev/null || true; } | sort | tail -n 1 )
logged() { [ -n "$LAST_LOG" ] && grep -aq "$1" "$LAST_LOG"; }

if [ "$RC" = 0 ]; then
  log "server stopped cleanly"
elif logged 'EULA acceptance required'; then
  log "server exited $RC: EULA acceptance required (first start, or the terms changed) — read data/server/EULA.md, then set DS_ACCEPT_EULA=true for one start"
elif logged 'Internal CLR error\|Could not load file or assembly'; then
  log "server exited $RC: the bundled .NET runtime failed to load — reinstall with UPDATE_ON_START=true for one start"
elif [ "$RC" = 4 ]; then
  log "server exited 4: the Coop module under data/server/engine/Modules/Coop does not match this release — reinstall with UPDATE_ON_START=true for one start"
else
  log "server exited with code $RC — see ${LAST_LOG:-data/CoopData/DedicatedServer/logs/}"
fi
exit "$RC"

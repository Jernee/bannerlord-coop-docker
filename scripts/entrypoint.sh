#!/usr/bin/env bash
# Bannerlord Co-op dedicated server — container entrypoint.
#
# 1. (root) maps the runtime user to PUID/PGID, fixes /data ownership, drops privileges
# 2. downloads the official server from the Co-op team on first start or version change,
#    verifies it against the release manifest (size + SHA-256), unpacks it
# 3. writes server-config.json from the environment
# 4. runs BannerlordCoopServer.exe under Wine with a console FIFO on stdin, so
#    `docker compose stop` sends the server's own `stop` command (it saves first)
set -euo pipefail

log()  { printf '[coop] %s\n' "$*"; }
warn() { printf '[coop] WARNING: %s\n' "$*" >&2; }
die()  { printf '[coop] ERROR: %s\n' "$1" >&2; exit "${2:-1}"; }
is_true() { case "${1,,}" in 1|true|yes|on) return 0 ;; *) return 1 ;; esac; }

# --- fixed layout inside the container ---------------------------------------
DATA_ROOT=/data
SERVER_DIR=$DATA_ROOT/server
DATA_DIR=$DATA_ROOT/CoopData/DedicatedServer
CACHE_DIR=$DATA_ROOT/.cache
BACKUP_DIR=$DATA_ROOT/backups
export WINEPREFIX=$DATA_ROOT/wine
CONSOLE_DIR=/run/coop
CONSOLE_FIFO=$CONSOLE_DIR/console

MANIFEST_URL_FMT='https://github.com/Bannerlord-Coop-Team/BannerlordCoop/releases/download/v%s/manifest.json'
LATEST_URL='https://bannerlordcoop.com/download/server'

# --- settings (see .env.example) ---------------------------------------------
COOP_VERSION="${COOP_VERSION:-0.1.8}"
UPDATE_ON_START="${UPDATE_ON_START:-false}"
KEEP_ARCHIVE="${KEEP_ARCHIVE:-false}"
BACKUP_ON_UPDATE="${BACKUP_ON_UPDATE:-true}"
DS_ACCEPT_EULA="${DS_ACCEPT_EULA:-false}"

JOIN_PORT="${JOIN_PORT:-4200}"
JOIN_PORT_2="${JOIN_PORT_2:-4201}"
ENGINE_PORT="${ENGINE_PORT:-7210}"
REGION="${REGION:-EU}"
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
# (= stop the server). Turn the terminal's signal keys off so it is just a keystroke.
if [ -t 0 ]; then stty -isig -echoctl 2>/dev/null || true; fi

if [ "$(id -u)" = 0 ] && [ "$PUID" != 0 ]; then
  [[ $PUID =~ ^[0-9]+$ && $PGID =~ ^[0-9]+$ ]] || die "PUID/PGID must be numeric (got $PUID:$PGID)"
  groupmod -o -g "$PGID" coop
  usermod  -o -u "$PUID" -g "$PGID" coop >/dev/null
  mkdir -p "$DATA_ROOT" "$CONSOLE_DIR"
  chown coop:coop "$CONSOLE_DIR"
  chown -R coop:coop /home/coop
  # Full recursive chown only when ownership is actually wrong (the tree is ~7 GB).
  if [ "$(stat -c '%u:%g' "$DATA_ROOT")" != "$PUID:$PGID" ] \
     || [ -n "$(find "$DATA_ROOT" -maxdepth 3 ! -user "$PUID" -print -quit 2>/dev/null)" ]; then
    log "fixing ownership of /data for $PUID:$PGID (one-off, can take a minute)"
    chown -R "$PUID:$PGID" "$DATA_ROOT"
  fi
  export HOME=/home/coop
  exec setpriv --reuid="$PUID" --regid="$PGID" --init-groups -- "$0" "$@"
fi
export HOME="${HOME:-/home/coop}"
mkdir -p "$CONSOLE_DIR"

# =============================================================================
# Phase 2 — validate settings
# =============================================================================
for v in JOIN_PORT JOIN_PORT_2 ENGINE_PORT AUTOSAVE_MINUTES STOP_TIMEOUT; do
  [[ ${!v} =~ ^[0-9]+$ ]] || die "$v must be a number (got '${!v}')"
done
[ "$JOIN_PORT_2" -eq $((JOIN_PORT + 1)) ] \
  || die "JOIN_PORT_2 must be JOIN_PORT + 1 (got $JOIN_PORT and $JOIN_PORT_2) — the server always uses both"
[ "${#SERVER_PASSWORD}" -le 128 ] || die "SERVER_PASSWORD is longer than 128 characters"

# =============================================================================
# Phase 3 — install / update the official server
# =============================================================================
installed_version() {
  # coop-pin.json ships with the server: {"coopVersion":"v0.1.8",...}
  [ -f "$SERVER_DIR/coop-pin.json" ] || { cat "$SERVER_DIR/.installed-version" 2>/dev/null || true; return; }
  python3 - "$SERVER_DIR/coop-pin.json" <<'PY' || true
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8-sig")).get("coopVersion", "").lstrip("v"))
PY
}

resolve_version() {
  if [ "${COOP_VERSION,,}" = latest ]; then
    local eff
    if eff=$(curl -fsSLI --retry 3 -o /dev/null -w '%{url_effective}' "$LATEST_URL") \
       && [[ $eff =~ /v([0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*)/ ]]; then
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
}

manifest_get() {  # manifest_get <file> <key>   -> windows.<key>
  python3 - "$1" "$2" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["windows"][sys.argv[2]])
PY
}

backup_saves() {
  local from=$1 out f files=("Game Saves")
  [ -d "$DATA_DIR/Game Saves" ] || return 0
  for f in "$DATA_DIR"/*.json "$DATA_DIR"/eula.txt; do [ -e "$f" ] && files+=("$(basename "$f")"); done
  mkdir -p "$BACKUP_DIR"
  out="$BACKUP_DIR/saves-v${from:-unknown}-$(date -u +%Y%m%d-%H%M%S).tar.gz"
  log "backing up saves and config to $out (the old build can't read saves once the new one re-saves them)"
  tar -C "$DATA_DIR" -czf "$out" "${files[@]}"
}

install_server() {
  local manifest url sha bytes archive actual free_gb
  mkdir -p "$CACHE_DIR"
  manifest=$CACHE_DIR/manifest-v$COOP_VERSION.json
  archive=$CACHE_DIR/BannerlordCoop-DedicatedServer-Win64-v$COOP_VERSION.7z

  log "reading release manifest for Co-op v$COOP_VERSION"
  # shellcheck disable=SC2059
  curl -fsSL --retry 5 --retry-delay 3 -o "$manifest" "$(printf "$MANIFEST_URL_FMT" "$COOP_VERSION")" \
    || die "cannot fetch the v$COOP_VERSION release manifest — is COOP_VERSION a published release?"
  url=$(manifest_get "$manifest" url)      || die "the v$COOP_VERSION manifest has no Windows server"
  sha=$(manifest_get "$manifest" sha256)   || sha=""
  bytes=$(manifest_get "$manifest" bytes)  || bytes=""

  # Drop archives of other versions so a stale partial is never resumed against a new URL.
  find "$CACHE_DIR" -maxdepth 1 -name 'BannerlordCoop-DedicatedServer-Win64-*.7z' ! -path "$archive" -delete

  free_gb=$(( $(df -Pk "$DATA_ROOT" | awk 'NR==2{print $4}') / 1024 / 1024 ))
  [ "$free_gb" -ge 8 ] || warn "only ${free_gb} GB free under /data — an install needs about 8 GB"

  if [ -n "$bytes" ] && [ -f "$archive" ] && [ "$(stat -c %s "$archive")" = "$bytes" ]; then
    log "archive already downloaded ($archive)"
  else
    log "downloading $url ($(( ${bytes:-0} / 1024 / 1024 )) MB, resumes if interrupted)"
    ( while sleep 30; do
        [ -f "$archive" ] && log "  ... $(( $(stat -c %s "$archive") / 1024 / 1024 )) / $(( ${bytes:-0} / 1024 / 1024 )) MB"
      done ) &
    local progress=$!
    if ! curl -fL --no-progress-meter --retry 5 --retry-delay 5 --continue-at - -o "$archive" "$url"; then
      kill "$progress" 2>/dev/null || true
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
  else
    warn "the manifest has no SHA-256 for this release — size check only"
  fi

  log "unpacking into $SERVER_DIR"
  rm -rf "$SERVER_DIR.new" "$SERVER_DIR.old"
  mkdir -p "$SERVER_DIR.new"
  7z x -y -bso0 -bsp0 -o"$SERVER_DIR.new" "$archive" || die "extraction failed"
  [ -f "$SERVER_DIR.new/BannerlordCoopServer.exe" ] || die "the archive has no BannerlordCoopServer.exe"

  # Keep modules the operator added: anything in the old engine/Modules the new archive does not ship.
  if [ -d "$SERVER_DIR/engine/Modules" ]; then
    local m name
    for m in "$SERVER_DIR"/engine/Modules/*/; do
      name=$(basename "$m")
      if [ ! -e "$SERVER_DIR.new/engine/Modules/$name" ]; then
        log "carrying over module $name"
        mv "$m" "$SERVER_DIR.new/engine/Modules/$name"
      fi
    done
  fi

  printf '%s\n' "$COOP_VERSION" > "$SERVER_DIR.new/.installed-version"
  [ -d "$SERVER_DIR" ] && mv "$SERVER_DIR" "$SERVER_DIR.old"
  mv "$SERVER_DIR.new" "$SERVER_DIR"
  rm -rf "$SERVER_DIR.old"
  is_true "$KEEP_ARCHIVE" || rm -f "$archive"
  log "installed Bannerlord Co-op dedicated server v$COOP_VERSION"
}

mkdir -p "$DATA_DIR" "$CACHE_DIR" "$WINEPREFIX"
INSTALLED=""
[ -f "$SERVER_DIR/BannerlordCoopServer.exe" ] && INSTALLED=$(installed_version)
resolve_version

if [ -z "$INSTALLED" ]; then
  install_server
elif [ "$INSTALLED" != "$COOP_VERSION" ]; then
  warn "installed v$INSTALLED, COOP_VERSION is v$COOP_VERSION — switching. Players must run the matching Co-op build."
  is_true "$BACKUP_ON_UPDATE" && backup_saves "$INSTALLED"
  install_server
elif is_true "$UPDATE_ON_START"; then
  log "UPDATE_ON_START=true — reinstalling v$COOP_VERSION"
  install_server
else
  log "server v$INSTALLED already installed"
fi

# =============================================================================
# Phase 4 — EULA (operator's decision; never implied)
# =============================================================================
EULA_ARGS=()
if is_true "$DS_ACCEPT_EULA"; then
  log "DS_ACCEPT_EULA=true — passing --accept-eula (set it back to false after this start so changed terms ask again)"
  EULA_ARGS=(--accept-eula)
elif ! grep -qi '^eula=true' "$DATA_DIR/eula.txt" 2>/dev/null; then
  cat >&2 <<EOM

[coop] The Bannerlord Co-op EULA has not been accepted, so the server will not start.
[coop]   1. Read the terms (on the host): ./data/server/EULA.md and ./data/server/LICENSE.txt
[coop]   2. If you agree and are entitled to accept them, set DS_ACCEPT_EULA=true in .env
[coop]   3. docker compose up -d   — then set it back to false.

EOM
  exit 6
fi

# =============================================================================
# Phase 5 — server-config.json (.env is authoritative for the keys it manages)
# =============================================================================
CFG=$DATA_DIR/server-config.json
CFG="$CFG" MODULES="$MODULES" SAVE_NAME="$SAVE_NAME" SERVER_PASSWORD="$SERVER_PASSWORD" \
AUTOSAVE_MINUTES="$AUTOSAVE_MINUTES" JOIN_PORT="$JOIN_PORT" python3 - <<'PY'
import json, os
path = os.environ["CFG"]
try:
    with open(path, encoding="utf-8-sig") as fh:
        cfg = json.load(fh)
except FileNotFoundError:
    cfg = {}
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
with open(tmp, "w", encoding="utf-8") as fh:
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
if [ ! -d "$WINEPREFIX/drive_c" ]; then
  log "creating the Wine prefix (first start only, ~30 s)"
  timeout 300 wineboot -u >/dev/null 2>&1 || true
  timeout 60 wineserver -w || true
fi

# --- mod-config.json --------------------------------------------------------
# The server reads mod-config.json from the Windows Documents folder inside the
# Wine prefix. Link it to data/CoopData/DedicatedServer/mod-config.json (as the
# AMP template does) so it sits next to server-config.json. The file's contents
# are yours: this only creates it from the shipped defaults when it is missing.
MODCFG=$DATA_DIR/mod-config.json
DOCS_DIR="$WINEPREFIX/drive_c/users/$(id -un)/Documents/Mount and Blade II Bannerlord/CoopData"
DOCS_CFG=$DOCS_DIR/mod-config.json
mkdir -p "$DOCS_DIR"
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
ln -sfn "$MODCFG" "$DOCS_CFG"

win_path() { printf 'Z:%s' "$1" | sed 's|/|\\|g'; }

# Console: a FIFO on the server's stdin. fd 3 keeps a writer open so the server
# never sees EOF; `console <cmd>` (docker compose exec) writes commands into it.
rm -f "$CONSOLE_FIFO"; mkfifo -m 0660 "$CONSOLE_FIFO"
exec 3<>"$CONSOLE_FIFO"

# Attached consoles (docker attach, Portainer/Dockge "Attach"): forward the
# container's stdin into the same FIFO. Needs `stdin_open: true` in compose.
# fd 4 is a copy of stdin because bash points background jobs' stdin at /dev/null.
# Control characters (a stray Ctrl-C, arrow keys) are dropped so they can't corrupt a command.
exec 4<&0
sed -u -e 's/\x1b\[[0-9;?]*[A-Za-z~]//g' -e 's/\x1bO.//g' -e 's/\x1b.//g' -e 's/[[:cntrl:]]//g' <&4 >&3 2>/dev/null &
STDIN_FWD=$!

ARGS=(--no-tui --data-dir "$(win_path "$DATA_DIR")" -p "$ENGINE_PORT" --region "$REGION" --no-watchdog)
ARGS+=("${EULA_ARGS[@]}")
# shellcheck disable=SC2206  # word splitting is intended for EXTRA_ARGS
[ -n "$EXTRA_ARGS" ] && ARGS+=($EXTRA_ARGS)

log "version  : v$COOP_VERSION"
log "save     : $SAVE_NAME   (autosave every ${AUTOSAVE_MINUTES} min)"
log "data     : $DATA_DIR"
log "ports    : $JOIN_PORT/udp + $JOIN_PORT_2/udp (players), engine $ENGINE_PORT (internal)"
log "starting : wine BannerlordCoopServer.exe ${ARGS[*]}"
log "ready when you see: [DedicatedServer] SERVING"

cd "$SERVER_DIR"
# Wine's output goes through a pipe, never straight to a TTY: on a TTY Wine's console
# adds cursor escape codes and wraps long lines at the terminal width.
wine BannerlordCoopServer.exe "${ARGS[@]}" <&3 4<&- > >(exec sed -u 's/\r$//') 2>&1 &
PID=$!

KILLER=""
# shellcheck disable=SC2329  # invoked via trap
on_signal() {
  [ -n "$KILLER" ] && return
  log "stop requested — sending 'stop' to the server (saves the world, up to ${STOP_TIMEOUT}s)"
  printf 'stop\n' >&3 || true
  ( sleep "$STOP_TIMEOUT"
    printf '[coop] server did not stop in %ss — terminating\n' "$STOP_TIMEOUT"
    kill -TERM "$PID" 2>/dev/null; sleep 10; wineserver -k 2>/dev/null ) &
  KILLER=$!
}
trap on_signal TERM INT

# `wait` returns early when a trapped signal arrives; loop until the server really exits.
RC=0
while :; do
  if wait "$PID"; then RC=0; else RC=$?; fi
  kill -0 "$PID" 2>/dev/null || break
done
[ -n "$KILLER" ] && kill "$KILLER" 2>/dev/null || true
kill "$STDIN_FWD" 2>/dev/null || true
wineserver -k 2>/dev/null || true   # reap Windows-side leftovers
exec 3>&-

# Wine truncates Windows exit codes to 8 bits (e.g. CLR fail-fast 0x80131506 -> 6),
# so explain the code from what the server actually logged, not from the number.
LAST_LOG=$(find "$DATA_DIR/logs" -maxdepth 1 -name 'coop-server-*.log' -newer "$CONSOLE_FIFO" 2>/dev/null | sort | tail -1)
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

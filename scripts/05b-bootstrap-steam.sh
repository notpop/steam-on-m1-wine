#!/usr/bin/env bash
#
# 05b-bootstrap-steam.sh — Let Steam download its client once, so that
# bin/cef exists before scripts/06-install-wrapper.sh runs.
#
# Why
# ---
# scripts/03-install-steam.sh only installs Valve's bootstrapper
# (Steam.exe, a few MB). The real client, including the CEF directories
# bin/cef/cef.winXXX/ that hold steamwebhelper.exe, is downloaded the first
# time Steam runs. Until then 06 has nothing to wrap, and the first launch
# starts Valve's unwrapped helper, which paints a black window.
#
# What this script does (idempotent)
# ----------------------------------
# 1. Exits immediately if a cef.winXXX/steamwebhelper.exe already exists.
# 2. Starts Steam WITHOUT -noverifyfiles. With that flag the bootstrapper
#    can report "Verification skipped" and exit without downloading anything.
# 3. Waits until the CEF directories exist and Steam has started its web
#    helper (that is, the client update is finished), or until Steam exits
#    on its own, or until STEAM_BOOTSTRAP_TIMEOUT runs out.
# 4. Shuts Steam and the wineserver down, so 06 can install the wrapper.
#
# Failure is not fatal: install.sh continues, and scripts/launch-steam.sh
# runs this script again on the next launch if bin/cef is still missing.
#
# Env overrides
# -------------
#   STEAM_BOOTSTRAP_TIMEOUT   seconds to wait for the download (default 1200)
#   STEAM_BOOTSTRAP_LOG       log file (default: $TMPDIR/steam-on-m1-wine-bootstrap.log)

# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"
require_wine_installed
require_prefix_initialised

STEAM_DIR="$WINEPREFIX/drive_c/Program Files (x86)/Steam"
STEAM_EXE="$STEAM_DIR/Steam.exe"
STEAM_CEF_ROOT="$STEAM_DIR/bin/cef"
TIMEOUT="${STEAM_BOOTSTRAP_TIMEOUT:-1200}"
LOG_FILE="${STEAM_BOOTSTRAP_LOG:-${TMPDIR:-/tmp}/steam-on-m1-wine-bootstrap.log}"
PROC_PATTERN='steam\.exe|steamwebhelper|steamservice|wineserver|wine64-preloader|winedevice|explorer\.exe'

log_step "Bootstrapping the Steam client (first-run download)"

[[ -x "$STEAM_EXE" ]] || die "Steam.exe not found at $STEAM_EXE. Run scripts/03-install-steam.sh first."

cef_ready() {
    find "$STEAM_CEF_ROOT" -mindepth 2 -maxdepth 2 -path '*/cef.win*/steamwebhelper.exe' \
        -print 2>/dev/null | grep -q .
}

stop_steam() {
    # wineserver -k asks every process in the prefix to exit and lets the
    # server flush the registry; pkill only mops up anything left over.
    WINEPREFIX="$WINEPREFIX" arch -x86_64 "$WINESERVER_BIN" -k >/dev/null 2>&1 || true
    WINEPREFIX="$WINEPREFIX" arch -x86_64 "$WINESERVER_BIN" -w >/dev/null 2>&1 || true
    pkill -9 -if "$PROC_PATTERN" 2>/dev/null || true
}

if cef_ready; then
    log_ok "Steam client already downloaded (bin/cef present); nothing to do"
    exit 0
fi

stop_steam

log_info "Starting Steam so it can download its client (log: $LOG_FILE)."
log_info "A Steam update window will appear. Leave it open; it is closed"
log_info "automatically when the download finishes (up to ${TIMEOUT}s)."

# Same DLL overrides as launch-steam.sh, minus the DXMT ones: nothing here
# needs D3D11, and Valve's unwrapped helper is only allowed to start.
WINEDLLOVERRIDES="bcrypt=b;ncrypt=b;gameoverlayrenderer,gameoverlayrenderer64=d" \
    wine_run "$STEAM_EXE" -no-cef-sandbox -cef-single-process >"$LOG_FILE" 2>&1 &
steam_pid=$!

elapsed=0
gone=0
result=timeout
while (( elapsed < TIMEOUT )); do
    sleep 5
    elapsed=$(( elapsed + 5 ))

    if cef_ready && pgrep -if 'steamwebhelper' >/dev/null 2>&1; then
        result=ready
        break
    fi
    # The bootstrapper restarts itself after updating, so require Steam to
    # be gone on two checks in a row before calling it "exited".
    if ! kill -0 "$steam_pid" 2>/dev/null && ! pgrep -if 'steam\.exe' >/dev/null 2>&1; then
        gone=$(( gone + 1 ))
        if (( gone >= 2 )); then
            result=exited
            break
        fi
    else
        gone=0
    fi
    if (( elapsed % 60 == 0 )); then
        log_info "Still downloading... (${elapsed}s)"
    fi
done

if [[ "$result" == "ready" ]]; then
    # The helper starting means the update is done; give the client a moment
    # to finish writing before shutting it down.
    sleep 10
fi
stop_steam
wait "$steam_pid" 2>/dev/null || true

if cef_ready; then
    log_ok "Steam client downloaded; bin/cef is ready for the wrapper"
    exit 0
fi

case "$result" in
    exited)  log_warn "Steam exited before downloading its client." ;;
    timeout) log_warn "Steam did not finish downloading within ${TIMEOUT}s." ;;
    *)       log_warn "Steam started its helper, but bin/cef/cef.win*/steamwebhelper.exe is missing." ;;
esac
log_warn "Check $LOG_FILE and Steam/logs/bootstrap_log.txt in the prefix."
log_warn "Re-run this script (or just launch Steam) to try again; for a slow"
log_warn "connection raise STEAM_BOOTSTRAP_TIMEOUT, e.g. STEAM_BOOTSTRAP_TIMEOUT=3600."
exit 0

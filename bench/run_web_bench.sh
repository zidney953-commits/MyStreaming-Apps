#!/usr/bin/env bash
# Menjalankan uji kinerja klien WEB MyStreaming secara otomatis di Chrome headless.
# Prasyarat: server uji berjalan (node server.js, port 4000) dan build web
# (flutter build web --release) disajikan di http://localhost:8800.
# Pemakaian: bash run_web_bench.sh [ulangan_normal] [ulangan_seluler]
set -u
CHROME="${CHROME:-/c/Program Files/Google/Chrome/Application/chrome.exe}"
APP="${APP:-http://localhost:8800}"
SERVER="${SERVER:-http://localhost:4000}"
RES="${RES:-$(dirname "$0")/results}"
PROFILE="${PROFILE:-$(mktemp -d)}"
REPS_N="${1:-10}"
REPS_S="${2:-5}"

count() { local n; n=$(grep -c ",web,.*,$1," "$RES/sessions.csv" 2>/dev/null); echo "${n:-0}"; }

run_phase() { # $1 jaringan, $2 ulangan, $3 seed
  local target=$(( $2 * 5 ))
  echo "[$(date +%H:%M:%S)] Mulai fase $1: $target sesi"
  "$CHROME" --headless=new --user-data-dir="$PROFILE" --no-first-run --no-default-browser-check \
    --disable-extensions --disable-component-extensions-with-background-pages --disable-sync \
    --window-size=1280,800 --disable-background-timer-throttling --disable-renderer-backgrounding \
    --disable-backgrounding-occluded-windows \
    "$APP/?bench=1&autostart=1&reps=$2&events=100&interval=600&network=$1&seed=$3&server=$SERVER" \
    >/dev/null 2>&1 &
  until [ "$(count "$1")" -ge "$target" ]; do sleep 15; done
  powershell -NoProfile -Command "Get-CimInstance Win32_Process -Filter \"Name='chrome.exe'\" | Where-Object { \$_.CommandLine -like '*$(basename "$PROFILE")*' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >/dev/null 2>&1
  echo "[$(date +%H:%M:%S)] Fase $1 selesai: $(count "$1") sesi"
  sleep 5
}

run_phase normal "$REPS_N" 42
run_phase seluler "$REPS_S" 43
echo "SELESAI"

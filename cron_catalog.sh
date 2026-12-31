#!/bin/bash
# ============================================================
# Zpravobot: Katalog (build_catalog.rb) — Cron Wrapper
# ============================================================
# Generuje a nahrává katalog zdrojů (katalog.zpravobot.news).
# Argumenty se předávají rovnou bin/build_catalog.rb.
#
# Usage:
#   ./cron_catalog.sh                 # plný build (Účty + web) + upload na PROD
#   ./cron_catalog.sh --posts-only    # posts.json (Posty + Vyhledávání) + radar.json + upload na PROD
#   ./cron_catalog.sh --radar-only    # jen radar.json (Radar) + upload na PROD
#   ./cron_catalog.sh --upload-test   # plný build na TEST (ruční)
#   ./cron_catalog.sh --posts-only --upload-test   # posty na TEST (ruční)
#
# Crontab (PROD, od 25. 9. 2026):
#   # Účty + web — denně ráno po syncu profilů (avatary mají čerstvé URL)
#   17 6 * * *        /app/data/zbnw-ng/cron_catalog.sh
#   # Posty + Vyhledávání (sdílený posts.json) — 3× denně
#   17 0,12,18 * * *  /app/data/zbnw-ng/cron_catalog.sh --posts-only
#   # Týdenní plný build (Ne 20:30) zůstal, denní ho ale pokrývá
#   30 20 * * 0       /app/data/zbnw-ng/cron_catalog.sh
#
#   # Radar + Titulka — každou hodinu
#   47 * * * *        /app/data/zbnw-ng/cron_catalog.sh --radar-only
#
# Titulka vychází, jen když je v env.sh TITULKA_URL (a TITULKA_USERNAME + TITULKA_PASSWORD).
# Radbot píše, jen když je v env.sh RADBOT_SEND=1, vždy až po úspěšném běhu s čerstvým Radarem.
#
# TEST (/app/data/zbnw-ng-test) spouštíme jen ručně s --upload-test.
#
# Location: <projekt>/cron_catalog.sh
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

# Režim pro pojmenování logu: posts-only, radar-only, nebo plný build.
if [[ "$*" == *--posts-only* ]]; then
    MODE="posts"
elif [[ "$*" == *--radar-only* ]]; then
    MODE="radar"
else
    MODE="full"
fi

LOG_DIR="${SCRIPT_DIR}/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/catalog_${MODE}_$(date '+%Y%m%d').log"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >> "$LOG_FILE"
}

log "=== Katalog start (${MODE}) args: $* ==="

cd "$SCRIPT_DIR" || exit 1

# Dva běhy naráz by si přepisovaly tmp/catalog. Hodinový Radar počká na příště, build a posty
# si počkají na zámek. Zámek drží fd 9, uvolní se sám i po pádu.
mkdir -p tmp
exec 9>tmp/catalog.lock
if [ "$MODE" = radar ]; then WAIT=(-n); else WAIT=(-w 900); fi
if ! flock "${WAIT[@]}" 9; then
    log "=== Předchozí běh ještě trvá, přeskakuji ==="
    [ "$MODE" = radar ] && exit 0
    exit 1
fi

# Plný build trvá kolem 5 minut
timeout 1800 bundle exec ruby bin/build_catalog.rb "$@" >> "$LOG_FILE" 2>&1
EXIT_CODE=$?
[ "$EXIT_CODE" = 124 ] && log "Build nedoběhl do 30 minut, ukončen"

# Radbot jen po ostrém běhu, který obnovil Radar. Jeho chyba katalog neshodí, hlídá ho Údržbot.
if [ "$EXIT_CODE" = 0 ] && [ "$RADBOT_SEND" = 1 ] && ! [[ " $* " =~ \ --(upload-test|upload-only|web-only|no-upload|no-posts|output|test|help)[\ =] ]]; then
    timeout 120 bundle exec ruby bin/radbot.rb --send --cards --catalog tmp/catalog --out logs/radbot \
        --story-url "${TITULKA_URL%/}/#zprava-" >> "$LOG_FILE" 2>&1 || log "Radbot selhal, kód $?"
fi

log "=== Katalog hotovo (${MODE}, exit code: $EXIT_CODE) ==="

exit $EXIT_CODE

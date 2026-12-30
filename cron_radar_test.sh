#!/bin/bash
# Zkušební Radar: obnovuje katalog.zpravobot.news/2905-test/ jako ostrý katalog.
# Dočasné, kód je z větve feat/radar. Ostrý zbnw-ng jen čte (env.sh, config, gemy).
#
# Cloudron → Cron:  47 * * * *  /app/data/zbnw-ng-radar/cron_radar_test.sh
#   6 h plný build, 0/12/18 h posty + Radar, jinak jen Radar
# Zrušení: smazat řádek v Cloudronu, tuhle složku a 2905-test v Surferu.

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIVE=/app/data/zbnw-ng
source "$LIVE/env.sh"
export ZBNW_CONFIG_DIR="$LIVE/config" BUNDLE_GEMFILE="$LIVE/Gemfile"
export SURFER_TEST_URL=https://katalog.zpravobot.news SURFER_TEST_DIR=2905-test
export SURFER_TEST_USERNAME="$SURFER_USERNAME" SURFER_TEST_PASSWORD="$SURFER_PASSWORD"
export TITULKA_URL=https://titulka.online # přihlášení TITULKA_* je v env.sh

case "$(date +%H)" in
  06)       MODE=() ;;
  00|12|18) MODE=(--posts-only) ;;
  *)        MODE=(--radar-only) ;;
esac
[ -f "$DIR/tmp/catalog/data.json" ] || MODE=()
[ "$1" = --full ] && { MODE=(); shift; }

mkdir -p "$DIR/logs" "$DIR/tmp"
LOG="$DIR/logs/radar_$(date +%Y%m%d).log"
find "$DIR/logs" -name 'radar_*.log' -mtime +14 -delete
cd "$DIR" || exit 1
exec 9>"$DIR/tmp/lock"
flock -n 9 || { echo "[$(date '+%F %T')] předchozí běh ještě trvá, přeskakuji" >> "$LOG"; exit 0; }

echo "[$(date '+%F %T')] === start ${MODE[*]:-plný build} $* ===" >> "$LOG"
timeout 900 bundle exec ruby bin/build_catalog.rb --upload-test --titulka --no-stubs "${MODE[@]}" "$@" >> "$LOG" 2>&1
CODE=$?
echo "[$(date '+%F %T')] === konec, kód $CODE ===" >> "$LOG"

# Radbot: píše přes @titulka jen jeho sledujícím. Vypnutí odesílání: smazat --send.
if [ "$CODE" = 0 ]; then
  timeout 120 bundle exec ruby bin/radbot.rb --send --cards --catalog tmp/catalog --out logs/radbot \
    --story-url 'https://titulka.online/#zprava-' >> "$LOG" 2>&1 \
    || echo "[$(date '+%F %T')] Radbot selhal, kód $?" >> "$LOG"
fi
exit $CODE

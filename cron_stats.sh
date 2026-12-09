#!/bin/bash
# ============================================================
# Zpravobot: ZpravobotTOP10 Weekly Hitparáda — Cron Wrapper
# ============================================================
# Od 9. 12. 2026 se hitparáda NEPUBLIKUJE — běží jen --snapshot-only.
# Snapshot (account_stats_snapshot) dál potřebuje katalog: followers,
# posts_week a týdenní skokany. Vyřazení z cronu by čísla v katalogu zmrazilo.
# Publikace zpět: --publish --account zpravobot --bluesky
# Spouštět 1x týdně — neděle 20:00.
#
# Crontab:
#   0 20 * * 0 /app/data/zbnw-ng/cron_stats.sh
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

LOG_FILE="${ZBNW_LOG_DIR}/stats.log"

cd "$ZBNW_DIR" || exit 1
bundle exec ruby bin/zpravobot_stats.rb --snapshot-only >> "$LOG_FILE" 2>&1

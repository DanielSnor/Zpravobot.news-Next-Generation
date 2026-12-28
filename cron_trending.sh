#!/bin/bash
# ============================================================
# Zpravobot: Trending Post - Cron Wrapper
# ============================================================
# Zkontroluje nové trendy a publikuje quote posty z @zpravobot.
# Event-driven: pokud nejsou nové trendy, skript tiše odejde.
#
# Crontab:
#   45 * * * * /app/data/zbnw-ng/cron_trending.sh
# ============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/env.sh"

LOG_FILE="${ZBNW_LOG_DIR}/trending.log"

cd "$ZBNW_DIR" || exit 1
# Bez --bluesky od 28. 12. 2026: účet zpravobot.news je na Bluesky pozastavený.
# Po obnovení vrátit: ruby bin/trending_post.rb --bluesky
bundle exec ruby bin/trending_post.rb >> "$LOG_FILE" 2>&1

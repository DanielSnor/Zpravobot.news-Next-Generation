#!/bin/bash
# ============================================================
# Zpravobot: Sync Prod → Local (jen konfigurace zdrojů a účtů)
# ============================================================
# Srovná lokální config/sources a config/mastodon_accounts.yml podle produkce,
# kde se zdroje a účty zakládají. Na serveru nic nemění.
#
#   - zdroje z produkce se zkopírují, rozdílné se přepíšou
#   - co je na produkci v retired/, zmizí i lokálně z aktivních
#   - zdroj, který produkce nezná, zůstane a skript na něj upozorní
#   - předchozí stav uloží do tmp/backup_config (posledních 5 záloh, s tokeny!)
#
# Použití: ./scripts/sync_prod_to_local.sh [--dry-run]
# ============================================================

set -e
umask 077 # soubory s tokeny čte jen vlastník

LOCAL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SOURCES="$LOCAL_DIR/config/sources"
ACCOUNTS="$LOCAL_DIR/config/mastodon_accounts.yml"
BACKUP_DIR="$LOCAL_DIR/tmp/backup_config"
KEEP_BACKUPS=5

case "$LOCAL_DIR" in
    /app/*) echo "Tenhle skript se pouští na Macu, ne na serveru."; exit 1 ;;
esac

case "${1:-}" in
    '') DRY_RUN=false ;;
    --dry-run) DRY_RUN=true ;;
    *) echo "Neznámý parametr: $1 (umím jen --dry-run)"; exit 1 ;;
esac

ENV_FILE="$LOCAL_DIR/env.sh"
if [ ! -f "$ENV_FILE" ]; then
    echo "Chybí $ENV_FILE — zkopíruj env.sh.example a doplň hodnoty."
    exit 1
fi
# env.sh zakládá složky serveru, na Macu to selže a nevadí
set +e
# shellcheck source=/dev/null
source "$ENV_FILE" > /dev/null 2>&1
set -e

REMOTE="${ZBNW_REMOTE:?ZBNW_REMOTE není nastaveno v env.sh}"
REMOTE_PORT="${ZBNW_REMOTE_PORT:?ZBNW_REMOTE_PORT není nastaveno v env.sh}"
TEST_DIR="${ZBNW_TEST_DIR:?ZBNW_TEST_DIR není nastaveno v env.sh}"
# Produkce leží vedle testu
PROD_DIR="${ZBNW_PROD_DIR:-$(dirname "$TEST_DIR")/zbnw-ng}"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

echo "Čtu produkci..."
rsync -a --rsync-path="sudo rsync" -e "ssh -p $REMOTE_PORT -o ConnectTimeout=30" \
    --include='sources/' --include='sources/*.yml' \
    --include='sources/retired/' --include='sources/retired/*.yml' \
    --include='mastodon_accounts.yml' --exclude='*' \
    "$REMOTE:$PROD_DIR/config/" "$STAGE/"

count() { find "$1" -maxdepth 1 -name '*.yml' 2>/dev/null | wc -l | tr -d ' '; }

# Neúplné stažení nesmí přepsat dobrou kopii
mkdir -p "$SOURCES/retired" "$STAGE/sources/retired"
if [ "$(count "$STAGE/sources")" -eq 0 ] || [ $(( $(count "$STAGE/sources") * 2 )) -lt "$(count "$SOURCES")" ]; then
    echo "Z produkce přišlo jen $(count "$STAGE/sources") zdrojů, lokálně jich je $(count "$SOURCES"). Nic neměním."
    exit 1
fi
if ! grep -q '^[^#[:space:]].*:' "$STAGE/mastodon_accounts.yml" 2>/dev/null; then
    echo "Soubor s účty z produkce je prázdný nebo chybí. Nic neměním."
    exit 1
fi

NEW=(); CHANGED=(); RETIRED=(); UNKNOWN=()
for file in "$STAGE"/sources/*.yml; do
    name="$(basename "$file")"
    if [ ! -f "$SOURCES/$name" ]; then
        NEW+=("$name")
    elif ! cmp -s "$file" "$SOURCES/$name"; then
        CHANGED+=("$name")
    fi
done
for file in "$SOURCES"/*.yml; do
    [ -f "$file" ] || continue
    name="$(basename "$file")"
    [ -f "$STAGE/sources/$name" ] && continue
    if [ -f "$STAGE/sources/retired/$name" ]; then RETIRED+=("$name"); else UNKNOWN+=("$name"); fi
done
ACCOUNTS_DIFFER=false
cmp -s "$STAGE/mastodon_accounts.yml" "$ACCOUNTS" || ACCOUNTS_DIFFER=true

list() { # nadpis, názvy...
    local title="$1"; shift
    [ $# -eq 0 ] && return 0
    echo "$title ($#):"
    printf '  %s\n' "$@"
}
list "Nové" ${NEW[@]+"${NEW[@]}"}
list "Přepíšou se" ${CHANGED[@]+"${CHANGED[@]}"}
list "Vyřazené" ${RETIRED[@]+"${RETIRED[@]}"}
list "Jen tady, produkce je nezná, nechávám" ${UNKNOWN[@]+"${UNKNOWN[@]}"}
if [ "$ACCOUNTS_DIFFER" = true ]; then echo "Účty (mastodon_accounts.yml): liší se"; fi

if [ ${#NEW[@]} -eq 0 ] && [ ${#CHANGED[@]} -eq 0 ] && [ ${#RETIRED[@]} -eq 0 ] && [ "$ACCOUNTS_DIFFER" = false ]; then
    echo "Kopie odpovídá produkci, není co měnit."
    exit 0
fi
if [ "$DRY_RUN" = true ]; then
    echo "=== DRY RUN — žádné změny provedeny ==="
    exit 0
fi

mkdir -p "$BACKUP_DIR"
BACKUP="$BACKUP_DIR/config_$(date +%Y%m%d_%H%M%S).tgz"
OLD=(config/sources)
[ -f "$ACCOUNTS" ] && OLD+=(config/mastodon_accounts.yml)
tar czf "$BACKUP" -C "$LOCAL_DIR" "${OLD[@]}"
echo "Záloha: $BACKUP"

cp "$STAGE"/sources/*.yml "$SOURCES/"
if [ "$(count "$STAGE/sources/retired")" -gt 0 ]; then
    cp "$STAGE"/sources/retired/*.yml "$SOURCES/retired/"
fi
for name in ${RETIRED[@]+"${RETIRED[@]}"}; do
    rm "$SOURCES/$name"
done
cp "$STAGE/mastodon_accounts.yml" "$ACCOUNTS.nove"
mv "$ACCOUNTS.nove" "$ACCOUNTS"

# Názvy začínají datem, abecedně je nejstarší první
find "$BACKUP_DIR" -name 'config_*.tgz' | sort -r | tail -n +$((KEEP_BACKUPS + 1)) | while read -r old; do rm "$old"; done

echo "=== Hotovo: $(count "$SOURCES") zdrojů, $(count "$SOURCES/retired") vyřazených ==="

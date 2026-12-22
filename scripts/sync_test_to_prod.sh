#!/bin/bash
# ============================================================
# Zpravobot: Sync Test to Production
# ============================================================
# Synchronizuje kód a konfigurace z test prostředí do produkce.
# Vynechává soubory specifické pro prostředí a runtime data.
#
# Umístění: /app/data/zbnw-ng/scripts/sync_test_to_prod.sh
# Použití:  ./scripts/sync_test_to_prod.sh [--dry-run]
# ============================================================

set -e
set -o pipefail  # bez něj by chybu rsync zakryl konec roury

# Cesty
TEST_DIR="${SYNC_TEST_DIR:-/app/data/zbnw-ng-test}"
PROD_DIR="${SYNC_PROD_DIR:-/app/data/zbnw-ng}"
LOCK_WAIT="${SYNC_LOCK_WAIT:-600}"  # s, jak dlouho čekat na doběhnutí runneru

# Soubory k vynechání
EXCLUDE_RB=""  # webhook_server.rb (dřív ifttt_webhook.rb) se od 25. 9. 2026 synchronizuje; po změně restart: kill + ./cron_webhook.sh
EXCLUDE_SH="env.sh"            # Prostředí-specifická konfigurace

# Barvy
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Dry run mode
DRY_RUN=false
if [ "$1" == "--dry-run" ]; then
    DRY_RUN=true
    echo -e "${YELLOW}=== DRY RUN MODE ===${NC}"
    echo ""
fi

# Runner (hlavní i twitterový) nesmí běžet, když se mu pod rukama mění soubory.
# Skript drží jejich zámky až do konce, takže se mezitím ani nespustí.
# Podle procesů to poznat nejde: cron běží v jiném kontejneru, pgrep ho nevidí.
if [ "$DRY_RUN" == false ]; then
    command -v flock >/dev/null || { echo "Chybí flock, nesynchronizuji." >&2; exit 1; }
    mkdir -p "$PROD_DIR/tmp"
    exec 8<>"$PROD_DIR/tmp/run_zbnw.lock" 9<>"$PROD_DIR/tmp/run_zbnw_twitter.lock"
    echo "Čekám, až doběhne runner (nejvýš $LOCK_WAIT s na každý zámek)..."
    if ! flock -w "$LOCK_WAIT" 8 || ! flock -w "$LOCK_WAIT" 9; then
        echo "Runner pořád běží, nic se nezkopírovalo." >&2
        exit 1
    fi
fi

# Při první chybě skript skončí (set -e); ať je jasné, v jakém stavu to zůstalo
report_failure() {
    [ "$1" -eq 0 ] || echo "!!! Synchronizace SELHALA. V $PROD_DIR může být směs staré a nové verze, odstraňte příčinu a spusťte skript znovu." >&2
}
trap 'report_failure $?' EXIT

# Funkce pro kopírování s logem
copy_file() {
    local src="$1"
    local dest="$2"
    local label="$3"
    
    if [ "$DRY_RUN" == true ]; then
        echo -e "  ${YELLOW}[DRY]${NC} $label"
    else
        cp "$src" "$dest"
        echo -e "  ${GREEN}✔${NC} $label"
    fi
}

echo "============================================================"
echo -e "  ${CYAN}Sync: $TEST_DIR → $PROD_DIR${NC}"
echo "============================================================"
echo ""

# ============================================================
# RUBY KÓDY
# ============================================================

# 1. bin/*.rb (kromě EXCLUDE_RB)
echo -e "${CYAN}=== bin/*.rb ===${NC}"
for f in "$TEST_DIR"/bin/*.rb; do
    [ -f "$f" ] || continue
    fname=$(basename "$f")
    if [ "$fname" != "$EXCLUDE_RB" ]; then
        copy_file "$f" "$PROD_DIR/bin/" "bin/$fname"
    else
        echo -e "  ${YELLOW}⭐${NC} bin/$fname (excluded)"
    fi
done
echo ""

# 2. lib/**/*.rb + frontend šablony katalogu (lib/catalog/templates/*)
#    POZOR: katalog má v lib/ i ne-rb assety (app.js, app.css, index.html.erb,
#    *.png, *.jpg) — bez nich se na prod přenese jen Ruby a web zůstane starý
#    (+ build failne na chybějících obrázcích).
echo -e "${CYAN}=== lib/**/*.rb + lib/catalog/templates/* ===${NC}"
if [ "$DRY_RUN" == true ]; then
    echo -e "  ${YELLOW}[DRY]${NC} rsync lib/ ($(find "$TEST_DIR/lib" -name "*.rb" | wc -l) .rb + templates)"
else
    rsync -av --include='*/' --include='*.rb' --include='*.erb' --include='*.js' \
        --include='*.css' --include='*.jpg' --include='*.png' --exclude='*' \
        "$TEST_DIR/lib/" "$PROD_DIR/lib/" | { grep -E "\.(rb|erb|js|css|jpg|png)$" || true; } | while read line; do
        echo -e "  ${GREEN}✔${NC} lib/$line"
    done
    echo -e "  ${GREEN}✔${NC} lib/ synced"
fi
echo ""

# ============================================================
# SHELL SKRIPTY
# ============================================================

# 3. *.sh v rootu (kromě EXCLUDE_SH)
echo -e "${CYAN}=== *.sh (root) ===${NC}"
for f in "$TEST_DIR"/*.sh; do
    [ -f "$f" ] || continue
    fname=$(basename "$f")
    if [ "$fname" != "$EXCLUDE_SH" ]; then
        copy_file "$f" "$PROD_DIR/" "$fname"
    else
        echo -e "  ${YELLOW}⭐${NC} $fname (excluded)"
    fi
done
echo ""

# 4. scripts/*.sh + scripts/*.rb
echo -e "${CYAN}=== scripts/*.sh + scripts/*.rb ===${NC}"
mkdir -p "$PROD_DIR/scripts"
for f in "$TEST_DIR"/scripts/*.sh "$TEST_DIR"/scripts/*.rb; do
    [ -f "$f" ] || continue
    fname=$(basename "$f")
    copy_file "$f" "$PROD_DIR/scripts/" "scripts/$fname"
done
echo ""

# 5. docs/
echo -e "${CYAN}=== docs/ ===${NC}"
mkdir -p "$PROD_DIR/docs"
if [ "$DRY_RUN" == true ]; then
    echo -e "  ${YELLOW}[DRY]${NC} rsync docs/ ($(find "$TEST_DIR/docs" -type f 2>/dev/null | wc -l) souborů)"
else
    rsync -av --delete "$TEST_DIR/docs/" "$PROD_DIR/docs/" | { grep -vE '/$|^$' || true; } | while read line; do
        echo -e "  ${GREEN}✔${NC} docs/$line"
    done
    echo -e "  ${GREEN}✔${NC} docs/ synced"
fi
echo ""

# 6. test/
echo -e "${CYAN}=== test/ ===${NC}"
mkdir -p "$PROD_DIR/test"
if [ "$DRY_RUN" == true ]; then
    echo -e "  ${YELLOW}[DRY]${NC} rsync test/ ($(find "$TEST_DIR/test" -type f 2>/dev/null | wc -l) souborů)"
else
    rsync -av --delete "$TEST_DIR/test/" "$PROD_DIR/test/" | { grep -vE '/$|^$' || true; } | while read line; do
        echo -e "  ${GREEN}✔${NC} test/$line"
    done
    echo -e "  ${GREEN}✔${NC} test/ synced"
fi
echo ""

# ============================================================
# KONFIGURACE
# ============================================================

# 7. config/platforms/*.yml
echo -e "${CYAN}=== config/platforms/*.yml ===${NC}"
for f in "$TEST_DIR"/config/platforms/*.yml; do
    [ -f "$f" ] || continue
    fname=$(basename "$f")
    copy_file "$f" "$PROD_DIR/config/platforms/" "config/platforms/$fname"
done
echo ""

# 8. config/global.yml
echo -e "${CYAN}=== config/global.yml ===${NC}"
if [ -f "$TEST_DIR/config/global.yml" ]; then
    copy_file "$TEST_DIR/config/global.yml" "$PROD_DIR/config/" "config/global.yml"
else
    echo -e "  ${YELLOW}⭐${NC} config/global.yml (neexistuje)"
fi
echo ""

# 9. config/test_catalog.yml
echo -e "${CYAN}=== config/test_catalog.yml ===${NC}"
if [ -f "$TEST_DIR/config/test_catalog.yml" ]; then
    copy_file "$TEST_DIR/config/test_catalog.yml" "$PROD_DIR/config/" "config/test_catalog.yml"
else
    echo -e "  ${YELLOW}⭐${NC} config/test_catalog.yml (neexistuje)"
fi
echo ""

# 10. config/broadcast.yml
echo -e "${CYAN}=== config/broadcast.yml ===${NC}"
if [ -f "$TEST_DIR/config/broadcast.yml" ]; then
    copy_file "$TEST_DIR/config/broadcast.yml" "$PROD_DIR/config/" "config/broadcast.yml"
else
    echo -e "  ${YELLOW}⭐${NC} config/broadcast.yml (neexistuje)"
fi
echo ""

# 11. config/health_monitor.yml
echo -e "${CYAN}=== config/health_monitor.yml ===${NC}"
if [ -f "$TEST_DIR/config/health_monitor.yml" ]; then
    copy_file "$TEST_DIR/config/health_monitor.yml" "$PROD_DIR/config/" "config/health_monitor.yml"
else
    echo -e "  ${YELLOW}⭐${NC} config/health_monitor.yml (neexistuje)"
fi
echo ""

# ============================================================
# DATABÁZE
# ============================================================

# 11. db/*.sql
echo -e "${CYAN}=== db/*.sql ===${NC}"
mkdir -p "$PROD_DIR/db"
for f in "$TEST_DIR"/db/*.sql; do
    [ -f "$f" ] || continue
    fname=$(basename "$f")
    copy_file "$f" "$PROD_DIR/db/" "db/$fname"
done
echo ""

# ============================================================
# RUBY ENVIRONMENT
# ============================================================

# 12. Gemfile, Gemfile.lock
echo -e "${CYAN}=== Gemfile* ===${NC}"
for f in Gemfile Gemfile.lock; do
    if [ -f "$TEST_DIR/$f" ]; then
        copy_file "$TEST_DIR/$f" "$PROD_DIR/" "$f"
    else
        echo -e "  ${YELLOW}⭐${NC} $f (neexistuje)"
    fi
done
echo ""

# 13. .ruby-version
echo -e "${CYAN}=== .ruby-version ===${NC}"
if [ -f "$TEST_DIR/.ruby-version" ]; then
    copy_file "$TEST_DIR/.ruby-version" "$PROD_DIR/" ".ruby-version"
else
    echo -e "  ${YELLOW}⭐${NC} .ruby-version (neexistuje)"
fi
echo ""

# ============================================================
# OVĚŘENÍ
# ============================================================

echo "============================================================"
echo -e "  ${CYAN}Ověření${NC}"
echo "============================================================"
echo ""
echo "bin/*.rb: $(ls -1 "$PROD_DIR"/bin/*.rb 2>/dev/null | wc -l) souborů"
echo "lib/**/*.rb: $(find "$PROD_DIR/lib" -name "*.rb" 2>/dev/null | wc -l) souborů"
echo "*.sh (root): $(ls -1 "$PROD_DIR"/*.sh 2>/dev/null | wc -l) souborů"
echo "scripts/: $(ls -1 "$PROD_DIR"/scripts/*.sh "$PROD_DIR"/scripts/*.rb 2>/dev/null | wc -l) souborů"
echo "docs/: $(find "$PROD_DIR/docs" -type f 2>/dev/null | wc -l) souborů"
echo "test/: $(find "$PROD_DIR/test" -type f 2>/dev/null | wc -l) souborů"
echo "config/platforms/*.yml: $(ls -1 "$PROD_DIR"/config/platforms/*.yml 2>/dev/null | wc -l) souborů"
echo "db/*.sql: $(ls -1 "$PROD_DIR"/db/*.sql 2>/dev/null | wc -l) souborů"
echo ""

if [ "$DRY_RUN" == true ]; then
    echo -e "${YELLOW}=== DRY RUN - žádné změny provedeny ===${NC}"
else
    echo -e "${GREEN}=== Synchronizace dokončena ===${NC}"
fi

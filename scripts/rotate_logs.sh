#!/bin/bash
# ============================================================
# Rotace trvalých logů (bez data v názvu)
# ============================================================
# Denní logy (runner_YYYYMMDD.log, ...) se uklízejí jinde; ostatní jen rostou.
# Log nad limitem se zkopíruje do <log>.1 (předchozí záloha se přepíše) a
# vyprázdní na místě, takže běžící proces s >> píše dál do téhož souboru.
#
# Použití: scripts/rotate_logs.sh <adresář s logy> [limit v bajtech, výchozí 10 MB]
# ============================================================
LOG_DIR="${1:?chybí adresář s logy}"
MAX_BYTES="${2:-10485760}"

for f in "$LOG_DIR"/*.log; do
    [ -f "$f" ] || continue
    [[ "$f" =~ _[0-9]{8}\.log$ ]] && continue
    if [ "$(wc -c < "$f")" -gt "$MAX_BYTES" ]; then
        cp "$f" "$f.1" && : > "$f"
    fi
done

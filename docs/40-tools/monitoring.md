# Monitoring ZBNW‑NG

Tento dokument popisuje **monitoring a sledování stavu systému ZBNW‑NG**.

Monitoring odpovídá na otázku:

> „je systém zdravý a funguje, jak má?“

---

## Přehled

Monitoring sleduje:

- běh systému (pipeline)
- publikaci obsahu
- stav zdrojů
- stav queue
- základní výkon a stabilitu

Monitoring je:

- doplňková vrstva (neblokuje systém)
- nezávislá na core pipeline
- založená na logách a kontrolách stavu

Monitoring může být realizován jako samostatné běhy v runtime vrstvě
(viz [`runtime.md`](runtime.md)), ale z pohledu architektury je považován
za **oddělenou pozorovací vrstvu** — existuje mimo tok dat, neovlivňuje ho.

---

## Zdravý systém a incident

**Zdravý systém:**

- cron běhy probíhají pravidelně bez fatálních chyb
- posty se publikují odpovídající aktivitě sledovaných zdrojů
- chyby jsou sporadické a neopakující se

**Incident vyžadující zásah:**

- žádná publikace déle než 60 minut
- webhook server nereaguje
- spike chyb napříč více zdroji naráz
- queue backlog roste nebo je zaseknutá

Podrobné thresholdy jsou v [sekci 5 — Alerting pravidla](#5-alerting-pravidla).

---

## 1. Co se monitoruje

| Oblast | OK stav | Problém |
|---|---|---|
| Běh pipeline | Pravidelné cron běhy, žádné fatální chyby | Nespouští se, padá opakovaně |
| Publikace obsahu | Publikace odpovídá aktivitě zdrojů | Dlouhá pauza bez publikace |
| Stav zdrojů | Jednotlivé chyby jsou normální | Zdroj selhává dlouhodobě nebo více zdrojů naráz |
| Chyby pipeline | Sporadické chyby | Opakující se vzor, stejná chyba napříč zdroji |
| Serverové zdroje | CPU/RAM/disk v normálu | Vysoký disk, nízká RAM, aktivní swap |

---

## 2. Údržbot — monitoring systém

Monitoring v ZBNW‑NG je realizován nástrojem **Údržbot** (`bin/health_monitor.rb`).

Údržbot provádí **15 zdravotních checků** a posílá alerty na Mastodon.
Podrobné CLI viz [`cli.md`](cli.md).

### Health checky

| # | Check | Co kontroluje |
|---|---|---|
| 1 | ServerResources | CPU load, disk utilization, dostupná RAM, swap I/O |
| 2 | LogAnalysis | Error patterny v logu za poslední hodinu |
| 3 | Webhook | Dostupnost webhook serveru pro tlambot broadcast (`/health` endpoint) |
| 4 | Nitter | Dostupnost Nitter instance (rate limit, suspended) |
| 5 | NitterAccounts | Account-related chyby v activity_log (rate_limit, unauthorized, …) |
| 6 | Processing | Čas od posledního publish, zdroje s chybami, activity trend |
| 7 | Mastodon | Dostupnost Mastodon API (`/api/v1/instance`) |
| 8 | ProblematicSources | Top 10 zdrojů s opakovanými chybami nebo dlouhým výpadkem (viz [konfigurace níže](#problematické-zdroje)) |
| 9 | RecurringWarnings | Opakující se WARN patterny v logu (normalizované) |
| 11 | RunnerHealth | Staleness a po sobě jdoucí crashe cron runneru |
| 12 | Nastavení zdrojů | Překlepy v názvech voleb, chybějící účet, dva zdroje se stejným feedem na stejný účet, bot s `profile_sync` zapnutým u víc zdrojů. Novou volbu je třeba přidat do `Config::SourceCheck::KNOWN` |
| 13 | BroadcastQueue | Broadcast, který ve frontě čeká přes hodinu (`broadcast_stuck_minutes`): webhook server běží, ale frontu nikdo nezpracovává |
| 14 | Katalog | Web katalogu odpovídá a má čerstvá data: účty do 26 hodin (`catalog_accounts_hours`), příspěvky do 8 hodin (`catalog_posts_hours`). Dívá se na web, ne do logu, protože úplný build skončí úspěchem i se selhaným sběrem příspěvků |
| 15 | Radar | `radar.json` na webu není starší než 2 hodiny (`radar_stale_minutes`) |
| 16 | Radbot | Bot v posledních 2 hodinách běžel (`radbot_stale_minutes`) a daří se mu odesílat. Že nic nenapsal, chyba není; zapnutý (`RADBOT_SEND=1`) bez `stav.json` ano. V souhrnu je jen počet příspěvků za 24 hodin |

### Alert úrovně

| Ikona | Úroveň | Příklady |
|---|---|---|
| ✅ | OK | Vše funguje v normálu |
| ⚠️ | WARNING | Degradovaný stav (např. Nitter pomaly, queue backlog) |
| ❌ | CRITICAL | Výpadek (webhook server nereaguje, Mastodon nedostupný) |

### Chytré alerting (AlertStateManager)

Údržbot neposílá alert při každém cron běhu — deduplikuje:

- **Nové problémy** → okamžitý alert
- **Přetrvávající problémy** → opakovací interval: 30 min (7:00–23:00) / 60 min (23:00–7:00)
- **Vyřešené problémy** → “resolved” alert po stabilizační době 10 min (2 cykly)
- **Přechodné problémy** (chyby v logu, opakované warningy, CPU a swap, Katalog, Radar, Radbot) → alert až po 2 hodinách trvání, připomínka po 6 hodinách; co odezní dřív, je jen v ranním souhrnu

Ranní souhrn (`--heartbeat`, 8:00) odchází vždy, i když něco není v pořádku.

### Hlídání zdrojů (SourceWatch)

Zdroje, které nehlásí chybu, a přesto se chovají jinak než obvykle:

| Co | Kdy | Kam |
|---|---|---|
| Vlna | 6+ postů za 15 minut a aspoň dvojnásobek dosavadního maxima zdroje | návrh na pozastavení správci |
| Nedaří se stáhnout | 5+ chyb po sobě a 3+ dny bez úspěchu | návrh na pozastavení správci |
| Ticho | 3+ dny bez postu a déle než nejdelší pauza za 120 dní (zdroj s 20+ posty a historií aspoň 14 dní) | ranní souhrn, každé ticho jednou |

Ztichlé zdroje údržbot každé ráno stáhne a porovná s vydanými posty. Jmenovitě vypíše jen ty, kde jsou příspěvky novější než poslední vydaný, které prošly filtrem, a přesto nevyšly, a ty, které se nepodařilo stáhnout. Zdroje, kde není co vydat, jen spočítá; celý seznam dá příkaz `ticho`.

Zdroje s `monitoring.ok_if_idle: true` se na ticho nehlídají.

Stav alertů se persistuje v `logs/health/alert_state.json`.

---

## 3. CommandListener — interaktivní monitoring

Druhá část Údržbotu — `bin/command_listener.rb` — polluje Mastodon mentions a odpovídá na příkazy přes DM.

Spouští se každých 5 minut jako cron job (`cron_command_listener.sh`).

### Příkazy

| Příkaz | Výstup |
|---|---|
| `@udrzbot help` | Seznam příkazů |
| `@udrzbot status` | Kompaktní přehled + jednořádkové výsledky všech checků |
| `@udrzbot detail` | Plný report s remediací |
| `@udrzbot heartbeat` | Status + problematické zdroje |
| `@udrzbot sources` | Výpis problematických zdrojů s @mentions |
| `@udrzbot check server` | Detail konkrétního checku (server/webhook/nitter/…) |
| `@udrzbot ticho` | Zdroje, které ztichly nebo dlouho nic nevydaly |
| `@udrzbot proč <odkaz>` | Kde příspěvek vyšel, nebo proč nevyšel |

Zásahy smí jen účty z `command_listener.action_accounts`; ostatní povolené účty jen čtou:

| Příkaz | Co udělá |
|---|---|
| `@udrzbot pozastav <zdroj> [důvod]` | Jako `manage_source.rb pause` |
| `@udrzbot obnov <zdroj>` | Jako `manage_source.rb resume` od teď |
| `@udrzbot spusť <zdroj>` | Zdroj se stáhne v nejbližším běhu |
| `@udrzbot sync <zdroj>` | Srovná profil bota; u bota s víc zdroji vybere ten, ze kterého se profil bere |
| `@udrzbot návrhy`, `ano 3`, `ne 3` | Vyřízení návrhů |

Místo ID zdroje jde napsat i jméno bota; má-li víc zdrojů, údržbot je vypíše. Provedené zásahy se zapisují do `logs/health/actions.jsonl`, otevřené návrhy do `logs/health/proposals.json`. Mazat posty ani vyřazovat zdroje údržbot neumí.

---

## 4. Konfigurace checků

### Problematické zdroje

Check **ProblematicSources** reportuje zdroje s `error_count > 0` nebo s `last_success` starším než threshold.

Threshold vychází z `profile_sync.retention_days` zdroje: `retention_days / 3 * 24` hodin. Výchozí hodnota je 720 hodin (90 dní / 3 * 24).

Pro zdroje, které **publikují výjimečně** a nemají smysl alertovat na idle, lze přidat do source configu:

```yaml
monitoring:
  ok_if_idle: true  # nealertovat na chybějící aktivity; chyby se stále reportují
```

Tento flag přeskočí staleness kontrolu, ale chyby (`error_count > 0`) se reportují nadále.

---

## 5. Alerting pravidla

### Kritické alerty (❌)

- webhook server nereaguje
- Mastodon API nedostupné
- runner log je starý > 60 min bez úspěchu
- disk využití > 95%

→ akce: okamžitý zásah

### Varovné alerty (⚠️)

- Nitter degradovaný (rate_limit, suspended)
- zdroj selhává opakovaně (error_count ≥ 5)
- queue backlog starý > 30 min nebo > 100 čekajících
- žádná publikace > 60 min
- activity trend pod 80 % baseline

→ akce: analyzovat příčinu, plánovat opravu

---

## 6. Vztah k ostatním nástrojům

Monitoring říká „něco není v pořádku” — řešení je jinde:

- **CLI** (`health_monitor.rb --details`) → ruční diagnostika
- **DB** (`source_state.error_count`) → stav zdrojů
- **Logy** (`runner_YYYYMMDD.log`, `webhook_server.log`) → detail chyb

Monitoring **nesmí blokovat pipeline** ani měnit chování systému.
I při selhání monitoringu musí pipeline fungovat normálně.

---

## 7. Shrnutí

Monitoring ZBNW‑NG odpovídá na:

- „běží systém správně?” — 11 automatizovaných checků
- „zhoršuje se stav?” — activity trend, recurring warnings
- „mám zasáhnout?” — smart alerting, Mastodon DM notifikace
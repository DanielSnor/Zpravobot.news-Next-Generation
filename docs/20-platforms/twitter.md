# Twitter / X

## Platforma (orientace)

Twitter/X v kontextu ZBNW‑NG představuje:

- **Zdroj dat** – tweety přes Nitter polling (`/with_replies/rss`)
- **Integrační vrstvu** – `TwitterAdapter` + `TwitterTweetProcessor`; když se stránka tweetu nenačte, použijí se data z Nitter RSS
- **Platform-specific chování** – vlákna, editace, retweets, quotes, enrichment z Nitteru
- **Konfigurační jednotku** – definovanou v YAML (`config/sources/*.yml`)

Platforma je vždy vstupní bod systému, izolovaná adapterem a sjednocená do modelu `Post`.

---

Tento dokument popisuje **integraci platformy Twitter/X** do systému ZBNW‑NG.
Zaměřuje se na technický model integrace, specifika dat a chování systému při
zpracování obsahu z této platformy.

Použité pojmy jsou definovány v [`../00-overview/terminologie.md`](../00-overview/terminologie.md).
Důvody konkrétních architektonických voleb jsou popsány v [`../90-meta/decisions.md`](../90-meta/decisions.md).

Provozní problémy a diagnostika jsou popsány v [`../50-operations/troubleshooting.md`](../50-operations/troubleshooting.md).

---

## 1. Charakteristika platformy

Twitter/X je **dynamická, vysoce frekvenční textová platforma** se silným důrazem na:

- krátké textové příspěvky
- vláknovou strukturu (self‑reply chains)
- editace obsahu po publikaci
- časté znovupublikování stejného obsahu

Z pohledu ZBNW‑NG je Twitter/X **nejkomplexnější platforma pro ingest**,
protože kombinuje vysokou variabilitu obsahu, omezenou dostupnost dat
bez oficiálního API a nutnost fallback chování.

---

## 2. Integrační model

Twitter/X je integrován jako **pull model**: runner periodicky stahuje timeline
zdroje z Nitteru a jednotlivé tweety obohacuje.

| Vrstva | Komponenta | Role | Kdy se použije |
|---|---|---|---|
| Trigger (pull) | Nitter `/with_replies/rss` | Timeline zdroje, nové tweety | Každý twitterový zdroj |
| Enrichment | Nitter HTML (`TweetDetail`) | Plný text, vlákna, média | Každý nový tweet |
| Fallback | Položka z RSS | Text a příznaky z timeline | Když se stránka tweetu nenačte |

Základní principy:

- platforma negarantuje plnohodnotný přístup k datům bez oficiálního API
- každý tweet projde stejným stažením, pipeline a publikováním
- downstream zpracování je sjednoceno na úrovni `Post`

Do prosince 2026 přicházely tweety přes IFTTT webhooky; ty jsou vypnuté a kód
odstraněn (ADR‑056). Webhook server dál běží jen pro tlambot broadcast.

Podrobné odůvodnění modelu je v [`decisions.md`](../90-meta/decisions.md) (ADR‑056, ADR‑057).

---

## 3. Vstupní kanál: Nitter polling

```
Nitter instance
    │  /<handle>/with_replies/rss (stránkování přes min-id)
    ▼
TwitterAdapter#fetch_timeline
    │
    ▼
Orchestrator#process_twitter_polling
    │  evidence twitter_seen_tweets (co už bylo vidět)
    ▼
TwitterTweetProcessor
(stránka tweetu + pipeline)
```

Charakteristiky:

- runner (`cron_zbnw.sh`) bere všechny zapnuté twitterové zdroje podle intervalu priority
- o novosti tweetu rozhoduje evidence `twitter_seen_tweets`, ne čas
  (retweet nese datum původního tweetu)
- první běh zdroje jen označí tweety na první stránce jako viděné, nic nepublikuje
- cizí odpovědi se přeskočí ještě před stažením detailu z Nitteru
- tweety se zpracují od nejstaršího; strop na běh zbytek jen odloží
- při rate limitu Mastodonu zůstane zbytek neviděný a přijde v dalším běhu
- tweet, který Mastodon nepřijal (timeout, chyba), zůstane neviděný a zkouší se
  znovu nejvýš 12 hodin (`PUBLISH_RETRY_SECONDS`); hlavička `Idempotency-Key`
  brání duplicitě, když Mastodon post přijal a jen neodpověděl

---

## 4. Zdroj dat tweetu

| Pořadí | Zdroj | Média | Kdy |
|---|---|---|---|
| 1 | Stránka tweetu z Nitteru (3 pokusy) | fotky, mp4 ve všech kvalitách | vždy |
| 2 | Položka z Nitter RSS | podle feedu | stránka se nenačetla |

Příznaky typu postu (retweet, citace) z položky RSS opraví výsledek ze stránky
tweetu, pokud je Nitter HTML nezachytil.

Do prosince 2026 existovaly Tiery 1.5 a 3.5 přes Syndication API a přepínač
`nitter_processing`. Obojí je zrušené (ADR‑057); klíč `nitter_processing`
byl ze zdrojů odstraněn a kontrola nastavení ho hlásí jako neznámý.

### Indikace zkráceného textu

Texty, které ze zdroje dorazí zkrácené (~280 znaků),
jsou v pipeline označeny tečkovou trojtečkou `…` a flagem `force_read_more`,
který způsobí přidání read‑more URL k Mastodon postu. Detekce probíhá v kroku 6
pipeline (`PostProcessor#mark_source_truncation` → `Utils::TruncationDetector`)
a text ze stránky tweetu vynechává (Nitter ho dává celý). Heuristika: text ≥ práh **a** chybí přirozený
terminátor (interpunkce, emoji, hashtag, mention, URL) **nebo** text končí
holým `t.co/…` odkazem. Práh i zapnutí jsou konfigurovatelné per‑zdroj
přes `processing.truncation_indicator` (viz [Konfigurace](#13-konfigurace)).

---

## 5. Získávání obsahu

Získávání Twitter/X obsahu probíhá vícefázově.

Z pohledu architektury:

- systém zjistí nový post z timeline (Nitter RSS)
- ze stránky tweetu na Nitteru získá kompletní kontext
- získaná data jsou sjednocena do modelu `Post`

Ne všechny vstupy poskytují:

- kompletní text
- všechna média
- informace o vláknech

Integrace je proto navržena tak, aby:

- maximálně využila dostupná data
- degradovala kvalitu obsahu řízeným způsobem
- **nikdy nezablokovala celý běh systému**

---

## 6. Mapování na interní model `Post`

Bez ohledu na zdroj dat jsou Twitter/X příspěvky mapovány na jednotný objekt `Post`.

Typicky vyplňované atributy zahrnují:

- `id`
- `text`
- `url`
- `author`
- `media`
- příznaky typů postů (`is_reply`, `is_repost`, `is_quote`, `is_thread_post`)

Ne všechny atributy jsou vždy dostupné.
Model `Post` je proto navržen tak, aby:

- měl rozumné default hodnoty
- umožňoval downstream zpracování i při částečných datech

---

## 7. Vlákna (Threading)

Twitter/X vlákna nejsou poskytována ve strukturované podobě.

ZBNW‑NG k nim přistupuje jako k:

- sekvenci samostatných postů
- které mohou, ale nemusí tvořit souvislý řetězec

Výsledkem může být:

- plně rekonstruované vlákno
- částečné vlákno
- samostatný post bez návazností

Z hlediska architektury:

- threading je best‑effort
- případné nespojení vlákna není považováno za chybu
- systém preferuje publikaci neúplného obsahu před jeho ztrátou

Bez stránky tweetu z Nitteru není kontext vlákna.

---

## 8. Editace obsahu

Twitter/X umožňuje editaci již publikovaných postů do 1 hodiny od zveřejnění.

Timeline obsahuje původní tweet i editovanou verzi jako samostatné položky.
Bez detekce by systém publikoval obě verze jako nezávislé posty.

ZBNW‑NG s editacemi pracuje takto:

- `EditDetector` porovnává obsah nově příchozího tweetu s bufferem posledních publikací
- při detekci podobnosti ≥ 80 % je tweet označen jako editace
- stejný text s jiným odkazem nebo citací a tweet bez vlastních slov editace nejsou, vyjdou samostatně
- post, jehož text má méně než 60 % délky toho druhého, editace není (krátký popisek po dlouhém postu)

Editace přepíše stávající post na Mastodonu (`PUT /api/v1/statuses/:id`), i když
má média: nahrají se znovu a připojí k úpravě. Nový post vyjde, jen když není
známé ID původního postu nebo Mastodon úpravu odmítne (post už neexistuje, úprava
není povolená nebo neplatná). Když Mastodon neodpoví, vrátí chybu serveru nebo
limit, úprava se zkusí znovu v dalším běhu, aby nevznikla duplicita.

Detekce editací probíhá v pipeline a je oddělena od běžné deduplikace.
Konkrétní prahy a TTL bufferu jsou popsány v [`decisions.md`](../90-meta/decisions.md) (ADR‑012, ADR‑013).

---

## 9. Média

Twitter/X posty mohou obsahovat obrázky, videa nebo jejich kombinace.

Specifika práce s médii:

- obrázky jsou stahovány podle odkazů z Nitteru
- Nitter dává všechny mp4 kvality videa; nahraje se největší, která projde limitem, jinak náhled s odkazem
- kombinace více než 4 médií je ořezána (limit Mastodon API)
- pokud post obsahuje video, obrázky jsou zahozeny (Mastodon odmítá mixed-media)

---

## 10. Formátování výstupu

`TwitterFormatter` transformuje `Post` na text pro Mastodon. Výstupní formát závisí na typu postu:

**Běžný tweet** (bez odkazu na originál):
```
Text tweetu
```

Odkaz se přidá jen ke kartě odkazu (adresa článku), k anketě a ke zkrácenému textu.

**Repost:**
```
SourceBot 𝕏🔁 @author@twitter.com:

Text původního tweetu

https://x.com/author/status/99
```

**Quote:**
```
SourceBot 𝕏💬:

Text tweetu

↪️ Jméno Autora (@author@twitter.com):
„Celý citovaný tweet
na dva řádky“

https://x.com/user/status/123
```

Citovaný tweet je celý v uvozovkách a nad ním je jeho autor
(`Formatters::QuoteBlock`), hlavička ho proto neopakuje. Když se post nevejde do
limitu, zkracuje se nejdřív citace, vlastní slova bota zůstávají. Vypíná se přes
`formatting.include_quoted_text: false`.

**Video bez přímého mp4 (jen data z RSS, zkrácený text):**
```
Text tweetu

🎬 + 📖➡️ https://x.com/user/status/123
```

Odkazy na Twitter míří na `x.com` (`formatting.url_domain`); přepisují se i
adresy `twitter.com`, `xcancel.com`, `nitter.net` a vlastního Nitteru.

---

## 11. Mentions transformace

Twitter mentions (`@username`) může systém transformovat do různých formátů
dle platformového nastavení.

| Typ | Výstup pro lokální handle | Výstup pro cizí handle |
|---|---|---|
| `none` | `@ct24zive` | `@ct24zive` |
| `domain_suffix` | `@ct24zive@twitter.com` | `@ct24zive@twitter.com` |
| `domain_suffix_with_local` | `@ct24@zpravobot.news` | `@ct24zive@twitter.com` |
| `local_or_domain_suffix` | `@ct24` (holý — Mastodon resolvne lokálně) | `@ct24zive@twitter.com` |

**Aktuální nastavení pro Twitter platformu:** `domain_suffix`, které
`ConfigLoader#enrich_mentions_config` při načtení rozšíří na `domain_suffix_with_local`.

Účet, který má na zpravobot.news bota, se tak zapíše jako `@bot@zpravobot.news`,
ostatní jako `@handle@twitter.com`.

Mapa lokálních handles se automaticky sestavuje z Twitter zdrojů s `mastodon_instance: https://zpravobot.news`.

### Profile card blocker

Mastodon zobrazuje profile card prvního zmíněného profilu v postu pokud nemá jiné přílohy.
Toto chování by zakrývalo link card článku.

Řešení: pipeline automaticky přidá **bílý proužek 1280×1 px** jako dummy přílohu
pokud post obsahuje mention, ale žádná jiná média. Mastodon pak upřednostní link card
před profile card. (Průhledný 1×1 px byl dříve v Elk klientu renderován jako zelený čtverec.)

---

## 12. Profile sync

Twitter profily (avatar, banner, bio, metadata pole) jsou synchronizovány přes Nitter
do příslušných Mastodon botů.

Charakteristiky:

- synchronizace probíhá periodicky, nezávisle na hlavní pipeline
- profily jsou rozděleny do **3 skupin** rotujících po dnech týdne
- přiřazení do skupiny je deterministické (z `source_id`)
- každá skupina se synchronizuje **1× týdně** — rozložení zátěže na Nitter

**Bio** prochází stejným zpracováním jako text postů:
- t.co krátké URL jsou rozbaleny na skutečné adresy (`Utils::TcoExpander`)
- Twitter mentions (`@username`) jsou transformovány do Mastodon formátu dle konfigurace
  `mentions:` zdroje (lokální handle → `@account`, ostatní → `@handle@twitter.com`)

Metadata pole Mastodon profilu obsahují odkaz na originální Twitter profil,
příznak správy systémem (`spravuje:`) a nastavení retence (`retence:`).

Cron konfigurace profile syncu viz [`../40-tools/runtime.md`](../40-tools/runtime.md).

---

## 13. Konfigurace

### Platform defaults (`config/platforms/twitter.yml`)

Výběr klíčů, úplný a okomentovaný je přímo v souboru:

```yaml
source:
  nitter_instance: "http://xn.zpravobot.news:8080"

filtering:
  skip_replies: true
  skip_self_replies: false
  skip_retweets: false
  skip_quotes: false

formatting:
  prefix_repost: "𝕏🔁"
  prefix_quote: "𝕏💬"
  prefix_video: "🎬"
  move_url_to_end: false
  include_quoted_text: true
  url_domain: "x.com"

url:
  replace_to: "https://x.com/"
  replace_from: ["https://twitter.com/", "https://x.com/", "https://xcancel.com/", "https://nitter.net/"]

mentions:
  type: "domain_suffix"
  value: "twitter.com"

processing:
  max_length: 2400
  trim_strategy: "smart"
  max_video_size_mb: 10

scheduling:
  priority: normal
  priority_intervals:   # minuty
    high: 10
    normal: 20
    low: 50
```

### Per-source konfigurace

Klíčové per-source přepisy:

| Parametr | Popis |
|---|---|
| `source.handle` | Twitter handle sledovaného účtu |
| `target.mastodon_account` | Cílový Mastodon účet |
| `processing.truncation_indicator.enabled` | Přepis platformového defaultu (Twitter = `true`); vypnutí pro zdroj, který dodává plný text vlastní cestou |
| `processing.truncation_indicator.threshold` | Délka, od níž se hledá chybějící terminátor (default 270 pro Twitter) |
| `profile_sync.enabled` | Zapnutí/vypnutí profile syncu |
| `profile_sync.language` | Jazyk metadata polí (`cs`, `sk`, `en`) |
| `profile_sync.retention_days` | Retence dat v Mastodon profilu (7/30/90/180 dní) |
| `thread_handling.enabled` | Zapnutí/vypnutí rekonstrukce vláken |
| `monitoring.ok_if_idle` | `true` = nealertovat na idle (pro příležitostné zdroje); chyby se stále reportují |

---

## 14. Limity integrace

Známé architektonické limity Twitter/X integrace:

- ne vždy dostupný kompletní kontext vlákna
- Nitter je jediný zdroj dat z X — bez něj twitterové zdroje stojí
- Nitter je best‑effort — výpadky jsou normální součástí provozu
- změny chování platformy bez předchozího oznámení

Tyto limity jsou:

- akceptované
- ošetřené opakováním a náhradou z RSS
- dokumentované formou ADR

---

## 15. Shrnutí

Twitter/X integrace v ZBNW‑NG:

- je technologicky nejnáročnější ze všech platforem
- je navržena jako tolerantní vůči chybám
- preferuje konzistentní chování systému před dokonalostí obsahu
- nezavádí platformně‑specifickou logiku do core pipeline

Vše z X jde jednou cestou přes vlastní Nitter; položka z RSS je náhrada, když se
stránka tweetu nenačte.

> Bez ohledu na zdroj dat nebo kvalitu vstupu jsou všechny příspěvky převedeny
> na model `Post`, který vstupuje do jednotné pipeline.

Nitter infrastruktura viz [`../40-tools/nitter.md`](../40-tools/nitter.md).
Provozní problémy viz [`../50-operations/troubleshooting.md`](../50-operations/troubleshooting.md).

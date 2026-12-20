# Twitter / X

## Platforma (orientace)

Twitter/X v kontextu ZBNW‑NG představuje:

- **Zdroj dat** – tweety přes Nitter polling (`/with_replies/rss`)
- **Integrační vrstvu** – `TwitterAdapter` + `TwitterTweetProcessor` s fallbackem Nitter → Syndication API → data z RSS
- **Platform-specific chování** – vlákna, editace, retweets, quotes, enrichment (Nitter + Syndication API)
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
| Enrichment | Nitter HTML (`TweetDetail`) | Plný text, vlákna, média | Pokud `nitter_processing: true` (default) |
| Enrichment | Syndication API | Média a text bez Nitteru | `nitter_processing: false` nebo fallback |
| Fallback | Položka z RSS | Text a příznaky z timeline | Když selže Nitter i Syndication |

Základní principy:

- platforma negarantuje plnohodnotný přístup k datům bez oficiálního API
- každý tweet projde stejnou Tier logikou, pipeline a publikováním
- downstream zpracování je sjednoceno na úrovni `Post`

Do prosince 2026 přicházely tweety přes IFTTT webhooky; ty jsou vypnuté a kód
odstraněn (ADR‑056). Webhook server dál běží jen pro tlambot broadcast.

Podrobné odůvodnění modelu je v [`decisions.md`](../90-meta/decisions.md) (ADR‑015, ADR‑021, ADR‑056).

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
(Tier logika + pipeline)
```

Charakteristiky:

- runner (`cron_zbnw.sh`) bere všechny zapnuté twitterové zdroje podle intervalu priority
- o novosti tweetu rozhoduje evidence `twitter_seen_tweets`, ne čas
  (retweet nese datum původního tweetu)
- první běh zdroje jen označí tweety na první stránce jako viděné, nic nepublikuje
- cizí odpovědi se přeskočí ještě před stažením detailu z Nitteru
- tweety se zpracují od nejstaršího; strop na běh zbytek jen odloží
- při rate limitu Mastodonu zůstane zbytek neviděný a přijde v dalším běhu

---

## 4. Tier systém

Zpracování každého tweetu probíhá v jednom z Tierů, které se liší
zdrojem dat, dostupností médií a počtem HTTP požadavků.

| Tier | Zdroj dat | Média | Plný text | Kdy se použije |
|---|---|---|---|---|
| **2** | Nitter HTML + Syndication (video) | ✅ mp4/foto | ✅ | `nitter_processing: true` (default) |
| **1.5** | Syndication API | ✅ mp4/foto | ⚠️ možná zkrácený | `nitter_processing: false` |
| **3.5** | Syndication API | ✅ mp4/foto | ⚠️ možná zkrácený | fallback po selhání Nitteru |
| **3** | Položka z RSS | ⚠️ podle feedu | ⚠️ možná zkrácený | finální fallback (Nitter i Syndication selhaly) |

> Detailní zdůvodnění fallback modelu viz [`decisions.md`](../90-meta/decisions.md) (ADR‑015, ADR‑021).

Příznaky typu postu (retweet, citace) z položky RSS opraví výsledek Tieru 2,
pokud je Nitter HTML nezachytil.

### `nitter_processing` konfigurace

| Nastavení | Tier | Typické použití |
|---|---|---|
| `enabled: true` (default) | Tier 2 | zpravodajské zdroje, Twitter Blue účty, vlákna |
| `enabled: false` | Tier 1.5 (Syndication) | high‑volume zdroje, sportovní boty, zdroje kde média > text |

Při `nitter_processing: false` odpadá stahování detailu z Nitteru (timeline se
stahuje dál), ale systém nezíská plný text pro Twitter Blue tweety ani vlákna.

### Syndication API

Twitter Syndication API je neoficiální endpoint používaný pro embed widgety.
ZBNW‑NG ho využívá jako:

- **Tier 1.5** — primární zdroj pro `nitter_processing: false`
- **Tier 3.5** — záchranný fallback po výpadku Nitteru
- **Video enrichment** — v Tier 2 doplní přehratelné mp4 pokud Nitter poskytl jen thumbnail

Volá se jen jednou, bez opakování; neúspěch je varování, ne chyba.

Limitace Syndication API: neoficiální; pro Twitter Blue tweety text zkracuje na ~280 znaků; bez thread kontextu.

### Indikace zkráceného textu

Tweety, které dorazí zkrácené (Syndication ~280 znaků),
jsou v pipeline označeny tečkovou trojtečkou `…` a flagem `force_read_more`,
který způsobí přidání read‑more URL k Mastodon postu. Detekce probíhá v kroku 6
pipeline (`PostProcessor#mark_source_truncation` → `Utils::TruncationDetector`)
a je sdílená napříč všemi Tiery. Heuristika: text ≥ práh **a** chybí přirozený
terminátor (interpunkce, emoji, hashtag, mention, URL) **nebo** text končí
holým `t.co/…` odkazem. Práh i zapnutí jsou konfigurovatelné per‑zdroj
přes `processing.truncation_indicator` (viz [Konfigurace](#13-konfigurace)).

**Note Tweets (Twitter Blue)**: Syndication API u Note Tweetů vrací pole
`note_tweet` (jen GraphQL ID, plný text endpoint neposkytuje — to je za
autentizovaným API mimo náš dosah). Přítomnost pole je ale **definitivní signál**,
že `data['text']` je uťatý. `SyndicationMediaFetcher` propaguje `is_note_tweet:`
flag až do `post.raw`, kde `mark_source_truncation` heuristiku obejde a označí
text bezpodmínečně — i kdyby náhodou končil tečkou.

---

## 5. Získávání obsahu

Získávání Twitter/X obsahu probíhá vícefázově.

Z pohledu architektury:

- systém zjistí nový post z timeline (Nitter RSS)
- podle konfigurace a zvoleného Tieru se pokusí získat kompletní kontext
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

Bez ohledu na Tier jsou Twitter/X příspěvky mapovány na jednotný objekt `Post`.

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

Threading vyžaduje `nitter_processing: true` — Syndication API thread context neposkytuje.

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

Strategie aktualizace závisí na přítomnosti médií:

| Situace | Akce |
|---|---|
| Editace bez médií | `UPDATE` — Mastodon edit (zachová historii verzí) |
| Editace s médii | `DELETE` + `PUBLISH` — Mastodon Update API neumožňuje změnu médií |

Detekce editací probíhá v pipeline a je oddělena od běžné deduplikace.
Konkrétní prahy a TTL bufferu jsou popsány v [`decisions.md`](../90-meta/decisions.md) (ADR‑012, ADR‑013).

---

## 9. Média

Twitter/X posty mohou obsahovat obrázky, videa nebo jejich kombinace.

Specifika práce s médii:

- obrázky jsou stahovány přímo z Nitteru nebo přes Syndication API
- videa jsou obohacena o přehratelné mp4 (Tier 2 video enrichment, Tier 1.5)
- kombinace více než 4 médií je ořezána (limit Mastodon API)
- pokud post obsahuje video, obrázky jsou zahozeny (Mastodon odmítá mixed-media)

---

## 10. Formátování výstupu

`TwitterFormatter` transformuje `Post` na text pro Mastodon. Výstupní formát závisí na typu postu:

**Běžný tweet:**
```
Text tweetu

https://xcancel.com/user/status/123
```

**Repost:**
```
SourceBot 𝕏🔁 @author:

Text původního tweetu

https://xcancel.com/author/status/123
```

**Quote:**
```
SourceBot 𝕏💬 @quoted_author:

Text tweetu s citací

https://xcancel.com/quoted_author/status/123
```

**Video (Tier 3 fallback — bez přímého mp4):**
```
Text tweetu…

🎬 + 📖➡️ https://xcancel.com/user/status/123
```

URL cíle je konfigurováno přes `url_domain` — výchozí hodnota je `xcancel.com` (veřejná Twitter proxy).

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

**Aktuální nastavení pro Twitter platformu:** `local_or_domain_suffix`

Lokální zpravobot.news účty tak dostávají holý `@mastodon_id`, který Mastodon
resolvne jako klikatelný lokální profil a případně vytvoří notifikaci.
Ostatní Twitter handles jsou formátovány jako `@handle@twitter.com`.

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

```yaml
platform: twitter

filtering:
  skip_replies: true
  skip_retweets: false
  skip_quotes: false

formatting:
  platform_emoji: "𝕏"
  prefix_repost: "𝕏🔁"
  prefix_quote: "𝕏💬"
  prefix_video: "🎬"
  move_url_to_end: true

mentions:
  type: local_or_domain_suffix
  value: "twitter.com"

processing:
  max_length: 2400
  trim_strategy: smart

url:
  domain: "xcancel.com"
  rewrite_domains:
    - twitter.com
    - x.com

scheduling:
  priority: normal
```

### Per-source konfigurace

Klíčové per-source přepisy:

| Parametr | Popis |
|---|---|
| `source.handle` | Twitter handle sledovaného účtu |
| `target.mastodon_account` | Cílový Mastodon účet |
| `nitter_processing.enabled` | `true` (default) nebo `false` (Syndication only) |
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
- Syndication API není oficiální — může se změnit bez varování
- Nitter je best‑effort — výpadky jsou normální součástí provozu
- změny chování platformy bez předchozího oznámení

Tyto limity jsou:

- akceptované
- ošetřené fallback mechanismy (Tier systém)
- dokumentované formou ADR

---

## 15. Shrnutí

Twitter/X integrace v ZBNW‑NG:

- je technologicky nejnáročnější ze všech platforem
- je navržena jako tolerantní vůči chybám
- preferuje konzistentní chování systému před dokonalostí obsahu
- nezavádí platformně‑specifickou logiku do core pipeline

Model Nitter polling + Syndication API + data z RSS maximalizuje dostupnost dat
při zachování provozní odolnosti.

> Bez ohledu na zdroj dat nebo kvalitu vstupu jsou všechny příspěvky převedeny
> na model `Post`, který vstupuje do jednotné pipeline.

Nitter infrastruktura viz [`../40-tools/nitter.md`](../40-tools/nitter.md).
Provozní problémy viz [`../50-operations/troubleshooting.md`](../50-operations/troubleshooting.md).

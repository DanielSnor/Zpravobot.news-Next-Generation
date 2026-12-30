# Katalog zdrojů

Statický web [katalog.zpravobot.news](https://katalog.zpravobot.news), který zveřejňuje všechny zdroje běžící na instanci a umožňuje je procházet, filtrovat a sdílet. Generuje se dávkově (plný build denně, posty 3× denně) jako sada statických souborů a nahrává na Surfer (Cloudron static hosting).

Použité pojmy viz [`../00-overview/terminologie.md`](../00-overview/terminologie.md).

---

## Systém jednou větou

```
config/mastodon_accounts.yml ┐
config/sources/*.yml         ├─→ DataAggregator → records → Renderer → statické soubory → Surfer
Mastodon API + DB snapshot   ┘
```

Žádný runtime server, žádný build step, žádný framework. Frontend je vanilla JS nad jedním `data.json`; filtrování i řazení ~540 záznamů běží celé v prohlížeči.

---

## Architektura

Tři zdroje pravdy spojuje [`Catalog::DataAggregator`](../../lib/catalog/data_aggregator.rb) do jednoho pole záznamů; [`Catalog::Renderer`](../../lib/catalog/renderer.rb) z nich vyrobí statické soubory. Upload řeší [`bin/build_catalog.rb`](#nástroje).

| Zdroj | Co poskytuje |
|---|---|
| `config/mastodon_accounts.yml` | `type`, `family`, `categories`, `instance`, `aggregator` |
| `config/sources/*.yml` | `language` (default `cs`), `source_details` (platforma + handle + URL na originální profil) |
| Mastodon API (`verify_credentials`) | `avatar`, `display_name`, `bio` (note), `created_at` |
| DB `account_stats_snapshot` | `followers`, `posts_week`, týdenní delty (skokani), fallback `created_at` |

**Efektivní platforma** zohledňuje `rss_source_type` — FB/IG/Threads feedy přicházející přes RSS.app se hlásí jako `instagram`/`facebook`, ne generické `rss`.

### Co projde do katalogu

[`include_account?`](../../lib/catalog/data_aggregator.rb) propustí účet, jen pokud:

- běží na **zpravobot.news** (cizí Mastodon instance se vynechávají), a
- má vyplněnou **`family`** (nekategorizované/sběrné boty jako `betabot` vypadnou).

**Agregátory (`aggregator: true`) v katalogu zůstávají** — v našem pojetí je agregátor plnohodnotný samostatný zdroj, jen obohacený z více vstupů (např. DVTVcz = X + YT videa DVTV).

---

## Datový model

Každý záznam v `data.json` (z [`build_record`](../../lib/catalog/data_aggregator.rb)):

| Pole | Zdroj / poznámka |
|---|---|
| `id`, `display_name` | account_id; jméno z API (fallback na id) |
| `type` | `person` \| `media` \| `institution` \| `team` \| `other` |
| `family` | tématická oblast (`sport`, `news`, `culture`, …) |
| `language` | `cs` \| `sk` \| `en` (víc jazyků zdroje → default `cs`) |
| `categories` | tagy účtu (filtr + skryté full-text vyhledávání) |
| `avatar`, `bio` | z Mastodon API (bio = HTML, sanitizace na klientovi) |
| `followers`, `posts_week` | nejnovější DB snapshot |
| `followers_delta`, `activity_delta` | týdenní nárůst (skokani); `null` bez předchozího snapshotu |
| `created_at` | z `verify_credentials` (datum vzniku účtu); fallback nejstarší snapshot, jinak `null` |
| `profile_url` | `https://zpravobot.news/@<id>` |
| `source_platforms` | dedup. seznam platforem (odvozeno ze `source_details`) |
| `source_details` | `[{ platform, handle, url }]` — odkazy na originální profily |

---

## Funkce webu

Frontend ([`templates/app.js`](../../lib/catalog/templates/app.js), `app.css`, `index.html.erb`):

- **Filtry** — oblast (rodina), typ účtu, jazyk, tag (autocomplete + dynamické chips); AND mezi sekcemi, OR uvnitř.
- **Full-text** — jméno + handle + **skrytě tagy** (hledání „f1" najde i otagované účty).
- **Řezy / žebříčky** (lišta záložek): platforma (X/Bluesky/FB/IG/Threads/YT/RSS), Top 10/50 sledovaných/aktivních, **skokani týdne** (nárůst sledujících / aktivity), nedávno přidané (<90 dní). Top N respektuje jen oblast a přepisuje ostatní filtry.
- **Detail** — hover preview (jen hover-capable zařízení) + klik otevře modal (`<dialog>`) s bio, odkazy na originální profily, statistikami a „přidán před X". Zavírá Escape / klik mimo / ×.
- **Kontextové štítky typu** — `institution` se podle oblasti zobrazí jako „Instituce" (vláda/kultura) nebo „Organizace"; týmy mají vlastní typ `team` → „Tým".
- **Řazení** — abecedně / sledující / aktivita / přidání.
- **Stav v URL hash** — `#family=…&type=…&slice=…&sort=…` (sdílitelné, přežije refresh).
- **Responsivita** — pod 640px jednosloupcový seznam + sidebar jako accordion.
- **SEO / sdílení** — OG/Twitter card, canonical, `sitemap.xml`, `robots.txt`; **per-účet stuby** `zdroj/<id>.html` s vlastním OG (avatar/bio) → redirect do katalogu s otevřeným modalem (`#account=<id>`).
- **I18n** — přepínač **CZ \| EN** v hlavičce. Default čeština, EN je jen UI shell (obsah zůstává v původním jazyce). Volba v `localStorage` + `?lang=en`.

---

## Build & deploy

URL katalogu je v `config/global.yml`:

```yaml
infrastructure:
  catalog_prod_url: https://katalog.zpravobot.news
  catalog_test_url: https://katalog-test.zpravobot.news
```

Tokeny pro zápis na Surfer jsou v `env.sh` (jen na produkci):

| Proměnná | Účel |
|---|---|
| `SURFER_TOKEN` | prod access token (zápis na katalog.zpravobot.news) |
| `SURFER_TEST_USERNAME` + `SURFER_TEST_PASSWORD` | přihlášení pro `--upload-test` (starší Surfer: `SURFER_TEST_TOKEN`) |
| `SURFER_TEST_DIR` | podsložka pro test, když nemá vlastní web. Na adresu ostrého katalogu se bez ní test nenahraje |
| `TITULKA_URL` + `TITULKA_USERNAME` + `TITULKA_PASSWORD` | vlastní web Titulky. Soubory jdou do jeho kořene, odkaz na katalog vede na ostrý a chyba nahrání nezastaví Radar ani bota. Bez adresy se na ostro nevydává. Zkušební běh (`--upload-test`) na ni nahrává, jen když má i `--titulka`, jinak zůstane v podsložce `titulka/` |
| `TITULKA_INDEX=1` | pustí na Titulku vyhledávače, jinak má `noindex` |
| `RADBOT_SEND=1` | po ostrém běhu s čerstvým Radarem píše Radbot |
| `SURFER_URL` / `SURFER_TEST_URL` | volitelný env override URL z global.yml |

Token se generuje v **Surfer adminu** (Access Tokens); upload jde přes Surfer HTTP API `PUT /api/files/<path>` (token jako `Authorization: Bearer` i `?access_token=`). Doména a samotná Surfer app žijí v Cloudronu, ne v repu.

### Výstupní soubory

`data.json`, `index.html`, `app.js`, `app.css`, `favicon.png`, `header.jpg`, `sitemap.xml`, `robots.txt` a `zdroj/<id>.html` (~540 per-účet stubů). `data.json` je samostatný kvůli cache-friendly rebuildu.

---

## Nástroje

### `build_catalog.rb`

Vygeneruje katalog a nahraje na Surfer.

```bash
ruby bin/build_catalog.rb                 # build + upload na PRODUKCI
ruby bin/build_catalog.rb --upload-test   # build + upload na TEST instanci
ruby bin/build_catalog.rb --no-upload     # jen build do tmp/catalog (lokální náhled)
ruby bin/build_catalog.rb --no-stubs      # bez per-účet sdílecích stubů
```

| Přepínač | Default | Popis |
|---|---|---|
| `--no-upload` | upload zapnut | Jen build, bez uploadu (lokální náhled) |
| `--upload-test` | prod | Upload na zkušební adresu, stránka má `noindex` |
| `--posts-only` | plný build | Jen `posts.json` + `radar.json`, účty z existujícího `data.json` |
| `--radar-only` | plný build | Jen `radar.json`, účty z existujícího `data.json` |
| `--no-stubs` | stuby zapnuty | Přeskočit per-účet stuby `zdroj/<id>.html` |
| `--output DIR` | `tmp/catalog` | Build adresář |
| `--test` | `false` | Použít schéma `zpravobot_test` |

### `catalog_dump.rb`

Vytiskne agregované záznamy (JSON) na stdout — kontrola spojení tří zdrojů před generací HTML.

```bash
ruby bin/catalog_dump.rb               # pretty JSON na stdout
ruby bin/catalog_dump.rb --count       # jen počty + souhrn rodin/typů/jazyků
ruby bin/catalog_dump.rb --no-mastodon # přeskočit Mastodon API (rychlé, bez avatarů)
```

---

## Cron

Přes wrapper `cron_catalog.sh` (sourcuje `env.sh`, loguje do `logs/catalog_full_YYYYMMDD.log` / `catalog_posts_YYYYMMDD.log`). Od 25. 9. 2026 plný build **denně ráno po syncu profilů** (2:00), aby katalog nesl čerstvé URL avatarů; posty a vyhledávání 3× denně:

```cron
17 6 * * *        /app/data/zbnw-ng/cron_catalog.sh                # účty + web
17 0,12,18 * * *  /app/data/zbnw-ng/cron_catalog.sh --posts-only   # posts.json + radar.json
30 20 * * 0       /app/data/zbnw-ng/cron_catalog.sh                # týdenní, denní ho pokrývá
```

Snapshot z `zpravobot_stats.rb` (neděle 20:00) se bere nejnovější dostupný; skokani týdne se počítají proti snapshotu o týden starším než ten nejnovější, ne než datum buildu.

---

## Radar

Pohled, který ukazuje, o čem píše víc českých a slovenských redakcí najednou. Data jsou v `radar.json`, nejvýš 7 dní zpět, nic se neukládá do databáze a nepoužívá se AI.

1. **Zprávy:** `Radar::Collector` čte `published_posts` (odkaz na článek, čas) a Mastodonovu tabulku `statuses` (text). Berou se jen účty typu `media` z rodin `news`, `business` a `sport`, česky nebo slovensky.
2. **Události:** `Radar::Clusterer` spojí zprávy s podobnými slovy (TF-IDF, hrubý kmen společný pro češtinu a slovenštinu). Událost musí mít aspoň 4 vydavatele; víc účtů téhož vydavatele se počítá jednou (`PUBLISHERS`). Účty, které nepíše redakce (`NOT_NEWSROOMS`), sdílené příspěvky z X a stránky zápasů (přenos, pozvánka, kurzy) se vynechají.
3. **Kauzy:** události se spojí podle podobnosti a společných jmen. Jména, která jsou ve zprávách pořád (`EVERGREEN`), nic nespojují. Nestačí jediná společná věc (medvěd, Tel Aviv, Tadej Pogačar), bez ní musí zbýt ještě další shoda (`OTHER_MATCH`); výjimkou je jméno aspoň v osmi událostech (`STRONG_NAME_FROM`). Po 48 hodinách ticha se spojí jen hodně podobné události a po 5 dnech žádné. Běžná slova, která se v obou jazycích liší, srovnává slovník `Words::SLOVAK`, tvary jmen `Words.name_key`.
4. **Oblast:** `Radar::Topics` nejdřív hledá v titulcích slova z vědy a kultury (`WORDS`, stačí polovina titulků), protože takové zprávy redakce často dávají do rubriky „svět“ nebo „domov“. Jinak ji bere z rubriky v odkazu. Sport od 35 % zpráv, ostatní od poloviny zpráv se známou rubrikou, jinak Zprávy.

Pořadí a velikost karet řeší `radar.js`: za 24 hodin váha vydavatele klesá s poločasem 8 hodin, za 3 a 7 dní rozhoduje počet vydavatelů. Velkou kartu má kauza s aspoň 8, 12 nebo 15 vydavateli (24 hodin, 3 dny, 7 dní).

Nahoře v kartě je událost, podle které se kauza jmenuje, pod ní ostatní od nejnovější. Titulek je v češtině, slovensky jen když o události píše aspoň 1,5× víc slovenských vydavatelů (`Radar::Language`). S časem se většinou nemění, vývoj ukazuje řádek „Nejnovější“ pod ním. `Radar::Latest` do něj vybere nejnovější zprávu, která je aspoň o 3 hodiny novější než titulek, má ji i jiný vydavatel a neopakuje titulek; krátký titulek má přednost před začátkem dlouhého příspěvku. Když taková není nebo ji už ukazuje první z vypsaných událostí, řádek chybí. Seznam má nejvýš 50 kauz, počítadlo pak píše „50 z 241 kauz“. Období je v adrese (`#view=radar&days=7`). Odkaz `#view=radar&story=<značka>` ukáže kauzu s daným článkem první a celou a podle potřeby prodlouží období; značku počítá stejně `radar.js` i `Announcer.mark`. Událost s tím článkem je rozbalená a má krátký perex se zdrojem (`Radar::Excerpt`). Perex je z téhož článku jako titulek; když ho ten nemá, z nejnovějšího, nejdřív ve stejném jazyce. Perex hlavní události je na každé velké kartě pod titulkem, u úsporného řádku až v podrobnostech, u ostatních událostí po jejich rozbalení. Změna období nebo oblasti odkaz zruší.

Otevřená stránka si nová data dotáhne sama, když jsou zobrazená starší než 63 minut. Data starší než 24 hodin nezobrazí. `radar.json` vzniká v plném buildu, v `--posts-only` a samostatně v `--radar-only`. Selhání Radaru build nezastaví a na webu zůstane předchozí soubor.

Prahy jsou naladěné na týdnu 22.–29. 12. 2026. Při změně pravidel spustit `ruby test/test_catalog_radar.rb`.

### Titulka (zkušební provoz)

Titulní strana novin z týchž dat, hotové HTML v `titulka/index.html` + `archiv.html` + `titulka.css`. Vzniká v každém běhu, který obnoví Radar; na ostro jen s `TITULKA_URL`. Prázdné vydání ani prázdný Radar (žádná kauza) se nenahraje. Když selže, Radar i katalog se nahrají dál a na webu zůstane předchozí vydání (v logu `Titulka selhala`). Stránka vychází v pražském čase bez ohledu na čas serveru.

| Rubrika | Oblasti | Vydavatelů | Za | Krátce od |
|---|---|---|---|---|
| Hlavní | všechny | 8 | 24 h | 6 |
| Zprávy | Zprávy | 5 | 24 h | 4 |
| Byznys | Byznys | 4 | 48 h | 3 |
| Věda a technika | Věda a technika | 4 | 4 dny | 3 |
| Kultura | Kultura, Životní styl | 4 | 72 h | 3 |
| Sport | Sport | 4 | 24 h | 3 |

Výběr dělá `Titulka::Edition`, stránku `Titulka::Page`. Pořadí je jako v Radaru, hlas vydavatele slábne na polovinu za třetinu období rubriky. **Otvírák** je největší jedna událost, ne nejdelší kauza; událost, o které redakce píšou aspoň z poloviny citáty nebo „údajně“, má váhu 0,6. Zpráva se jmenuje podle jedné události, proto i počet vydavatelů a čas na kartě jsou její, za celých 7 dní jako v detailu; o zařazení do rubriky ale rozhoduje celá kauza za její období. Když má kauza vydavatelů víc, stojí vedle „o celé kauze N“. Perex z jiného článku než titulek má v závorce zdroj a o víc než 2 hodiny starší se nepoužije. Citát v titulku otvíráku se vymění za jiný titulek téže události, když je skoro stejně typický a není o víc než 2 hodiny starší. Titulek s „údajně“ nebo „prý“ se nemění. Titulek o nedokončeném ději („míří“, „chystá“, „pohřešuje se“) vymění `Radar::Overtaken`, když o téže události píšou aspoň o 3 hodiny později nejméně tři vydavatelé: vybere typický titulek z posledních 12 hodin psaní (a když tam žádný není, ze všech novějších), který má s původním společné aspoň jedno slovo, ne výklad, otázku ani další nedokončený, a perex jen z nových článků. V `radar.json` je to klíč `o`, používá ho jen Titulka, Radar ani bot ne.

Titulek vede na **detail** v téže stránce (`#zprava-<značka článku>`, stejná značka jako v odkazech na Radar), jméno redakce rovnou na článek. Detail má za celých 7 dní všechny články o události a sbalené další události kauzy, bez grafu. Značka platí pro kterýkoli článek v detailu. Když zpráva ve vydání není, stránka ji najde v `archiv.html` (detaily všech kauz za 7 dní, asi 220 kB po kompresi, stahuje se jen v tomto případě); starší než 7 dní už nemá a řekne to nad dnešním vydáním. Výjimečně může chybět i mladší, když ji Radar při dalším seskupení rozdělí pod hranici. Čtenáři Titulka o Radaru nic neříká a neodkazuje na něj. Bez JavaScriptu vedou titulky na články. Po obnovení stránky nebo návratu z článku zůstane čtenář na svém místě (`sessionStorage`), zvolený vzhled se pamatuje v `localStorage`. Karta při sdílení adresy se do stránky dá, jen když je nastavené `TITULKA_URL`.

Návštěvnost měří Umami, jen na doméně titulka.online. Celé vydání je pro něj jedna stránka, proto se zvlášť hlásí události **Rubrika** a **Zpráva** (titulek a jestli čtenář přišel `z titulky`, nebo `z odkazu`).

Údržbot ji hlídá, když je v `health_monitor.yml` klíč `titulka_url`; vydání starší než 2 hodiny hlásí.

Zkušební provoz pouští `cron_radar_test.sh` z vlastní složky, z ostrého zbnw-ng jen čte. Předlohy ikon a obrázků profilu jsou v `assets/titulka/`: `*.svg` jsou ikony, `pozadi.html` koláž, `tvar.swift` vypíše obrys T a `swift snimek.swift pozadi.html pozadi.png 1500 500` ji vykreslí (jen na Macu, písmo New York jinde není). `profil.rb` nastaví texty a obrázky účtu.

### Radbot (zkušební provoz)

`bin/radbot.rb` ohlašuje velké události z hotového `radar.json`. Rozhoduje `Radar::Announcer`: jakmile o jedné události během 6 hodin píše 10 vydavatelů, vznikne příspěvek s titulkem, odkazem na článek a jmény dalších vydavatelů, bez obrázku. Článek vybírá podle toho, jak je pro událost typický, s předností pro jazyk události a srážkou pro weby, ze kterých Mastodon neudělá náhledovou kartu (`NO_CARD`). Další velká událost téže kauzy je odpověď pod předchozím příspěvkem, nejdřív po 6 hodinách; do té doby čeká (`wait`) a z víc čekajících odejde jen nejnovější. Když předchozí příspěvek někdo smazal, odejde samostatně. Stejně se ohlásí druhá vlna téže události, když hranici po víc než šestihodinové pauze překročí znovu; titulek i odkaz se pak berou jen z nových článků. Mezi 22. a 7. hodinou nepíše, a co nestihne do 3 hodin, už neohlásí. Co hranici překročí po 21. hodině, má čas do rána. Stav se ukládá po každém příspěvku.

S `--send` píše přes `@titulka` jen pro jeho sledující (`Radar::BetaSender`, účet i viditelnost jsou natvrdo), bez něj jen zapisuje. Rozhodnutí jsou v `logs/radbot/10-za-6h.jsonl`; vedle se pro srovnání zapisuje mírnější hranice `8-za-24h.jsonl`, ta se nikdy neodesílá. Druhý odkaz příspěvku vede na kauzu: začátek adresy dává `--story-url`, za něj se připíše značka článku. Bez něj je to Radar, ve zkušebním provozu detail v Titulce (`…/titulka/#zprava-`). Když kauza z vydání vypadne, Titulka ji ukáže z archivu.

S `--cards` má příspěvek jediný odkaz a náhledovou kartu z Titulky („Co o tom píše 10 redakcí“, perex ne o víc než 2 hodiny starší než titulek a čtvercové `karta.png`). Mastodon při skládání karty nevidí část adresy za `#`, proto má každá ohlášená zpráva vlastní stránku `titulka/z/<značka>.html` (`Titulka::Cards`), která čtenáře hned přesune na detail. Bot ji nahraje a ověří dřív, než napíše; když to nejde, odejde podoba s odkazem na článek a v logu je `post bez karty`. Srážka za weby bez náhledu (`NO_CARD`) tu neplatí. Stránky se po 8 dnech mažou, jejich seznam je v `stav.json`.

 Co už bylo ohlášeno, drží `logs/radbot/stav.json`; bez něj by bot událost z posledních 3 hodin ohlásil znovu. Proto `--send` bez `stav.json` skončí chybou, první spuštění vůbec potřebuje `--first-run`.

### Přechod Titulky a Radbota na ostrý provoz

Zkušební a ostrý běh nesmějí jet zároveň: přepisovaly by si titulka.online a bot by psal dvakrát.

1. Sloučit větev, nasadit kód a hned přidat do cronu `47 * * * * /app/data/zbnw-ng/cron_catalog.sh --radar-only`. Údržbot od té chvíle hlídá i Radar a data starší než 2 hodiny hlásí.
2. Ručně spustit `cron_catalog.sh`. V katalogu přibude pohled Radar; Titulka a bot zatím jedou ze zkušebního provozu.
3. Smazat v Cloudronu řádek `cron_radar_test.sh` a počkat, až doběhne poslední běh.
4. Zkopírovat `zbnw-ng-radar/logs/radbot/` do `zbnw-ng/logs/radbot/`.
5. Do ostrého `env.sh` přidat `export TITULKA_URL=https://titulka.online` a `export RADBOT_SEND=1` (přihlášení `TITULKA_*` tam už je).
6. Ručně spustit `cron_catalog.sh --radar-only`, zkontrolovat `logs/catalog_radar_*.log` a čas uzávěrky na webu.
7. Příkazy `check radar`, `check titulka` a `check radbot` u Údržbota musí být v pořádku.
8. Až to poběží, uklidit složku `zbnw-ng-radar` a `2905-test` v Surferu. Pro vyhledávače přidat `TITULKA_INDEX=1`.

Zpět: odebrat `RADBOT_SEND` a `TITULKA_URL` z `env.sh`; na titulka.online zůstane poslední vydání.

---

## Provozní poznámky

- **Skokani týdne** potřebují alespoň 2 týdenní snapshoty v `account_stats_snapshot`, jinak jsou prázdní.
- **Per-účet stuby** = ~540 malých souborů uploadovaných přes Surfer API jednotlivě → build trvá pár minut navíc. Vypínatelné `--no-stubs`.
- Lokální náhled: `ruby bin/build_catalog.rb --no-upload && cd tmp/catalog && python3 -m http.server`.

---

## Soubory

```
bin/build_catalog.rb           # build + upload na Surfer
bin/catalog_dump.rb            # kontrolní výpis agregovaných dat
lib/catalog/
  data_aggregator.rb           # spojení tří zdrojů → records
  renderer.rb                  # records → statické soubory (+ OG, sitemap, stuby)
  radar/                       # Radar: collector, clusterer, excerpt, language, topics, words → radar.json
  templates/
    index.html.erb             # layout + SEO meta + i18n data-atributy
    app.js                     # filtry, řezy, modal, i18n, URL stav
    radar.js                   # pohled Radar
    app.css                    # styly (light/dark, responsivní)
    header.jpg                 # hlavičkový obrázek (i OG náhled)
config/global.yml              # infrastructure.catalog_*_url
test/test_catalog_aggregator.rb
```

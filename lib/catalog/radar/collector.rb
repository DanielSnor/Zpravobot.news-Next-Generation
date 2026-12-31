# frozen_string_literal: true

require_relative '../../support/loggable'
require_relative 'clusterer'
require_relative 'excerpt'
require_relative 'language'
require_relative 'latest'
require_relative 'overtaken'
require_relative 'topics'

module Catalog
  module Radar
    # radar.json: o čem píše víc českých a slovenských redakcí najednou, nejvýš 7 dní zpět.
    #
    # Text zprávy je v Mastodonově `statuses`, odkaz na původní článek v `published_posts`.
    # Boti staré příspěvky mažou, proto Radar odkazuje na články a nic si neukládá.
    #
    # Usage:
    #   Catalog::Radar::Collector.new(conn: db.conn, records: records, schema: 'zpravobot').collect
    class Collector
      include Support::Loggable

      WINDOW_DAYS   = 7
      PERIODS       = [1, 3, 7].freeze   # období v radar.js
      QUERY_TIMEOUT = '30s'
      FAMILIES      = %w[news business sport].freeze
      LANGUAGES     = %w[cs sk].freeze
      MIN_TITLE     = 20
      REST_LENGTH   = 350
      TITLE_LENGTH  = 150

      # Víc účtů téhož vydavatele se počítá jednou
      PUBLISHERS = {
        'mafra'      => %w[idnescz idnescz_sport lidovky],
        'seznam'     => %w[novinkycz seznamzpravy sportcz ptamseja zaminutusest],
        'rozhlas'    => %w[irozhlas_sport radiozurnal1 radiozurnals croplus cro_radiowave vinohradska12 datarozhlas],
        'cnc'        => %w[deniksport e15news reflex_cz],
        'denikn'     => %w[denikn enkocz minuta_n],
        'dennikn'    => %w[dennikn spravy_mpm],
        'economia'   => %w[aktualnecz hospodarky ekonom_cz], # Respekt od listopadu 2023 patří jinému vydavateli
        'spm'        => %w[echo24cz hrot24cz],
        'vlm'        => %w[denikcz moravskoslezskydenik],
        'dvtv'       => %w[dvtvcz dvtv_sk],
        'markizask'  => %w[markizask televiznenoviny]
      }.flat_map { |publisher, accounts| accounts.map { |a| [a, publisher] } }.to_h.freeze

      # V katalogu jsou média, ale nepíše je redakce: fanoušci a jednotlivci, podcasty a pořady,
      # přeposílači cizích článků, úřad a hlídači
      NOT_NEWSROOMS = %w[
        z_nohy
        spartanske sportovnihlasky pdcczskfanclub fc_koeficient telhstats pikoskyzhokeje pod_y39 cheza1945_2025 ligamlada speedwayazcz
        eisking_f1 kontakttambyl bombyktyci za_carou vysoke_napeti tazkytyzden vlnycz
        odemknuto ceska_sojka napranyri hlidacstatu demagogcz
      ].freeze
      # Místo titulku hlavička z X („Hokej.cz 𝕏🔁 :“): sdílení a komentáře cizích příspěvků
      SHARED = /𝕏[^:]{0,20}:\s*\z/

      # „- FOTO“, „(VIDEO)“, „- VIDEO, FOTO“ na konci titulku. Rozhovor nebo komentář zůstane, ten něco říká.
      # é v hranatých závorkách by velké É nepoznalo
      MEDIA = /(?:foto|video|text|(?:foto|video)?gal(?:e|é)ri[ae])/i
      MEDIA_SUFFIX = /(?:\s[-–—]\s*|\s*\()#{MEDIA}(?:\s*[,+a]\s*#{MEDIA})*\)?\s*\z/i

      # Katalog má u účtu s víc zdroji v různých jazycích výchozí češtinu
      LANGUAGE_OVERRIDES = { 'dennikn' => 'sk' }.freeze

      # Stránka zápasu není zpráva: přenos, pozvánka nebo kurzy („Česko - Lotyšsko 0:0. Také ve druhém…“,
      # „ONLINE: Česko - Norsko, dvacítka zahájí…“, „Kde sledovat extraligu živě“). O výsledku píšou jiné články.
      # Delší text bývá ČTK s místem na začátku („Londýn - Jmelí, pod kterým…“).
      TEAM         = /\p{Lu}[\p{L}.]*(?: [\p{L}.]+){0,2}/
      MATCH        = /\A(?:[\p{L} ]*ON-?LINE:? )?#{TEAM} [-–—] #{TEAM}(?: \d+ ?: ?\d+(?!\d)|[.,:] | v TV)/
      MATCH_LENGTH = 130
      WHERE        = /kde sledovat/i
      # Titulky, které se nehodí jako název kauzy: přenosy, ankety, citace useknutá dvojtečkou
      POOR_TITLE = /\A(ON-?LINE|ŽIVĚ|ANKETA|AKTUÁLNĚ|PS:|Sledujte)|\bONLINE:|naživo|(?:živý|přímý) přenos|:\s*\z/i

      # @param conn [PG::Connection]
      # @param records [Array<Hash>] záznamy katalogu (username, type, family, language)
      # @param schema [String] schéma ZBNW-NG (published_posts)
      # @param mastodon_schema [String] schéma Mastodonu (statuses, accounts)
      def initialize(conn:, records:, schema: 'zpravobot', mastodon_schema: 'public', now: Time.now)
        @conn = conn
        @schema = checked_schema(schema)
        @mastodon_schema = checked_schema(mastodon_schema)
        @now = now.to_i
        @accounts = media_accounts(records)
      end

      # @return [Hash] { 'generated_at', 'days', 'stories' }
      def collect
        posts = @accounts.empty? ? [] : query.filter_map { |row| build_post(row) }.uniq { |p| p[:id] }
        stories = Clusterer.new.stories(posts).filter_map { |events| build_story(events) }
        stories = stories.sort_by { |s| s.delete(:rank) }
        log_info("[Radar] #{posts.size} zpráv od #{@accounts.size} redakcí → #{stories.size} kauz")
        { generated_at: @now, days: WINDOW_DAYS, stories: stories }
      end

      private

      def media_accounts(records)
        records.each_with_object({}) do |rec, acc|
          next unless rec[:type].to_s == 'media' && FAMILIES.include?(rec[:family].to_s) && LANGUAGES.include?(rec[:language].to_s)

          username = (rec[:username] || rec[:id]).to_s.downcase
          next if NOT_NEWSROOMS.include?(username)

          acc[username] = { family: rec[:family].to_s, language: LANGUAGE_OVERRIDES[username] || rec[:language].to_s }
        end
      end

      # Postup je daný natvrdo (MATERIALIZED): články z okna → jejich příspěvky podle
      # primárního klíče → teprve pak účty. Když si pořadí volí databáze sama, začne kvůli
      # filtru na účty od nich a porovnává všechno se vším (29. 12. 2026 přes 45 s).
      # mastodon_status_id je text; CASE zaručí, že se na číslo převádí jen číslo.
      def query
        sql = <<~SQL
          WITH published AS MATERIALIZED (
            SELECT CASE WHEN mastodon_status_id ~ '^[0-9]+$' THEN mastodon_status_id::bigint END AS status_id,
                   published_at, post_url
            FROM #{@schema}.published_posts
            WHERE published_at > to_timestamp($1::bigint)
          ), posts AS MATERIALIZED (
            SELECT s.id, s.account_id, s.text, p.published_at, p.post_url
            FROM published p
            JOIN #{@mastodon_schema}.statuses s ON s.id = p.status_id
            WHERE s.deleted_at IS NULL AND s.visibility = 0
          )
          SELECT posts.id::text                                 AS id,
                 lower(a.username)                              AS username,
                 extract(epoch FROM posts.published_at)::bigint AS published,
                 posts.post_url                                 AS url,
                 posts.text                                     AS text
          FROM posts
          JOIN #{@mastodon_schema}.accounts a ON a.id = posts.account_id AND a.domain IS NULL
          WHERE lower(a.username) = ANY(string_to_array($2, ','))
          ORDER BY posts.published_at
        SQL
        # Pojistka pro hodinový cron: pomalý dotaz nesmí zatěžovat databázi donekonečna
        @conn.exec("SET statement_timeout TO '#{QUERY_TIMEOUT}'")
        @conn.exec_params(sql, [@now - (WINDOW_DAYS * 86_400), @accounts.keys.join(',')]).to_a
      ensure
        @conn.exec('RESET statement_timeout')
      end

      def build_post(row)
        account = @accounts[row['username']] or return
        lines = row['text'].to_s.gsub(%r{https?://\S+}, ' ').gsub(/@[\w@.]+/, ' ').strip.lines
        title = lines.first.to_s.strip
        return if title.length < MIN_TITLE || title.match?(SHARED) || match_page?(title)

        { id: row['id'], user: row['username'], t: row['published'].to_i, url: clean_url(row['url']),
          title: title, rest: lines.drop(1).join(' ')[0, REST_LENGTH],
          publisher: PUBLISHERS[row['username']] || row['username'], **account }
      end

      def match_page?(title)
        title.match?(WHERE) || (title.length <= MATCH_LENGTH && title.sub(/\A[^\p{L}]+/, '').match?(MATCH))
      end

      # Klíče jsou krátké, soubor se stahuje do prohlížeče: n = titulek, l = jazyk,
      # r = nejnovější vývoj podle období, p = zprávy, x = perex (v události jen jeden), u = účet, v = vydavatel, t = čas, f = oblast, e = události,
      # o = novější titulek pro Titulku, když původní předběhly události (Overtaken).
      def build_story(events)
        since = @now - (WINDOW_DAYS * 86_400)
        events = events.map { |event| event.merge(headline: headline(event)) }
        kept = events.filter_map do |event|
          posts = event[:posts].select { |p| p[:t] >= since }.sort_by { |p| p[:t] }
          next if posts.empty?

          headline = event[:headline]
          { n: display_title(headline[:title]), l: headline[:language], url: headline[:url], p: with_excerpt(posts, headline), o: overtaken(posts, headline) }.compact
        end
        posts = kept.flat_map { |e| e[:p] }
        publishers = posts.map { |p| p[:v] }.uniq.size
        return if publishers < Clusterer::MIN_PUBLISHERS

        { id: events.first[:posts].first[:id], f: Topics.story(events.flat_map { |e| e[:posts] }), e: kept, r: latest(events),
          rank: [-publishers, -posts.size] }
      end

      # Perex jen z nových článků, starý by k novému titulku neseděl; from = adresa článku, ze kterého je
      def overtaken(posts, headline)
        found = Overtaken.find(posts, headline, skip: POOR_TITLE) or return
        post = found[:post]
        source = Excerpt.source(found[:posts], post)
        { n: display_title(post[:title]), l: post[:language], url: post[:url],
          x: source && Excerpt.text(source), from: source && source[:url] }.compact
      end

      def latest(events)
        PERIODS.filter_map do |days|
          post = Latest.find(events, @now - (days * 86_400), skip: POOR_TITLE)
          [days, compact(post.merge(title: Latest.whole_sentence(post[:title])))] if post
        end.to_h
      end

      def with_excerpt(posts, headline)
        source = Excerpt.source(posts, headline)
        posts.map { |p| p.equal?(source) ? compact(p).merge(x: Excerpt.text(p)) : compact(p) }
      end

      def compact(post)
        { u: post[:user], v: post[:publisher], l: post[:language], t: post[:t],
          n: display_title(post[:title]), url: post[:url] }
      end

      # Název události: typický pro ni, v jazyce většiny vydavatelů a spíš novější.
      def headline(event)
        posts = event[:posts]
        candidates = posts.reject { |p| p[:title].match?(POOR_TITLE) || p[:title].length > 130 }
        candidates = posts if candidates.empty?
        main = Language.main(posts.map { |p| p.values_at(:publisher, :language) })
        span = [event[:to] - event[:from], 1].max
        candidates.max_by do |p|
          Clusterer.similarity(p[:vec], event[:centroid]) +
            (p[:language] == main ? Language::BONUS : 0) + (0.12 * (p[:t] - event[:from]) / span)
        end
      end

      def display_title(title)
        t = title.gsub(/\p{Extended_Pictographic}|\u{FE0F}|[\u{1F1E6}-\u{1F1FF}\u{1F3FB}-\u{1F3FF}]/, ' ')
                 .sub(/\A\s*Celý článok tu\s*/i, '').sub(/\s*•\s*Informační servis\s*\z/, '').gsub(/\s+/, ' ').strip.sub(MEDIA_SUFFIX, '')
        t.length > TITLE_LENGTH ? "#{t[0, TITLE_LENGTH - 3].sub(/\s+\S*\z/, '')}…" : t
      end

      def clean_url(url)
        url.to_s.split('#').first.to_s.gsub(/([?&])utm_[^&]*/, '\1').gsub(/\?&+/, '?').gsub(/&{2,}/, '&').sub(/[?&]+\z/, '')
      end

      def checked_schema(name)
        raise ArgumentError, "Nevalidní schéma: #{name.inspect}" unless name.to_s.match?(/\A[a-z_][a-z0-9_]*\z/)

        name.to_s
      end
    end
  end
end

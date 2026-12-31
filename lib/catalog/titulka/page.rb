# frozen_string_literal: true

require 'cgi'
require 'date'
require 'digest'
require 'erb'
require 'fileutils'
require_relative '../radar/announcer'
require_relative '../whole_file'
require_relative 'edition'

module Catalog
  module Titulka
    # Titulka: vydání Radaru jako titulní strana novin. Jedna hotová stránka se všemi rubrikami
    # i detaily zpráv, skript v ní jen přepíná, co je vidět, a světlý a tmavý vzhled.
    # Titulek vede na detail (#zprava-<značka článku>), bez skriptu rovnou na článek.
    #
    # Usage:
    #   Catalog::Titulka::Page.new(radar_data, records, catalog_url: url).write('tmp/catalog/titulka')
    class Page
      TEMPLATE_DIR = File.expand_path('../templates', __dir__)
      FILES = %w[titulka.css karta.png favicon.png ikona.png oscloud.png archiv.html index.html].freeze # stránka až po souborech, na které odkazuje

      AREA_NAMES = { 'news' => 'Zprávy', 'business' => 'Byznys', 'sport' => 'Sport', 'culture' => 'Kultura',
                     'science_tech' => 'Věda a technika', 'lifestyle' => 'Životní styl' }.freeze
      # Účty, jejichž zobrazené jméno se do novin nehodí
      NAMES = { 'ceskenoviny_cz' => 'ČeskéNoviny.cz', 'novinkycz' => 'Novinky.cz', 'e15news' => 'e15' }.freeze
      DAYS = %w[Neděle Pondělí Úterý Středa Čtvrtek Pátek Sobota].freeze
      MONTHS = %w[ledna února března dubna května června července srpna září října listopadu prosince].freeze

      # @param radar [Hash] data Radaru
      # @param records [Array<Hash>] účty katalogu (username, display_name)
      # @param catalog_url [String] adresa katalogu pro odkazy
      # @param url [String, nil] adresa Titulky, pro kartu při sdílení odkazu
      # @param noindex [Boolean] zkušební web: vyhledávače ho nemají ukládat
      def initialize(radar, records, catalog_url:, url: nil, noindex: false)
        @edition = Edition.new(radar)
        @names = records.to_h { |r| [(r[:username] || r[:id]).to_s.downcase, r[:display_name].to_s] }
        @catalog_url = catalog_url.to_s.chomp('/')
        @url = "#{url.chomp('/')}/" unless url.to_s.empty?
        @noindex = noindex
        @now = local(@edition.generated_at)
      end

      # @return [Array<String>] jména zapsaných souborů v pořadí pro nahrání
      def write(dir)
        raise 'prázdné vydání' if @edition.sections.all? { |s| s[:lead].nil? && s[:brief].empty? }

        html = render # nejdřív všechno vyrobit; když něco selže, zůstane předchozí vydání
        old = archive_html
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, 'titulka.css'), css)
        # karta.png je obrázek pro Cards, ikona.png pro plochu telefonu; logo OSCLOUD je společné s katalogem
        FILES.grep(/png\z/).each { |name| FileUtils.cp(image_source(name), File.join(dir, name)) }
        Catalog.write_whole(File.join(dir, 'archiv.html'), old)
        Catalog.write_whole(File.join(dir, 'index.html'), html)
        FILES
      end

      def render
        template = File.read(File.join(TEMPLATE_DIR, 'titulka.html.erb'), encoding: 'UTF-8')
        ERB.new(template, trim_mode: '-').result(binding)
      end

      private

      def image_source(name) = File.join(TEMPLATE_DIR, name == 'oscloud.png' ? name : "titulka-#{name}")
      def css = @css ||= File.read(File.join(TEMPLATE_DIR, 'titulka.css'), encoding: 'UTF-8')
      # Prohlížeč si styl pamatuje hodinu; nový obsah má novou adresu
      def css_version = Digest::SHA256.hexdigest(css)[0, 8]

      # Detaily všech kauz za 7 dní. Stránka si je stáhne, až když čtenář přijde odkazem na zprávu,
      # která ve vydání není. Do vyhledávačů nepatří.
      def archive_html
        <<~HTML
          <!doctype html>
          <html lang="cs"><head><meta charset="utf-8"><meta name="robots" content="noindex"><title>Titulka: posledních 7 dní</title></head><body>
          #{@edition.archive.map { |s| detail_html(s) }.join("\n")}
          </body></html>
        HTML
      end

      def section_html(section)
        parts = [section[:lead] ? lead_html(section[:lead], section) : empty_html]
        cells = section[:grid].map { |s| article_html(s, section) }
        parts << %(<div class="paper">#{cells.join}</div>) if cells.any?
        parts << brief_html(section) if section[:brief].any?
        %(<main data-page="#{section[:id]}" class="page"#{' hidden' unless main?(section)}>\n#{parts.join("\n")}\n</main>)
      end

      def main?(section) = section[:id] == 'hlavni'
      def single?(section) = section[:areas].size == 1 # v rubrice se její název neopakuje

      def empty_html
        '<p class="empty">V téhle rubrice se teď na ničem neshodl dost velký počet vydavatelů.</p>'
      end

      def lead_html(story, section)
        <<~HTML
          <article class="edit">
          <div class="k">Hlavní událost#{" · #{AREA_NAMES[story[:area]]}" unless single?(section)}</div>
          <h2>#{detail_link(story[:head])}</h2>
          #{byline(story)}
          <div class="cols"><div>#{lead_excerpt(story[:excerpt])}</div>#{lead_columns(story)}</div>
          </article>
        HTML
      end

      def lead_excerpt(post)
        return unless post

        %(<p class="x" lang="#{h(post['l'])}">#{text(post['x'])}</p><p>#{link(post, name(post['u']), 'more')}</p>)
      end

      # Vedle perexu titulky ostatních redakcí a další události téže kauzy, případně další titulky
      def lead_columns(story)
        main, *more = story[:events]
        others = main[:posts].reverse.uniq { |p| p['v'] }
                             .reject { |p| p['url'] == story[:head]['url'] || p['n'].match?(Edition::POOR) }
        if more.any?
          newest = more.sort_by { |e| -last(e) }.first(4)
          column('Jak to vidí ostatní', others.first(4).map { |p| post_item(p) }) +
            column('V téže kauze', newest.map { |e| item(event_label(e), e[:data], detail: true) })
        else
          shown = others.first(8).map { |p| post_item(p) }
          left = shown.first((shown.size / 2.0).ceil)
          column('Jak to vidí ostatní', left) + column('A další', shown.drop(left.size))
        end
      end

      # Titulek patří jedné události, proto i počet a čas. Kauza s dalšími událostmi má svůj počet navíc.
      def byline(story)
        main = story[:events].first
        verb = main[:total].between?(2, 4) ? 'Píšou' : 'Píše'
        %(<div class="by small"><b>#{verb} o tom #{count(main[:total])}</b>#{whole(story)} · poprvé #{at(story[:first])} · naposledy #{at(last(main))}</div>)
      end

      def whole(story) = story[:total] == story[:events].first[:total] ? '' : " · o celé kauze #{story[:total]}"

      def event_label(event) = "#{count(event[:total])} · #{at(last(event))}"

      # Detaily všech zpráv vydání. Tatáž zpráva bývá ve víc rubrikách, detail má jeden.
      def details_html(sections)
        stories = sections.flat_map { |s| [s[:lead], *s[:grid], *s[:brief]].compact }
        stories.uniq { |s| s[:head]['url'] }.map { |s| detail_html(@edition.whole(s)) }.join("\n")
      end

      # Vnitřní strana: kdo všechno o události píše a co dalšího se v kauze stalo
      def detail_html(story)
        head = story[:head]
        main, *more = story[:events]
        <<~HTML
          <main class="page story" data-story="#{mark(head)}"#{also(story)} hidden>
          <a class="back small" href="#hlavni">← Zpět</a>
          <article class="edit">
          <div class="k">#{AREA_NAMES[story[:area]]}#{' · slovensky' if head['l'] == 'sk'}</div>
          <h2>#{link(head)}</h2>
          #{byline(story)}
          <div class="cols"><div>#{detail_excerpt(story)}</div>
          <div class="who"><h3>Kdo o tom píše</h3><ul>#{articles(main)}</ul></div></div>
          </article>
          #{more_events(more)}
          </main>
        HTML
      end

      def detail_excerpt(story)
        head, post = story.values_at(:head, :excerpt)
        read = %(<p>#{link(head, "Číst na #{name(head['u'])}", 'read')}</p>) if head['u']
        return read.to_s unless post

        %(<p class="x" lang="#{h(post['l'])}">#{text(post['x'])}#{credit(story)}</p>#{read})
      end

      # Perex z jiného článku než titulek musí říct, čí je
      def credit(story)
        " <span class=\"small\">(#{h(name(story[:excerpt]['u']))})</span>" unless story[:excerpt]['url'] == story[:head]['url']
      end

      def articles(event) = listed(event).map { |p| post_item(p) }.join
      def listed(event) = event[:posts].reverse.uniq { |p| p.values_at('u', 'n') }

      # Tentýž titulek téhož účtu je vypsaný jednou, odkaz na druhý článek ale musí detail najít také
      def also(story)
        marks = story[:events].flat_map { |e| (e[:posts].map { |p| mark(p) } - listed(e).map { |p| mark(p) }) }.uniq
        %( data-also="#{marks.join(' ')}") if marks.any?
      end

      def more_events(events)
        return if events.empty?

        items = events.sort_by { |e| -last(e) }.map do |e|
          %(<details><summary><span class="src">#{event_label(e)}</span><span class="t" lang="#{h(e[:data]['l'])}">#{text(headline(e[:data]['n']))}</span></summary><ul>#{articles(e)}</ul></details>)
        end
        %(<section class="events"><h3>V téže kauze</h3>#{items.join}</section>)
      end

      def last(event) = event[:posts].map { |p| p['t'] }.max

      def column(title, items)
        items.empty? ? '' : "<div><h3>#{title}</h3><ul>#{items.join}</ul></div>"
      end

      def post_item(post) = item("#{h(name(post['u']))} · #{at(post['t'])}", post)
      def item(label, post, detail: false)
        %(<li><span class="src">#{label}</span>#{detail ? detail_link(post) : link(post)}</li>)
      end

      def article_html(story, section)
        head = story[:head]
        excerpt = story[:excerpt]
        main = story[:events].first
        writers = "#{count(main[:total])}#{whole(story)}"
        label = single?(section) ? writers : AREA_NAMES[story[:area]]
        foot = [(writers unless single?(section)), at(last(main))].compact.join(' · ')
        <<~HTML
          <article class="art"><div class="k">#{label}#{' · slovensky' if head['l'] == 'sk'}</div>
          <h2>#{detail_link(head)}</h2>
          #{%(<p lang="#{h(excerpt['l'])}">#{text(excerpt['x'])}#{credit(story)}</p>) if excerpt}
          <div class="foot">#{link(head, name(head['u']), 'more') if head['u']}<span class="small">#{foot}</span></div></article>
        HTML
      end

      def brief_html(section)
        items = section[:brief].map do |s|
          label = [(AREA_NAMES[s[:area]] unless single?(section)), "#{count(s[:events].first[:total])}#{whole(s)}"].compact.join(' · ')
          %(<div class="t"><span class="src">#{label}</span>#{detail_link(s[:head])}</div>)
        end
        %(<section class="toots"><h3>Krátce</h3><div class="g">#{items.join}</div></section>)
      end

      def mark(post) = Radar::Announcer.mark(post['url'].to_s)
      def detail_link(post) = link(post, detail: true)

      def link(post, label = nil, css_class = nil, detail: false)
        url = post['url'].to_s
        body = text(label || headline(post['n']))
        return body unless url.match?(%r{\Ahttps?://}i) # adresa je z cizího zdroje

        %(<a#{%( class="#{css_class}") if css_class} href="#{h(url)}" lang="#{h(post['l'])}"#{%( data-detail="#{mark(post)}") if detail}>#{body}</a>)
      end

      # Tečka za jednovětým titulkem do novin nepatří
      def headline(title)
        title.match?(/[.!?]\s+\p{Lu}/) ? title : title.sub(/(?<=\p{L}{3})\.\z/, '')
      end

      # Jednopísmenné předložky nezůstanou na konci řádku
      def text(string) = h(string).gsub(/(?<=\s|\A)([KkSsVvZzOoUuAaIi])\s+/, "\\1\u00A0")
      def h(string) = CGI.escapeHTML(string.to_s)

      def name(user)
        shown = NAMES[user] || @names[user].to_s.gsub(/:\w+:/, '').strip
        shown.empty? ? user.to_s : shown
      end

      def count(number)
        "#{number}\u00A0#{{ 1 => 'vydavatel', 2 => 'vydavatelé', 3 => 'vydavatelé', 4 => 'vydavatelé' }.fetch(number, 'vydavatelů')}"
      end

      def period(hours) = hours > 72 ? "#{hours / 24} #{hours < 120 ? 'dny' : 'dní'}" : "#{hours} hodin"

      def at(timestamp)
        time = local(timestamp)
        days = (@now.to_date - time.to_date).to_i
        day = ['', 'včera ', 'předevčírem '][days] || time.strftime('%-d. %-m. ')
        "#{day}#{time.strftime('%-H.%M')}"
      end

      # Server běží v UTC, noviny vycházejí v Praze. Letní čas v EU: od poslední březnové
      # do poslední říjnové neděle, vždy v 1:00 UTC.
      def local(timestamp)
        utc = Time.at(timestamp).utc
        start, finish = [3, 10].map do |month|
          last_day = Date.new(utc.year, month, -1)
          sunday = last_day - last_day.wday
          Time.utc(sunday.year, sunday.month, sunday.day, 1)
        end
        utc.getlocal(utc >= start && utc < finish ? '+02:00' : '+01:00')
      end
    end
  end
end

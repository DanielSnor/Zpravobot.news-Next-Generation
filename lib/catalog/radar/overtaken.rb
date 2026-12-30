# frozen_string_literal: true

require_relative 'clusterer'
require_relative 'language'
require_relative 'words'

module Catalog
  module Radar
    # Titulek, který předběhly události: „Brankář se pohřešuje“, i když už redakce píšou, že zemřel.
    # Mění se jen titulky o nedokončeném ději. U ostatních by místo zprávy vyhrál výklad nebo ohlas.
    # Naladěno na týdnu 24.–30. 12. 2026: 33 takových titulků ze 415.
    module Overtaken
      GAP        = 3 * 3600   # o kolik musí být nové články mladší než titulek
      FRESH      = 12 * 3600  # vybírá se z posledních hodin, kdy se o události psalo
      PUBLISHERS = 3
      CONFIRMED  = 0.35       # podobnost se zprávou jiného vydavatele
      NEWER      = 0.12       # přednost novějšího, stejně jako u názvu události
      LENGTH     = 130

      # Česky i slovensky: co se teprve stane nebo ještě není jisté
      UNFINISHED = /(?<!\p{L})(?:
        (?:za)?míří|(?:za)?mieri|zamířit|zamieriť|chyst(?:á|ají|ajú)|plánuj[eí]|(?:od)?startuj[eí]|začn(?:e|ou|ú)|začínají?|začína(?:jú)?|zahájí|spustí|
        čeká|čekají|čaká(?:jú)?|vyrazí|pohřešuj[eí]|pohrešuj[eú]|nezvěstn\p{L}*|nezvestn\p{L}*|hledají?|hľadá|hľadajú|
        pátr(?:á|ají|ajú)|podepíše|podpíše|rozhodn(?:e|ou|ú)|vystoupí|vystúpi|vyhlásí|přiletí|priletí|odletí|pojede|
        pocestuje|setká|stretne|setkat|stretnúť|bude|budou|budú|zítra|zajtra
      )(?!\p{L})/xi
      # Co má přijít až za týdny, to za pár hodin nic nepředběhne
      LATER = /(?<!\p{L})(?:příští(?:ho|m|ch)?|budúc\p{L}*|najbližš\p{L}*|nejbližš\p{L}*)\s+(?:týd|týž|měs|mes|rok|roc)/i
      # Výklad, otázka a useknutá věta neřeknou, co se stalo
      COMMENT = /(?:\A|:\s)(?:Jak|Čím|Proč|Co|Kdo|Ako|Prečo|Čo|Kto)\s|\ACelý článok|[?…]\s*\z/

      module_function

      # @param posts [Array<Hash>] zprávy události ({ t:, title:, vec:, publisher:, language: })
      # @param headline [Hash] zpráva, podle které se událost jmenuje
      # @param skip [Regexp] titulky, které se nehodí (přenosy, ankety)
      # @return [Hash, nil] { post: zpráva s novějším titulkem, posts: nové zprávy }
      def find(posts, headline, skip:)
        return if !headline[:title].match?(UNFINISHED) || headline[:title].match?(LATER)

        newer = posts.select { |p| p[:t] - headline[:t] >= GAP }
        last = newer.map { |p| p[:t] }.max
        # Po dni už vycházejí jen ohlasy. Co se stalo, je pak ve starších článcích.
        [newer.select { |p| p[:t] > last - FRESH }, newer].each do |fresh|
          post = best(fresh, headline, Language.main(posts.map { |p| p.values_at(:publisher, :language) }), skip)
          return { post: post, posts: fresh } if post
        end
        nil
      end

      def best(newer, headline, main, skip)
        return if newer.map { |p| p[:publisher] }.uniq.size < PUBLISHERS

        words = title_words(headline)
        newer.select { |p| tells?(p[:title], skip) && title_words(p).intersect?(words) && confirmed?(p, newer) }
             .max_by { |p| score(p, newer, main) }
      end

      # Aspoň jedno společné slovo: podobnost celých textů okrajový článek téže události nepozná
      def title_words(post) = Words.weights(post[:title], '').keys

      def tells?(title, skip)
        title.length <= LENGTH && [skip, COMMENT, UNFINISHED].none? { |pattern| title.match?(pattern) }
      end

      def confirmed?(post, others)
        others.any? { |o| o[:publisher] != post[:publisher] && Clusterer.similarity(post[:vec], o[:vec]) >= CONFIRMED }
      end

      # Jak je typický pro nové články; v jazyce události a spíš novější
      def score(post, newer, main)
        from, to = newer.map { |p| p[:t] }.minmax
        sum = newer.each_with_object(Hash.new(0.0)) { |p, all| p[:vec].each { |k, w| all[k] += w } }
        length = Math.sqrt(sum.values.sum { |w| w * w })
        (Clusterer.similarity(post[:vec], sum) / length) +
          (post[:language] == main ? Language::BONUS : 0) + (NEWER * (post[:t] - from) / [to - from, 1].max)
      end
    end
  end
end

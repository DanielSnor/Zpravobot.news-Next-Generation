# frozen_string_literal: true

require_relative 'clusterer'

module Catalog
  module Radar
    # Nejnovější vývoj kauzy pro řádek pod titulkem. Titulek je typický, ne čerstvý, a poslední
    # zpráva bývá komentář nebo ohlas. Bere se proto nejnovější zpráva, kterou má i jiný
    # vydavatel a která neopakuje titulek. Když taková není, řádek se neukáže.
    module Latest
      GAP        = 3 * 3600  # o kolik musí být novější než titulek
      CONFIRMED  = 0.4       # podobnost se zprávou jiného vydavatele
      REPEATS    = 0.6       # podobnost s titulkem, od které už nic nového neříká
      SAME_WORDS = 0.6       # totéž podle podílu slov, která už v titulku jsou
      SHORT      = 130       # delší „titulek“ bývá začátek příspěvku; stejně jako u názvu události
      PATIENCE   = 3 * 3600  # o kolik smí být krátký titulek starší než ten nejnovější

      module_function

      # @param events [Array<Hash>] události kauzy { posts:, headline: zpráva, podle které se jmenuje }
      # @param since [Integer] začátek období
      # @param skip [Regexp] titulky, které se nehodí (přenosy, ankety)
      # @return [Hash, nil] zpráva
      def find(events, since, skip: nil)
        kept = events.map { |e| { posts: e[:posts].select { |p| p[:t] >= since }, headline: e[:headline] } }
                     .reject { |e| e[:posts].empty? }
        return if kept.empty?

        # Stejná volba hlavní události jako topEvent v radar.js
        main = kept.each_with_index.min_by { |e, i| [-publishers(e[:posts]), -e[:posts].size, i] }.first
        shown = main[:posts].include?(main[:headline]) ? main[:headline] : main[:posts].min_by { |p| p[:t] }
        newer = kept.flat_map { |e| e[:posts] }.select { |p| p[:t] - shown[:t] >= GAP }.sort_by { |p| -p[:t] }
        words = title_words(main[:headline])
        found = newer.select do |post|
          !(skip && post[:title].match?(skip)) &&
            Clusterer.similarity(post[:vec], main[:headline][:vec]) < REPEATS &&
            !same_words?(title_words(post), words) &&
            newer.any? do |other|
              other[:publisher] != post[:publisher] && Clusterer.similarity(post[:vec], other[:vec]) >= CONFIRMED
            end
        end
        found.find { |p| p[:title].length <= SHORT && found.first[:t] - p[:t] <= PATIENCE } || found.first
      end

      def title_words(post) = Words.weights(post[:title], '').keys

      def same_words?(words, headline)
        words.any? && (words & headline).size >= words.size * SAME_WORDS
      end

      # Začátek dlouhého příspěvku končí celou větou, když nějakou má.
      def whole_sentence(title)
        return title if title.length <= SHORT

        title[/\A.{30,}?\p{Ll}{3,}[.!?](?=\s+[\p{Lu}„"])/m] || title
      end

      def publishers(posts) = posts.map { |p| p[:publisher] }.uniq.size
    end
  end
end

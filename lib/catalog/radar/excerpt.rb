# frozen_string_literal: true

module Catalog
  module Radar
    # Perex události: krátký úryvek z příspěvku, vždy se zdrojem.
    module Excerpt
      MIN        = 60    # kratší zbytek příspěvku nic nevysvětlí
      MAX        = 250
      SENTENCE   = 80    # radši celá věta, pokud po ní zbude aspoň tohle
      SENTENCES  = /\A.*(?:\p{L}{3,}(?<!např|napr|resp|tzv|mil|mld|min)|\d%|\))[.!?]+[“”"]?(?=\s+[\p{Lu}„"]|\s*\z)/m
      CREDIT     = /\s*(?:📸|📷|Foto:|Zdroj:).*\z/m
      DATELINE   = %r{\A(?:/\p{Lu}+/\s*|\p{Lu}[\p{L}/ ]{2,45}(?: \(\p{Lu}[\p{L} ]+\))? - (?=\p{Lu}))}
      SYMBOLS    = /\p{Extended_Pictographic}|[\u{FE0F}\u{200D}\u{20E3}\u{1F1E6}-\u{1F1FF}\u{1F3FB}-\u{1F3FF}]|\s\|(?=\s|\z)/

      module_function

      # @param post [Hash] zpráva ({ title:, rest: })
      # @return [String, nil]
      def text(post)
        body = post[:rest].sub(/\s---\s.*\z/m, '').sub(CREDIT, '')
                          .gsub(/(?<!\S)#[\p{L}\p{N}_]+/, ' ').gsub(SYMBOLS, ' ')
                          .gsub(/\s+/, ' ').strip.sub(DATELINE, '').sub(/(?<=[.!?])\s*…\z/, '')
        return if body.length < MIN || body.start_with?(post[:title][0, 30])
        return body if body.length <= MAX && body.match?(/[.!?][“”"]?\z/)

        sentence = body[0, MAX][SENTENCES]
        return sentence if sentence && sentence.length >= SENTENCE

        cut = body.length > MAX ? body[0, MAX - 1].sub(/\s+\S*\z/, '') : body
        "#{cut.sub(/[\s,;:–-]*(?:…|\.\.\.)?\z/, '')}…"
      end

      # Perex patří k titulku: má ho mít tentýž článek. Jinak se vezme nejnovější, nejdřív v jazyce
      # titulku, ať u rostoucích čísel neříká něco staršího.
      # @param posts [Array<Hash>] zprávy události v období
      # @param headline [Hash] zpráva, podle které se událost jmenuje
      # @return [Hash, nil] zpráva, ze které se perex vezme
      def source(posts, headline)
        with = posts.select { |p| text(p) }
        with.find { |p| p.equal?(headline) } ||
          with.max_by { |p| [p[:language] == headline[:language] ? 1 : 0, p[:t]] }
      end
    end
  end
end

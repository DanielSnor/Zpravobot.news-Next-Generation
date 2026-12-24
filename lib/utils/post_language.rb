# frozen_string_literal: true

module Utils
  # Language of a post, for the label Mastodon filters and translates by.
  #
  # Answers only when sure: nil leaves the default language of the account. A Czech post
  # labelled as English would vanish from the timelines of those who read Czech only,
  # a missed English one stays as it was. So short texts, mixed ones and Czech without
  # diacritics get nil. In a short post of a Czech source one Czech word is enough for that:
  # "Vyšlo album What Is It All For? Poslouchejte na Spotify."
  module PostLanguage
    # Words that carry the grammar. One that several languages share counts for each.
    WORDS = {
      'en' => %w[the and of to is are was were be been have has had it its this that these those with for from
                 not but they he she you we our your his her their my i in on at by as an or if so will would
                 can could what who when which about there than just do does did how all no out up more into
                 after a me him them it's don't i'm],
      'de' => %w[der die das und ist sind war nicht ein eine einen einem einer mit für von zu auf dem den des
                 im in es ich sie wir er auch als an wird werden hat haben bei nach aus über dass wie noch nur
                 oder aber sich zum zur am um so was],
      'fr' => %w[le la les des du de et est sont une un dans pour que qui sur pas ne avec ce cette ces il elle
                 nous vous ils au aux par plus mais ou où son sa ses être été a en se je],
      'es' => %w[el la los las de del y es son una un en que por para con no se su sus lo como más pero al este
                 esta ha han fue ser está muy ya o a me si],
      'it' => %w[il lo la gli le di del della dei delle e è sono una un in che per con non si su come più ma al
                 alla nel nella questo questa ha hanno anche da dal i o a se],
      'pl' => %w[i w na z do nie to się jest że są o jak po co dla ale od za tym tego przez był była było przy
                 który która które oraz czy już tylko jego jej ich ze być może a u],
      'cs' => %w[a je se na v z že to s o do i k pro ve by si jsem jsou jako byl byla bylo ale za po tak ze co
                 jak od které který která už nebo jen když ho jeho podle být má ne u až před při mezi bude této
                 tento kde proto jeste kdyz uz ktery ktera ktere nez jsme aby ten ta my on no tam jsi mi mu],
      'sk' => %w[a je sa na v z že to s o do i k pre vo by si som sú ako bol bola bolo ale za po tak zo čo ak
                 od ktoré ktorý ktorá už alebo len keď ho jeho podľa byť má nie aj pri medzi bude tento kde
                 preto sme aby ten tá my on no tam mi mu so]
    }.transform_values(&:to_a).freeze
    LANGUAGES_OF = WORDS.each_with_object(Hash.new { |_, _| [] }) do |(language, words), index|
      words.each { |word| index[word] = index[word] + [language] }
    end.freeze

    CZECH_SLOVAK = %w[cs sk].freeze
    CZECH_SLOVAK_LETTERS = /[ěřůčšžťďňľĺŕ]/
    POLISH_LETTERS = /[ąęłśźżćń]/

    # Below this the words say too little
    MIN_WORDS = 6
    MIN_HITS = 3
    MIN_SHARE = 0.25
    # Over another foreign language; Spanish and Italian share a third of these words
    LEAD = 1.5
    # Czech or Slovak words in a foreign text: one is a coincidence, more is a mixed text
    CZECH_SLOVAK_LEAD = 4

    # In a source at home even one tells a Czech sentence with a long foreign title,
    # unless the foreign words are this many times more
    HOME_LEAD = 8
    # Not these: "co-host", "pro", "ten years"
    ALSO_ENGLISH = %w[co pro ten pre ho mi].freeze

    # "> " starts the text of another author
    QUOTED = /^>.*/m

    # Other scripts give the language away by themselves
    MIN_LETTERS = 12
    SCRIPT_SHARE = 0.7

    NOISE = %r{https?://\S+|[@#][\p{L}\p{N}_.@-]+|\b[\w-]+(?:\.[\w-]+)+(?:/\S*)?}

    module_function

    # @param text [String, nil] what the author wrote: no header, no quoted post
    # @param home [String, nil] language of the source; Czech and Slovak are sent only
    #   for a source in another language, they are not told from one another otherwise
    # @return [String, nil] ISO 639-1 code, nil when not sure
    def guess(text, home: nil)
      text = text.to_s.sub(QUOTED, '').gsub(NOISE, ' ')
      letters = text.scan(/\p{L}/)
      latin = letters.count { |letter| letter.match?(/\p{Latin}/) }
      return by_script(letters) if letters.size >= MIN_LETTERS && letters.size - latin >= letters.size * SCRIPT_SHARE
      return nil if latin < letters.size * 0.9

      home_czech = home.nil? || CZECH_SLOVAK.include?(home)
      language = by_words(text, home_czech: home_czech)
      return nil if CZECH_SLOVAK.include?(language) && home_czech

      language
    end

    def by_script(letters)
      sample = letters.join.downcase
      most = ->(script) { sample.scan(script).size >= letters.size * SCRIPT_SHARE }
      return 'he' if most.(/\p{Hebrew}/)
      return 'el' if most.(/\p{Greek}/)
      return 'ko' if most.(/\p{Hangul}/)
      return (sample.match?(/[پچژگکی]/) ? nil : 'ar') if most.(/\p{Arabic}/)
      return by_cyrillic(sample) if most.(/\p{Cyrillic}/)
      return nil unless most.(/[\p{Han}\p{Hiragana}\p{Katakana}]/)

      sample.match?(/[\p{Hiragana}\p{Katakana}]/) ? 'ja' : 'zh'
    end

    # Letters the other one lacks. Both or neither: Belarusian, Bulgarian, Serbian, ...
    def by_cyrillic(sample)
      ukrainian = sample.match?(/[іїєґ]/)
      russian = sample.match?(/[ыэ]/)
      return nil if ukrainian == russian || sample.match?(/[ўјљњћђџѓќѕ]/)

      ukrainian ? 'uk' : 'ru'
    end

    def by_words(text, home_czech: false)
      words = text.tr('’', "'").scan(/(?<![\p{L}\p{N}$€£])\p{L}+(?:'\p{L}+)?/)
      return nil if words.size < MIN_WORDS

      hits = Hash.new(0)
      grammar = Hash.new { |hash, language| hash[language] = [] }
      czech = 0
      words.each do |word|
        languages = LANGUAGES_OF[word.downcase]
        # Only lower case: "Dvořák" is a name in any language
        languages |= CZECH_SLOVAK if word.match?(/\A\p{Ll}/) && word.match?(CZECH_SLOVAK_LETTERS)
        languages |= ['pl'] if word.match?(/\A\p{Ll}/) && word.match?(POLISH_LETTERS)
        languages.each { |language| hits[language] += 1; grammar[language] << word.downcase }
        # "na", "v", "že"; not "to", "on" or "se", which other languages have too, nor "S&P"
        czech += 1 if languages.any? && (languages - CZECH_SLOVAK - ['pl']).empty? && word.match?(/\A\p{Ll}/) && !ALSO_ENGLISH.include?(word)
      end
      best, count = hits.max_by { |_, hit| hit }
      return nil if best.nil? || grammar[best].uniq.size < MIN_HITS || count < words.size * MIN_SHARE

      # Polish shares too many words with Czech for this
      return nil if home_czech && ![*CZECH_SLOVAK, 'pl'].include?(best) && count < czech * HOME_LEAD

      sure?(hits, best, count) ? best : nil
    end

    def sure?(hits, best, count)
      home = CZECH_SLOVAK.include?(best)
      hits.all? do |language, hit|
        next true if language == best
        next hit < count || language == 'sk' if home && CZECH_SLOVAK.include?(language)

        count >= hit * (CZECH_SLOVAK.include?(language) && best != 'pl' ? CZECH_SLOVAK_LEAD : LEAD)
      end
    end
  end
end

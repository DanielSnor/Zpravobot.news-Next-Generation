# frozen_string_literal: true

# Which of @zpravobot's Mastodon lists a bot account belongs in.
#
# Every bot sits in three kinds of lists: one for the platform its source
# comes from, one for its language and one or more for its topic. The platform
# and language lists are derived here; topic lists are chosen by hand (the
# catalog categories do not map cleanly onto them), so they are only validated.
module AccountLists
  PLATFORM_LISTS = {
    'twitter'   => '! 𝕏',
    'facebook'  => '! 📘',
    'instagram' => '! 📸',
    'youtube'   => '! 📺',
    'bluesky'   => '! 🦋',
    'threads'   => '! 🧵',
    'rss'       => '!📙📗'
  }.freeze

  LANGUAGE_LISTS = {
    'cs' => 'czech',
    'en' => 'english',
    'sk' => 'slovak'
  }.freeze

  TOPIC_LISTS = [
    'news & media', 'goverment', 'mvps & talking heads', 'technology',
    'education, history, nature & science', 'art, music & culture',
    'comic, gfx, design & photo', 'entertainment', 'transport & travel',
    'auto & moto', 'football', 'ice hockey', 'formula 1', 'the rest of sport',
    '…casts'
  ].freeze

  module_function

  # Lists a new bot belongs in: the language list, the platform list (when the
  # platform is known) and the chosen topic lists, without duplicates.
  def titles(lang:, platform: nil, topics: [])
    list = [LANGUAGE_LISTS.fetch(lang.to_s)]
    list << PLATFORM_LISTS.fetch(platform.to_s) if platform
    list.concat(Array(topics).map { |t| normalize(t) })
    list.uniq
  end

  # Problems with the input, as readable messages (empty when it is fine).
  def problems(lang:, platform: nil, topics: [])
    errors = []
    errors << "language '#{lang}' has no list (#{LANGUAGE_LISTS.keys.join(', ')})" unless LANGUAGE_LISTS.key?(lang.to_s)
    if platform && !PLATFORM_LISTS.key?(platform.to_s)
      errors << "platform '#{platform}' has no list (#{PLATFORM_LISTS.keys.join(', ')})"
    end
    Array(topics).each do |t|
      errors << "topic list '#{t}' is unknown (#{TOPIC_LISTS.join(' | ')})" unless TOPIC_LISTS.include?(normalize(t))
    end
    errors
  end

  # Mastodon titles are not always clean (one list ends in a space), so titles
  # are compared stripped and with single spaces.
  def normalize(title)
    title.to_s.strip.gsub(/\s+/, ' ')
  end
end

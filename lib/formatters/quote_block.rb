# frozen_string_literal: true

module Formatters
  # A quoted tweet inside a post: a line naming its author, then the whole text in
  # quotation marks. Mastodon shows plain text, and marks around the block stay
  # visible however the lines wrap.
  module QuoteBlock
    OPEN = '„'
    CLOSE = '“'
    LABEL = '↪️'

    module_function

    # @param name [String, nil] Display name of the quoted author
    # @param mention [String, nil] "@user@twitter.com"
    # @return [String] The line above the quotation
    def label(name, mention)
      name = name.to_s.strip
      mention = mention.to_s.strip
      return LABEL if name.empty? && mention.empty?
      return "#{LABEL} #{name.empty? ? mention : name}:" if name.empty? || mention.empty?

      "#{LABEL} #{name} (#{mention}):"
    end

    def mark(text)
      "#{OPEN}#{text.strip}#{CLOSE}"
    end

    def build(text, name: nil, mention: nil)
      "#{label(name, mention)}\n#{mark(text)}"
    end

    # Where the block sits among the lines of a post
    # @return [Array(Integer, Integer), nil] Indexes of the label line and the closing line
    def locate(lines)
      first = lines.each_index.find { |i| lines[i].start_with?(LABEL) && lines[i + 1].to_s.start_with?(OPEN) }
      return nil unless first

      last = lines.rindex { |line| line.end_with?(CLOSE) }
      last && last > first ? [first, last] : nil
    end
  end
end

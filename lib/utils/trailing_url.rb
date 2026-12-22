# frozen_string_literal: true

# Splits off the address a post ends with, so that trimming and replacements
# leave it whole.
module TrailingUrl
  # What may stand before the address on its line and stay with it:
  # "📖➡️ ", "Podpořte nezávislou žurnalistiku 👉 "
  MAX_LABEL_LENGTH = 100

  # Last paragraph is a real sentence: only the address itself is kept
  END_OF_PARAGRAPH = %r{(?<=\S)[ \t]+https?://\S+\s*\z}

  # @param text [String]
  # @param max_label [Integer] 0 = split off the address alone
  # @return [Array(String, String), Array(String, nil)] text without the address, the address with what precedes it
  def self.split(text, max_label: MAX_LABEL_LENGTH)
    index = text.index(%r{[\r\n]+[^\r\n]{0,#{max_label.to_i}}?https?://\S+\s*\z})
    index ||= text.index(END_OF_PARAGRAPH) if text.strip.match?(/[\r\n]/)
    index ? [text[0...index], text[index..].rstrip] : [text, nil]
  end
end

# frozen_string_literal: true

require 'json'
require_relative 'html_cleaner'

module Utils
  # Descriptions of pictures that websites put into their feeds, for the blind.
  #
  # A caption is paired with its picture by the file name: an item may carry several
  # pictures and only one goes to the post. What says nothing about the picture is
  # left out: a wrong or repeated description is worse than none.
  module ImageCaption
    MIN_LENGTH = 8
    MIN_NAME_LENGTH = 5
    TITLE_SHARE = 0.6

    # WordPress keeps the same picture as photo.jpg, photo-1200x800.jpg and photo-scaled.jpg
    SIZE_SUFFIX = /(?:-\d+x\d+|-scaled)+\z/
    FILE_NAME = /\.(?:jpe?g|png|webp|gif|avif)\z|\A(?:img|dsc|screenshot|snímek obrazovky)[\s_\d-]/i
    ILLUSTRATION = /\A\(?ilustra\p{L}+(?:\s+(?:foto\p{L}*|obr\p{L}+|snímek|snímka|záběr))?\)?\.?\z/i
    # "Obrázek článku", "Featured image": what the template says about every picture
    PLACEHOLDER = /\A(?:(?:(?:hlavní|úvodní|náhledový|hlavný|úvodný)\s+)?(?:obráz\p{L}+|fot(?:o|k\p{L}+|ografi\p{L}+)|náh[lľ]ad|náhled)\s+(?:ke?\s+)?(?:článk\p{L}+|příspěvk\p{L}+|príspevk\p{L}+)|(?:article|featured|post)\s+(?:image|photo|picture|thumbnail))\.?\z/i
    # What somebody said, not what is in the picture. A short one may be a name of a work.
    QUOTE = /\A[„“"»«][^“”"»«]{40,}/
    # "Ilustrační foto FOTO: Freepik": who took it is not what is in it
    CREDIT = /(?:\A|[\s(])(?:(?:foto|zdroj|autor)\s*:|[©@]).*\z/i
    # The same after a caption. "@" only as "(@ ČTK / Jan Novák)" at the end: "@name" may
    # be somebody in the picture.
    CREDIT_BEHIND = /[\s,;|\/–(-]+(?:(?:foto|zdroj|autor)\s*:|©).*\z|\s*\(@\s[^()]*\)\.?\z/i
    IMG_TAG = /<img\b[^>]*>/im

    module_function

    # @param html [String, nil] text of an article
    # @return [Hash{String => String}] name of the picture => its alt
    def from_html(html)
      html.to_s.scan(IMG_TAG).each_with_object({}) do |tag, captions|
        name = picture_name(attribute(tag, 'src'))
        alt = attribute(tag, 'alt')
        captions[name] ||= alt if name && alt && !alt.strip.empty?
      end
    end

    # @param min [Integer] a shorter name says too little to tell pictures apart
    # @return [String, nil] what the addresses of all sizes of a picture have in common
    def picture_name(url, min: MIN_NAME_LENGTH)
      # photo.jpg!w=666.jpg is photo.jpg in another size
      path = url.to_s.split(/[?#]/).first.to_s.sub(/(\.\w{3,4})!.*\z/, '\1')
      name = File.basename(path, '.*').downcase.sub(SIZE_SUFFIX, '')
      name if name.length >= min
    end

    # @param caption [String, nil]
    # @param title [String, nil] title of the article
    # @param text [String, nil] its text
    # @return [String] cleaned caption, '' when it does not describe the picture
    def clean(caption, title: nil, text: nil)
      caption = caption.to_s.gsub(/<!\[CDATA\[|\]\]>/, '')
      caption = unwrap(HtmlCleaner.clean(caption).gsub(/[[:space:]]+/, ' ').strip)
      return '' if caption.length < MIN_LENGTH || !caption.include?(' ')
      return '' if credit_only?(caption)

      caption = caption.sub(CREDIT_BEHIND, '')
      return '' if caption.match?(FILE_NAME) || filler?(caption) || caption.match?(QUOTE)
      return '' if caption.match?(/\A\p{Ll}(?!\p{Lu})/) # "dárek vánoce rodina": keywords for search engines
      return '' if repeats?(caption, title) || opens?(caption, text)

      caption
    end

    # ["Surgeon in a hospital."]: a website printed its list of captions as it was
    def unwrap(caption)
      return caption unless caption.start_with?('["') && caption.end_with?('"]')

      JSON.parse(caption).grep(String).join(' ').strip
    rescue JSON::ParserError
      caption
    end

    def credit_only?(caption)
      rest = caption.sub(CREDIT, '').strip
      rest != caption && (rest.length < MIN_LENGTH || filler?(rest))
    end

    def filler?(caption) = caption.match?(ILLUSTRATION) || caption.match?(PLACEHOLDER)

    # The title once more, also with the name of the website: "Title | Web". A name that
    # is only a part of the title tells who is in the picture.
    def repeats?(caption, other)
      caption = squeeze(caption)
      other = squeeze(other)
      return false if other.empty?

      (other.include?(caption) && caption.length > other.length * TITLE_SHARE) || (other.length >= MIN_LENGTH && caption.start_with?(other))
    end

    # The reader has just read it at the start of the text
    def opens?(caption, text)
      caption = squeeze(caption)
      text = squeeze(text)
      text.start_with?(caption) || (text.length >= MIN_LENGTH && caption.start_with?(text))
    end

    def squeeze(text) = text.to_s.downcase.gsub(/[^\p{L}\p{N}]+/, '')

    def attribute(tag, name)
      value = tag[/\s#{name}\s*=\s*"([^"]*)"/im, 1] || tag[/\s#{name}\s*=\s*'([^']*)'/im, 1]
      value && HtmlCleaner.decode_html_entities(value)
    end
  end
end

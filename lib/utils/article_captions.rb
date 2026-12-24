# frozen_string_literal: true

require 'json'
require 'uri'
require_relative 'image_caption'

module Utils
  # What an article says about one picture of its own.
  #
  # The page shows it in another size, so its address differs from the one in the feed.
  # Only a page picture that is certainly the same one counts.
  module ArticleCaptions
    FIGURE = %r{<figure\b.*?</figure>}im
    FIGCAPTION = %r{<figcaption\b[^>]*>(.*?)</figcaption>}im
    JSON_LD = %r{<script\b[^>]*application/ld\+json[^>]*>(.*?)</script>}im
    # src, srcset, data-src, data-srcset: a page may load its pictures later
    SOURCE = /\s(?:data-)?src(?:set)?\s*=\s*(?:"([^"]*)"|'([^']*)')/im

    # /img/6b2ce0f2e912e548a94b5479/1180/614/CROP: the picture is named by a folder.
    # Not when a file follows: a web may keep all its pictures in one such folder.
    CODE = %r{/(\h{24,})/}
    FILE = /\.(?:jpe?g|png|gif|webp|avif)(?:[!?#]|\z)/i
    # What a size adds to a name: o_7792619_1024.jpg, koala-1440x810-c.png
    RESIZED = /(?:[-_](?:\d+x\d+|\d{3,4}|[a-z]|scaled))*/

    META_TAG = /<meta\b[^>]*>/im
    SIZE = /(?:-\d+x\d+(?:-[a-z])?|-scaled)*/

    module_function

    # @param html [String] page of the article
    # @param picture [String] address of the picture in the post
    # @return [Array<String>] raw captions, the most reliable first
    def find(html, picture)
      same = matcher(picture) || main_picture_matcher(html, picture)
      return [] unless same

      alts = html.scan(ImageCaption::IMG_TAG).filter_map { |tag| ImageCaption.attribute(tag, 'alt') if shows?(tag, same) }
      below = html.scan(FIGURE).filter_map { |figure| figcaption(figure) if pictures(figure) == 1 && shows?(figure, same) }
      (alts + below + structured(html, same)).map(&:strip).reject(&:empty?).uniq
    end

    # @return [Regexp, nil] for names of the same picture in any size
    def matcher(picture)
      name = name_of(picture)
      name && /\A(?:[a-z][-_])?#{Regexp.escape(name)}#{RESIZED}\z/
    end

    # "1-5.jpg" or "zuna.jpg" may be any picture. It is enough when the page gives it as
    # its main one and shows no other of that name.
    def main_picture_matcher(html, picture)
      return unless FILE.match?(picture.to_s)

      main = html.scan(META_TAG).find { |tag| ImageCaption.attribute(tag, 'property') == 'og:image' }
      return unless main && place_of(ImageCaption.attribute(main, 'content')) == place_of(picture)

      name = File.basename(place_of(picture))
      same = /\A#{Regexp.escape(name)}#{SIZE}\z/
      shown = html.scan(ImageCaption::IMG_TAG).flat_map { |tag| addresses(tag) }.select { |url| same.match?(name_of(url, min: 1).to_s) }
      same if shown.map { |url| place_of(url) }.uniq.size == 1
    end

    # @return [String] path without the size and the extension
    def place_of(url)
      url.to_s.sub(%r{\A(?:https?:)?//[^/]+}i, '').split(/[?#]/).first.to_s.downcase.sub(/\.\w{3,4}\z/, '').sub(/#{SIZE}\z/, '')
    end

    def name_of(url, min: ImageCaption::MIN_NAME_LENGTH)
      url = url.to_s
      # /_next/image?url=https%3A%2F%2Fweb.sk%2Fphoto.jpg&w=640
      inner = url[/[?&]url=([^&]+)/, 1]
      url = URI.decode_www_form_component(inner) if inner
      (url[CODE, 1]&.downcase unless FILE.match?(url)) || ImageCaption.picture_name(url, min: min)
    rescue ArgumentError
      nil
    end

    def shows?(html, same)
      addresses(html).any? { |address| same.match?(name_of(address, min: 1).to_s) }
    end

    def addresses(html)
      html.scan(SOURCE).flatten.compact.flat_map { |value| HtmlCleaner.decode_html_entities(value).split(/\s+/) }
    end

    # One caption under a gallery does not say which picture it describes
    def pictures(figure) = figure.scan(ImageCaption::IMG_TAG).size

    def figcaption(figure) = figure[FIGCAPTION, 1]&.gsub(/<[^>]+>/, ' ')

    # schema.org ImageObject
    def structured(html, same)
      html.scan(JSON_LD).flatten.flat_map do |json|
        image_objects(JSON.parse(json)).filter_map do |image|
          image['caption'] if image['caption'].is_a?(String) && image.values_at('url', 'contentUrl').any? { |url| same.match?(name_of(url, min: 1).to_s) }
        end
      rescue JSON::ParserError
        []
      end
    end

    def image_objects(node)
      case node
      when Array then node.flat_map { |child| image_objects(child) }
      when Hash then [node, *node.values.flat_map { |child| image_objects(child) }]
      else []
      end
    end
  end
end

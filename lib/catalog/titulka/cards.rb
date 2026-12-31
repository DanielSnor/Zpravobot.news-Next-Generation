# frozen_string_literal: true

require 'cgi'
require 'net/http'
require 'uri'
require_relative '../radar/announcer'

module Catalog
  module Titulka
    # Stránky, ze kterých Mastodon složí náhledovou kartu příspěvku bota. Část adresy za # při tom
    # nevidí, takže detaily v Titulce by měly všechny stejnou kartu. Každá ohlášená zpráva má proto
    # vlastní malou stránku z/<značka>.html, která čtenáře hned přesune na detail.
    #
    # Usage:
    #   cards = Cards.new('https://…/titulka/', user: '…', password: '…')
    #   cards.publish(cards.card(source, posts))   # vyhodí výjimku, když stránka není na webu
    class Cards
      IMAGE    = 'karta.png' # čtvercový, Mastodon pak kartu ukáže malou
      NAME     = "Titulka …\u00A0jen to hlavní" # řádek nad nadpisem karty
      DEFAULT  = 'Titulky redakcí vedle sebe a co se v kauze stalo dál.'
      OLDER_BY = 2 * 3600 # starší perex může říkat, že se to teprve stane
      MARK     = /\A\h{8}\z/

      # @param titulka_url [String] adresa Titulky
      def initialize(titulka_url, user: nil, password: nil)
        @base = "#{titulka_url.to_s.chomp('/')}/"
        @user = user
        @password = password
      end

      def url(mark) = "#{@base}z/#{mark}.html"

      # @param source [Hash] článek, podle kterého se příspěvek jmenuje
      # @param posts [Array<Hash>] články události
      def card(source, posts)
        fresh = posts.select { |p| p['x'] && p['t'] >= source['t'] - OLDER_BY }
        excerpt = [source, *fresh.sort_by { |p| [p['l'] == source['l'] ? 0 : 1, -p['t']] }].find { |p| p['x'] }
        { mark: Radar::Announcer.mark(source['url']), title: source['n'], url: source['url'],
          count: posts.map { |p| p['v'] }.uniq.size, excerpt: excerpt && excerpt['x'] }
      end

      # Mastodon si kartu pamatuje, proto musí být stránka na webu dřív než příspěvek
      def publish(card)
        html = render(card)
        upload(card[:mark], html)
        shown = request(Net::HTTP::Get, URI(url(card[:mark])))
        return if shown.body.to_s.b == html.b

        raise "Stránka s kartou není na webu (HTTP #{shown.code})"
      end

      def remove(mark)
        response = request(Net::HTTP::Delete, api(mark), auth: true)
        raise "Mazání karty: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess) || response.is_a?(Net::HTTPNotFound)
      end

      def render(card)
        detail = "../#zprava-#{card[:mark]}"
        <<~HTML
          <!doctype html>
          <html lang="cs"><head><meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta name="robots" content="noindex">
          <title>#{h(card[:title])} · Titulka</title>
          <meta property="og:type" content="website">
          <meta property="og:site_name" content="#{h(NAME)}">
          <meta property="og:title" content="#{h(headline(card[:count]))}">
          <meta property="og:description" content="#{h(card[:excerpt] || DEFAULT)}">
          <meta property="og:image" content="#{h(@base + IMAGE)}">
          <meta property="og:image:alt" content="Titulka">
          <script>location.replace('#{detail}');</script>
          </head><body><p><a href="#{detail}">#{h(card[:title])}</a></p></body></html>
        HTML
      end

      private

      def headline(count) = count.between?(2, 4) ? "Co o tom píšou #{count} redakce" : "Co o tom píše #{count} redakcí"
      def h(string) = CGI.escapeHTML(string.to_s)

      def api(mark)
        raise ArgumentError, "Neplatná značka #{mark.inspect}" unless mark.to_s.match?(MARK)

        uri = URI(url(mark))
        path = uri.path.delete_prefix('/')
        uri.path = "/api/files/#{path}"
        uri.query = URI.encode_www_form(newFilePath: path)
        uri
      end

      def upload(mark, html)
        response = request(Net::HTTP::Post, api(mark), auth: true) do |req|
          req.set_form([['file', html, { filename: "#{mark}.html", content_type: 'text/html; charset=utf-8' }]], 'multipart/form-data')
        end
        raise "Nahrání karty: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
      end

      def request(type, uri, auth: false)
        req = type.new(uri)
        req.basic_auth(@user, @password) if auth
        yield req if block_given?
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 10, read_timeout: 15, max_retries: 0) { |http| http.request(req) }
      end
    end
  end
end

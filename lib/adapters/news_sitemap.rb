# frozen_string_literal: true

require 'rexml/document'
require 'time'

module Adapters
  # Mapa zpráv (Google News sitemap): weby bez RSS ji často mají a odkazují na ni
  # v robots.txt. Převede se na RSS, takže zbytek adaptéru o ní nemusí vědět.
  module NewsSitemap
    NAMESPACE = 'http://www.google.com/schemas/sitemap-news/'

    module_function

    def match?(xml)
      xml[0, 2000].match?(/<(?:\w+:)?urlset\b/) && xml.include?(NAMESPACE)
    end

    # @return [String] RSS 2.0; adresa článku je zároveň jeho ID
    def to_rss(xml)
      rss = REXML::Document.new('<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel/></rss>')
      channel = rss.root.elements['channel']
      entries = articles(xml)
      add(channel, 'title', entries.first&.fetch(:site))
      add(channel, 'link', entries.first&.fetch(:url))
      add(channel, 'description', nil)
      entries.each { |entry| add_item(channel, entry) }
      rss.to_s
    end

    def articles(xml)
      nodes(REXML::Document.new(xml).root, 'url').filter_map do |url|
        news = nodes(url, 'news').first
        entry = { url: text(url, 'loc'), title: news && text(news, 'title') }
        next if entry.values.any? { |value| value.nil? || value.empty? }

        publication = nodes(news, 'publication').first
        entry.merge(date: text(news, 'publication_date'), site: publication && text(publication, 'name'))
      end
    end

    def add_item(channel, entry)
      item = channel.add_element('item')
      add(item, 'title', entry[:title])
      add(item, 'link', entry[:url])
      add(item, 'guid', entry[:url])
      date = parse_date(entry[:date])
      add(item, 'pubDate', date.rfc2822) if date
    end

    # Datum smí být i bez času (2026-12-23)
    def parse_date(value)
      Time.parse(value.to_s)
    rescue ArgumentError
      nil
    end

    # Podle místního jména: předpona jmenného prostoru se web od webu liší
    def nodes(parent, name)
      parent.elements.to_a.select { |node| node.name == name }
    end

    def text(parent, name)
      nodes(parent, name).first&.texts&.map(&:value)&.join&.strip
    end

    def add(parent, name, value)
      parent.add_element(name).add_text(REXML::Text.new(value.to_s, false, nil, false))
    end
  end
end

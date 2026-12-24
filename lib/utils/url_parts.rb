# frozen_string_literal: true

module Utils
  # Questions about an address that a plain substring search answers wrongly:
  # "x.com" is also in "netflix.com", and all YouTube videos are "youtube.com/watch".
  module UrlParts
    # Sites with one path for many pages, and the parameters that tell the pages apart
    PAGE_PARAMS = {
      'youtube.com' => %w[v],
      'facebook.com' => %w[id story_fbid fbid v]
    }.freeze

    # bbc.co.uk, mvcr.gov.cz: the site is one level below. Not every short name: e15.cz is a site.
    SHARED_SUFFIXES = %w[co com gov org net ac edu].freeze

    module_function

    # "https://a.cz/x“." -> "https://a.cz/x": what the sentence adds after an address.
    # A closing bracket goes only when it was not opened in the address.
    # @param marks [String] characters that do not end an address
    def without_punctuation(url, marks: '.,;:!?…"\'„”“‘’»«')
      url = url[0...-1] while marks.include?(url[-1] || ' ') || unopened_bracket?(url)
      url
    end

    def unopened_bracket?(url)
      opening = { ')' => '(', ']' => '[' }[url[-1]]
      !opening.nil? && url.count(url[-1]) > url.count(opening)
    end

    # @param domains [Array<String>] "x.com" also covers its subdomains, a name without
    #   a dot ("nitter") any host with such a part
    def on_domain?(url, domains)
      host = host_of(url)
      return false unless host

      domains.any? do |domain|
        host == domain || host.end_with?(".#{domain}") || (!domain.include?('.') && host.split('.').include?(domain))
      end
    end

    # @return [String] what of the query belongs to the identity of the page ("?v=abc"), or ''
    def page_query(url)
      params = PAGE_PARAMS.find { |domain, _| on_domain?(url, [domain]) }&.last
      query = url[/\?([^#]*)/, 1]
      return '' unless params && query

      kept = query.split('&').select { |pair| params.include?(pair[/\A[^=]+/]) }
      kept.empty? ? '' : "?#{kept.sort.join('&')}"
    end

    # The part of an article's address that stays when the site moves it to another
    # of its subdomains (www.postoj.sk/205040/x -> podpora.postoj.sk/205040/x).
    # @return [String, nil] path with the query; nil when it is too general to tell articles apart
    def article_path(url)
      path = url.to_s[%r{\Ahttps?://[^/?#]+(/[^#]*)}i, 1]
      path if path && (path.length >= 20 || path[/\A[^?]*/].match?(/\d{4}/))
    end

    # @return [Boolean] both addresses belong to one site, whatever the subdomain
    def same_site?(one, other)
      sites = [one, other].map { |url| site_of(url) }
      !sites.first.nil? && sites.first == sites.last
    end

    # "blog.example.cz" -> "example.cz", "www.bbc.co.uk" -> "bbc.co.uk"
    def site_of(url)
      labels = host_of(url)&.split('.')
      return nil unless labels && labels.size > 1

      labels.last(SHARED_SUFFIXES.include?(labels[-2]) && labels.last.length == 2 && labels.size > 2 ? 3 : 2).join('.')
    end

    def host_of(url)
      url.to_s[%r{\Ahttps?://(?:[^/?#@]*@)?([^/?#:\s]+)}i, 1]&.downcase
    end
  end
end

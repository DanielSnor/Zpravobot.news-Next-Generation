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

    module_function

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

    def host_of(url)
      url.to_s[%r{\Ahttps?://(?:[^/?#@]*@)?([^/?#:\s]+)}i, 1]&.downcase
    end
  end
end

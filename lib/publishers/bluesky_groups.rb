# frozen_string_literal: true

require 'uri'
require_relative 'bluesky_publisher'

module Publishers
  # Puts bridged bots (Bridgy Fed) into the groups of the zpravobot.news
  # Bluesky account, so readers can filter them out:
  #   - the complete list and the complete mute list,
  #   - the mute list of each topic and the starter pack of the same topic,
  #   - the accounts zpravobot.news follows.
  #
  # Everything already in place is skipped, so a run can be repeated.
  class BlueskyGroups < BlueskyPublisher
    PUBLIC_API    = 'https://public.api.bsky.app'
    BRIDGE_DOMAIN = 'zpravobot.news.ap.brid.gy'
    LIST_ITEM     = 'app.bsky.graph.listitem'
    FOLLOW        = 'app.bsky.graph.follow'
    COMPLETE_LIST = 'Zprávobot.news'
    COMPLETE_MUTE = 'Zprávobot.news: a complete mute list'

    # Topic names as they stand on Bluesky (including the "goverment" typo).
    TOPICS = [
      'news & media', 'goverment & state', 'mvps & talking heads', 'technology',
      'education, history, nature & science', 'art, music & culture',
      'comic, gfx, design & photo', 'entertainment & fun', 'gaming',
      'transport & travel', 'auto & moto', 'football', 'ice hockey',
      'formula 1', 'the rest of sport', '…casts', 'others & uncategorized'
    ].freeze

    class << self
      # Bridgy Fed turns underscores into hyphens.
      def bridged_handle(username)
        "#{username.downcase.tr('_', '-')}.#{BRIDGE_DOMAIN}"
      end

      # A Bluesky handle cannot start or end with a hyphen, so Bridgy Fed
      # silently skips accounts with an underscore there.
      def bridgeable?(username)
        !username.start_with?('_') && !username.end_with?('_')
      end

      # 'Zprávobot.news: "football" mute list' → 'football'. One starter pack
      # shortens "education" to "edu".
      def topic_of(title)
        title.to_s[/"(.+?)"/, 1]&.sub(/\Aedu,/, 'education,')
      end

      # @param lists [Array<Hash>] { 'name', 'purpose', 'uri' }
      # @param packs [Array<Hash>] { 'name', 'list' } (list = uri of its list)
      # @return [Array<Hash>] { name:, uri: } the bot belongs in
      # @raise [ArgumentError] when a list is missing: a bot nobody can filter
      #   out is worse than a stopped run
      def targets(topics, lists:, packs:)
        raise ArgumentError, 'no topic given' if topics.empty?

        unknown = topics - TOPICS
        raise ArgumentError, "unknown topic: #{unknown.join(', ')}" unless unknown.empty?

        found = [COMPLETE_LIST, COMPLETE_MUTE].map do |name|
          list = lists.find { |l| l['name'] == name } or raise ArgumentError, "list not found: #{name}"
          { name: name, uri: list['uri'] }
        end
        topics.each do |topic|
          mute = lists.find { |l| l['purpose'].to_s.end_with?('#modlist') && topic_of(l['name']) == topic }
          raise ArgumentError, "mute list not found: #{topic}" unless mute

          found << { name: "mute „#{topic}“", uri: mute['uri'] }
          pack = packs.find { |p| topic_of(p['name']) == topic }
          found << { name: "balíček „#{topic}“", uri: pack['list'] } if pack
        end
        found
      end
    end

    attr_reader :did

    def lists
      @lists ||= pages("#{PUBLIC_API}/xrpc/app.bsky.graph.getLists", 'lists', actor: @did)
    end

    def packs
      @packs ||= pages("#{PUBLIC_API}/xrpc/app.bsky.graph.getActorStarterPacks", 'starterPacks', actor: @did)
                 .map { |p| { 'name' => p.dig('record', 'name'), 'list' => p.dig('record', 'list') } }
    end

    # DID of the bridged account, nil while the bridge has not created it.
    def bridged_did(username)
      url  = "#{PUBLIC_API}/xrpc/app.bsky.actor.getProfile?#{URI.encode_www_form(actor: self.class.bridged_handle(username))}"
      resp = HttpClient.get(url, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT)
      return nil if resp.code.to_i == 400

      handle_response(resp, 'app.bsky.actor.getProfile')['did']
    end

    # @return [Array<String>] names of the groups the account is not in yet
    def missing(subject, topics)
      names = self.class.targets(topics, lists: lists, packs: packs)
                  .reject { |t| memberships.include?([t[:uri], subject]) }
      names << { name: 'sledované účty', uri: nil } unless follows.include?(subject)
      names
    end

    # Adds the account to everything it is missing in.
    # @return [Array<String>] names of the groups it was added to
    def add(subject, topics)
      missing(subject, topics).map do |target|
        if target[:uri]
          create_graph_record(LIST_ITEM, 'subject' => subject, 'list' => target[:uri])
          memberships << [target[:uri], subject]
        else
          create_graph_record(FOLLOW, 'subject' => subject)
          follows << subject
        end
        target[:name]
      end
    end

    private

    # Read from the account's own repository: the public API shows new
    # records with a delay, which would lead to duplicates.
    def memberships
      @memberships ||= own_records(LIST_ITEM).map { |v| [v['list'], v['subject']] }.to_set
    end

    def follows
      @follows ||= own_records(FOLLOW).map { |v| v['subject'] }.to_set
    end

    def own_records(collection)
      pages("#{@pds_url}/xrpc/com.atproto.repo.listRecords", 'records', repo: @did, collection: collection)
        .map { |r| r['value'] }
    end

    def pages(url, key, **params)
      items  = []
      cursor = nil
      loop do
        query = params.merge(limit: 100)
        query[:cursor] = cursor if cursor
        data = with_retry do
          handle_response(HttpClient.get("#{url}?#{URI.encode_www_form(query)}",
                                         open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT), url)
        end
        items.concat(data.fetch(key))
        cursor = data['cursor']
        return items if cursor.nil? || data[key].empty?
      end
    end

    def create_graph_record(collection, fields)
      record = { '$type' => collection, 'createdAt' => Time.now.utc.iso8601(3) }.merge(fields)
      with_retry do
        xrpc_post('com.atproto.repo.createRecord',
                  { repo: @did, collection: collection, record: record }, jwt: @access_jwt)
      end
    end
  end
end

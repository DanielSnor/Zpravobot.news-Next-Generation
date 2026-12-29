# frozen_string_literal: true

require_relative '../../config/config_loader'
require_relative '../../publishers/mastodon_publisher'

module Catalog
  module Radar
    # Odesílání Radbota ve zkušebním provozu. Účet i viditelnost jsou natvrdo: MastodonPublisher
    # bez viditelnosti zveřejňuje veřejně a záměna účtu by poslala zkoušku ostrým sledujícím.
    class BetaSender
      ACCOUNT    = 'betabot'
      VISIBILITY = 'private' # jen sledující; na Bluesky most takový příspěvek nepřenáší
      INSTANCE   = 'https://zpravobot.news'

      def self.from_config
        token = Config::ConfigLoader.new(ENV['ZBNW_CONFIG_DIR'] || 'config').mastodon_credentials(ACCOUNT)[:token]
        new(Publishers::MastodonPublisher.new(instance_url: INSTANCE, access_token: token))
      end

      def initialize(publisher)
        @publisher = publisher
      end

      # @return [String] id příspěvku
      def call(text, reply_to, key, language)
        check_account
        status = @publisher.publish(text, visibility: VISIBILITY, in_reply_to_id: reply_to,
                                          idempotency_key: "radbot-#{key}", language: language)
        status['id']
      end

      private

      def check_account
        @account ||= @publisher.verify_credentials['username']
        raise "Token patří účtu #{@account.inspect}, ne #{ACCOUNT}" unless @account == ACCOUNT
      end
    end
  end
end

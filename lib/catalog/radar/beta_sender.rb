# frozen_string_literal: true

require_relative '../../config/config_loader'
require_relative '../../publishers/mastodon_publisher'

module Catalog
  module Radar
    # Odesílání Radbota ve zkušebním provozu. Účet i viditelnost jsou natvrdo: MastodonPublisher
    # bez viditelnosti zveřejňuje veřejně a záměna účtu by poslala zkoušku ostrým sledujícím.
    class BetaSender
      ACCOUNT    = 'titulka'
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
        publish(text, reply_to, key, language)
      rescue Zpravobot::PublishError => e
        raise unless reply_to && e.status_code == 404

        # Předchozí příspěvek někdo smazal. Samostatný je lepší než žádný, jinak by kauza mlčela 6 dní.
        publish(text, nil, key, language)
      end

      private

      def publish(text, reply_to, key, language)
        @publisher.publish(text, visibility: VISIBILITY, in_reply_to_id: reply_to,
                                 idempotency_key: "radbot-#{key}", language: language)['id']
      end

      def check_account
        @account ||= @publisher.verify_credentials['username']
        raise "Token patří účtu #{@account.inspect}, ne #{ACCOUNT}" unless @account == ACCOUNT
      end
    end
  end
end

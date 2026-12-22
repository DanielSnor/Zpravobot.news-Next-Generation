# frozen_string_literal: true

require 'ipaddr'

module Utils
  # Addresses that come from a post (a picture, a link) must lead to the internet,
  # not to the services next to the bot: database, Redis, cloud metadata.
  module PublicAddress
    PRIVATE_RANGES = [
      IPAddr.new('0.0.0.0/8'),       # "this network" včetně 0.0.0.0
      IPAddr.new('10.0.0.0/8'),      # private (RFC 1918)
      IPAddr.new('100.64.0.0/10'),   # CGNAT — může vést do internal cloud infrastructure
      IPAddr.new('127.0.0.0/8'),     # loopback
      IPAddr.new('169.254.0.0/16'),  # link-local + AWS/GCP/Azure metadata (169.254.169.254)
      IPAddr.new('172.16.0.0/12'),   # private (RFC 1918)
      IPAddr.new('192.168.0.0/16'),  # private (RFC 1918)
      IPAddr.new('192.0.0.0/24'),    # IETF protocol assignments
      IPAddr.new('198.18.0.0/15'),   # benchmarking
      IPAddr.new('224.0.0.0/4'),     # multicast
      IPAddr.new('240.0.0.0/4'),     # reserved + broadcast
      IPAddr.new('::/127'),          # IPv6 unspecified + loopback
      IPAddr.new('fc00::/7'),        # IPv6 ULA (zahrnuje fd00::/8)
      IPAddr.new('fe80::/10'),       # IPv6 link-local
      IPAddr.new('fec0::/10'),       # IPv6 site-local (zrušené)
      IPAddr.new('ff00::/8'),        # IPv6 multicast
      IPAddr.new('64:ff9b::/96'),    # NAT64, nese v sobě IPv4
      IPAddr.new('64:ff9b:1::/48'),  # místní NAT64
      IPAddr.new('2002::/16')        # 6to4, nese v sobě IPv4
    ].freeze

    module_function

    # @return [Boolean] true for a private address and for anything that is not an address
    def private_ip?(address)
      ip = IPAddr.new(address.to_s.sub(/%.*/, '')).native # ::ffff:10.0.0.1 is 10.0.0.1
      PRIVATE_RANGES.any? { |range| range.include?(ip) }
    rescue IPAddr::Error
      true
    end

    # The address to connect to. One private address among the public ones is enough
    # to refuse the host; IPv4 is preferred.
    # @param addresses [Array<String>] everything the host name resolves to
    # @return [String, nil]
    def pick(addresses)
      return nil if addresses.empty? || addresses.any? { |ip| private_ip?(ip) }

      addresses.find { |ip| !ip.include?(':') } || addresses.first
    end
  end
end

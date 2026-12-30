# frozen_string_literal: true

require 'net/http'
require 'time'
require 'uri'

# Jak starý je soubor na veřejném webu katalogu.
# Dívá se tam, kam čtenář, takže pozná každou příčinu: cron, databázi i nahrávání.
class WebFile
  class Unavailable < StandardError; end

  HEAD_BYTES = 300 # generated_at je na začátku souboru

  def initialize(url)
    @uri = URI(url)
  end

  # @return [Time] kdy byl soubor naposledy nahrán
  def uploaded_at
    Time.httpdate(fetch(Net::HTTP::Head)['Last-Modified'].to_s)
  rescue ArgumentError
    raise Unavailable, "#{name}: chybí čas nahrání"
  end

  # Úplný build nahraje i starý posts.json, když sběr postů selže. Čas nahrání je pak
  # čerstvý, čas uvnitř souboru ne.
  # @return [Time] kdy data vznikla
  def generated_at
    body = fetch(Net::HTTP::Get, 'Range' => "bytes=0-#{HEAD_BYTES - 1}").body.to_s.b[0, HEAD_BYTES]
    case body
    when /"generated_at":\s*"([^"]+)"/ then Time.iso8601(Regexp.last_match(1))
    when /"generated_at":\s*(\d+)/ then Time.at(Regexp.last_match(1).to_i)
    else raise Unavailable, "#{name}: chybí čas vzniku"
    end
  rescue ArgumentError
    raise Unavailable, "#{name}: nečitelný čas vzniku"
  end

  # @raise [Unavailable] když soubor nejde stáhnout
  def check!
    fetch(Net::HTTP::Head)
    nil
  end

  private

  def name
    file = File.basename(@uri.path)
    file.empty? || file == '/' ? 'stránka' : file
  end

  def fetch(verb, headers = {})
    # Bez komprese, aby šel přečíst začátek souboru
    request = verb.new(@uri, { 'Accept-Encoding' => 'identity' }.merge(headers))
    response = Net::HTTP.start(@uri.host, @uri.port, use_ssl: @uri.scheme == 'https',
                                                     open_timeout: 5, read_timeout: 10) { |http| http.request(request) }
    raise Unavailable, "#{name}: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    response
  rescue SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError => e
    raise Unavailable, "#{name}: #{e.message}"
  end
end

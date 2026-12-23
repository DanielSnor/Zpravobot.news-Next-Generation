# frozen_string_literal: true

# Kde leží konfigurace, se kterou nástroje na správu zdrojů pracují.
#
# env.sh nastavuje ZBNW_DIR i ZBNW_CONFIG_DIR na produkci také v testovací
# instalaci, takže s --test se obojí přehlíží a platí ZBNW_DIR_TEST.
module ConfigLocation
  OWN_CONFIG = File.expand_path('../../config', __dir__)

  def self.dir(test_mode:, env: ENV)
    return under(env['ZBNW_DIR_TEST']) || OWN_CONFIG if test_mode

    present(env['ZBNW_CONFIG_DIR']) || under(env['ZBNW_DIR']) || OWN_CONFIG
  end

  def self.under(base)
    File.join(base, 'config') if present(base)
  end
  private_class_method :under

  def self.present(value)
    value unless value.to_s.strip.empty?
  end
  private_class_method :present
end

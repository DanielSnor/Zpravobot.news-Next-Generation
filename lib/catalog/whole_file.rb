# frozen_string_literal: true

module Catalog
  # Zapíše soubor najednou. Běh, který ho zrovna čte (data.json každou hodinu), nebo pád uprostřed
  # zápisu tak nikdy nenechá půlku.
  # @return [String] cesta
  def self.write_whole(path, content)
    File.write("#{path}.tmp", content)
    File.rename("#{path}.tmp", path)
    path
  end
end

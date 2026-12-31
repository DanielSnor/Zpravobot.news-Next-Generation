# Texty a obrázky profilu @titulka. Spouští se v kontejneru přes rails runner Mastodonu.
dir = File.dirname(File.expand_path(__FILE__))
a = Account.find_local('titulka') or abort 'účet chybí'
note = <<~T.strip
  … jen to hlavní

  Titulní strana českých a slovenských zpráv. 📰
  Když o jedné události píše najednou hodně redakcí, dám ti vědět a ukážu, kdo o ní píše a jak.

  O výběru rozhoduje jen to, kolik redakcí se zprávě věnuje.
T
fields = [
  ['web:', 'https://titulka.online'],
  ['zdroje:', 'https://katalog.zpravobot.news'],
  ['spravuje:', '@zpravobot@zpravobot.news'],
  ['retence:', '7 dní']
]
File.open("#{dir}/profilovka.png") do |av|
  File.open("#{dir}/pozadi.png") do |he|
    UpdateAccountService.new.call(a, { display_name: 'Titulka Beta :bot:', note: note, avatar: av, header: he,
      fields_attributes: fields.each_with_index.to_h { |(n, v), i| [i.to_s, { name: n, value: v }] } }, raise_error: true)
  end
end
puts 'profil uložen'

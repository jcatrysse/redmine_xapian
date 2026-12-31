# frozen_string_literal: true

# Redmine Xapian is a Redmine plugin to allow attachments searches by content.
#
# Xabier Elkano, Karel Pičman <karel.picman@kontron.com>
#
# This file is part of Redmine Xapian plugin.
#
# Redmine Xapian plugin is free software: you can redistribute it and/or modify it under the terms of the GNU General
# Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any
# later version.
#
# Redmine Xapian plugin is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even
# the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
# more details.
#
# You should have received a copy of the GNU General Public License along with Redmine Xapian plugin. If not, see
# <https://www.gnu.org/licenses/>.

require File.expand_path('../../../../../test/test_helper', __FILE__)

# The texts of the languages that are kept complete
class TranslationsTest < ActiveSupport::TestCase
  LANGUAGES = %w[nl fr de es].freeze
  TEXTS = {
    'fr' => {
      'label_enable_redmine_xapian' => 'Activer Xapian pour rechercher dans les fichiers et les dépôts',
      'label_index_database' => 'Répertoire contenant les bases de données Xapian',
      'label_stemming_lang' => 'Langue de racinisation',
      'label_repository_search' => 'Activer la recherche dans les dépôts'
    },
    'de' => {
      'label_repository_search' => 'Suche in Repositories aktivieren',
      'label_save_search_scope' => 'Suchbereich speichern',
      'label_enable_cjk_ngrams' => 'Erzeugung von N-Grammen aus CJK-Text aktivieren'
    },
    'es' => {
      'label_enable_redmine_xapian' => 'Habilitar xapian para búsquedas en ficheros y repositorios',
      'label_stemming_lang' => 'Idioma de las raíces de palabras',
      'label_repository_search' => 'Habilitar la búsqueda en repositorios',
      'label_search_languages' => 'Idiomas de las raíces en la pantalla de búsqueda'
    }
  }.freeze

  TEXTS.each do |locale, texts|
    define_method("test_#{locale}_texts_are_translated") do
      texts.each { |key, text| assert_equal text, ::I18n.t(key, locale: locale), key }
    end
  end

  def test_the_languages_have_every_english_text_with_its_interpolations
    wrong = LANGUAGES.index_with { |locale| differences(texts('en'), texts(locale)) }
    assert_equal({}, wrong.reject { |_, keys| keys.empty? })
  end

  private

  # Every text of this plugin in one language: { 'label_x' => 'X', 'label_y.one' => 'Y' }
  def texts(locale)
    flatten(YAML.load_file(File.expand_path("../../config/locales/#{locale}.yml", __dir__))[locale])
  end

  def differences(english, translated)
    english.reject { |key, text| translated.key?(key) && names(text) == names(translated[key]) }.keys
  end

  def names(text) = text.scan(/%\{\w+\}/).uniq.sort

  def flatten(tree, prefix = nil)
    tree.each_with_object({}) do |(key, value), all|
      path = [prefix, key].compact.join('.')
      value.is_a?(Hash) ? all.merge!(flatten(value, path)) : all[path] = value.to_s
    end
  end
end

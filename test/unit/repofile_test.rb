# frozen_string_literal: true

# Redmine plugin Xapian
#
# This file is part of Redmine plugin Xapian.

# Load the normal Rails helper
require File.expand_path('../../../../../test/test_helper', __FILE__)

# Repository file unit test, with an index of its own
class RepofileTest < ActiveSupport::TestCase
  def setup
    User.current = @admin = User.active.where(admin: true).first
    @project = Project.generate!(enabled_module_names: %w[repository])
    Repository::Subversion.create!(project: @project, identifier: 'files', url: 'file:///nowhere')
    @dir = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry @dir
  end

  # All languages search the same index. "calibrate" finds "calibration" by its English stem only.
  def test_files_of_more_languages_are_all_listed_once
    index 'before.txt' => 'calibration', 'crane.txt' => 'calibrate', 'quay.txt' => 'quay'
    assert_equal %w[crane.txt], search('calibrate', %w[none])
    assert_equal %w[before.txt crane.txt], search('calibrate', %w[english])
    assert_equal %w[before.txt crane.txt], search('calibrate', %w[english none])
    assert_equal %w[before.txt crane.txt], search('calibrate', %w[none english])
  end

  private

  def index(files)
    database = Xapian::WritableDatabase.new(File.join(@dir, 'repodb'), Xapian::DB_CREATE_OR_OPEN)
    files.each do |name, text|
      document = Xapian::Document.new
      document.data = "date=2026-01-02 03:04:05\nsample=#{text}\n" \
                      "url=/projects/#{@project.identifier}/repository/files/entry/#{name}\n"
      generator = Xapian::TermGenerator.new
      generator.stemmer = Xapian::Stem.new('english')
      generator.document = document
      generator.index_text text
      database.add_document document
    end
    database.close
  end

  # The files as the search page lists them
  def search(word, languages)
    settings = { 'enable' => '1', 'index_database' => @dir, 'stemming_strategy' => 'STEM_SOME' }
    with_settings plugin_redmine_xapian: settings do
      fetcher = Redmine::Search::Fetcher.new(word, @admin, %w[repofiles], nil,
                                             all_words: true, params: { xapian_stem_langs: languages })
      fetcher.results(0, 10).map(&:filename).sort
    end
  end
end

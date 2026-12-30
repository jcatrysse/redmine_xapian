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

  def test_results_are_those_of_the_user_who_searched
    index 'crane.txt' => 'crane'
    ids = with_index { fetcher('crane').result_ids.map(&:last) }
    assert_equal 1, ids.size
    User.current = User.generate!
    assert_empty Repofile.search_results_from_ids(ids)
    User.current = @admin
    assert_equal %w[crane.txt], Repofile.search_results_from_ids(ids).map(&:filename)
  end

  def test_results_follow_the_permissions_of_the_user
    index 'crane.txt' => 'crane'
    @project.update! is_public: false
    User.current = user = User.generate!
    User.add_to_project user, @project, Role.generate!(permissions: [:browse_repository])
    ids = with_index { fetcher('crane').result_ids.map(&:last) }
    2.times { assert_equal %w[crane.txt], Repofile.search_results_from_ids(ids).map(&:filename) }
    Member.where(user_id: user.id).destroy_all
    User.current = User.find(user.id)
    assert_empty Repofile.search_results_from_ids(ids)
  end

  def test_only_a_hash_in_the_cache_is_a_result
    index 'crane.txt' => 'crane'
    id = with_index { fetcher('crane').result_ids.first.last }
    key = "Repofile-#{User.current.id}-#{id}"
    assert_equal 'crane.txt', Redmine::Search.cache_store.read(key)[:filename]

    marker = File.join(@dir, 'marker')
    Redmine::Search.cache_store.write key, "File.write(#{marker.inspect}, '') && nil"
    assert_empty(Repofile.search_results_from_ids([id]))
    assert_not File.exist?(marker)
  end

  def test_two_searches_of_a_user_keep_their_own_results
    index 'crane.txt' => 'crane', 'quay.txt' => 'quay'
    with_index do
      searches = %w[crane quay].map { |word| fetcher(word).tap(&:result_ids) }
      2.times do
        found = searches.map { |search| search.results(0, 10).map(&:filename) }
        assert_equal [%w[crane.txt], %w[quay.txt]], found
      end
    end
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
    with_index { fetcher(word, languages).results(0, 10).map(&:filename).sort }
  end

  def fetcher(word, languages = ['english'])
    Redmine::Search::Fetcher.new(word, User.current, %w[repofiles], nil,
                                 all_words: true, params: { xapian_stem_langs: languages })
  end

  def with_index(&)
    settings = { 'enable' => '1', 'index_database' => @dir, 'stemming_strategy' => 'STEM_SOME' }
    with_settings(plugin_redmine_xapian: settings, &)
  end
end

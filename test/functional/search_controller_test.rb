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

# Load the normal Rails helper
require File.expand_path('../../../../../test/test_helper', __FILE__)

# Search controller tests
class SearchControllerTest < ActionDispatch::IntegrationTest
  SEARCH = { q: 'zzreport', all_words: 1, titles_only: '', attachments: 1 }.freeze

  def setup
    attachment = Attachment.find_by(id: 1)
    @xapian_data = attachment ? [[attachment.created_on, attachment.id]] : []
    # That plugin shows the attachments of an issue only with this permission
    Role.find(1).add_permission! :view_issue_description if Redmine::Plugin.installed?(:redmine_view_issue_description)
    post '/login', params: { username: 'jsmith', password: 'jsmith' }
  end

  def test_search_with_xapian
    RedmineXapian::XapianSearchService.expects(:search).returns(@xapian_data).once
    get '/search', params: { q: 'xyz', attachments: true, titles_only: '' }
    assert_response :success
  end

  def test_file_found_by_name_and_by_content_is_listed_and_counted_once
    attachment = Attachment.create!(container: Issue.find(1), author: User.find(2), filename: 'zzreport.txt',
                                    disk_filename: 'zzreport.txt')
    RedmineXapian::XapianSearchService.stubs(:search).returns([[attachment.created_on, attachment.id]])
    get '/search', params: { q: 'zzreport', attachments: true, titles_only: '' }
    assert_response :success
    assert_select '#search-results dt a', text: 'zzreport.txt', count: 1
    assert_select 'h3', text: 'Results (1)'
  end

  def test_search_without_xapian
    RedmineXapian::XapianSearchService.expects(:search).never
    get '/search', params: { q: 'xyz', attachments: true, titles_only: true }
    assert_response :success
  end

  def test_search_in_a_project_keeps_the_search_types
    types = Redmine::Search.available_search_types
    before = types.dup
    assert_includes before, 'projects'
    get '/projects/ecookbook/search', params: { q: 'xyz', titles_only: true }
    assert_response :success
    assert_equal before, Redmine::Search.available_search_types
  ensure
    types.replace(before)
  end

  def test_search_index_stem
    with_settings plugin_redmine_xapian: { 'stem_langs' => %w[english german] } do
      get '/search'
      assert_response :success
      assert_select 'select#xapian_stem_langs', id: 'xapian_stem_langs'
    end
  end

  def test_search_index_no_stem
    with_settings plugin_redmine_xapian: { 'stem_langs' => ['english'] } do
      get '/search'
      assert_response :success
      assert_select 'select#xapian_stem_langs', id: 'xapian_stem_langs', count: 0
    end
  end

  def test_text_of_a_file_belongs_to_the_search
    with_indexed_file do
      assert_equal 'The report of the crane', shown_text(page: 1)
      assert_equal 'Own description', shown_text(titles_only: 1)
      assert_equal 'Own description', shown_text(titles_only: 1, page: 1)
      # The same words in another project, which has no such file
      get '/projects/onlinestore/search', params: SEARCH
      assert_select '#search-results dt', 0
      # A reload of the first search
      2.times { assert_equal 'The report of the crane', shown_text(page: 1) }
    end
  end

  # Two users search at the same time: showing the one's results leaves the other's alone
  def test_text_of_a_file_for_each_user_who_searched
    with_indexed_file do
      searches = [self, open_session]
      searches.last.post '/login', params: { username: 'admin', password: 'admin' }
      # Twice: the second time the results of the first are shown again
      (searches * 2).each do |user|
        user.get '/search', params: SEARCH.merge(page: 1)
        assert_includes user.response.body, 'The report of the crane'
      end
    end
  end

  # The results of a page are kept, as core does; the text goes with the permission
  def test_text_of_a_file_follows_the_permissions_of_the_user
    with_indexed_file do
      2.times { assert_equal 'The report of the crane', shown_text(page: 1) }
      Issue.any_instance.stubs(:detail_access_granted?).returns(false)
      assert_equal 'Own description', shown_text(page: 1)
      Issue.any_instance.stubs(:detail_access_granted?).returns(true)
      Issue.any_instance.stubs(:visible?).returns(false)
      assert_equal 'Own description', shown_text(page: 1)
    end
  end

  def test_repository_file_in_the_api
    with_indexed_repository_files do |project, _hidden|
      get '/search.json', params: { q: 'crane', repofiles: 1 }
      assert_response :success
      result = ActiveSupport::JSON.decode(response.body)['results'].sole
      assert_equal 'open.txt', result['title']
      assert_equal "/projects/#{project.identifier}/repository/files/entry/open.txt", result['url']
      get '/search.xml', params: { q: 'crane', repofiles: 1 }
      assert_response :success
      assert_select 'results result title', text: 'open.txt', count: 1
    end
  end

  # With the REST API off the key is not read: the answer is the one for anonymous
  def test_api_gives_the_repository_files_of_the_search_page
    both = %w[open.txt secret.txt]
    with_indexed_repository_files do |_project, hidden|
      User.add_to_project User.find(2), hidden, Role.generate!(permissions: [:browse_repository])
      { 'admin' => both, 'jsmith' => both, 'someone' => %w[open.txt], nil => %w[open.txt] }.each do |login, names|
        assert_equal names, files_on_the_page(login), "page for #{login.inspect}"
        with_settings(rest_api_enabled: '1') { assert_equal names, files_in_the_api(login), "API for #{login.inspect}" }
        with_settings(rest_api_enabled: '0') { assert_equal %w[open.txt], files_in_the_api(login) }
      end
    end
  end

  private

  # A file with the same word in a public project and in a private one
  def with_indexed_repository_files
    [Role.non_member, Role.anonymous].each { |role| role.add_permission! :browse_repository }
    projects = [true, false].map { |open| Project.generate!(is_public: open, enabled_module_names: %w[repository]) }
    Dir.mktmpdir do |dir|
      database = Xapian::WritableDatabase.new(File.join(dir, 'repodb'), Xapian::DB_CREATE_OR_OPEN)
      projects.zip(%w[open.txt secret.txt]) do |project, name|
        Repository::Subversion.create!(project: project, identifier: 'files', url: 'file:///nowhere')
        document = Xapian::Document.new
        document.data = "date=2026-01-02 03:04:05\nsample=crane\n" \
                        "url=/projects/#{project.identifier}/repository/files/entry/#{name}\n"
        document.add_term 'crane'
        database.add_document document
      end
      database.close
      with_settings(plugin_redmine_xapian: { 'enable' => '1', 'index_database' => dir }) { yield(*projects) }
    end
  end

  def files_on_the_page(login)
    session = open_session
    if login
      session.post '/login', params: { username: login, password: login == 'someone' ? 'foo' : login }
      session.assert_response :redirect
    end
    session.get '/search', params: { q: 'crane', repofiles: 1 }
    session.assert_response :success
    session.css_select('#search-results dt > a').map(&:text).sort
  end

  def files_in_the_api(login)
    headers = login ? { 'X-Redmine-API-Key' => User.find_by(login: login).api_key } : {}
    session = open_session
    session.get '/search.json', params: { q: 'crane', repofiles: 1 }, headers: headers
    session.assert_response :success
    ActiveSupport::JSON.decode(session.response.body)['results'].pluck('title').sort
  end

  # A file that is found by its name and by its content
  def with_indexed_file(&)
    Redmine::Search.cache_store.clear
    Issue.any_instance.stubs(:detail_access_granted?).returns(true)
    Attachment.create!(container: Issue.find(1), author: User.find(2), filename: 'zzreport.txt',
                       disk_filename: 'zzreport.txt', description: 'Own description')
    Dir.mktmpdir do |dir|
      database = Xapian::WritableDatabase.new(File.join(dir, 'english'), Xapian::DB_CREATE_OR_OPEN)
      document = Xapian::Document.new
      document.data = "url=/zzreport.txt\nsample=The report of the crane\ntype=text/plain\n"
      document.add_term 'zzreport'
      database.add_document document
      database.close
      with_settings(plugin_redmine_xapian: { 'enable' => '1', 'index_database' => dir }, &)
    end
  end

  def shown_text(params = {})
    get '/search', params: SEARCH.merge(params)
    assert_response :success
    assert_select '#search-results dt a', text: 'zzreport.txt', count: 1
    css_select('#search-results dd .description').text
  end
end

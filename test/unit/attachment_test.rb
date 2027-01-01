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

# Attachment unit test
class AttachmentTest < ActiveSupport::TestCase
  def setup
    @admin = User.active.where(admin: true).first
    @projects_to_search = Project.active.all
  end

  def test_truth
    assert_kind_of User, @admin
  end

  def test_attachment_search
    Attachment.search_result_ranks_and_ids(
      ['xyz'],
      @admin,
      @projects_to_search,
      { all_words: true,
        titles_only: '',
        offset: nil,
        before: false,
        user_stem_lang: '',
        user_stem_strategy: '' }
    )
    assert true
  end

  def test_attachments_of_issues_only_those_of_visible_issues
    user = User.generate!
    other = User.generate!
    project = Project.generate!
    User.add_to_project user, project, Role.generate!(permissions: [:view_issues], issues_visibility: 'own')
    mine = attach(Issue.generate!(project: project, author: other, assigned_to: user))
    attach Issue.generate!(project: project, author: other)
    assert_equal [mine.id], search_by_name(user)
    assert_equal 2, search_by_name(@admin).size
  end

  def test_content_hits_only_those_the_user_may_see
    open_details true
    member = User.generate!
    owner = User.generate!
    outsider = User.generate!
    other = User.generate!
    open_project = Project.generate!(is_public: true)
    closed_to_others = Project.generate!(is_public: false)
    archived = Project.generate!(is_public: true)
    [[member, 'default'], [owner, 'own']].each do |user, visibility|
      role = Role.generate!(permissions: [:view_issues], issues_visibility: visibility)
      [open_project, closed_to_others, archived].each { |project| User.add_to_project user, project, role }
    end
    Role.non_member.update! permissions: [:view_issues], issues_visibility: 'default'
    hits = {
      public: attach(Issue.generate!(project: open_project, author: other)),
      private: attach(Issue.generate!(project: open_project, author: other, is_private: true)),
      owned: attach(Issue.generate!(project: open_project, author: other, assigned_to: owner, is_private: true)),
      inside: attach(Issue.generate!(project: closed_to_others, author: other)),
      archived: attach(Issue.generate!(project: archived, author: other)),
      message: attach(Message.create!(board: Board.generate!(project: open_project), subject: 's', content: 'c',
                                      author: other))
    }
    archived.archive
    names = hits.to_h { |name, attachment| [attachment.id, name] }

    { @admin => %i[public private owned inside message], member => %i[public inside], owner => %i[owned],
      outsider => %i[public] }.each do |user, expected|
      assert_equal expected, content_hits(user, hits.values).map { |id| names[id] }, user.login
      in_project = content_hits(user, hits.values, closed_to_others)
      assert_equal expected & %i[inside], in_project.map { |id| names[id] }, user.login
    end
  end

  def test_file_found_by_name_and_by_content_once
    project = Project.generate!
    both = attach(Issue.generate!(project: project))
    by_content = attach(Issue.generate!(project: project))
    by_content.update! filename: 'other.txt'
    # The second hit on the same file: the index of another language
    hits = [both, by_content, both].map { |attachment| [attachment.reload.created_on, attachment.id] }
    RedmineXapian::XapianSearchService.stubs(:search).returns(hits)
    found = Attachment.search_result_ranks_and_ids(['zzreport'], @admin, nil, { all_words: true })
    assert_equal [both.id, by_content.id], found.map(&:last).sort
    assert_equal both.created_on.to_i, found.to_h(&:reverse)[both.id]
  end

  # As redmine_view_issue_description does
  def test_content_hits_follow_a_plugin_that_shows_more_or_less
    open_details true
    user = User.generate!
    project = Project.generate!
    User.add_to_project user, project, Role.generate!(permissions: [:view_issues], issues_visibility: 'own')
    seen = Issue.generate!(project: project, author: user)
    unseen = Issue.generate!(project: project, author: @admin)
    hits = [seen, unseen].map { |issue| attach(issue) }
    assert_equal [hits[0].id], content_hits(user, hits)

    Issue.any_instance.stubs(:visible?).returns(true)
    assert_equal hits.map(&:id), content_hits(user, hits)

    open_details false
    assert_empty content_hits(user, hits)
  end

  def test_content_hits_need_view_issues_in_the_project
    user = User.generate!
    project = Project.generate!(is_public: false)
    User.add_to_project user, project, Role.generate!(permissions: [])
    hit = attach(Issue.generate!(project: project, author: @admin))
    open_details true
    Issue.stubs(:visible).returns(Issue.joins(:project))
    Issue.any_instance.stubs(:visible?).returns(true)
    assert_empty content_hits(user, [hit])
  end

  def test_content_hits_cost_the_same_queries_for_two_issues_as_for_eight
    user = User.generate!
    project = Project.generate!
    User.add_to_project user, project, Role.generate!(permissions: [:view_issues], issues_visibility: 'own')
    hits = Array.new(8) { attach(Issue.generate!(project: project, author: User.generate!)) }
    content_hits(user, hits) # what a plugin remembers of the user is read here
    counts = [hits.first(2), hits].map do |list|
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:cached] || payload[:name] == 'SCHEMA' }
      searcher = User.find(user.id)
      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { assert_empty content_hits(searcher, list) }
      count
    end
    assert_equal counts.first, counts.last
  end

  def test_content_hits_in_more_projects_cost_an_administrator_the_same_queries
    hits = Array.new(8) { attach(wiki_page_of_a_new_project) }
    content_hits(@admin, hits)
    counts = [hits.first(2), hits].map do |list|
      count_queries { assert_equal list.map(&:id), content_hits(User.find(@admin.id), list) }
    end
    assert_equal counts.first, counts.last
  end

  def test_results_in_more_projects_cost_an_administrator_the_same_queries
    open_details true
    User.current = @admin
    [-> { Issue.generate!(project: Project.generate!) }, -> { wiki_page_of_a_new_project }].each do |container|
      ids = Array.new(8) { attach(container.call).id }
      Redmine::Search.cache_store.write RedmineXapian::XapianSearchService.hits_key(@admin, ['x'], {}), ids
      ids.each { |id| Redmine::Search.cache_store.write "Attachment-#{@admin.id}-#{id}", "text #{id}" }
      counts = [ids.first(2), ids].map do |some|
        results = Attachment.where(id: some).order(:id).to_a
        queries = count_queries { Attachment.load_xapian_samples(results, ['x'], {}) }
        assert_equal(some.map { |id| "text #{id}" }, results.map(&:event_description))
        queries + count_queries { results.each(&:project) }
      end
      assert_equal counts.first, counts.last
    end
  end

  private

  def wiki_page_of_a_new_project
    project = Project.generate!
    wiki = project.wiki || Wiki.create!(project: project, start_page: 'Start')
    WikiPage.create!(wiki: wiki, title: 'Start')
  end

  def count_queries(&)
    count = 0
    counter = ->(*, payload) { count += 1 unless payload[:cached] || payload[:name] == 'SCHEMA' }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &)
    count
  end

  # The answer of redmine_view_issue_description, whether it is installed or not
  def open_details(granted)
    Issue.any_instance.stubs(:detail_access_granted?).returns(granted)
  end

  def attach(container)
    name = "zzreport-#{SecureRandom.hex(4)}.txt"
    Attachment.create!(container: container, author: @admin, filename: name, disk_filename: name)
  end

  def search_by_name(user)
    Attachment.search_result_ranks_and_ids(['zzreport'], user, nil, { all_words: true, titles_only: true }).map(&:last)
  end

  # The ids of the attachments left of what the Xapian index returns
  def content_hits(user, attachments, project = nil)
    data = RedmineXapian::SearchData.new(Attachment, ['x'], project, {}, user, 'Attachment')
    found = attachments.map { |attachment| { url: attachment.disk_filename, sample: 'text' } }
    RedmineXapian::XapianSearchService.send(:process_attachments, data, found).map(&:id).sort
  end
end

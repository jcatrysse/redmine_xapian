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

# Repository module
class Repofile
  include RedmineXapian
  include ActiveModel::Model
  include ActiveRecord::Reflection
  include Redmine::Acts::Searchable

  acts_as_searchable columns: %w[filename description], permission: :browse_repository, date_column: :created_on,
                     project_key: :project_id

  attr_accessor :id, :description, :created_on, :project_id, :filename, :repository_id, :url, :revision
  attr_writer :project, :repository

  def event_title
    filename.force_encoding 'UTF-8'
  end

  def event_datetime
    created_on
  end

  def event_url(_options = {})
    url.force_encoding 'UTF-8'
  end

  def event_description
    description.force_encoding 'UTF-8'
  end

  def event_type
    repo_type
  end

  def repo_type
    repository.type.split('::')[1].downcase
  end

  def project
    return @project if defined?(@project)

    @project = Project.find_by(id: project_id)
  end

  def repository
    return @repository if defined?(@repository)

    @repository = Repository.find_by(id: repository_id)
  end

  def identifier
    revision.to_s
  end

  def format_identifier
    identifier
  end

  def self.search_result_ranks_and_ids(tokens, user = User.current, projects = nil, options = {})
    r = search tokens, user, projects, options
    r.map { |x| [x[0].to_i, x[1]] }
  end

  def self.search_results_from_ids(ids)
    results = []
    found = ids.index_with { |id| Redmine::Search.cache_store.fetch "Repofile-#{User.current.id}-#{id}" }
    found.select! { |_, attributes| attributes.is_a?(Hash) }
    projects = Project.where(id: found.values.pluck(:project_id)).preload(:enabled_modules).index_by(&:id)
    repositories = Repository.where(id: found.values.pluck(:repository_id)).index_by(&:id)
    found.each do |id, attributes|
      repofile = Repofile.new
      repofile.id = id
      repofile.filename = attributes[:filename]
      repofile.created_on = attributes[:created_on].to_datetime
      repofile.project_id = attributes[:project_id]
      repofile.description = attributes[:description]
      repofile.repository_id = attributes[:repository_id]
      repofile.url = attributes[:url]
      repofile.revision = attributes[:revision]
      repofile.project = projects[repofile.project_id]
      repofile.repository = repositories[repofile.repository_id]
      results << repofile if repofile.repository && User.current.allowed_to?(:browse_repository, repofile.project)
    end
    results
  end

  class << self
    private

    def search(tokens, user, projects, options)
      Rails.logger.debug 'Repository::search'
      search_data = RedmineXapian::SearchData.new self, tokens, projects, options, user, name
      search_results = []
      unless options[:titles_only]
        Rails.logger.debug { "Call xapian search service for #{name.inspect}" }
        xapian_results = RedmineXapian::XapianSearchService.search search_data
        search_results.concat xapian_results if xapian_results.present?
        Rails.logger.debug { "Call xapian search service for  #{name.inspect} completed" }
      end
      search_results
    end
  end
end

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

require 'uri'
require 'xapian'

# Redmine Xapian module
module RedmineXapian
  include ContainerTypeHelper

  # Xapian search
  module XapianSearch
    def xapian_search(search_data)
      Rails.logger.debug 'XapianSearch::xapian_search'
      xpattachments = []
      # All languages search the same index of repository files
      repo_urls = Set.new
      # The project and the repository of the files, by their identifiers in the address
      repositories = {}
      return nil unless RedmineXapian.enable?

      stemming_langs = search_data.options[:params][:xapian_stem_langs].presence || ['english']
      Rails.logger.debug { "Global settings dump #{Setting.plugin_redmine_xapian.inspect}" }
      stemming_langs.each do |stemming_lang|
        Rails.logger.debug { "stemming_lang: #{stemming_lang}" }
        stemming_strategy = RedmineXapian.stemming_strategy
        Rails.logger.debug { "stemming_strategy: #{stemming_strategy}" }
        databasepath = get_database_path(search_data.element, stemming_lang)
        Rails.logger.debug { "databasepath: #{databasepath}" }

        begin
          database = Xapian::Database.new(databasepath)
        rescue StandardError => e
          Rails.logger.error "Can't open Xapian database #{databasepath} - #{e.inspect}"
          next
        end

        # Start an enquire session.
        enquire = Xapian::Enquire.new(database)

        query_string = search_data.tokens.join(' ')
        # Parse the query string to produce a Xapian::Query object.
        qp = Xapian::QueryParser.new
        stemmer = Xapian::Stem.new(stemming_lang)
        qp.stemmer = stemmer
        qp.database = database
        case stemming_strategy
        when 'STEM_NONE'
          qp.stemming_strategy = Xapian::QueryParser::STEM_NONE
        when 'STEM_SOME'
          qp.stemming_strategy = Xapian::QueryParser::STEM_SOME
        when 'STEM_ALL'
          qp.stemming_strategy = Xapian::QueryParser::STEM_ALL
        end
        qp.default_op = search_data.options[:all_words] ? Xapian::Query::OP_AND : Xapian::Query::OP_OR
        flags = Xapian::QueryParser::FLAG_WILDCARD
        flags |= Xapian::QueryParser::FLAG_CJK_NGRAM if RedmineXapian.enable_cjk_ngrams?
        query = build_query(qp, search_data.tokens, flags, qp.default_op)
        Rails.logger.debug { "query_string is: #{query_string}" }
        Rails.logger.debug { "Parsed query is: #{query.description}" }

        # Find the top 100 results for the query.
        enquire.query = query
        matchset = enquire.mset(0, 1000)

        return nil if matchset.nil?

        # Display the results.
        Rails.logger.debug { "Matches 1-#{matchset.size} records:" }
        Rails.logger.debug { "Searching for #{search_data.element == 'Repofile' ? 'repofiles' : 'attachments'}" }
        attachment_hits = []
        matchset.matches.each do |m|
          case search_data.element
          when 'Repofile'
            if m.document.data =~ /^date=(.+)\W+sample=(.+)\W+url=(.+)\W/
              dochash = {
                date: Regexp.last_match(1),
                sample: Regexp.last_match(2),
                url: URI::DEFAULT_PARSER.unescape(Regexp.last_match(3))
              }
              next unless repo_urls.add?(dochash[:url])

              repo_file = process_repo_file(search_data.projects, dochash, search_data.user, repositories)
              xpattachments << repo_file if repo_file
            else
              Rails.logger.error "Wrong format of document data: #{m.document.data}"
            end
          when 'Attachment'
            if m.document.data =~ /^url=(.+)\W+sample=(.+)\W+(author|type|caption|modtime|size)=/
              dochash = {
                url: URI::DEFAULT_PARSER.unescape(Regexp.last_match(1)),
                sample: Regexp.last_match(2)
              }
              attachment_hits << dochash
            else
              Rails.logger.error "Wrong format of document data: #{m.document.data}"
            end
          end
        end
        xpattachments.concat process_attachments(search_data, attachment_hits) if attachment_hits.any?
      end
      if search_data.element == 'Attachment'
        Redmine::Search.cache_store.write hits_key(search_data.user, search_data.tokens, search_data.options),
                                          xpattachments.map(&:id), expires_in: 1.day
      end
      Rails.logger.debug 'Xapian searched'
      xpattachments.map { |a| [a.created_on, a.id] }
    end

    # Where the ids of the attachments a search found by content are kept
    def hits_key(user, tokens, options)
      search = [tokens, options.values_at(:all_words, :titles_only, :open_issues),
                (options[:params] || {}).values_at(:id, :scope, :xapian_stem_langs)]
      "AttachmentHits-#{user.id}-#{Digest::SHA256.hexdigest(search.to_json)}"
    end

    # Plugins such as redmine_view_issue_description let some users see an issue in lists but not
    # open its details (description, notes, attachments). The search must not show them the
    # attachment's name or a sample of its text either.
    def issue_details_visible?(issue, user)
      return true unless issue.respond_to?(:detail_access_granted?)

      issue.detail_access_granted?(user)
    end

    # What the files hang on, and what the permissions and the list of results read of its project
    def preload_containers(attachments)
      project = { project: :enabled_modules }
      associations = { container: [:enabled_modules, project, { wiki: project }, { board: project }] }
      ActiveRecord::Associations::Preloader.new(records: attachments, associations: associations).call
    end

    private

    # Each word matches its stemmed form (e.g. "calibrate" also finds "calibration") OR any word
    # starting with it ("calib" finds "calibration"). Appending "*" to every word, as before,
    # turned all words into wildcards, and Xapian does not stem wildcards, so word forms were not
    # found. A word the user ends with "*" stays a pure wildcard.
    def build_query(query_parser, tokens, flags, default_op)
      subqueries = tokens.map do |token|
        if token.end_with?('*')
          query_parser.parse_query(token, flags)
        else
          Xapian::Query.new(Xapian::Query::OP_OR,
                            [query_parser.parse_query(token, flags), query_parser.parse_query("#{token}*", flags)])
        end
      end
      subqueries.one? ? subqueries.first : Xapian::Query.new(default_op, subqueries)
    end

    # Turns the Xapian hits into the attachments the user may see. Everything is loaded in batches
    # (attachments, their issues and projects). Issue.visible decides on all the issues at once, as
    # for the issue list and the search in issues. An issue it does not return is asked itself: a
    # plugin may let a user open an issue the lists leave out. The other permissions are checked
    # once per project.
    def process_attachments(search_data, dochashes)
      user = search_data.user
      names = dochashes.flat_map { |dochash| dochash[:url].split('/') }.uniq
      attachments = Attachment.where(disk_filename: names).to_a
      return [] if attachments.empty?

      samples = {}
      dochashes.each { |dochash| dochash[:url].split('/').each { |name| samples[name] ||= dochash[:sample] } }
      issue_ids = attachments.select { |a| a.container_type == 'Issue' }.map(&:container_id)
      issue_scope = Issue.where(id: issue_ids).preload(:status, project: :enabled_modules)
      issue_scope = issue_scope.open if search_data.options[:open_issues]
      issues = issue_scope.index_by(&:id)
      visible_ids = Issue.visible(user).where(Project.allowed_to_condition(user, :view_issues))
                         .where("#{Issue.table_name}.id IN (?)", issues.keys).ids.to_set
      ActiveRecord::Associations::Preloader.new(records: issues.except(*visible_ids).values,
                                                associations: %i[author assigned_to]).call
      preload_containers(attachments.reject { |a| a.container_type == 'Issue' })
      project_ids = search_data.projects&.collect(&:id)
      container_allowed = {}
      issue_allowed = {}
      permissions = Hash.new { |known, type| known[type] = ContainerTypeHelper.to_permission(type) }
      result = []
      attachments.each do |attachment|
        if attachment.container_type == 'Issue'
          issue = issues[attachment.container_id]
          next unless issue
        end
        container = issue || attachment.container
        next unless container

        project = container.try(:project)
        container_type = attachment[:container_type]
        permission = permissions[container_type]
        allowed = issue && visible_ids.include?(issue.id)
        unless allowed
          key = [permission, project&.id]
          container_allowed[key] = user.allowed_to?(permission, project) unless container_allowed.key?(key)
          allowed = container_allowed[key]
        end
        if allowed && container_type == 'Issue'
          unless issue_allowed.key?(issue.id)
            visible = visible_ids.include?(issue.id) || issue.visible?(user)
            issue_allowed[issue.id] = visible && issue_details_visible?(issue, user)
          end
          allowed = issue_allowed[issue.id]
        end
        unless allowed && (project_ids.blank? || (project && project_ids.include?(project.id)))
          Rails.logger.warn 'User without permissions'
          next
        end

        sample = samples[attachment.disk_filename]
        if sample
          Redmine::Search.cache_store.write(
            "Attachment-#{user.id}-#{attachment.id}", sample.encode('UTF-8', invalid: :replace, undef: :replace),
            expires_in: 1.day
          )
        end
        result << attachment
      end
      result
    end

    def process_repo_file(projects, dochash, user, repositories)
      Rails.logger.debug { "Repository file: #{dochash[:url]}" }
      Rails.logger.debug { "Repository date: #{dochash[:date]}" }
      Rails.logger.debug { "Repository sample field: #{dochash[:sample]}" }
      repository_attachment = nil
      rur = Redmine::Utils.relative_url_root
      regexp = %r{
        ^#{rur}/projects/(.+)/repository/(?:revisions/(.*)/|([a-z0-9_-]*)/)?(?:revisions/(.*))?/?entry/
        (?:(?:branches|tags)/(.+?)/)?(.+?)(?:\?rev=(.*))?$
      }x
      if dochash[:url] =~ regexp
        repo_project_identifier = Regexp.last_match(1)
        Rails.logger.debug { "Project identifier: #{repo_project_identifier}" }
        repo_identifier = Regexp.last_match(3)
        Rails.logger.debug { "Repository identifier: #{repo_identifier}" }
        repo_filename = Regexp.last_match(6)
        Rails.logger.debug { "Repository file: #{repo_filename}" }
        repo_revision = (Regexp.last_match(2) || '') +
                        (Regexp.last_match(4) || '') +
                        (Regexp.last_match(5) || '') +
                        (Regexp.last_match(7) || '')
        Rails.logger.debug { "Repository revision: #{repo_revision}" }
        project, repository = repositories[[repo_project_identifier, repo_identifier]] ||=
          find_repository(repo_project_identifier, repo_identifier)
        if project
          if repository
            Rails.logger.debug { "Repository found #{repository.identifier}" }
            projects = [] << projects if projects.is_a?(Project)
            project_ids = projects.collect(&:id) if projects
            if user.allowed_to?(:browse_repository, repository.project)
              if project_ids.blank? || project_ids.include?(project.id)
                repository_attachment = Repofile.new
                repository_attachment.filename = repo_filename
                begin
                  repository_attachment.created_on = dochash[:date].to_datetime
                rescue StandardError => e
                  Rails.logger.error e.message
                  repository_attachment.created_on = Time.zone.at(0)
                end
                repository_attachment.project_id = project.id
                if dochash[:sample]
                  repository_attachment.description = if dochash[:sample].encoding.to_s == 'UTF-8'
                                                        dochash[:sample]
                                                      else
                                                        dochash[:sample].force_encoding('UTF-8')
                                                      end
                end
                repository_attachment.repository_id = repository.id
                # The same file has the same id in every search
                repository_attachment.id = Digest::SHA256.hexdigest(dochash[:url])[0, 13].hex
                repository_attachment.url = dochash[:url]
                repository_attachment.revision = repo_revision
                h = { filename: repository_attachment.filename, created_on: repository_attachment.created_on.to_s,
                      project_id: repository_attachment.project_id, description: repository_attachment.description,
                      repository_id: repository_attachment.repository_id, url: repository_attachment.url,
                      revision: repository_attachment.revision }
                Redmine::Search.cache_store.write "Repofile-#{user.id}-#{repository_attachment.id}", h,
                                                  expires_in: 1.day
              else
                Rails.logger.warn 'No projects to search in'
              end
            else
              Rails.logger.warn 'User without :browse_repository permissions'
            end
          else
            Rails.logger.error 'Repository not found'
          end
        else
          Rails.logger.error "Project #{repo_project_identifier} not found"
        end
      else
        Rails.logger.error 'Wrong format of the URL'
      end
      repository_attachment
    end

    # The project and its repository, or nil for the one that is not there
    def find_repository(project_identifier, identifier)
      project = Project.where(identifier: project_identifier).first
      return [nil, nil] unless project

      repository = if identifier == ''
                     Repository.where(project_id: project.id).first
                   else
                     Repository.where(project_id: project.id, identifier: identifier)
                               .or(Repository.where(project_id: project.id, id: identifier))
                               .first
                   end
      [project, repository]
    end

    def get_database_path(xapian_file, stemming_lang)
      if xapian_file == 'Repofile'
        File.join RedmineXapian.index_database, 'repodb'
      else
        File.join RedmineXapian.index_database, stemming_lang
      end
    end
  end
end

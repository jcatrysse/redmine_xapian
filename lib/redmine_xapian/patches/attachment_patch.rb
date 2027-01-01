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

module RedmineXapian
  module Patches
    # Attachment module patch
    module AttachmentPatch
      def self.included(base)
        base.class_eval do
          Attachment.acts_as_searchable(
            columns: ["#{Attachment.table_name}.filename", "#{Attachment.table_name}.description"],
            project_key: 'project_id',
            date_column: 'created_on'
          )
        end
      end

      def self.prepended(base)
        base.send(:prepend, EventMethods)
        class << base
          prepend SearchMethods
        end
      end

      # Event methods module
      module EventMethods
        attr_accessor :xapian_sample

        def event_description
          xapian_sample || description
        end
      end

      # Search methods module
      module SearchMethods
        def search_result_ranks_and_ids(tokens, user = User.current, projects = nil, options = {})
          r = search(tokens, user, projects, options)
          # A file can match by name and by content, and in the index of more than one language
          r.map { |x| [x[0].to_i, x[1]] }.uniq(&:last)
        end

        # Gives the files this search found by content the text the index keeps of them
        def load_xapian_samples(results, tokens, options)
          hits = Redmine::Search.cache_store.read(XapianSearchService.hits_key(User.current, tokens, options)) || []
          attachments = results.grep(self)
          XapianSearchService.preload_containers(attachments)
          attachments.each do |attachment|
            next unless hits.include?(attachment.id) && attachment.visible? &&
                        XapianSearchService.issue_details_visible?(attachment.container, User.current)

            attachment.xapian_sample = Redmine::Search.cache_store.read("Attachment-#{User.current.id}-#{attachment.id}")
          end
        end

        private

        def search(tokens, user, projects = nil, options = {})
          Rails.logger.debug 'Attachment::search'
          search_data = SearchData.new(self, tokens, projects, options, user, name)
          search_results = search_for_issues_attachments(user, search_data)
          search_results.concat search_for_message_attachments(user, search_data)
          search_results.concat search_for_wiki_page_attachments(user, search_data)
          search_results.concat search_for_project_files(user, search_data)
          unless options[:titles_only]
            Rails.logger.debug { "Call xapian search service for #{name}" }
            xapian_results = XapianSearchService.search(search_data)
            search_results.concat(xapian_results) if xapian_results.present?
            Rails.logger.debug { "Call xapian search service for #{name} completed" }
          end
          search_results
        end

        def search_for_issues_attachments(user, search_data)
          results = []
          sql = %(
            #{Attachment.table_name}.container_type = 'Issue' AND
            #{Project.table_name}.status = ? AND
            #{Project.allowed_to_condition(user, :view_issues)} AND
            (#{Issue.visible_condition(user)})
          )
          sql << " AND #{search_data.project_conditions}" if search_data.project_conditions
          Attachment.joins("JOIN #{Issue.table_name} ON #{Attachment.table_name}.container_id = #{Issue.table_name}.id")
                    .joins("JOIN #{Project.table_name} ON #{Issue.table_name}.project_id = #{Project.table_name}.id")
                    .where(sql, Project::STATUS_ACTIVE).scoping do
                      where(tokens_condition(search_data)).scoping do
                        results = where(search_data.limit_options).distinct.pluck(searchable_options[:date_column], :id)
                      end
                    end
          results
        end

        def search_for_message_attachments(user, search_data)
          results = []
          sql = %(
            #{Attachment.table_name}.container_type = 'Message' AND
            #{Project.table_name}.status = ? AND
            #{Project.allowed_to_condition(user, :view_messages)}
          )
          sql << " AND #{search_data.project_conditions}" if search_data.project_conditions
          Attachment
            .joins("JOIN #{Message.table_name} ON #{Attachment.table_name}.container_id = #{Message.table_name}.id")
            .joins("JOIN #{Board.table_name} ON #{Board.table_name}.id = #{Message.table_name}.board_id")
            .joins("JOIN #{Project.table_name} ON #{Board.table_name}.project_id = #{Project.table_name}.id")
            .where(sql, Project::STATUS_ACTIVE).scoping do
              where(tokens_condition(search_data)).scoping do
                results = where(search_data.limit_options).distinct.pluck(searchable_options[:date_column], :id)
              end
            end
          results
        end

        def search_for_wiki_page_attachments(user, search_data)
          results = []
          sql = %(
            #{Attachment.table_name}.container_type = 'WikiPage' AND
            #{Project.table_name}.status = ? AND
            #{Project.allowed_to_condition(user, :view_wiki_pages)}
          )
          sql << " AND #{search_data.project_conditions}" if search_data.project_conditions
          Attachment
            .joins("JOIN #{WikiPage.table_name} ON #{Attachment.table_name}.container_id = #{WikiPage.table_name}.id")
            .joins("JOIN #{Wiki.table_name} ON #{Wiki.table_name}.id = #{WikiPage.table_name}.wiki_id")
            .joins("JOIN #{Project.table_name} ON #{Wiki.table_name}.project_id = #{Project.table_name}.id")
            .where(sql, Project::STATUS_ACTIVE).scoping do
              where(tokens_condition(search_data)).scoping do
                results = where(search_data.limit_options).distinct.pluck(searchable_options[:date_column], :id)
              end
            end
          results
        end

        def search_for_project_files(user, search_data)
          results = []
          sql = %(
            container_type = 'Project' AND
            #{Project.table_name}.status = ? AND
            #{Project.allowed_to_condition(user, :view_files)}
          )
          sql << " AND #{search_data.project_conditions}" if search_data.project_conditions
          Attachment.joins("JOIN #{Project.table_name} ON #{Project.table_name}.id = container_id")
                    .where(sql, Project::STATUS_ACTIVE).scoping do
                      where(tokens_condition(search_data)).scoping do
                        results = where(search_data.limit_options).distinct.pluck(searchable_options[:date_column], :id)
                      end
                    end
          results
        end

        def search_options(search_data, search_joins_query)
          search_data.find_options.merge joins: search_joins_query
        end

        def tokens_condition(search_data)
          options = search_data.options
          columns = search_data.columns
          tokens = search_data.tokens
          columns = columns[0..0] if options[:titles_only]
          token_clauses = columns.collect { |column| "(LOWER(#{column}) LIKE ?)" }
          sql = (["(#{token_clauses.join(' OR ')})"] * tokens.size).join(options[:all_words] ? ' AND ' : ' OR ')
          [sql, * (tokens.collect { |w| "%#{w.downcase}%" } * token_clauses.size).sort]
        end
      end
    end
  end
end

Attachment.include RedmineXapian::Patches::AttachmentPatch
Attachment.prepend RedmineXapian::Patches::AttachmentPatch

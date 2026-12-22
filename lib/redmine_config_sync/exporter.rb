# frozen_string_literal: true

require 'json'

module RedmineConfigSync
  class Exporter
    SCHEMA_VERSION = 1
    ALL_SECTIONS = %w[
      enumerations
      issue_statuses
      trackers
      roles
      groups
      custom_fields
      workflows
    ].freeze

    def initialize(sections: nil)
      requested = Array(sections).map(&:to_s)
      @sections = requested.empty? ? ALL_SECTIONS : (ALL_SECTIONS & requested)
    end

    def export
      payload = {
        'schema_version' => SCHEMA_VERSION,
        'exported_at' => Time.now.utc.iso8601,
        'source_redmine_version' => Redmine::VERSION.to_s,
        'source_ruby_version' => RUBY_VERSION,
        'sections' => @sections
      }

      payload['enumerations'] = export_enumerations if include_section?('enumerations')
      payload['issue_statuses'] = export_issue_statuses if include_section?('issue_statuses')
      payload['trackers'] = export_trackers if include_section?('trackers')
      payload['roles'] = export_roles if include_section?('roles')
      payload['groups'] = export_groups if include_section?('groups')
      payload['custom_fields'] = export_custom_fields if include_section?('custom_fields')
      payload['workflows'] = export_workflows if include_section?('workflows')

      payload
    end

    private

    def include_section?(name)
      @sections.include?(name)
    end

    def export_enumerations
      {
        'issue_priorities' => serialize_enum_scope(IssuePriority.order(:position, :id)),
        'time_entry_activities' => serialize_enum_scope(TimeEntryActivity.where(project_id: nil).order(:position, :id)),
        'document_categories' => serialize_enum_scope(DocumentCategory.order(:position, :id))
      }
    end

    def serialize_enum_scope(scope)
      scope.map do |item|
        {
          'name' => item.name,
          'position' => item.position,
          'is_default' => !!item.is_default,
          'active' => !!item.active
        }
      end
    end

    def export_issue_statuses
      IssueStatus.order(:position, :id).map do |st|
        row = {
          'name' => st.name,
          'is_closed' => !!st.is_closed,
          'position' => st.position
        }
        if st.respond_to?(:default_done_ratio)
          row['default_done_ratio'] = st.default_done_ratio
        end
        row
      end
    end

    def export_trackers
      Tracker.includes(:default_status).order(:position, :id).map do |tr|
        row = {
          'name' => tr.name,
          'position' => tr.position,
          'default_status_name' => tr.default_status&.name
        }
        row['description'] = tr.description if tr.respond_to?(:description)
        row['core_fields'] = Array(tr.core_fields).map(&:to_s) if tr.respond_to?(:core_fields)
        row
      end
    end

    def export_roles
      Role.where(builtin: 0).order(:position, :id).map do |role|
        row = {
          'name' => role.name,
          'position' => role.position,
          'assignable' => !!role.assignable,
          'issues_visibility' => role.issues_visibility,
          'users_visibility' => role.users_visibility,
          'time_entries_visibility' => role.time_entries_visibility,
          'permissions' => Array(role.permissions).map(&:to_s).uniq
        }
        if role.respond_to?(:all_roles_managed)
          row['all_roles_managed'] = !!role.all_roles_managed
        end
        if role.respond_to?(:managed_roles)
          row['managed_role_names'] = role.managed_roles.map(&:name)
        end
        row
      end
    end

    def export_groups
      Group.where(type: 'Group').order(:id).map do |grp|
        { 'name' => grp.lastname }
      end
    end

    def export_custom_fields
      CustomField.order(:type, :position, :id).map do |cf|
        row = {
          'type' => cf.type,
          'name' => cf.name,
          'field_format' => cf.field_format,
          'possible_values' => cf.possible_values.is_a?(Array) ? cf.possible_values : nil,
          'regexp' => cf.regexp,
          'min_length' => cf.min_length,
          'max_length' => cf.max_length,
          'is_required' => !!cf.is_required,
          'is_for_all' => !!cf.is_for_all,
          'is_filter' => !!cf.is_filter,
          'position' => cf.position,
          'searchable' => !!cf.searchable,
          'default_value' => cf.default_value,
          'editable' => !!cf.editable,
          'visible' => !!cf.visible,
          'multiple' => !!cf.multiple,
          'description' => cf.respond_to?(:description) ? cf.description : nil,
          'format_store' => stringify_hash(cf.format_store)
        }

        if cf.respond_to?(:trackers)
          row['tracker_names'] = cf.trackers.order(:position, :id).map(&:name)
        end

        if cf.respond_to?(:roles)
          row['role_names'] = cf.roles.where(builtin: 0).map(&:name)
        end

        if cf.field_format == 'enumeration' && cf.respond_to?(:enumerations)
          row['enumerations'] = cf.enumerations.order(:position, :id).map do |en|
            {
              'name' => en.name,
              'active' => !!en.active,
              'position' => en.position
            }
          end
        end

        row
      end
    end

    def export_workflows
      roles_by_id = Role.where(builtin: 0).pluck(:id, :name).to_h
      trackers_by_id = Tracker.pluck(:id, :name).to_h
      statuses_by_id = IssueStatus.pluck(:id, :name).to_h
      cfs_by_id = IssueCustomField.pluck(:id, :name).to_h

      transitions = WorkflowTransition.order(:role_id, :tracker_id, :old_status_id, :new_status_id).filter_map do |wf|
        role_name = roles_by_id[wf.role_id]
        tracker_name = trackers_by_id[wf.tracker_id]
        new_status_name = statuses_by_id[wf.new_status_id]
        next unless role_name && tracker_name && new_status_name

        old_status_name = wf.old_status_id.to_i.zero? ? nil : statuses_by_id[wf.old_status_id]
        next if wf.old_status_id.to_i > 0 && old_status_name.nil?

        {
          'role_name' => role_name,
          'tracker_name' => tracker_name,
          'old_status_name' => old_status_name,
          'new_status_name' => new_status_name,
          'author' => !!wf.author,
          'assignee' => !!wf.assignee
        }
      end

      permissions = WorkflowPermission.order(:role_id, :tracker_id, :old_status_id, :field_name).filter_map do |wp|
        role_name = roles_by_id[wp.role_id]
        tracker_name = trackers_by_id[wp.tracker_id]
        old_status_name = wp.old_status_id.to_i.zero? ? nil : statuses_by_id[wp.old_status_id]
        next unless role_name && tracker_name
        next if wp.old_status_id.to_i > 0 && old_status_name.nil?

        entry = {
          'role_name' => role_name,
          'tracker_name' => tracker_name,
          'old_status_name' => old_status_name,
          'rule' => wp.rule
        }

        if wp.field_name.to_s.match?(/\A\d+\z/)
          cf_name = cfs_by_id[wp.field_name.to_i]
          next unless cf_name

          entry['custom_field_name'] = cf_name
        else
          entry['field_name'] = wp.field_name
        end

        entry
      end

      {
        'transitions' => transitions,
        'permissions' => permissions
      }
    end

    def stringify_hash(obj)
      return {} unless obj.is_a?(Hash)

      obj.each_with_object({}) do |(k, v), acc|
        acc[k.to_s] = v.is_a?(Hash) ? stringify_hash(v) : v
      end
    end
  end
end

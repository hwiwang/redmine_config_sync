# frozen_string_literal: true

module RedmineConfigSync
  class Importer
    ALLOWED_CF_CLASSES = {
      'IssueCustomField' => IssueCustomField,
      'ProjectCustomField' => ProjectCustomField,
      'UserCustomField' => UserCustomField,
      'VersionCustomField' => VersionCustomField,
      'TimeEntryCustomField' => TimeEntryCustomField,
      'GroupCustomField' => GroupCustomField,
      'DocumentCustomField' => DocumentCustomField
    }.freeze

    CF_TYPE_ALIASES = {
      'issue' => 'IssueCustomField',
      'project' => 'ProjectCustomField',
      'user' => 'UserCustomField',
      'version' => 'VersionCustomField',
      'time_entry' => 'TimeEntryCustomField',
      'group' => 'GroupCustomField',
      'document' => 'DocumentCustomField'
    }.freeze

    def initialize(primary_data, overlay_data: nil, options: {})
      @primary = primary_data || {}
      @overlay = nil
      @options = options || {}
      requested = Array(@options[:sections]).map(&:to_s)
      @sections = requested.empty? ? Exporter::ALL_SECTIONS : (Exporter::ALL_SECTIONS & requested)
      @dry_run = !!@options[:dry_run]
      @deactivate_unlisted_enum = !!@options[:deactivate_unlisted_enumerations]
      @replace_possible_values = !!@options[:replace_possible_values]
      @replace_scoped_workflows = @options.key?(:replace_scoped_workflows) ? !!@options[:replace_scoped_workflows] : true

      @stats = Hash.new { |h, k| h[k] = { created: 0, updated: 0, skipped: 0, deactivated: 0 } }
      @warnings = []
      @id_map = {
        custom_fields: {},
        trackers: {},
        roles: {},
        issue_statuses: {},
        groups: {}
      }
    end

    def import
      merged = @primary.is_a?(Hash) ? @primary : {}

      ActiveRecord::Base.transaction do
        import_enumerations(merged['enumerations']) if run_section?('enumerations', merged)
        import_issue_statuses(merged['issue_statuses']) if run_section?('issue_statuses', merged)
        import_trackers(merged['trackers']) if run_section?('trackers', merged)
        import_roles(merged['roles']) if run_section?('roles', merged)
        import_groups(merged['groups']) if run_section?('groups', merged)
        import_custom_fields(merged['custom_fields']) if run_section?('custom_fields', merged)
        import_workflows(merged['workflows']) if run_section?('workflows', merged)

        raise ActiveRecord::Rollback if @dry_run
      end

      {
        dry_run: @dry_run,
        source_redmine_version: @primary['source_redmine_version'] || 'unknown',
        target_redmine_version: Redmine::VERSION.to_s,
        stats: @stats,
        warnings: @warnings.uniq,
        id_map: @id_map
      }
    end

    private

    def run_section?(name, merged)
      @sections.include?(name) && merged.key?(name) && !merged[name].nil?
    end

    def merge_payloads(base, overlay)
      return base unless overlay.is_a?(Hash) && !overlay.empty?

      result = Marshal.load(Marshal.dump(base))

      %w[issue_statuses trackers roles groups].each do |sec|
        next unless overlay.key?(sec)

        if overlay[sec].is_a?(Hash)
          result[sec] = merge_named_list(result[sec], overlay[sec])
        elsif overlay[sec].is_a?(Array)
          result[sec] = overlay[sec]
        end
      end

      if overlay['enumerations'].is_a?(Hash)
        result['enumerations'] ||= {}
        overlay['enumerations'].each do |k, v|
          result['enumerations'][k] = v if v.is_a?(Array)
        end
      end

      if overlay['custom_fields'].is_a?(Hash)
        cf_map = {}
        Array(result['custom_fields']).each do |cf|
          cf_map[cf_natural_key(cf)] = cf
        end
        Array(overlay.dig('custom_fields', 'remove_keys')).each do |k|
          cf_map.delete(cf_natural_key(k))
        end
        Array(overlay.dig('custom_fields', 'upsert')).each do |cf|
          key = cf_natural_key(cf)
          cf_map[key] = (cf_map[key] || {}).merge(cf)
        end
        result['custom_fields'] = cf_map.values
      elsif overlay['custom_fields'].is_a?(Array)
        result['custom_fields'] = overlay['custom_fields']
      end

      if overlay['workflows'].is_a?(Hash)
        if overlay['workflows']['override'].is_a?(Array)
          result['workflows'] = {
            'transitions' => overlay['workflows']['override'],
            'permissions' => []
          }
        else
          result['workflows'] ||= { 'transitions' => [], 'permissions' => [] }
          if overlay['workflows']['transitions'].is_a?(Array)
            result['workflows']['transitions'] =
              Array(result['workflows']['transitions']) + overlay['workflows']['transitions']
          end
          if overlay['workflows']['permissions'].is_a?(Array)
            result['workflows']['permissions'] =
              Array(result['workflows']['permissions']) + overlay['workflows']['permissions']
          end
        end
      end

      result
    end

    def merge_named_list(base_items, ov_cfg)
      map = {}
      Array(base_items).each do |item|
        key = item.is_a?(Hash) ? (item['name'] || item['lastname']).to_s : item.to_s
        map[key] = item unless key.empty?
      end
      Array(ov_cfg['remove_names']).each { |name| map.delete(name.to_s) }
      Array(ov_cfg['add']).each do |item|
        next unless item.is_a?(Hash)

        key = (item['name'] || item['lastname']).to_s
        next if key.empty?

        map[key] = (map[key] || {}).merge(item)
      end
      map.values
    end

    def cf_natural_key(cf)
      type = resolve_cf_type_name(cf)
      [type, cf['name'].to_s]
    end

    def resolve_cf_type_name(cf)
      return cf['type'] if cf['type'].present?

      CF_TYPE_ALIASES[cf['customized_type'].to_s] || 'IssueCustomField'
    end

    def import_enumerations(enums)
      return unless enums.is_a?(Hash)

      mapping = {
        'issue_priorities' => IssuePriority,
        'time_entry_activities' => TimeEntryActivity,
        'document_categories' => DocumentCategory
      }

      mapping.each do |key, klass|
        items = enums[key]
        unless items.is_a?(Array) && !items.empty?
          @warnings << "Enumerations '#{key}': empty or missing in payload, skipped."
          next
        end

        imported_names = []
        items.each_with_index do |item, idx|
          name = item['name'].to_s.strip
          next if name.empty?

          scope = klass == TimeEntryActivity ? klass.where(project_id: nil) : klass
          rec = scope.find_or_initialize_by(name: name)
          is_new = rec.new_record?
          rec.position = item['position'] || (idx + 1)
          rec.is_default = !!item['is_default']
          rec.active = item.key?('active') ? !!item['active'] : true
          rec.save!

          imported_names << name
          @stats[key][is_new ? :created : :updated] += 1
        end

        if @deactivate_unlisted_enum && !imported_names.empty?
          scope = klass == TimeEntryActivity ? klass.where(project_id: nil) : klass
          count = scope.where(active: true).where.not(name: imported_names).update_all(active: false, is_default: false)
          @stats[key][:deactivated] += count
        end
      end
    end

    def import_issue_statuses(items)
      return unless items.is_a?(Array)

      items.each_with_index do |item, idx|
        name = item['name'].to_s.strip
        next if name.empty?

        rec = IssueStatus.find_or_initialize_by(name: name)
        is_new = rec.new_record?
        rec.is_closed = !!item['is_closed'] unless item['is_closed'].nil?
        rec.position = item['position'] || (idx + 1)
        if rec.respond_to?(:default_done_ratio=) && item.key?('default_done_ratio')
          rec.default_done_ratio = item['default_done_ratio']
        end
        rec.save!

        @id_map[:issue_statuses][rec.name] = rec.id
        @stats['issue_statuses'][is_new ? :created : :updated] += 1
      end
    end

    def import_trackers(items)
      return unless items.is_a?(Array)

      statuses_by_name = IssueStatus.pluck(:name, :id).to_h
      fallback_status_id = IssueStatus.order(:position, :id).pick(:id)
      valid_core_fields = defined?(Tracker::CORE_FIELDS) ? Tracker::CORE_FIELDS.map(&:to_s) : nil

      items.each_with_index do |item, idx|
        name = item['name'].to_s.strip
        next if name.empty?

        rec = Tracker.find_or_initialize_by(name: name)
        is_new = rec.new_record?
        rec.position = item['position'] || (idx + 1)
        rec.description = item['description'] if rec.respond_to?(:description=) && item.key?('description')

        default_name = item['default_status_name'] || item.dig('default_status', 'name')
        resolved_status_id = statuses_by_name[default_name] || rec.default_status_id || fallback_status_id
        rec.default_status_id = resolved_status_id if resolved_status_id

        if rec.respond_to?(:core_fields=) && item['core_fields'].is_a?(Array)
          fields = item['core_fields'].map(&:to_s)
          if valid_core_fields
            dropped = fields - valid_core_fields
            @warnings << "Tracker '#{name}': dropped unsupported core_fields #{dropped.join(', ')}" unless dropped.empty?
            fields &= valid_core_fields
          end
          rec.core_fields = fields
        end

        rec.save!
        @id_map[:trackers][rec.name] = rec.id
        @stats['trackers'][is_new ? :created : :updated] += 1
      end
    end

    def import_roles(items)
      return unless items.is_a?(Array)

      valid_perms = Redmine::AccessControl.permissions.map { |p| p.name.to_s }
      managed_queue = []

      items.each_with_index do |item, idx|
        next unless item.is_a?(Hash)

        name = item['name'].to_s.strip
        next if name.empty?

        rec = Role.where(builtin: 0).find_or_initialize_by(name: name)
        is_new = rec.new_record?
        rec.type = 'Role' if rec.respond_to?(:type=) && rec.type.blank?
        rec.position = item['position'] || (idx + 1)
        rec.builtin = 0 if rec.respond_to?(:builtin=)
        rec.assignable = item.key?('assignable') && !item['assignable'].nil? ? !!item['assignable'] : true
        rec.issues_visibility = item['issues_visibility'] if item['issues_visibility'].present?
        rec.users_visibility = item['users_visibility'] if item['users_visibility'].present?
        rec.time_entries_visibility = item['time_entries_visibility'] if item['time_entries_visibility'].present?
        if rec.respond_to?(:all_roles_managed=) && !item['all_roles_managed'].nil?
          rec.all_roles_managed = !!item['all_roles_managed']
        end

        if item['permissions'].is_a?(Array)
          wanted = item['permissions'].map(&:to_s).uniq
          dropped = wanted - valid_perms
          unless dropped.empty?
            @warnings << "Role '#{name}': skipped unsupported permissions on Redmine #{Redmine::VERSION}: #{dropped.join(', ')}"
          end
          rec.permissions = (wanted & valid_perms).map(&:to_sym)
        end

        if rec.respond_to?(:workflow_role=) && item['workflow_role_name'].present?
          wf_role = Role.find_by(name: item['workflow_role_name'])
          rec.workflow_role = wf_role if wf_role
        end

        rec.save!
        if rec.respond_to?(:builtin) && (rec.builtin.to_i != 0 || (Role.column_names.include?('type') && rec.type != 'Role'))
          cols = { builtin: 0, assignable: true }
          cols[:type] = 'Role' if Role.column_names.include?('type')
          rec.update_columns(cols)
        end
        @id_map[:roles][rec.name] = rec.id
        @stats['roles'][is_new ? :created : :updated] += 1

        if item['managed_role_names'].is_a?(Array) && !item['managed_role_names'].empty? && rec.respond_to?(:managed_roles=)
          managed_queue << [rec, item['managed_role_names']]
        end
      end

      managed_queue.each do |rec, names|
        rec.managed_roles = Role.where(builtin: 0, name: names).to_a
        rec.save!
      end
    end

    def import_groups(items)
      return unless items.is_a?(Array)

      items.each do |item|
        next unless item.is_a?(Hash)

        name = (item['name'] || item['lastname']).to_s.strip
        next if name.empty?

        rec = Group.where(type: 'Group').find_or_initialize_by(lastname: name)
        rec.type = 'Group' if rec.respond_to?(:type=)
        is_new = rec.new_record?
        rec.save!
        @id_map[:groups][rec.lastname] = rec.id
        @stats['groups'][is_new ? :created : :updated] += 1
      end
    end

    def import_custom_fields(items)
      return unless items.is_a?(Array)

      trackers_by_name = Tracker.all.index_by(&:name)
      roles_by_name = Role.where(builtin: 0).index_by(&:name)
      available_formats = Redmine::FieldFormat.all.keys.map(&:to_s)

      items.each_with_index do |item, idx|
        name = item['name'].to_s.strip
        next if name.empty?

        type_name = resolve_cf_type_name(item)
        klass = ALLOWED_CF_CLASSES[type_name]
        unless klass
          @warnings << "CustomField '#{name}': unsupported type '#{type_name}', skipped."
          @stats['custom_fields'][:skipped] += 1
          next
        end

        fmt = item['field_format'].to_s
        if fmt.present? && !available_formats.include?(fmt)
          @warnings << "CustomField '#{name}': field_format '#{fmt}' is not installed on target Redmine (missing plugin?), skipped."
          @stats['custom_fields'][:skipped] += 1
          next
        end

        rec = klass.find_or_initialize_by(name: name)
        is_new = rec.new_record?
        rec.field_format = fmt if fmt.present?
        rec.position = item['position'] || (idx + 1)

        %w[regexp min_length max_length is_required is_for_all is_filter searchable default_value editable visible multiple description].each do |attr|
          next unless item.key?(attr) && rec.respond_to?("#{attr}=")

          rec.public_send("#{attr}=", item[attr])
        end

        if item['possible_values'].is_a?(Array)
          vals = item['possible_values'].map { |v| v.is_a?(Hash) ? (v['value'] || v['label']) : v }.compact.map(&:to_s).uniq
          if @replace_possible_values || is_new
            rec.possible_values = vals
          else
            rec.possible_values = (Array(rec.possible_values).map(&:to_s) + vals).uniq
          end
        end

        if item['format_store'].is_a?(Hash) && rec.respond_to?(:format_store=)
          existing_store = rec.format_store.is_a?(Hash) ? rec.format_store.stringify_keys : {}
          rec.format_store = existing_store.merge(item['format_store'].stringify_keys)
        end

        if rec.respond_to?(:trackers=) && item['tracker_names'].is_a?(Array)
          matched_trackers = item['tracker_names'].filter_map { |tn| trackers_by_name[tn] }
          rec.trackers = matched_trackers
        end

        if rec.respond_to?(:roles=) && item['role_names'].is_a?(Array) && !item['visible']
          rec.roles = item['role_names'].filter_map { |rn| roles_by_name[rn] }
        end

        rec.save!

        if rec.field_format == 'enumeration' && item['enumerations'].is_a?(Array) && rec.respond_to?(:enumerations)
          item['enumerations'].each_with_index do |en, eidx|
            en_name = en['name'].to_s.strip
            next if en_name.empty?

            en_rec = rec.enumerations.find_or_initialize_by(name: en_name)
            en_rec.active = en.key?('active') ? !!en['active'] : true
            en_rec.position = en['position'] || (eidx + 1)
            en_rec.save!
          end
        end

        @id_map[:custom_fields]["#{type_name}:#{rec.name}"] = rec.id
        @stats['custom_fields'][is_new ? :created : :updated] += 1
      end
    end

    def import_workflows(wf_data)
      transitions = if wf_data.is_a?(Array)
                      wf_data
                    elsif wf_data.is_a?(Hash)
                      Array(wf_data['transitions'])
                    else
                      []
                    end
      permissions = wf_data.is_a?(Hash) ? Array(wf_data['permissions']) : []
      if transitions.empty? && permissions.empty?
        @warnings << 'Workflows: transitions and permissions are both empty in payload, skipped.'
        return
      end

      roles_by_name = Role.where(builtin: 0).pluck(:name, :id).to_h
      roles_by_name.merge!(Role.where(type: 'BuiltinRole').pluck(:name, :id).to_h) if Role.column_names.include?('type')
      trackers_by_name = Tracker.pluck(:name, :id).to_h
      statuses_by_name = IssueStatus.pluck(:name, :id).to_h
      cfs_by_name = IssueCustomField.pluck(:name, :id).to_h

      if @replace_scoped_workflows
        scopes = []
        (transitions + permissions).each do |row|
          rid = roles_by_name[row['role_name']]
          tid = trackers_by_name[row['tracker_name']]
          scopes << [rid, tid] if rid && tid
        end
        scopes.uniq.each do |rid, tid|
          WorkflowTransition.where(role_id: rid, tracker_id: tid).delete_all unless transitions.empty?
          WorkflowPermission.where(role_id: rid, tracker_id: tid).delete_all unless permissions.empty?
        end
      end

      transitions.each do |wf|
        next unless wf.is_a?(Hash)

        rid = roles_by_name[wf['role_name']]
        tid = trackers_by_name[wf['tracker_name']]
        new_sid = statuses_by_name[wf['new_status_name']]
        old_sid = wf['old_status_name'].nil? ? 0 : statuses_by_name[wf['old_status_name']]

        unless rid && tid && new_sid && !old_sid.nil?
          @warnings << "Workflow transition skipped (missing role/tracker/status): role=#{wf['role_name'].inspect}, tracker=#{wf['tracker_name'].inspect}, #{wf['old_status_name'].inspect} -> #{wf['new_status_name'].inspect}"
          @stats['workflow_transitions'][:skipped] += 1
          next
        end

        rec = WorkflowTransition.find_or_initialize_by(
          role_id: rid,
          tracker_id: tid,
          old_status_id: old_sid,
          new_status_id: new_sid
        )
        is_new = rec.new_record?
        rec.author = !!wf['author']
        rec.assignee = !!wf['assignee']
        rec.save!
        @stats['workflow_transitions'][is_new ? :created : :updated] += 1
      end

      permissions.each do |wp|
        next unless wp.is_a?(Hash)

        rid = roles_by_name[wp['role_name']]
        tid = trackers_by_name[wp['tracker_name']]
        old_sid = wp['old_status_name'].nil? ? 0 : statuses_by_name[wp['old_status_name']]

        field_name = if wp['custom_field_name'].present?
                       cf_id = cfs_by_name[wp['custom_field_name']]
                       if cf_id.nil?
                         @warnings << "Workflow permission skipped (missing custom field '#{wp['custom_field_name']}'): role=#{wp['role_name'].inspect}, tracker=#{wp['tracker_name'].inspect}"
                         @stats['workflow_permissions'][:skipped] += 1
                         next
                       end
                       cf_id.to_s
                     else
                       wp['field_name']
                     end

        unless rid && tid && !old_sid.nil? && field_name.present? && wp['rule'].present?
          @warnings << "Workflow permission skipped (missing scope/field/rule): role=#{wp['role_name'].inspect}, tracker=#{wp['tracker_name'].inspect}, field=#{field_name.inspect}"
          @stats['workflow_permissions'][:skipped] += 1
          next
        end

        rec = WorkflowPermission.find_or_initialize_by(
          role_id: rid,
          tracker_id: tid,
          old_status_id: old_sid,
          field_name: field_name
        )
        is_new = rec.new_record?
        rec.rule = wp['rule']
        rec.save!
        @stats['workflow_permissions'][is_new ? :created : :updated] += 1
      end
    end
  end
end

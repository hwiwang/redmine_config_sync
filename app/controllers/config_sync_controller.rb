# frozen_string_literal: true

require 'json'

class ConfigSyncController < ApplicationController
  layout 'admin'
  self.main_menu = false
  before_action :require_admin
  menu_item :config_sync

  def index
    @all_sections = RedmineConfigSync::Exporter::ALL_SECTIONS
    @selected_sections = @all_sections
  end

  def export
    sections = Array(params[:sections]).map(&:to_s)
    exporter = RedmineConfigSync::Exporter.new(sections: sections)
    payload = exporter.export

    host_slug = Setting.host_name.to_s.gsub(/[^a-zA-Z0-9_-]+/, '_').gsub(/\A_+|_+\z/, '')
    host_slug = 'redmine' if host_slug.empty?
    filename = "redmine_config_#{host_slug}_#{Time.now.strftime('%Y%m%d_%H%M%S')}.json"

    send_data JSON.pretty_generate(payload),
              filename: filename,
              type: 'application/json; charset=utf-8',
              disposition: 'attachment'
  end

  def import
    @all_sections = RedmineConfigSync::Exporter::ALL_SECTIONS
    @selected_sections = Array(params[:sections]).map(&:to_s)
    @selected_sections = @all_sections if @selected_sections.empty?

    primary_file = params[:config_file]
    if primary_file.blank?
      flash.now[:error] = l(:error_config_sync_no_file)
      render :index
      return
    end

    primary_data = parse_uploaded_json(primary_file)
    overlay_data = params[:overlay_file].present? ? parse_uploaded_json(params[:overlay_file]) : nil
    dry_run = params[:commit_mode] != 'apply'

    importer = RedmineConfigSync::Importer.new(
      primary_data,
      overlay_data: overlay_data,
      options: {
        sections: @selected_sections,
        dry_run: dry_run,
        deactivate_unlisted_enumerations: params[:deactivate_unlisted_enumerations] == '1',
        replace_possible_values: params[:replace_possible_values] == '1',
        replace_scoped_workflows: params[:replace_scoped_workflows] == '1'
      }
    )

    @result = importer.import
    if dry_run
      flash.now[:notice] = l(:notice_config_sync_preview_success)
    else
      flash.now[:notice] = l(:notice_config_sync_import_success)
    end
    render :index
  rescue JSON::ParserError => e
    flash.now[:error] = l(:error_config_sync_invalid_json, error: e.message)
    render :index
  rescue StandardError => e
    flash.now[:error] = "#{e.class}: #{e.message}"
    render :index
  end

  private

  def parse_uploaded_json(uploaded)
    raw = uploaded.read.force_encoding('UTF-8')
    JSON.parse(raw)
  end
end

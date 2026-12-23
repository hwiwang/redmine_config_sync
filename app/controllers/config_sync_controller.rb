# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'fileutils'

class ConfigSyncController < ApplicationController
  layout 'admin'
  self.main_menu = false
  before_action :require_admin
  menu_item :config_sync

  STAGING_TTL_SECONDS = 1800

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
    staging_token = params[:staging_token].to_s.strip
    commit_mode = params[:commit_mode].to_s

    import_opts = {
      sections: @selected_sections,
      deactivate_unlisted_enumerations: params[:deactivate_unlisted_enumerations] == '1',
      replace_possible_values: params[:replace_possible_values] == '1',
      replace_scoped_workflows: params[:replace_scoped_workflows] == '1'
    }

    if commit_mode == 'apply_staged'
      primary_data = load_staged_payload(staging_token)
      if primary_data.nil?
        flash.now[:error] = '预检缓存已过期或无效，请重新上传文件并执行 Dry-run。'
        render :index
        return
      end

      @result = RedmineConfigSync::Importer.new(
        primary_data,
        options: import_opts.merge(dry_run: false)
      ).import
      delete_staged_payload(staging_token)
      flash.now[:notice] = l(:notice_config_sync_import_success)
      render :index
      return
    end

    if primary_file.blank?
      flash.now[:error] = l(:error_config_sync_no_file)
      render :index
      return
    end

    primary_data = parse_uploaded_json(primary_file)
    cleanup_expired_staged_payloads
    @staging_token = save_staged_payload(primary_data)
    @staged_sections = @selected_sections
    @staged_options = {
      deactivate_unlisted_enumerations: import_opts[:deactivate_unlisted_enumerations] ? '1' : '0',
      replace_possible_values: import_opts[:replace_possible_values] ? '1' : '0',
      replace_scoped_workflows: import_opts[:replace_scoped_workflows] ? '1' : '0'
    }

    @preview_result = RedmineConfigSync::Importer.new(
      primary_data,
      options: import_opts.merge(dry_run: true)
    ).import
    flash.now[:notice] = l(:notice_config_sync_preview_success)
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

  def staging_dir
    Rails.root.join('tmp', 'config_sync_staging')
  end

  def staging_path(token)
    return nil unless token.match?(/\A[a-f0-9]{32}\z/)

    staging_dir.join("#{token}.json")
  end

  def save_staged_payload(payload)
    FileUtils.mkdir_p(staging_dir)
    token = SecureRandom.hex(16)
    File.binwrite(staging_path(token), JSON.generate(payload))
    token
  end

  def load_staged_payload(token)
    path = staging_path(token)
    return nil unless path && File.exist?(path)

    if Time.now - File.mtime(path) > STAGING_TTL_SECONDS
      FileUtils.rm_f(path)
      return nil
    end

    JSON.parse(File.binread(path))
  rescue JSON::ParserError
    nil
  end

  def delete_staged_payload(token)
    path = staging_path(token)
    FileUtils.rm_f(path) if path
  end

  def cleanup_expired_staged_payloads
    return unless Dir.exist?(staging_dir)

    cutoff = Time.now - STAGING_TTL_SECONDS
    Dir.glob(staging_dir.join('*.json')).each do |f|
      FileUtils.rm_f(f) if File.mtime(f) < cutoff
    end
  end
end

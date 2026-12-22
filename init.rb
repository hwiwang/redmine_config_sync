# frozen_string_literal: true

Redmine::Plugin.register :redmine_config_sync do
  name 'Redmine Config Sync'
  author 'hwiwang'
  description 'Export and import Redmine admin configurations (enumerations, statuses, trackers, roles, groups, custom fields, workflows) across Redmine 5/6/7.'
  version '1.0.0'
  url ['https://github.com', 'hwiwang', 'redmine_config_sync'].join('/')
  author_url ['https://github.com', 'hwiwang'].join('/')
  requires_redmine version_or_higher: '5.0'

  menu_opts = {
    caption: :label_config_sync,
    html: { class: 'icon icon-package' }
  }
  menu_opts[:icon] = 'package' if Redmine::VERSION::MAJOR >= 6

  menu :admin_menu,
       :config_sync,
       { controller: 'config_sync', action: 'index' },
       **menu_opts
end

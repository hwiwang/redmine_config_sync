# frozen_string_literal: true

Rails.application.routes.draw do
  get  'admin/config_sync',        to: 'config_sync#index',  as: 'config_sync'
  post 'admin/config_sync/export', to: 'config_sync#export', as: 'config_sync_export'
  post 'admin/config_sync/import', to: 'config_sync#import', as: 'config_sync_import'
end

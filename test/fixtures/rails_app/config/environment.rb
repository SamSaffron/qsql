# frozen_string_literal: true

raise "qsql:check loaded config/environment.rb" if ENV["QSQL_RAILS_TEST_FORBID_BOOT"]

require_relative "application"
Rails.application.initialize!

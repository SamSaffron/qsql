# frozen_string_literal: true

require "rails"
require "active_record/railtie"
require "qsql/rails"

module QsqlRailsFixture
  class Application < Rails::Application
    config.root = File.expand_path("..", __dir__)
    config.load_defaults 8.0
    config.enable_reloading = true
    config.eager_load = false
    config.secret_key_base = "qsql-rails-test"
    config.qsql.query_globs += ["extra_queries/*_queries.rb"]
    if (globs = ENV["QSQL_RAILS_TEST_QUERY_GLOBS"])
      config.qsql.query_globs = globs.empty? ? [] : globs.split(";")
    end
    if (globs = ENV["QSQL_RAILS_TEST_SCAN_GLOBS"])
      config.qsql.scan_globs = globs.empty? ? [] : globs.split(";")
    end
    config.autoload_paths << config.root.join("extra_queries")
    config.qsql.skip_boot = ENV["QSQL_RAILS_TEST_SKIP_BOOT"] == "1"
    if (names = ENV["QSQL_RAILS_TEST_PRELOAD_MODEL_METADATA"])
      config.qsql.preload_model_metadata = names.split(";")
    end
    config.qsql.pools = :direct if ENV["QSQL_RAILS_TEST_DIRECT"] == "1"
    if (size = ENV["QSQL_RAILS_TEST_DIRECT_POOL_SIZE"])
      config.qsql.direct_pool_size = Integer(size, exception: false) || size
    end
    if ENV["QSQL_RAILS_TEST_ALLOWED_WRITES"]
      config.qsql.allowed_writes = ENV.fetch("QSQL_RAILS_TEST_ALLOWED_WRITES").split(";")
    elsif ENV["QSQL_RAILS_TEST_ALLOW_WRITE"] == "1"
      config.qsql.allowed_writes = ["ItemQueries::Insert"]
    end
  end
end

# frozen_string_literal: true

module ExtraQueries
  extend Qsql::Queries

  Slow = value("SELECT 42 AS answer FROM pg_sleep(0.02)")
end

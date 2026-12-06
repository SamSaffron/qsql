# frozen_string_literal: true

module ItemQueries
  extend Qsql::Queries

  First = value("SELECT label FROM widgets ORDER BY id LIMIT 1")
  Insert = exec("INSERT INTO widgets (label) VALUES (:label)")
  Tag = value("SELECT current_setting('qsql.test_tag')")
end

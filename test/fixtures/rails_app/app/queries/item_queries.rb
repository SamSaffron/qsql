# frozen_string_literal: true

module ItemQueries
  extend Qsql::Queries

  First = value("SELECT label FROM widgets ORDER BY id LIMIT 1")
  Insert = exec("INSERT INTO widgets (label) VALUES (:label)")
  Rename = value("UPDATE widgets SET label = :label WHERE id = (SELECT min(id) FROM widgets) RETURNING id")
  Tag = value("SELECT current_setting('qsql.test_tag')")
end

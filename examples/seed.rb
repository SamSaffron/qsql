# frozen_string_literal: true

# Deterministic forum data. Every value is a function of its row number.
module Forum
  # Drops and recreates the forum tables, so it only ever works inside a schema of its own.
  # Returns the PGOPTIONS value that points other connections at that schema.
  def self.seed(pg, schema:, users: 2000, topics: 10_000, posts_per_topic: 10)
    schema.match?(/\Aqsql_[a-z]+\z/) or raise ArgumentError, "refusing to seed schema #{schema.inspect}"
    pg.exec("SET client_min_messages = warning; CREATE SCHEMA IF NOT EXISTS #{schema}; SET search_path TO #{schema}")
    pg.exec("SELECT current_schema()").getvalue(0, 0) == schema or raise "could not switch to schema #{schema}"
    pg.exec(File.read(File.join(__dir__, "schema.sql")))
    pg.exec(<<~SQL)
      INSERT INTO users SELECT i, 'user' || i, CASE WHEN i % 3 > 0 THEN 'User Number ' || i END, i % 5,
        '2026-01-01'::timestamp + i * interval '1 minute' FROM generate_series(1, #{Integer(users)}) i;
      INSERT INTO categories VALUES (1, 'General', false), (2, 'Staff', true);
      INSERT INTO category_visibilities VALUES (2, 1);
      INSERT INTO tags VALUES (1, 'ruby'), (2, 'support'), (3, 'performance');
      INSERT INTO topics SELECT i, 1 + (i % 5 = 0)::int, 1 + i % #{Integer(users)}, 'Question ' || i || ' — how do I solve this?',
        i % 31 <> 0, CASE WHEN i % 43 = 0 THEN '2026-01-01'::timestamp END,
        '2026-01-01'::timestamp + i * interval '1 second', #{Integer(posts_per_topic)}
        FROM generate_series(1, #{Integer(topics)}) i;
      INSERT INTO topic_tags SELECT i, 1 + i % 3 FROM generate_series(1, #{Integer(topics)}) i;
      INSERT INTO topic_tags SELECT i, 1 + (i + 1) % 3 FROM generate_series(1, #{Integer(topics)}) i WHERE i % 2 = 0;
      INSERT INTO topic_users SELECT i, 1 + i % 7, i % (#{Integer(posts_per_topic)} + 1)
        FROM generate_series(1, #{Integer(topics)}) i WHERE i % 3 = 0;
      INSERT INTO posts SELECT (t - 1) * #{Integer(posts_per_topic)} + n, t, 1 + (t + n) % #{Integer(users)}, n,
        'A useful reply from user ' || (1 + (t + n) % #{Integer(users)}) || ' to question ' || t || '. Lorem ipsum with <markup> and unicode café. '
          || repeat('More words to make this the size of a real post. ', 6),
        (t * n) % 9, n = #{Integer(posts_per_topic)} AND t % 17 = 0,
        CASE WHEN n = #{Integer(posts_per_topic)} AND t % 19 = 0 THEN '2026-01-01'::timestamp END,
        '2026-01-01'::timestamp + t * interval '1 second' + n * interval '1 millisecond'
        FROM generate_series(1, #{Integer(topics)}) t CROSS JOIN generate_series(1, #{Integer(posts_per_topic)}) n;
      -- One long topic, for reading 1000 rows at once.
      INSERT INTO posts SELECT 10000000 + n, 1, 1 + n % #{Integer(users)}, #{Integer(posts_per_topic)} + n,
        'Reply ' || n || ' in a very long topic. ' || repeat('More words to make this the size of a real post. ', 6),
        n % 9, false, NULL, '2026-02-01'::timestamp + n * interval '1 second'
        FROM generate_series(1, 1000) n;
      ANALYZE;
    SQL
    "-c search_path=#{schema}"
  end
end

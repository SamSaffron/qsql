# Q

A data access layer for PostgreSQL and Ruby, built on two rules:

1. **It is the fastest.** Per call Q encodes the binds, runs a prepared statement and builds rows. Everything else happens once, at boot.
2. **It is made for agents.** You write SQL, every query has a name, and one command checks all of them against the schema without booting your app.

The gem is `qsql` (`q` is taken on RubyGems). The module is `Q`. Experimental, not yet released: use it from git.

```ruby
gem "qsql", github: "sam-saffron-jarvis/qsql"
```

Needs Ruby 3.3+ and the `pg` gem. `qsql check` needs PostgreSQL 16+.

## Define queries

A query is SQL assigned to a constant. The method says what comes back.

```ruby
require "qsql"

module Forum
  extend Q::Queries

  UserById = one <<~SQL
    SELECT id, username, name, trust_level, created_at
    FROM users
    WHERE id = :id
  SQL

  TopicIdsByAuthor = column <<~SQL
    SELECT id FROM topics WHERE user_id = :user_id ORDER BY id
  SQL

  RenameUser = exec <<~SQL
    UPDATE users SET name = :name WHERE id = :id
  SQL
end
```

| Method | Returns |
|---|---|
| `many` | Array of rows |
| `one` | first row or `nil` |
| `column` | Array of the first column |
| `value` | first column of the first row, or `nil` |
| `tuples` | Array of Arrays, no row objects |
| `exec` | number of rows affected |

## Call them

```ruby
db = Q.connect(PG.connect(dbname: "forum"))   # one Q::DB per PG::Connection
Q.boot!(db)                                   # compile everything now, not on the first request

user = Forum::UserById.call(db, id: 7)
user.username                                 # => "user7"
user.to_h                                     # => { id: 7, username: "user7", ... }

Forum::TopicIdsByAuthor.call(db, user_id: 7)  # => [6, 2006, 4006, 6006, 8006]
Forum::RenameUser.call(db, id: 7, name: "Sam") # => 1
```

Binds are keyword arguments, so Ruby names the mistake:

```
Forum::UserById.call(db)             # ArgumentError: missing keyword: :id
Forum::UserById.call(db, id: "x")    # ArgumentError: bind :id expects an integer, got "x"
```

Rows are generated classes with one reader per selected column. There is nothing else on them: no lazy loading, no dirty tracking, no `method_missing`.

## Associations

A `has_many` is one more statement, run once for all parents with `= ANY(:ids)`. Nothing loads unless you ask.

```ruby
LatestTopics = many <<~SQL
  SELECT t.id, t.title, t.highest_post_number, tu.last_read_post_number
  FROM topics t
  LEFT JOIN topic_users tu ON tu.topic_id = t.id AND tu.user_id = :viewer
  ORDER BY t.created_at DESC
  LIMIT :limit
SQL

TagNames = many <<~SQL
  SELECT tt.topic_id, tags.name
  FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id
  WHERE tt.topic_id = ANY(:topic_ids)
SQL

LatestTopics.has_many :tags, TagNames, foreign_key: :topic_id, pluck: :name

# Add behaviour to a row with plain Ruby.
LatestTopics.row do
  def unread? = last_read_post_number.nil? || last_read_post_number < highest_post_number
end

TopicList = LatestTopics.with(:tags)   # a load plan; keep it in a constant
```

```ruby
topics = Forum::TopicList.call(db, viewer: 1, limit: 30)   # 2 statements
topics.first.tags      # => ["ruby", "performance"]
topics.first.unread?   # => true

Forum::LatestTopics.call(db, viewer: 1, limit: 30).first.tags
# Q::NotLoaded: Forum::LatestTopics#tags is not loaded; call it through .with(:tags)
```

Without `pluck:` the children are rows of the child query. `key:` defaults to `:id`.

## Optional parts and shared SQL

SQL is never built per request. A query declares its optional parts, and each combination is its own prepared statement.

```ruby
fragment :live, "t.visible AND t.deleted_at IS NULL"

Topics = many <<~SQL
  SELECT t.id, t.title FROM topics t
  WHERE {live}
    /*in_category*/
  ORDER BY t.id DESC LIMIT :limit
SQL
Topics.optional :in_category, "AND t.category_id = :category_id"
```

```ruby
Forum::Topics.call(db, limit: 30)
Forum::Topics.variant(:in_category).call(db, limit: 30, category_id: 2)
```

`variant` returns a statement, so `.with(:tags)` works on it too.

## Check

```
$ qsql check app/queries
ok   Forum::UserById  (id int4) -> {id int4, username text, name text?, trust_level int4, created_at timestamp} or nil
warn Forum::TopicIdsByAuthor  (user_id int4) -> [id int4]
     app/queries/forum.rb:12: seq scan on topics (~10000 rows)
ok   Forum::RenameUser  (name text, id int4) -> rows affected
ok   Forum::Topics  (limit int8) -> [{id int4, title text}]
ok   Forum::Topics[in_category]  (category_id int4, limit int8) -> [{id int4, title text}]
fail Forum::Typo
     app/queries/forum.rb:30: column t.titel does not exist. Perhaps you meant to reference the column "t.title".
       t.titel
6 statements: 4 ok, 1 warn, 1 fail
```

It prepares, describes and plans every statement and every variant. It runs nothing and needs no bind values. Query files are loaded on their own, so they must only depend on `qsql`. The database comes from `--database`, `DATABASE_URL` or the `PG*` variables. Exit status is 1 if anything failed.

- `qsql check --json app/queries` prints the same facts as JSON: SQL, binds, columns, types, nullability, source location.
- `qsql show Forum::UserById app/queries` prints one query's SQL and its generated row class.

A `?` after a type means the column can be `NULL`. Q reads that from the catalog and from outer joins in the plan. Override it with an alias: `AS "name?"` or `AS "name!"`.

## Writes and transactions

Writes are queries like any other. Use `RETURNING` with `one` or `value` to read back what changed.

```ruby
MarkRead = value <<~SQL
  INSERT INTO topic_users (topic_id, user_id, last_read_post_number)
  VALUES (:topic_id, :viewer, :post_number)
  ON CONFLICT (topic_id, user_id) DO UPDATE
    SET last_read_post_number = GREATEST(topic_users.last_read_post_number, EXCLUDED.last_read_post_number)
  RETURNING last_read_post_number
SQL
```

```ruby
db.transaction do
  Forum::MarkRead.call(db, topic_id: 1, viewer: 9, post_number: 4)   # => 4
  Forum::RenameUser.call(db, id: 9, name: "Sam")
end
```

## Plans

Statements are prepared once per connection, so PostgreSQL usually reuses one plan for every call. When the best plan depends on the values, say so and that query is planned on each call instead:

```ruby
# A topic has 2 posts or 20,000.
TopicPosts = many <<~SQL
  SELECT p.id, p.raw FROM posts p WHERE p.topic_id = :topic_id ORDER BY p.post_number LIMIT :limit
SQL
TopicPosts.custom_plan
```

`Q.connect(pg, prepare: false)` does that for every statement. Use it behind a transaction-pooling pgbouncer older than 1.21.

## Benchmarks

Microseconds per call, with objects allocated in brackets. Ruby 3.4 with YJIT, PostgreSQL 18 on a Unix socket.

| | one row by primary key | 30 topics and their tags | 1000 posts |
|---|---:|---:|---:|
| pg, hand-written | 9 (9) | 270 (226) | 649 (3008) |
| **qsql** | 9 (7) | 267 (205) | 746 (3003) |
| mini_sql, prepared | 11 (42) | 269 (304) | 740 (3058) |
| Sequel + sequel_pg | 15 (16) | 391 (612) | 819 (3064) |
| ActiveRecord, joins + pluck | 31 (127) | 637 (1259) | 1390 (7149) |
| ActiveRecord, models + preload | 22 (59) | 1090 (4064) | 2555 (12145) |

Every runner reads every field and must produce the same checksum. `pg, hand-written` is the `pg` gem used directly, reading rows as arrays: the floor for anything built on `pg`. Q matches it on small reads. On 1000 rows, building a row object per row costs about 15% over raw arrays; `tuples` skips the objects.

Full results, including YJIT off, are in [bench/RESULTS.md](bench/RESULTS.md). Run them yourself with `rake bench`.

## Limits

- PostgreSQL only.
- One schema per process. Types are read from the first database you connect to.
- A query's variants must all return the same columns.
- `has_many` is the only association. Use a join for the rest.
- Deploy schema changes with a restart: a prepared statement whose result columns changed raises until it is prepared again.

## Development

```
eval "$(bin/pg start)"   # a throwaway PostgreSQL under tmp/
bundle exec rake test
bundle exec rake bench
bin/pg stop
```

MIT license.

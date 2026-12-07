# frozen_string_literal: true

require_relative "tuples"

class PgRunner
  ID = "pg-text"
  NAME = "pg, hand-written text"
  ROLE = "Text protocol comparison: prepared SQL, basic result type map, streams posts and tags via each_row."

  QUERIES = {
    "user" => "SELECT id, username, name, trust_level, created_at FROM users WHERE id = $1",
    "topics" => <<~SQL,
      SELECT t.id, t.title, c.name AS category, u.username AS author, t.highest_post_number, tu.last_read_post_number
      FROM topics t JOIN categories c ON c.id = t.category_id JOIN users u ON u.id = t.user_id
      LEFT JOIN topic_users tu ON tu.topic_id = t.id AND tu.user_id = $1
      WHERE t.visible AND t.deleted_at IS NULL AND (NOT c.restricted OR EXISTS (
        SELECT 1 FROM category_visibilities cv WHERE cv.category_id = c.id AND cv.user_id = $1))
      ORDER BY t.created_at DESC, t.id DESC LIMIT $2
    SQL
    "tags" => <<~SQL,
      SELECT tt.topic_id, tags.name FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id WHERE tt.topic_id = ANY($1)
      ORDER BY tt.topic_id, tt.tag_id
    SQL
    "posts" => "SELECT id, topic_id, post_number, user_id, raw, like_count, created_at FROM posts WHERE id > $1 ORDER BY id LIMIT $2"
  }.freeze

  def initialize
    @pg = PG.connect
    registry = PG::BasicTypeRegistry.new.register_default_types
    registry.register_type(0, "timestamp", PG::TextEncoder::TimestampUtc, PG::TextDecoder::TimestampUtc)
    @pg.type_map_for_results = PG::BasicTypeMapForResults.new(@pg, registry: registry)
    @ints = PG::TextEncoder::Array.new(elements_type: PG::TextEncoder::Integer.new, needs_quotation: false)
    QUERIES.each { |name, sql| @pg.prepare(name, sql).clear }
  end

  def user(id)
    u = user_values(id)
    u[0] + u[1].bytesize + (u[2] ? u[2].bytesize : 0) + u[3] + u[4].to_i
  end

  def topic_list(viewer, limit)
    topics = topic_rows(viewer, limit)
    tags = Hash.new(0)
    each_tag(topics.map(&:first)) { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      sum += t[0] + t[1].bytesize + t[2].bytesize + t[3].bytesize + tags[t[0]] + (t[5].nil? || t[5] < t[4] ? 1 : 0)
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    each_post(after, limit) { |p| sum += p[0] + p[1] + p[2] + p[3] + p[4].bytesize + p[5] + p[6].to_i }
    sum
  end

  def user_values(id)
    result = @pg.exec_prepared("user", [id])
    result.tuple_values(0)
  ensure
    result&.clear
  end

  def topic_values(viewer, limit)
    topics = topic_rows(viewer, limit)
    tags = []
    each_tag(topics.map(&:first)) { |row| tags << row }
    TopicValues.join(topics, tags)
  end

  def post_values(after, limit)
    rows = []
    each_post(after, limit) { |row| rows << row }
    rows
  end

  private

  def topic_rows(viewer, limit)
    result = @pg.exec_prepared("topics", [viewer, limit])
    result.values
  ensure
    result&.clear
  end

  def each_tag(ids, &)
    result = @pg.exec_prepared("tags", [@ints.encode(ids)])
    result.each_row(&)
  ensure
    result&.clear
  end

  def each_post(after, limit, &)
    result = @pg.exec_prepared("posts", [after, limit])
    result.each_row(&)
  ensure
    result&.clear
  end
end

class PgBinaryRunner
  include TupleWork

  ID = "pg-binary"
  NAME = "pg, hand-written binary"
  ROLE = "Matched baseline: prepared SQL, per-column binary result maps, text bind maps and the same checks and tuple consumers as qsql tuples."

  def initialize
    @pg = PG.connect
    registry = PG::BasicTypeRegistry.new.register_default_types
    registry.register_type(1, "timestamp", PG::BinaryEncoder::TimestampUtc, PG::BinaryDecoder::TimestampUtc)
    maps = PG::BasicTypeRegistry::CoderMapsBundle.new(@pg, registry: registry)
    encoders = maps.map_for(0, :encoder)
    decoders = maps.map_for(1, :decoder)
    statements = PgRunner::QUERIES.to_h do |name, sql|
      @pg.prepare(name, sql).clear
      @pg.describe_prepared(name) do |desc|
        params = PG::TypeMapByColumn.new(desc.nparams.times.map do |i|
          encoders.coder_by_oid(desc.paramtype(i)) or raise "#{name}: missing text bind encoder for parameter #{i + 1}"
        end)
        results = PG::TypeMapByColumn.new(desc.nfields.times.map do |i|
          decoders.coder_by_oid(desc.ftype(i)) or raise "#{name}: missing binary decoder for #{desc.fname(i)}"
        end)
        [name, [name, params, results].freeze]
      end
    end
    @user, @topics, @tags, @posts = statements.values_at("user", "topics", "tags", "posts")
  end

  def user_values(id)
    id = Qsql.int(:id, id) unless Integer === id
    tuples(@user, [id]).first
  end

  private

  def topic_rows(viewer, limit)
    viewer = Qsql.int(:viewer, viewer) unless Integer === viewer
    limit = Qsql.int(:limit, limit) unless Integer === limit
    tuples(@topics, [viewer, limit])
  end

  def tag_rows(ids) = tuples(@tags, [Qsql.ints(:topic_ids, ids)])

  def post_rows(after, limit)
    after = Qsql.int(:after, after) unless Integer === after
    limit = Qsql.int(:limit, limit) unless Integer === limit
    tuples(@posts, [after, limit])
  end

  def tuples(statement, params)
    name, param_map, result_map = statement
    result = @pg.exec_prepared(name, params, 1, param_map)
    result.type_map = result_map
    result.values
  ensure
    result&.clear
  end
end

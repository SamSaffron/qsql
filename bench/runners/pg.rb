# frozen_string_literal: true

# The floor: what you would write by hand against the pg gem, with nothing in between.
class PgRunner
  NAME = "pg, hand-written"

  def initialize
    @pg = PG.connect
    registry = PG::BasicTypeRegistry.new.register_default_types
    registry.register_type(0, "timestamp", PG::TextEncoder::TimestampUtc, PG::TextDecoder::TimestampUtc)
    @pg.type_map_for_results = PG::BasicTypeMapForResults.new(@pg, registry: registry)
    @ints = PG::TextEncoder::Array.new(elements_type: PG::TextEncoder::Integer.new, needs_quotation: false)
    @pg.prepare("user", "SELECT id, username, name, trust_level, created_at FROM users WHERE id = $1")
    @pg.prepare("topics", <<~SQL)
      SELECT t.id, t.title, c.name, u.username, t.highest_post_number, tu.last_read_post_number
      FROM topics t JOIN categories c ON c.id = t.category_id JOIN users u ON u.id = t.user_id
      LEFT JOIN topic_users tu ON tu.topic_id = t.id AND tu.user_id = $1
      WHERE t.visible AND t.deleted_at IS NULL AND (NOT c.restricted OR EXISTS (
        SELECT 1 FROM category_visibilities cv WHERE cv.category_id = c.id AND cv.user_id = $1))
      ORDER BY t.created_at DESC, t.id DESC LIMIT $2
    SQL
    @pg.prepare("tags", <<~SQL)
      SELECT tt.topic_id, tags.name FROM topic_tags tt JOIN tags ON tags.id = tt.tag_id WHERE tt.topic_id = ANY($1)
      ORDER BY tt.topic_id, tt.tag_id
    SQL
    @pg.prepare("posts", "SELECT id, topic_id, post_number, user_id, raw, like_count, created_at FROM posts WHERE id > $1 ORDER BY id LIMIT $2")
  end

  def user(id)
    result = @pg.exec_prepared("user", [id])
    u = result.tuple_values(0)
    u[0] + u[1].bytesize + (u[2] ? u[2].bytesize : 0) + u[3] + u[4].to_i
  ensure
    result&.clear
  end

  def topic_list(viewer, limit)
    result = @pg.exec_prepared("topics", [viewer, limit])
    topics = result.values
    result.clear
    tags = Hash.new(0)
    result = @pg.exec_prepared("tags", [@ints.encode(topics.map(&:first))])
    result.each_row { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      sum += t[0] + t[1].bytesize + t[2].bytesize + t[3].bytesize + tags[t[0]] + (t[5].nil? || t[5] < t[4] ? 1 : 0)
    end
    sum
  ensure
    result&.clear
  end

  def posts(after, limit)
    result = @pg.exec_prepared("posts", [after, limit])
    sum = 0
    result.each_row { |p| sum += p[0] + p[1] + p[2] + p[3] + p[4].bytesize + p[5] + p[6].to_i }
    sum
  ensure
    result&.clear
  end
end

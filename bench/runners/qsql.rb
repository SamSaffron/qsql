# frozen_string_literal: true

require_relative "../../examples/forum"

class QsqlRunner
  NAME = "qsql"

  def initialize
    @db = Q.connect(PG.connect)
    Q.boot!(@db)
  end

  def user(id)
    u = Forum::UserById.call(@db, id: id)
    u.id + u.username.bytesize + (u.name ? u.name.bytesize : 0) + u.trust_level + u.created_at.to_i
  end

  def topic_list(viewer, limit)
    sum = 0
    Forum::TopicList.call(@db, viewer: viewer, limit: limit).each do |t|
      sum += t.id + t.title.bytesize + t.category.bytesize + t.author.bytesize + (t.unread? ? 1 : 0)
      t.tags.each { |tag| sum += tag.bytesize }
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    Forum::PostsAfter.call(@db, after: after, limit: limit).each do |p|
      sum += p.id + p.topic_id + p.post_number + p.user_id + p.raw.bytesize + p.like_count + p.created_at.to_i
    end
    sum
  end
end

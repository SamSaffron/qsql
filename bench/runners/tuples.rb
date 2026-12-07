# frozen_string_literal: true

module TupleWork
  # The matched binary pg and qsql tuple cases use these exact same consumers.
  # The final sink keeps all the reads observable; full values are checked separately.
  def user(id)
    u = user_values(id)
    u[0] + u[1].bytesize + (u[2] ? u[2].bytesize : 0) + u[3] + u[4].to_i
  end

  def topic_list(viewer, limit)
    topics = topic_rows(viewer, limit)
    tags = Hash.new(0)
    tag_rows(topics.map(&:first)).each { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      sum += t[0] + t[1].bytesize + t[2].bytesize + t[3].bytesize + tags[t[0]] + (t[5].nil? || t[5] < t[4] ? 1 : 0)
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    post_rows(after, limit).each { |p| sum += p[0] + p[1] + p[2] + p[3] + p[4].bytesize + p[5] + p[6].to_i }
    sum
  end

  def topic_values(viewer, limit)
    topics = topic_rows(viewer, limit)
    TopicValues.join(topics, tag_rows(topics.map(&:first)))
  end

  def post_values(after, limit) = post_rows(after, limit)
end

# Only used for validation. Keep tag names (including multiplicity), topic IDs,
# and empty associations; query/preload tag ordering is not part of the contract.
module TopicValues
  def self.unread?(highest_post, last_read) = last_read.nil? || last_read < highest_post

  def self.join(topics, tags)
    by_topic = tags.group_by(&:first)
    values = topics.map do |row|
      names = by_topic.delete(row[0])&.map(&:last) || []
      [*row, unread?(row[4], row[5]), names.sort]
    end
    raise "tag rows for unexpected topics: #{by_topic.keys.inspect}" unless by_topic.empty?
    values
  end
end

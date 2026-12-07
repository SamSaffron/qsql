# frozen_string_literal: true

require "sequel"
require_relative "tuples"

class SequelRunner
  ID = "sequel"
  ROLE = "Application comparison: Sequel model for user, selected dataset hashes for topics and posts, unprepared SQL."
  NAME = "Sequel + sequel_pg"

  def initialize
    Sequel.default_timezone = :utc
    @db = Sequel.connect("postgres://#{ENV.fetch('PGUSER')}@/#{ENV.fetch('PGDATABASE')}?host=#{ENV.fetch('PGHOST')}&port=#{ENV.fetch('PGPORT')}")
    @user = Class.new(Sequel::Model(@db[:users]))
    visible = "t.visible AND t.deleted_at IS NULL AND (NOT c.restricted OR EXISTS (" \
              "SELECT 1 FROM category_visibilities cv WHERE cv.category_id = c.id AND cv.user_id = ?))"
    @topics = lambda do |viewer, limit|
      @db[Sequel[:topics].as(:t)]
        .join(Sequel[:categories].as(:c), id: :category_id)
        .join(Sequel[:users].as(:u), id: Sequel[:t][:user_id])
        .left_join(Sequel[:topic_users].as(:tu), topic_id: Sequel[:t][:id], user_id: viewer)
        .where(Sequel.lit(visible, viewer))
        .order(Sequel.desc(Sequel[:t][:created_at]), Sequel.desc(Sequel[:t][:id])).limit(limit)
        .select(Sequel[:t][:id], Sequel[:t][:title], Sequel[:c][:name].as(:category), Sequel[:u][:username].as(:author),
                Sequel[:t][:highest_post_number], Sequel[:tu][:last_read_post_number])
    end
  end

  def user(id)
    u = @user[id]
    u.id + u.username.bytesize + (u.name ? u.name.bytesize : 0) + u.trust_level + u.created_at.to_i
  end

  def topic_list(viewer, limit)
    topics = topic_rows(viewer, limit)
    tags = Hash.new(0)
    tag_rows(topics.map { |t| t[:id] }).each { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      unread = t[:last_read_post_number].nil? || t[:last_read_post_number] < t[:highest_post_number]
      sum += t[:id] + t[:title].bytesize + t[:category].bytesize + t[:author].bytesize + tags[t[:id]] + (unread ? 1 : 0)
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    post_dataset(after, limit).each do |p|
      sum += p[:id] + p[:topic_id] + p[:post_number] + p[:user_id] + p[:raw].bytesize + p[:like_count] + p[:created_at].to_i
    end
    sum
  end

  def user_values(id)
    u = @user[id]
    [u.id, u.username, u.name, u.trust_level, u.created_at]
  end

  def topic_values(viewer, limit)
    topics = topic_rows(viewer, limit)
    rows = topics.map { |t| t.values_at(:id, :title, :category, :author, :highest_post_number, :last_read_post_number) }
    TopicValues.join(rows, tag_rows(topics.map { |t| t[:id] }))
  end

  def post_values(after, limit)
    post_dataset(after, limit).map { |p| p.values_at(:id, :topic_id, :post_number, :user_id, :raw, :like_count, :created_at) }
  end

  private

  def topic_rows(viewer, limit) = @topics.(viewer, limit).all

  def tag_rows(ids)
    @db[:topic_tags].join(:tags, id: :tag_id).where(topic_id: ids).order(:topic_id, :tag_id).select_map([:topic_id, :name])
  end

  def post_dataset(after, limit)
    @db[:posts].where { id > after }.order(:id).limit(limit)
               .select(:id, :topic_id, :post_number, :user_id, :raw, :like_count, :created_at)
  end
end

# frozen_string_literal: true

require "sequel"

class SequelRunner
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
    topics = @topics.(viewer, limit).all
    tags = Hash.new(0)
    @db[:topic_tags].join(:tags, id: :tag_id).where(topic_id: topics.map { |t| t[:id] }).order(:topic_id, :tag_id)
                    .select_map([:topic_id, :name]).each { |topic_id, name| tags[topic_id] += name.bytesize }
    sum = 0
    topics.each do |t|
      unread = t[:last_read_post_number].nil? || t[:last_read_post_number] < t[:highest_post_number]
      sum += t[:id] + t[:title].bytesize + t[:category].bytesize + t[:author].bytesize + tags[t[:id]] + (unread ? 1 : 0)
    end
    sum
  end

  def posts(after, limit)
    sum = 0
    @db[:posts].where { id > after }.order(:id).limit(limit)
               .select(:id, :topic_id, :post_number, :user_id, :raw, :like_count, :created_at).each do |p|
      sum += p[:id] + p[:topic_id] + p[:post_number] + p[:user_id] + p[:raw].bytesize + p[:like_count] + p[:created_at].to_i
    end
    sum
  end
end

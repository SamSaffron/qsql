-- A small forum. Tests and benchmarks both use it.
DROP TABLE IF EXISTS post_actions, posts, topic_users, topic_tags, tags, topics, category_visibilities, categories, users CASCADE;
CREATE TABLE users (id integer PRIMARY KEY, username text NOT NULL, name text, trust_level integer NOT NULL DEFAULT 0, created_at timestamp NOT NULL);
CREATE TABLE categories (id integer PRIMARY KEY, name text NOT NULL, restricted boolean NOT NULL DEFAULT false);
CREATE TABLE category_visibilities (category_id integer NOT NULL, user_id integer NOT NULL, PRIMARY KEY (category_id, user_id));
CREATE TABLE topics (id integer PRIMARY KEY, category_id integer NOT NULL REFERENCES categories, user_id integer NOT NULL REFERENCES users,
  title text NOT NULL, visible boolean NOT NULL, deleted_at timestamp, created_at timestamp NOT NULL, highest_post_number integer NOT NULL);
CREATE TABLE tags (id integer PRIMARY KEY, name text NOT NULL);
CREATE TABLE topic_tags (topic_id integer NOT NULL REFERENCES topics, tag_id integer NOT NULL REFERENCES tags, PRIMARY KEY (topic_id, tag_id));
CREATE TABLE topic_users (topic_id integer NOT NULL REFERENCES topics, user_id integer NOT NULL REFERENCES users,
  last_read_post_number integer NOT NULL, PRIMARY KEY (topic_id, user_id));
CREATE TABLE posts (id integer PRIMARY KEY, topic_id integer NOT NULL REFERENCES topics, user_id integer NOT NULL REFERENCES users,
  post_number integer NOT NULL, raw text NOT NULL, like_count integer NOT NULL DEFAULT 0, hidden boolean NOT NULL DEFAULT false,
  deleted_at timestamp, created_at timestamp NOT NULL);
CREATE INDEX topics_recent ON topics (created_at DESC, id DESC) WHERE visible AND deleted_at IS NULL;
CREATE INDEX posts_topic_order ON posts (topic_id, post_number) WHERE deleted_at IS NULL AND NOT hidden;
CREATE INDEX topic_users_user ON topic_users (user_id, topic_id);

# frozen_string_literal: true

require_relative "test_helper"

class TransactionTest < QsqlTest
  def test_rescuing_a_server_error_cannot_report_a_rolled_back_write_as_committed
    q = queries { const_set(:Ratio, value("SELECT 1 / :n::int AS n")) }
    before = Forum::UserById.call(db, id: 1).name
    error = assert_raises(Qsql::TransactionRolledBack) do
      db.transaction do
        Forum::RenameUser.call(db, id: 1, name: "not committed")
        assert_raises(PG::DivisionByZero) { q::Ratio.call(db, n: 0) }
        :success
      end
    end
    assert_match(/rolled back.*rescue database errors outside db.transaction/, error.message)
    assert_equal PG::PQTRANS_IDLE, db.pg.transaction_status
    assert_equal before, Forum::UserById.call(db, id: 1).name
    assert_equal :committed, db.transaction { :committed }
  end

  def test_transaction_cannot_start_inside_pipeline
    before = Forum::UserById.call(db, id: 1).name
    error = assert_raises(Qsql::Error) do
      db.pipeline do |p|
        db.transaction do
          p.call(Forum::RenameUser, id: 1, name: "outside tx")
        end
      end
    end
    assert_includes error.message, "inside db.pipeline"
    assert_equal PG::PQTRANS_IDLE, db.pg.transaction_status
    assert_equal before, Forum::UserById.call(db, id: 1).name
  end

  def test_transaction_preserves_block_error_and_retires_when_rollback_fails
    conn = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact))
    orig_exec = conn.pg.method(:exec)
    conn.pg.define_singleton_method(:exec) do |sql, *args, &blk|
      raise PG::ConnectionBad, "rollback failed" if sql == "ROLLBACK"
      orig_exec.call(sql, *args, &blk)
    end
    error = assert_raises(RuntimeError) do
      conn.transaction { raise "original block error" }
    end
    assert_equal "original block error", error.message
    assert conn.pg.finished?
  ensure
    conn&.pg&.finish unless conn&.pg&.finished?
  end

  def test_transaction_retires_on_fatal_commit_error
    conn = Qsql::DB.new(PG.connect(db.pg.conninfo_hash.compact))
    orig_exec = conn.pg.method(:exec)
    conn.pg.define_singleton_method(:exec) do |sql, *args, &blk|
      raise PG::ConnectionBad, "commit lost connection" if sql == "COMMIT"
      orig_exec.call(sql, *args, &blk)
    end
    assert_raises(PG::ConnectionBad) { conn.transaction { :ok } }
    assert conn.pg.finished?
  ensure
    conn&.pg&.finish unless conn&.pg&.finished?
  end
end

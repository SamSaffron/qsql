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
end

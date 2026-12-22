# frozen_string_literal: true

module Qsql
  # Where the compiled columns are in the results of a process that is behind the schema, because a
  # migration added columns to its `SELECT t.*`. Loaders go on reading compiled positions.
  class Layout
    # positions[i] is where the result has the statement's column i.
    def initialize(statement, positions, size)
      @signature, @positions = statement.signature, positions.freeze
      coders = Array.new(size) # added columns are never read, so they need no decoder
      statement.result_map.coders.each_with_index { |coder, i| coders[positions[i]] = coder }
      @result_map = PG::TypeMapByColumn.new(coders)
    end

    # Reloading can compile other columns for SQL that this connection has already prepared.
    def for?(statement) = @signature.equal?(statement.signature)

    # Raises ArgumentError if the number of columns has changed again.
    def read(result)
      result.type_map = @result_map
      View.new(result, @positions)
    end

    # The PG::Result methods that loaders use, by compiled column.
    class View
      def initialize(result, positions)
        @result, @positions = result, positions
      end

      def nfields = @positions.size
      def ntuples = @result.ntuples
      def cmd_tuples = @result.cmd_tuples
      def getvalue(row, column) = @result.getvalue(row, @positions.fetch(column))
      def getisnull(row, column) = @result.getisnull(row, @positions.fetch(column))
      def column_values(column) = @result.column_values(@positions.fetch(column))
      def values = Array.new(ntuples) { |row| @positions.map { |position| @result.getvalue(row, position) } }
      def clear = @result.clear
    end
    private_constant :View
  end
  private_constant :Layout
end

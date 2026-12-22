# frozen_string_literal: true

require "set"
require "strscan"

module Qsql
  # The one place SQL text is read. Everything that is rewritten (binds, fragments, optional markers)
  # goes through this single-pass StringScanner lexer, so nothing inside a string, identifier or
  # comment is ever touched.
  #
  # Mirrors PostgreSQL's src/backend/parser/scan.l (with standard_conforming_strings = on and UTF-8
  # or US-ASCII SQL): unquoted identifiers consume `$` and non-ASCII characters (UTF-8 bytes
  # 0x80..0xFF, i.e. U+0080..U+10FFFF), dollar tags allow non-ASCII without `$`, line comments end
  # at `\r` or `\n`, nested block comments use a depth counter, E/U&/B/X/N prefixed literals only
  # start at a true token boundary, B/X strings have no `''` escape, and string continuations keep
  # the literal's scan state across newlines and `--` comments.
  # Named binds (`:name`) reject identifier characters and `:` immediately before `:` (so `x::int`,
  # `SELECT:foo`, and slices like `arr[1:hi]` / `arr[fooé:hi]` / `arr[foo$:hi]` are not binds,
  # while bind subscripts like `arr[:hi]` are; `arr[(1):hi]` is a documented trade-off that turns
  # `:hi` into a bind and fails closed at PostgreSQL).
  module SQL
    IDENT_START = "[A-Za-z_\\u{80}-\\u{10FFFF}]"
    IDENT_CONT  = "[A-Za-z0-9_$\\u{80}-\\u{10FFFF}]"
    DOLQ_CONT   = "[A-Za-z0-9_\\u{80}-\\u{10FFFF}]"

    SPACE_RE        = /[ \t\n\r\f\v]++/
    LINE_COMMENT_RE = /--[^\n\r]*+/
    BLOCK_DELIM_RE  = %r{/\*|\*/}
    STD_STR_CHUNK   = /[^']++/
    ESC_STR_CHUNK   = /[^'\\]++/
    DQUOTE_CHUNK    = /[^"]++/
    ANY_CHAR        = /./m
    # PostgreSQL quotecontinue keeps the string literal's state across newlines and `--` comments.
    QUOTE_CONTINUE  = /[ \t\f\v]*+(?:--[^\n\r]*+)?[\n\r](?:[ \t\n\r\f\v]++|--[^\n\r]*+[\n\r])*+'/
    WORD_RE         = /#{IDENT_START}#{IDENT_CONT}*+/
    # Trailing identifier characters belong to the number, as in PostgreSQL 16+ (which rejects them
    # as "trailing junk"). PostgreSQL 14/15 split `1FOR` into `1 FOR`; qsql requires 16+.
    NUMBER_RE       = /
      (?: 0[xX](?:_?[0-9a-fA-F])++
        | 0[oO](?:_?[0-7])++
        | 0[bB](?:_?[01])++
        | \d[\d_]*+(?:\.(?!\.)[\d_]*+)?(?:[eE][+-]?[\d_]++)? )
      (?:#{IDENT_START}#{IDENT_CONT}*+)?
    /x
    DOT_NUMBER_RE   = /\.\d[\d_]*+(?:[eE][+-]?[\d_]++)?(?:#{IDENT_START}#{IDENT_CONT}*+)?/
    DOLQ_OPEN_RE    = /\$(?:#{IDENT_START}#{DOLQ_CONT}*+)?\$/
    POSITIONAL_RE   = /\$\d++/
    FRAGMENT_RE     = /\{[A-Za-z0-9_]++\}/
    BIND_RE         = /:[a-z_][A-Za-z0-9_]*+(?!#{IDENT_CONT})/
    MARKER_RE       = %r{\A/\*([A-Za-z0-9_]++)\*/\z}

    # Bytes immediately before `:` that prevent starting a `:bind` (`IDENT_CONT` or `:`).
    BIND_BLOCKED_PREV = Array.new(256, false).tap do |a|
      (48..57).each { |b| a[b] = true }   # 0-9
      (65..90).each { |b| a[b] = true }   # A-Z
      (97..122).each { |b| a[b] = true }  # a-z
      a[95] = true                        # _
      a[36] = true                        # $
      a[58] = true                        # :
      (128..255).each { |b| a[b] = true } # non-ASCII UTF-8 bytes
    end.freeze

    private_constant :IDENT_START, :IDENT_CONT, :DOLQ_CONT, :SPACE_RE, :LINE_COMMENT_RE,
                     :BLOCK_DELIM_RE, :STD_STR_CHUNK, :ESC_STR_CHUNK, :DQUOTE_CHUNK, :ANY_CHAR,
                     :QUOTE_CONTINUE, :WORD_RE, :NUMBER_RE, :DOT_NUMBER_RE, :DOLQ_OPEN_RE,
                     :POSITIONAL_RE, :FRAGMENT_RE, :BIND_RE, :MARKER_RE, :BIND_BLOCKED_PREV

    # Names that cannot be Ruby keyword arguments, plus the two locals the generated code uses.
    RESERVED = %w[
      alias and begin break case class def defined do else elsif end ensure false for if in module
      next nil not or redo rescue retry return self super then true undef unless until when while yield
      __FILE__ __LINE__ __ENCODING__ db result _1 _2 _3 _4 _5 _6 _7 _8 _9
    ].freeze
    RESERVED_SET = RESERVED.to_set.freeze
    private_constant :RESERVED_SET

    # Statements that start with these only read, unless they also modify rows or lock them.
    READS = %w[select values table with explain show declare fetch move close].to_set.freeze
    SET_OPS = %w[union intersect except].to_set.freeze
    STRING_FOR_FUNCS = %w[substring overlay].to_set.freeze
    SUBQUERY_STARTS = %w[select values table with].to_set.freeze
    ANALYZE_SPELLING = %w[analyze analyse].to_set.freeze
    EXPLAIN_SAFE_OPTIONS = %w[
      verbose costs settings generic_plan buffers wal timing summary memory format serialize
    ].to_set.freeze
    DECLARE_CURSOR_OPTS = %w[binary asensitive insensitive scroll].to_set.freeze
    private_constant :SET_OPS, :STRING_FOR_FUNCS, :SUBQUERY_STARTS, :ANALYZE_SPELLING,
                     :EXPLAIN_SAFE_OPTIONS, :DECLARE_CURSOR_OPTS

    # Single-pass O(N) tokenizer yielding (kind, byte_start, byte_end) for every token in sql.
    # Kinds: :space, :line, :block, :string, :identifier, :dollar, :unterminated, :word, :number,
    # :cast, :positional, :fragment, :bind, :punct, :op.
    def self.each_token(sql, &block)
      validate_sql!(sql)
      return enum_for(:each_token, sql) unless block

      scan_tokens(sql, &block)
    end

    def self.scan_tokens(sql)
      sc = StringScanner.new(sql)
      while (b = sql.getbyte(pos = sc.pos))
        case b
        when 32, 9, 10, 13, 12, 11 # ' ', \t, \n, \r, \f, \v
          sc.skip(SPACE_RE)
          yield :space, pos, sc.pos
        when 45 # '-'
          if sql.getbyte(pos + 1) == 45
            sc.skip(LINE_COMMENT_RE)
            yield :line, pos, sc.pos
          else
            sc.pos = pos + 1
            yield :op, pos, sc.pos
          end
        when 47 # '/'
          if sql.getbyte(pos + 1) == 42 # '*'
            kind = scan_block_comment(sql, sc, pos)
            yield kind, pos, sc.pos
          else
            sc.pos = pos + 1
            yield :op, pos, sc.pos
          end
        when 39 # '\''
          kind = scan_standard_string(sql, sc, pos, 1)
          yield kind, pos, sc.pos
        when 34 # '"'
          kind = scan_quoted_identifier(sql, sc, pos, 1)
          yield kind, pos, sc.pos
        when 69, 101 # 'E', 'e'
          if sql.getbyte(pos + 1) == 39
            kind = scan_escape_string(sql, sc, pos)
            yield kind, pos, sc.pos
          else
            sc.skip(WORD_RE)
            yield :word, pos, sc.pos
          end
        when 66, 98, 88, 120 # 'B', 'b', 'X', 'x'
          if sql.getbyte(pos + 1) == 39
            kind = scan_bit_string(sql, sc, pos)
            yield kind, pos, sc.pos
          else
            sc.skip(WORD_RE)
            yield :word, pos, sc.pos
          end
        when 78, 110 # 'N', 'n'
          if sql.getbyte(pos + 1) == 39
            kind = scan_standard_string(sql, sc, pos, 2)
            yield kind, pos, sc.pos
          else
            sc.skip(WORD_RE)
            yield :word, pos, sc.pos
          end
        when 85, 117 # 'U', 'u'
          if sql.getbyte(pos + 1) == 38 # '&'
            nxt = sql.getbyte(pos + 2)
            if nxt == 39 # '\''
              kind = scan_standard_string(sql, sc, pos, 3)
              yield kind, pos, sc.pos
            elsif nxt == 34 # '"'
              kind = scan_quoted_identifier(sql, sc, pos, 3)
              yield kind, pos, sc.pos
            else
              sc.skip(WORD_RE)
              yield :word, pos, sc.pos
            end
          else
            sc.skip(WORD_RE)
            yield :word, pos, sc.pos
          end
        when 36 # '$'
          nxt = sql.getbyte(pos + 1)
          if nxt && nxt >= 48 && nxt <= 57 # '0'..'9'
            sc.skip(POSITIONAL_RE)
            yield :positional, pos, sc.pos
          elsif (delim = sc.scan(DOLQ_OPEN_RE))
            close_idx = sql.byteindex(delim, sc.pos)
            if close_idx
              sc.pos = close_idx + delim.bytesize
              yield :dollar, pos, sc.pos
            else
              sc.terminate
              yield :unterminated, pos, sc.pos
            end
          else
            sc.pos = pos + 1
            yield :op, pos, sc.pos
          end
        when 48..57 # '0'..'9'
          sc.skip(NUMBER_RE)
          yield :number, pos, sc.pos
        when 46 # '.'
          nxt = sql.getbyte(pos + 1)
          if nxt && nxt >= 48 && nxt <= 57
            sc.skip(DOT_NUMBER_RE)
            yield :number, pos, sc.pos
          elsif nxt == 46
            sc.pos = pos + 2
            yield :op, pos, sc.pos
          else
            sc.pos = pos + 1
            yield :punct, pos, sc.pos
          end
        when 58 # ':'
          if sql.getbyte(pos + 1) == 58
            sc.pos = pos + 2
            yield :cast, pos, sc.pos
          elsif !(pos.positive? && BIND_BLOCKED_PREV[sql.getbyte(pos - 1)]) && sc.skip(BIND_RE)
            yield :bind, pos, sc.pos
          else
            sc.pos = pos + 1
            yield :op, pos, sc.pos
          end
        when 123 # '{'
          if sc.skip(FRAGMENT_RE)
            yield :fragment, pos, sc.pos
          else
            sc.pos = pos + 1
            yield :op, pos, sc.pos
          end
        when 40, 41, 91, 93, 44, 59 # '(', ')', '[', ']', ',', ';'
          sc.pos = pos + 1
          yield :punct, pos, sc.pos
        when 65..90, 97..122, 95, 128..255 # A-Z, a-z, _, non-ASCII UTF-8
          sc.skip(WORD_RE)
          yield :word, pos, sc.pos
        else
          sc.pos = pos + 1
          yield :op, pos, sc.pos
        end
      end
    end
    private_class_method :scan_tokens

    def self.validate_sql!(sql)
      raise DefinitionError, "SQL must be a String" unless String === sql
      enc = sql.encoding
      unless (enc == Encoding::UTF_8 || enc == Encoding::US_ASCII || (enc.ascii_compatible? && sql.ascii_only?)) && sql.valid_encoding?
        raise DefinitionError, "SQL must be valid UTF-8 (got #{enc}#{sql.valid_encoding? ? "" : " with invalid bytes"})"
      end
      raise DefinitionError, "SQL must not contain NUL bytes" if sql.include?("\0")
      sql
    end
    private_class_method :validate_sql!

    def self.output_encoding(sql)
      sql.encoding == Encoding::US_ASCII ? Encoding::US_ASCII : Encoding::UTF_8
    end
    private_class_method :output_encoding

    def self.scan_block_comment(sql, sc, start)
      sc.pos = start + 2
      depth = 1
      while depth.positive?
        if sc.skip_until(BLOCK_DELIM_RE)
          if sql.getbyte(sc.pos - 1) == 42 # ended on "/*"
            depth += 1
          else # ended on "*/"
            depth -= 1
          end
        else
          sc.terminate
          return :unterminated
        end
      end
      :block
    end
    private_class_method :scan_block_comment

    def self.scan_standard_string(sql, sc, start, prefix_len)
      sc.pos = start + prefix_len
      loop do
        sc.skip(STD_STR_CHUNK)
        return :unterminated unless sql.getbyte(sc.pos) == 39
        sc.pos += 1
        if sql.getbyte(sc.pos) == 39
          sc.pos += 1
        elsif !sc.skip(QUOTE_CONTINUE)
          return :string
        end
      end
    end
    private_class_method :scan_standard_string

    def self.scan_escape_string(sql, sc, start)
      sc.pos = start + 2
      loop do
        sc.skip(ESC_STR_CHUNK)
        byte = sql.getbyte(sc.pos)
        if byte == 92 # '\\'
          sc.pos += 1
          next_byte = sql.getbyte(sc.pos)
          return :unterminated unless next_byte
          if next_byte < 128
            sc.pos += 1
          else
            sc.skip(ANY_CHAR)
          end
        elsif byte == 39 # '\''
          sc.pos += 1
          if sql.getbyte(sc.pos) == 39
            sc.pos += 1
          elsif !sc.skip(QUOTE_CONTINUE)
            return :string
          end
        else
          return :unterminated
        end
      end
    end
    private_class_method :scan_escape_string

    # B'...' and X'...' in PostgreSQL scan.l have no `''` escape, only `quotecontinue` or close.
    def self.scan_bit_string(sql, sc, start)
      sc.pos = start + 2
      loop do
        sc.skip(STD_STR_CHUNK)
        return :unterminated unless sql.getbyte(sc.pos) == 39
        sc.pos += 1
        return :string unless sc.skip(QUOTE_CONTINUE)
      end
    end
    private_class_method :scan_bit_string

    def self.scan_quoted_identifier(sql, sc, start, prefix_len)
      sc.pos = start + prefix_len
      loop do
        sc.skip(DQUOTE_CHUNK)
        return :unterminated unless sql.getbyte(sc.pos) == 34
        sc.pos += 1
        if sql.getbyte(sc.pos) == 34
          sc.pos += 1
        else
          return :identifier
        end
      end
    end
    private_class_method :scan_quoted_identifier

    def self.ends_in_line_comment?(sql)
      last = nil
      scan_tokens(sql) { |kind, _, _| last = kind }
      last == :line
    end
    private_class_method :ends_in_line_comment?

    # True when sql contains any positional `$n` parameter outside strings, identifiers and comments.
    def self.positional_param?(sql)
      validate_sql!(sql)
      scan_tokens(sql) { |kind, _, _| return true if kind == :positional }
      false
    end

    # Replace {name} with its fragment.
    def self.expand(sql, fragments, strip: false)
      validate_sql!(sql)
      # Validate first: String#strip also removes NULs and can raise on invalid UTF-8.
      sql = sql.strip if strip
      out = String.new(capacity: sql.bytesize, encoding: output_encoding(sql))
      cursor = 0
      scan_tokens(sql) do |kind, start, stop|
        next unless kind == :fragment
        out << sql.byteslice(cursor, start - cursor) if start > cursor
        name = sql.byteslice(start + 1, stop - start - 2)
        replacement = fragments.fetch(name) { raise DefinitionError, "unknown fragment {#{name}}; declared: #{fragments.keys.inspect}" }
        yield name, out.bytesize + replacement.bytesize if block_given?
        validate_sql!(replacement)
        out << replacement
        out << "\n" if ends_in_line_comment?(replacement)
        cursor = stop
      end
      out << sql.byteslice(cursor, sql.bytesize - cursor) if cursor < sql.bytesize
      out
    end

    # Inline a fixed read, not its numbered/prepared SQL. Neutralize leftover
    # marker-shaped comments so a parent's optional part can't patch the child.
    def self.subquery(sql, binds)
      validate_sql!(sql)
      # Keep the read one operand even next to UNION/INTERSECT or an outer
      # ORDER BY/LIMIT. An explicit pair in the consumer is fine too.
      out = String.new(capacity: sql.bytesize + 2, encoding: output_encoding(sql)) << "("
      cursor = 0
      scan_tokens(sql) do |kind, start, stop|
        case kind
        when :punct
          raise DefinitionError, "omit semicolons in subqueries" if sql.getbyte(start) == 59
          next
        when :bind
          name = sql.byteslice(start + 1, stop - start - 1).to_sym
          replacement = ":#{binds.fetch(name)}"
        when :block
          marker = sql.byteslice(start, stop - start)[MARKER_RE, 1]
          next unless marker
          replacement = "/* #{marker} */"
        else
          next
        end
        out << sql.byteslice(cursor, start - cursor) << replacement
        raise DefinitionError, "renamed subquery exceeds #{Subquery::MAX_BYTES} bytes" if out.bytesize > Subquery::MAX_BYTES
        cursor = stop
      end
      out << sql.byteslice(cursor, sql.bytesize - cursor)
      out << "\n" if ends_in_line_comment?(sql)
      out << ")"
      raise DefinitionError, "renamed subquery exceeds #{Subquery::MAX_BYTES} bytes" if out.bytesize > Subquery::MAX_BYTES
      out
    end

    # Is there a /*name*/ marker outside strings and other comments?
    def self.marker?(sql, name)
      validate_sql!(sql)
      target = "/*#{name}*/"
      target_len = target.bytesize
      scan_tokens(sql) do |kind, start, stop|
        return true if kind == :block && stop - start == target_len && sql.byteslice(start, target_len) == target
      end
      false
    end

    # All /*name*/ markers outside strings, identifiers and other comments, in appearance order.
    def self.markers(sql)
      validate_sql!(sql)
      seen = {}
      found = []
      scan_tokens(sql) do |kind, start, stop|
        next unless kind == :block
        name = sql.byteslice(start, stop - start)[MARKER_RE, 1]
        if name && !seen[name]
          seen[name] = true
          found << name
        end
      end
      found
    end

    # Switch each /*name*/ marker on (its SQL) or off. An off marker alone on its line takes the line with it.
    def self.switch(sql, markers, replacements, max_bytes = nil)
      validate_sql!(sql)
      replacements.each_value { |v| validate_sql!(v) if v }
      marker_set = Set === markers ? markers : markers.to_set
      out = String.new(capacity: sql.bytesize, encoding: output_encoding(sql))
      cursor = 0
      has_off = false
      scan_tokens(sql) do |kind, start, stop|
        next unless kind == :block
        raw = sql.byteslice(start, stop - start)[MARKER_RE, 1]
        next unless raw
        name = raw.to_sym
        next unless marker_set.include?(name)

        out << sql.byteslice(cursor, start - cursor) if start > cursor
        if (replacement = replacements[name])
          if max_bytes && out.bytesize + replacement.bytesize > max_bytes
            raise DefinitionError, "expanded optional parts exceed #{max_bytes} bytes"
          end
          out << replacement
          out << "\n" if ends_in_line_comment?(replacement)
        else
          out << "\0"
          has_off = true
        end
        cursor = stop
      end
      out << sql.byteslice(cursor, sql.bytesize - cursor) if cursor < sql.bytesize
      if max_bytes && out.bytesize > max_bytes
        raise DefinitionError, "expanded optional parts exceed #{max_bytes} bytes"
      end
      return out unless has_off
      out.gsub(/(?:\A|(?<=[\r\n]))[ \t]*+\0[ \t]*+(?:\r\n|\n|\r)/, "").delete("\0")
    end

    # What can follow a `*` that ends a result list. An operand makes it multiplication instead.
    AFTER_LIST = %w[, ; ) from into where group having window union intersect except order limit offset fetch for].to_set.freeze
    BEFORE_STAR = %w[. , select distinct all returning].to_set.freeze
    private_constant :AFTER_LIST, :BEFORE_STAR

    # Does the statement's own result list have a `*`, `t.*` or TABLE? Stars in parentheses (count(*),
    # subqueries, CTEs) don't decide its columns, nor do those before RETURNING.
    def self.result_star?(sql)
      validate_sql!(sql)
      depth = 0
      outer = nil # depth of the outermost query, which can itself be in parentheses
      before = nil
      star = undecided = false
      scan_tokens(sql) do |kind, start, stop|
        next if kind == :space || kind == :line || kind == :block
        token = sql.byteslice(start, stop - start).downcase(:ascii)
        depth -= 1 if kind == :punct && token == ")"
        outer ||= depth if kind == :word
        if depth == outer
          star ||= undecided && AFTER_LIST.include?(token)
          undecided = false
          if kind == :op && token == "*"
            star ||= BEFORE_STAR.include?(before)
            undecided = before == ")" # DISTINCT ON (a) * or (a) * b
          elsif kind == :word && token == "returning"
            star = false
          elsif kind == :word && token == "table" && before != "as"
            star = true
          end
          before = token
        end
        depth += 1 if kind == :punct && token == "("
      end
      star || undecided
    end

    # Strip comments, literals, quoted identifiers and binds for keyword scans.
    def self.code(sql)
      validate_sql!(sql)
      out = String.new(capacity: sql.bytesize, encoding: output_encoding(sql))
      cursor = 0
      scan_tokens(sql) do |kind, start, stop|
        case kind
        when :string, :identifier, :line, :block, :dollar, :positional, :fragment, :bind
          out << sql.byteslice(cursor, start - cursor) if start > cursor
          out << " "
          cursor = stop
        end
      end
      out << sql.byteslice(cursor, sql.bytesize - cursor) if cursor < sql.bytesize
      out
    end

    # nil for a read, else the word that makes it a write. Decided from the SQL, not from how the
    # query is declared: an UPDATE ... RETURNING read with `one` is still a write, and so is a SELECT
    # that takes row locks (FOR UPDATE/SHARE), which PostgreSQL refuses in a read-only transaction.
    # A function that writes (SELECT nextval(...)) cannot be seen from the text.
    def self.write_reason(sql)
      validate_sql!(sql)
      kinds = []
      texts = []
      match_paren = {}
      paren_stack = []
      statements = []
      stmt_start = 0

      scan_tokens(sql) do |kind, start, stop|
        return "UNTERMINATED" if kind == :unterminated
        next if kind == :space || kind == :line || kind == :block

        if kind == :punct && stop - start == 1 && sql.getbyte(start) == 59 # ';'
          if kinds.size > stmt_start
            statements << [stmt_start, kinds.size]
            stmt_start = kinds.size
          end
          paren_stack.clear
          next
        end

        idx = kinds.size
        case kind
        when :word
          kinds << :word
          texts << sql.byteslice(start, stop - start).downcase(:ascii)
        when :identifier
          kinds << :ident
          texts << nil
        when :string, :dollar
          kinds << :string
          texts << nil
        when :number
          kinds << :number
          texts << nil
        when :bind, :positional, :fragment
          kinds << :bind
          texts << nil
        when :cast
          kinds << :cast
          texts << "::"
        when :punct
          tok = sql.byteslice(start, stop - start)
          if tok == "("
            paren_stack << idx
          elsif tok == ")"
            if (open_idx = paren_stack.pop)
              match_paren[open_idx] = idx
            end
          end
          kinds << :punct
          texts << tok
        else # :op
          kinds << :op
          texts << sql.byteslice(start, stop - start)
        end
      end

      statements << [stmt_start, kinds.size] if kinds.size > stmt_start

      statements.each do |from, to|
        reason = check_statement_write_reason(kinds, texts, match_paren, from, to)
        return reason if reason
      end
      nil
    end

    def self.check_statement_write_reason(kinds, texts, match_paren, stmt_from, stmt_to)
      work = [[:stmt, stmt_from, stmt_to]]
      fallback = nil

      while (item = work.pop)
        mode, from, to = item
        next if from >= to

        if mode == :scan
          reason = scan_query_tokens(kinds, texts, match_paren, from, to, check_into: false, work: work)
          return reason if reason
          next
        end

        # Peel wrapping parenthesized statements linearly without recursion.
        while kinds[from] == :punct && texts[from] == "(" && match_paren[from] == to - 1
          from += 1
          to -= 1
          return "(" if from >= to
        end

        if kinds[from] == :punct && texts[from] == "("
          close = match_paren[from]
          return "(" unless close && close < to
          return "(" if from + 1 == close

          rest_from = close + 1
          if rest_from < to
            if kinds[rest_from] == :word && SET_OPS.include?(texts[rest_from])
              op_word = texts[rest_from]
              next_from = rest_from + 1
              if next_from < to && kinds[next_from] == :word && (texts[next_from] == "all" || texts[next_from] == "distinct")
                next_from += 1
              end
              return op_word.upcase(:ascii) if next_from >= to
              work << [:stmt, next_from, to]
            else
              work << [:scan, rest_from, to]
            end
          end
          work << [:stmt, from + 1, close]
          next
        end

        unless kinds[from] == :word
          return (texts[from] || kinds[from].to_s).upcase(:ascii)
        end

        first = texts[from]
        return first.upcase(:ascii) unless READS.include?(first)

        case first
        when "explain"
          reason = explain_write_reason(kinds, texts, match_paren, from, to, work)
          if reason == :analyze
            fallback ||= "EXPLAIN ANALYZE"
          elsif reason
            return reason
          end
        when "with"
          reason = with_write_reason(kinds, texts, match_paren, from, to, work)
          return reason if reason
        when "declare"
          reason = declare_write_reason(kinds, texts, from, to, work)
          return reason if reason
        when "select", "values", "table"
          reason = scan_query_tokens(kinds, texts, match_paren, from, to, check_into: first == "select", work: work)
          return reason if reason
        end
      end

      fallback
    end
    private_class_method :check_statement_write_reason

    def self.explain_write_reason(kinds, texts, match_paren, from, to, work)
      i = from + 1
      analyze = false
      if i < to && kinds[i] == :punct && texts[i] == "("
        close = match_paren[i]
        return "EXPLAIN" unless close && close < to
        opt = i + 1
        return "EXPLAIN" if opt >= close
        loop do
          return "EXPLAIN" unless opt < close && kinds[opt] == :word
          name = texts[opt]
          if ANALYZE_SPELLING.include?(name)
            analyze = true
          elsif !EXPLAIN_SAFE_OPTIONS.include?(name)
            return "EXPLAIN"
          end
          opt += 1
          if opt < close && !(kinds[opt] == :punct && texts[opt] == ",")
            if kinds[opt] == :word || kinds[opt] == :string || kinds[opt] == :ident || kinds[opt] == :number
              opt += 1
            elsif kinds[opt] == :op && (texts[opt] == "+" || texts[opt] == "-") && opt + 1 < close && kinds[opt + 1] == :number
              opt += 2
            else
              return "EXPLAIN"
            end
          end
          break if opt == close
          return "EXPLAIN" unless kinds[opt] == :punct && texts[opt] == ","
          opt += 1
          return "EXPLAIN" if opt == close
        end
        i = close + 1
      else
        while i < to && kinds[i] == :word && (ANALYZE_SPELLING.include?(texts[i]) || texts[i] == "verbose")
          analyze = true if ANALYZE_SPELLING.include?(texts[i])
          i += 1
        end
      end
      return "EXPLAIN" if i >= to
      work << [:stmt, i, to]
      analyze ? :analyze : nil
    end
    private_class_method :explain_write_reason

    def self.declare_write_reason(kinds, texts, from, to, work)
      i = from + 1
      return "DECLARE" unless i < to && (kinds[i] == :word || kinds[i] == :ident)
      i += 1 # cursor name
      while i < to && kinds[i] == :word
        if texts[i] == "no" && i + 1 < to && kinds[i + 1] == :word && texts[i + 1] == "scroll"
          i += 2
        elsif DECLARE_CURSOR_OPTS.include?(texts[i])
          i += 1
        else
          break
        end
      end
      return "DECLARE" unless i < to && kinds[i] == :word && texts[i] == "cursor"
      i += 1
      if i + 1 < to && kinds[i] == :word && texts[i] == "without" && kinds[i + 1] == :word && texts[i + 1] == "hold"
        i += 2
      elsif i + 1 < to && kinds[i] == :word && texts[i] == "with" && kinds[i + 1] == :word && texts[i + 1] == "hold"
        return "DECLARE"
      end
      return "DECLARE" unless i < to && kinds[i] == :word && texts[i] == "for"
      i += 1
      return "DECLARE" if i >= to
      work << [:stmt, i, to]
      nil
    end
    private_class_method :declare_write_reason

    def self.with_write_reason(kinds, texts, match_paren, from, to, work)
      i = from + 1
      # `WITH recursive AS (...)` / `WITH recursive(x) AS (...)` names a CTE `recursive`,
      # whereas `WITH RECURSIVE cte ...` uses the RECURSIVE keyword.
      if i + 1 < to && kinds[i] == :word && texts[i] == "recursive" &&
         !(kinds[i + 1] == :word && texts[i + 1] == "as") &&
         !(kinds[i + 1] == :punct && texts[i + 1] == "(")
        i += 1
      end

      cte_ranges = []
      loop do
        return "WITH" unless i < to && (kinds[i] == :word || kinds[i] == :ident)
        i += 1 # CTE name
        if i < to && kinds[i] == :punct && texts[i] == "("
          close = match_paren[i]
          return "WITH" unless close && close < to
          i = close + 1
        end
        return "WITH" unless i < to && kinds[i] == :word && texts[i] == "as"
        i += 1
        if i + 1 < to && kinds[i] == :word && texts[i] == "not" && kinds[i + 1] == :word && texts[i + 1] == "materialized"
          i += 2
        elsif i < to && kinds[i] == :word && texts[i] == "materialized"
          i += 1
        end
        return "WITH" unless i < to && kinds[i] == :punct && texts[i] == "("
        close = match_paren[i]
        return "WITH" unless close && close < to
        return "WITH" if i + 1 == close
        cte_ranges << [i + 1, close]
        i = close + 1

        if i < to && kinds[i] == :word && texts[i] == "search"
          return "WITH" unless i + 4 < to &&
            kinds[i + 1] == :word && (texts[i + 1] == "breadth" || texts[i + 1] == "depth") &&
            kinds[i + 2] == :word && texts[i + 2] == "first" &&
            kinds[i + 3] == :word && texts[i + 3] == "by"
          j = i + 4
          return "WITH" unless j < to && (kinds[j] == :word || kinds[j] == :ident)
          j += 1
          while j < to && kinds[j] == :punct && texts[j] == ","
            j += 1
            return "WITH" unless j < to && (kinds[j] == :word || kinds[j] == :ident)
            j += 1
          end
          return "WITH" unless j + 1 < to && kinds[j] == :word && texts[j] == "set" &&
            (kinds[j + 1] == :word || kinds[j + 1] == :ident)
          i = j + 2
        end

        if i < to && kinds[i] == :word && texts[i] == "cycle"
          j = i + 1
          return "WITH" unless j < to && (kinds[j] == :word || kinds[j] == :ident)
          j += 1
          while j < to && kinds[j] == :punct && texts[j] == ","
            j += 1
            return "WITH" unless j < to && (kinds[j] == :word || kinds[j] == :ident)
            j += 1
          end
          return "WITH" unless j + 1 < to && kinds[j] == :word && texts[j] == "set" &&
            (kinds[j + 1] == :word || kinds[j + 1] == :ident)
          j += 2
          if j < to && kinds[j] == :word && texts[j] == "to"
            j += 1
            j += 1 while j < to && !(kinds[j] == :word && texts[j] == "default")
            return "WITH" unless j < to && kinds[j] == :word && texts[j] == "default"
            j += 1
            j += 1 while j < to && !(kinds[j] == :word && texts[j] == "using")
          end
          return "WITH" unless j + 1 < to && kinds[j] == :word && texts[j] == "using" &&
            (kinds[j + 1] == :word || kinds[j + 1] == :ident)
          i = j + 2
        end

        break unless i < to && kinds[i] == :punct && texts[i] == ","
        i += 1
      end

      return "WITH" if i >= to
      work << [:stmt, i, to]
      cte_ranges.reverse_each { |c_from, c_to| work << [:stmt, c_from, c_to] }
      nil
    end
    private_class_method :with_write_reason

    def self.scan_query_tokens(kinds, texts, match_paren, from, to, check_into:, work:)
      stack = []
      i = from
      while i < to
        kind = kinds[i]
        if kind == :punct
          tok = texts[i]
          if tok == "("
            if i + 1 < to && kinds[i + 1] == :word && texts[i + 1] == "with"
              close = match_paren[i]
              return "WITH" unless close && close < to
              work << [:stmt, i + 1, close]
              i = close + 1
              next
            end
            string_func =
              i > from &&
              kinds[i - 1] == :word &&
              STRING_FOR_FUNCS.include?(texts[i - 1]) &&
              !(i - 2 >= from && kinds[i - 2] == :punct && texts[i - 2] == ".") &&
              !(i + 1 < to && ((kinds[i + 1] == :punct && texts[i + 1] == "(") ||
                               (kinds[i + 1] == :word && SUBQUERY_STARTS.include?(texts[i + 1]))))
            stack << (string_func ? :string_func : :other)
          elsif tok == ")"
            stack.pop
          end
        elsif kind == :word && (i == from || !(kinds[i - 1] == :punct && texts[i - 1] == "."))
          tok = texts[i]
          if check_into && tok == "into" && stack.empty?
            return "SELECT INTO"
          elsif tok == "for" && stack.last != :string_func
            if i + 1 < to && kinds[i + 1] == :word
              nxt = texts[i + 1]
              if nxt == "update" ||
                 (nxt == "no" && i + 3 < to && kinds[i + 2] == :word && texts[i + 2] == "key" &&
                  kinds[i + 3] == :word && texts[i + 3] == "update")
                return "UPDATE"
              elsif nxt == "share" ||
                    (nxt == "key" && i + 2 < to && kinds[i + 2] == :word && texts[i + 2] == "share")
                return "FOR SHARE"
              end
            end
          end
        end
        i += 1
      end
      nil
    end
    private_class_method :scan_query_tokens

    # Session control must use a separate, synchronous boundary, not a named statement.
    # Flags DISCARD ALL and any DEALLOCATE (named or ALL), even after comments with any line ending.
    def self.session_reset?(sql)
      validate_sql!(sql)
      state = :start
      scan_tokens(sql) do |kind, start, stop|
        next if kind == :space || kind == :line || kind == :block
        if kind == :punct && stop - start == 1 && sql.getbyte(start) == 59 # ';'
          state = :start
        elsif state == :start
          if kind == :word
            word = sql.byteslice(start, stop - start).downcase(:ascii)
            return true if word == "deallocate"
            state = word == "discard" ? :after_discard : :rest
          else
            state = :rest
          end
        elsif state == :after_discard
          return true if kind == :word && sql.byteslice(start, stop - start).downcase(:ascii) == "all"
          state = :rest
        end
      end
      false
    end

    # Turn :name into $1, $2 ... => [sql, [names]]
    def self.number_binds(sql)
      validate_sql!(sql)
      names = []
      index = {}
      out = String.new(capacity: sql.bytesize, encoding: output_encoding(sql))
      cursor = 0
      scan_tokens(sql) do |kind, start, stop|
        if kind == :positional
          raise DefinitionError, "found #{sql.byteslice(start, stop - start)}; use :named binds only"
        elsif kind == :bind
          out << sql.byteslice(cursor, start - cursor) if start > cursor
          name = sql.byteslice(start + 1, stop - start - 1).to_sym
          num = (index[name] ||= (names << name; names.size))
          out << "$" << num.to_s
          cursor = stop
        end
      end
      out << sql.byteslice(cursor, sql.bytesize - cursor) if cursor < sql.bytesize
      reserved = names.find { |n| RESERVED_SET.include?(n.name) }
      raise DefinitionError, "bind :#{reserved} is a reserved word in Ruby; rename it" if reserved
      [out, names]
    end
  end
end

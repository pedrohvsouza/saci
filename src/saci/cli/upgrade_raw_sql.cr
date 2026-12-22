require "set"
require "compiler/crystal/syntax"

module Saci
  module CLI
    # Finds raw SQL results that 0.13 returned as `String` (exact decimals)
    # and that the code still treats as text. Reads the SQL behind each call
    # and reports only columns known to be numeric.
    module UpgradeRawSql
      RAW_CALLS = {"select_value", "select_rows", "select_values", "select_all", "find_by_sql"}

      # Methods that return the receiver, one of its rows or one of its values.
      PASS_THROUGH = {"not_nil!", "first", "first?", "last", "last?", "to_a", "compact", "flatten", "reverse", "uniq", "each", "each_with_index", "dup"}

      # One result read as text. `certain` is false when the SQL (or the
      # column) could not be determined.
      record Finding, line : Int32, certain : Bool

      record Column, name : String?, numeric : Bool?

      # What is known about an expression that comes from a raw query.
      record Source, columns : Array(Column)?, key : Int32 | String | Nil = nil do
        def at(key : Int32 | String) : Source
          Source.new(columns, key)
        end
      end

      def self.findings(source : String, numeric_columns : Set(String)) : Array(Finding)
        node = Crystal::Parser.new(source).parse
        index = Definitions.new
        node.accept(index)
        scanner = Scanner.new(index, Sql.new(numeric_columns))
        node.accept(scanner)
        scanner.findings.uniq(&.line)
      rescue Crystal::SyntaxException
        [] of Finding
      end

      # Column names declared as exact decimals in migrations, SQL files and
      # models.
      def self.numeric_columns(sources : Enumerable(String)) : Set(String)
        names = Set(String).new
        sources.each do |source|
          source.scan(/\b([a-z_][a-z0-9_]*)"?\s+(?:numeric|decimal)\b/i) { |m| names << m[1].downcase }
          source.scan(/\.(?:numeric|decimal)\s*\(?\s*[:"]([a-z_][a-z0-9_]*)/) { |m| names << m[1] }
          source.scan(/\badd_column\b[^\n]*[:"]([a-z_][a-z0-9_]*)"?\s*,\s*[:"](?:numeric|decimal)\b/) { |m| names << m[1] }
          source.scan(/\bcolumn\s+([a-z_][a-z0-9_]*)\s*:\s*BigDecimal\b/) { |m| names << m[1] }
        end
        names.subtract({"as", "is", "returns", "type"})
        names
      end

      # Classifies the result columns of a SQL statement.
      class Sql
        INTERPOLATION = "saci_interpolation__"

        def initialize(@numeric_columns : Set(String))
        end

        def numeric_column?(name : String) : Bool
          @numeric_columns.includes?(name.downcase)
        end

        # Result columns, nil when the statement is not understood.
        def columns(sql : String) : Array(Column)?
          text = sql.gsub(/--[^\n]*/, " ").gsub(/'(?:[^']|'')*'/, "''").gsub(/\s+/, " ").strip
          list = result_list(text) || return nil
          split(list, /\G,/).map { |expr| column(expr.strip) }
        end

        private def result_list(text : String) : String?
          start = find(text, /\G(?:SELECT|RETURNING)\b/i) || return nil
          from = start + (text[start..].starts_with?(/SELECT/i) ? 6 : 9)
          rest = text[from..].sub(/\A\s*DISTINCT\b(?:\s+ON\s*\([^)]*\))?/i, "")
          stop = find(rest, /\G(?:FROM|WHERE|GROUP|ORDER|LIMIT|UNION)\b/i)
          (stop ? rest[0...stop] : rest).strip
        end

        private def column(expr : String) : Column
          name = nil
          if m = expr.match(/\A(.+?)\s+AS\s+"?(\w+)"?\z/i)
            expr, name = m[1], m[2]
          elsif m = expr.match(/\A(.+\))\s+"?(\w+)"?\z/)
            expr, name = m[1], m[2]
          elsif m = expr.match(/\A(?:"?\w+"?\.)*"?(\w+)"?\z/)
            name = m[1]
          end
          Column.new(name.try(&.downcase), numeric?(expr))
        end

        # nil when the type cannot be told from the text.
        private def numeric?(expr : String) : Bool?
          expr = expr.strip
          return nil if expr.empty? || expr.ends_with?('*') || expr == INTERPOLATION
          if m = expr.match(/::\s*"?([a-z_][a-z0-9_ ]*)"?(?:\s*\([^()]*\))?(?:\[\])?\z/i)
            return !!m[1].match(/\A(?:numeric|decimal)\b/i) && !expr.ends_with?("[]")
          end
          if expr.starts_with?('(') && closing(expr, 0) == expr.size - 1
            inner = expr[1...-1].strip
            return columns(inner).try(&.first?).try(&.numeric) if inner.matches?(/\A(?:SELECT|WITH)\b/i)
            return numeric?(inner)
          end
          return case_numeric?(expr) if expr.matches?(/\ACASE\b/i)
          return false if find(expr, /\G(?:\|\||[=<>]|(?:AND|OR|NOT|IS|IN|LIKE|ILIKE|BETWEEN)\b)/i)

          operands = split(expr, /\G[+\-*\/%]/).reject(&.blank?)
          return any_numeric(operands) if operands.size > 1

          if m = expr.match(/\A([a-z_]\w*)\s*\(/i)
            open = m[0].size - 1
            close = closing(expr, open) || return nil
            return nil unless expr[close + 1..].matches?(/\A\s*(?:(?:OVER|FILTER|WITHIN)\b.*)?\z/i)
            return function_numeric?(m[1].downcase, expr[open + 1...close])
          end
          return nil if expr.includes?(INTERPOLATION)
          if m = expr.match(/(?:\A|\.)"?(\w+)"?\z/)
            return numeric_column?(m[1])
          end
          false
        end

        private def function_numeric?(name : String, body : String) : Bool?
          args = split(body.sub(/\A\s*DISTINCT\b/i, ""), /\G,/)
          case name
          when "cast"
            !!body.match(/\bAS\s+(?:numeric|decimal)\b/i)
          when "sum", "avg"
            arg = args.first?.try(&.strip) || return nil
            return true if arg.matches?(/::\s*bigint\z/i)
            return name == "avg" if arg.matches?(/\A\d+\z|\ACASE\b.*\bTHEN \d+(?: ELSE \d+)? END\z/i)
            arg.matches?(/::[a-z0-9_ ]+\z/i) && numeric?(arg) == false ? false : true
          when "round", "trunc"
            args.size > 1 ? true : numeric?(args.first? || "")
          when "ceil", "ceiling", "floor", "abs", "max", "min", "nullif", "sqrt", "power", "mod"
            numeric?(args.first? || "")
          when "coalesce", "greatest", "least"
            any_numeric(args)
          else
            false
          end
        end

        private def case_numeric?(expr : String) : Bool?
          any_numeric(expr.scan(/\b(?:THEN|ELSE)\s+(.*?)(?=\s+(?:WHEN|ELSE|END)\b)/i).map(&.[1]))
        end

        private def any_numeric(exprs : Array(String)) : Bool?
          results = exprs.map { |expr| numeric?(expr) }
          return true if results.includes?(true)
          results.includes?(nil) ? nil : false
        end

        # Splits on *separator* outside parentheses.
        private def split(text : String, separator : Regex) : Array(String)
          parts = [] of String
          while index = find(text, separator)
            parts << text[0...index]
            text = text[index + 1..]
          end
          parts << text
        end

        # Index of the first match of *pattern* (anchored with `\G`) outside
        # parentheses.
        private def find(text : String, pattern : Regex) : Int32?
          depth = 0
          previous = ' '
          text.each_char_with_index do |char, index|
            case char
            when '(' then depth += 1
            when ')' then depth -= 1
            else
              word = char.ascii_letter? && (previous.ascii_alphanumeric? || previous == '_' || previous == '.')
              return index if depth == 0 && !word && pattern.match(text, index)
            end
            previous = char
          end
          nil
        end

        private def closing(text : String, open : Int32) : Int32?
          depth = 0
          (open...text.size).each do |index|
            case text[index]
            when '(' then depth += 1
            when ')'
              depth -= 1
              return index if depth == 0
            end
          end
          nil
        end
      end

      # Constants holding SQL, and methods that forward their first argument
      # to a raw query and return its result.
      class Definitions < Crystal::Visitor
        getter constants = {} of String => Crystal::ASTNode
        getter wrappers = Set(String).new

        def visit(node : Crystal::Assign)
          if (target = node.target).is_a?(Crystal::Path)
            constants[target.names.last] = node.value
          end
          true
        end

        def visit(node : Crystal::Def)
          body = node.body
          body = body.expressions.last? if body.is_a?(Crystal::Expressions)
          returns_value = node.return_type.try(&.to_s.includes?("Value")) != false
          if returns_value && body.is_a?(Crystal::Call) && RAW_CALLS.includes?(body.name) && body.named_args.nil?
            argument = body.args.first?
            if argument.is_a?(Crystal::Var) && argument.name == node.args.first?.try(&.name)
              wrappers << node.name
            end
          end
          true
        end

        def visit(node : Crystal::ASTNode)
          true
        end
      end

      class Scanner < Crystal::Visitor
        getter findings = [] of Finding

        def initialize(@definitions : Definitions, @sql : Sql)
          @sources = {} of String => Source
          @texts = {} of String => String
        end

        def visit(node : Crystal::Def)
          sources, texts = @sources, @texts
          @sources, @texts = sources.dup, texts.dup
          node.args.each { |arg| forget(arg.name) }
          node.body.accept(self)
          @sources, @texts = sources, texts
          false
        end

        def visit(node : Crystal::Assign)
          node.value.accept(self)
          if name = variable(node.target)
            forget(name)
            if text = sql_text(node.value)
              @texts[name] = text
            elsif source = source_of(node.value)
              @sources[name] = source
            end
          end
          false
        end

        def visit(node : Crystal::Cast | Crystal::NilableCast)
          report(node, node.obj) if string_type?(node.to)
          true
        end

        def visit(node : Crystal::IsA)
          report(node, node.obj) if string_type?(node.const)
          true
        end

        def visit(node : Crystal::Case)
          if subject = node.cond
            node.whens.each do |branch|
              branch.conds.each { |cond| report(cond, subject) if string_type?(cond) }
            end
          end
          true
        end

        def visit(node : Crystal::StringInterpolation)
          node.expressions.each { |part| report(part, part) }
          true
        end

        def visit(node : Crystal::Call)
          if receiver = node.obj
            argument = node.args.first?
            case node.name
            when "to_s"
              report(node, receiver) if node.args.empty?
            when "==", "!="
              report(node, receiver) if string?(argument)
            when "should", "should_not"
              if argument.is_a?(Crystal::Call) && argument.name == "eq" && string?(argument.args.first?)
                report(node, receiver)
              end
            end
          end

          node.obj.try &.accept(self)
          node.args.each &.accept(self)
          node.named_args.try &.each &.accept(self)
          node.block.try { |block| scan_block(node, block) }
          false
        end

        def visit(node : Crystal::ASTNode)
          true
        end

        private def scan_block(call : Crystal::Call, block : Crystal::Block) : Nil
          source = call.obj.try { |receiver| source_of(receiver) }
          block.args.each_with_index do |arg, index|
            forget(arg.name)
            next unless source
            if block.args.size == 1 || (index == 0 && call.name.includes?("with_"))
              @sources[arg.name] = source
            elsif !call.name.includes?("with_")
              @sources[arg.name] = source.at(index)
            end
          end
          block.body.accept(self)
          block.args.each { |arg| forget(arg.name) }
        end

        private def report(node : Crystal::ASTNode, subject : Crystal::ASTNode) : Nil
          source = source_of(subject) || return
          numeric = numeric?(source)
          return if numeric == false
          line = node.location.try(&.line_number) || subject.location.try(&.line_number) || return
          line = subject.end_location.try(&.line_number) || line if node.is_a?(Crystal::Cast | Crystal::NilableCast | Crystal::IsA)
          @findings << Finding.new(line, numeric == true)
        end

        private def numeric?(source : Source) : Bool?
          key = source.key
          columns = source.columns
          if key.is_a?(String)
            column = columns.try(&.find { |candidate| candidate.name == key.downcase })
            return column ? column.numeric : (@sql.numeric_column?(key) ? true : nil)
          end
          return nil unless columns
          return columns.first.numeric if columns.size == 1
          return columns[key]?.try(&.numeric) if key
          return true if columns.any?(&.numeric)
          columns.any?(&.numeric.nil?) ? nil : false
        end

        private def source_of(node : Crystal::ASTNode) : Source?
          case node
          when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar
            @sources[node.name]?
          when Crystal::Assign
            source_of(node.value)
          when Crystal::Expressions
            node.expressions.size == 1 ? source_of(node.expressions.first) : nil
          when Crystal::Call
            if RAW_CALLS.includes?(node.name) || (node.obj.nil? && @definitions.wrappers.includes?(node.name))
              return nil if node.named_args.try(&.any? { |arg| arg.name == "as" })
              text = node.args.first?.try { |arg| sql_text(arg) }
              return Source.new(text.try { |sql| @sql.columns(sql) })
            end
            receiver = node.obj || return nil
            case node.name
            when "[]", "[]?"
              source = source_of(receiver) || return nil
              case key = node.args.first?
              when Crystal::StringLiteral then source.at(key.value)
              when Crystal::SymbolLiteral then source.at(key.value)
              when Crystal::NumberLiteral
                (index = key.value.to_i?) ? source.at(index) : source
              else source
              end
            when .in?(PASS_THROUGH)
              source_of(receiver)
            end
          end
        end

        private def sql_text(node : Crystal::ASTNode, depth : Int32 = 0) : String?
          return nil if depth > 5
          case node
          when Crystal::StringLiteral
            node.value
          when Crystal::StringInterpolation
            node.expressions.join do |part|
              part.is_a?(Crystal::StringLiteral) ? part.value : (sql_text(part, depth + 1) || Sql::INTERPOLATION)
            end
          when Crystal::Path
            @definitions.constants[node.names.last]?.try { |value| sql_text(value, depth + 1) }
          when Crystal::Var
            @texts[node.name]?
          when Crystal::Call
            receiver = node.obj
            case node.name
            when "+" then (left = receiver) && (right = node.args.first?) ? "#{sql_text(left, depth + 1) || return nil}#{sql_text(right, depth + 1) || Sql::INTERPOLATION}" : nil
            when "strip", "chomp", "squeeze"
              receiver ? sql_text(receiver, depth + 1) : nil
            end
          end
        end

        private def variable(node : Crystal::ASTNode) : String?
          case node
          when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar then node.name
          end
        end

        private def forget(name : String) : Nil
          @sources.delete(name)
          @texts.delete(name)
        end

        private def string?(node : Crystal::ASTNode?) : Bool
          node.is_a?(Crystal::StringLiteral | Crystal::StringInterpolation)
        end

        private def string_type?(node : Crystal::ASTNode) : Bool
          case node
          when Crystal::Path  then node.names.last == "String"
          when Crystal::Union then node.types.any? { |type| string_type?(type) }
          else                     false
          end
        end
      end
    end
  end
end

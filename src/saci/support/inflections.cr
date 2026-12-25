# Additional inflections layered onto `Saci::Record::Inflector`: extra word
# rules plus a small irregular table.
#
# `constantize` is intentionally not provided: Crystal has no runtime
# constant lookup/eval. Use a case/when registry or a macro in application
# code instead.
module Saci
  module Record
    module Inflector
      @@irregular : Hash(String, String)? = nil
      @@reverse_irregular : Hash(String, String)? = nil

      private def self.irregular_map : Hash(String, String)
        @@irregular ||= {
          "person"   => "people",
          "man"      => "men",
          "woman"    => "women",
          "child"    => "children",
          "sex"      => "sexes",
          "move"     => "moves",
          "zombie"   => "zombies",
          "mouse"    => "mice",
          "goose"    => "geese",
          "foot"     => "feet",
          "tooth"    => "teeth",
          "ox"       => "oxen",
          "datum"    => "data",
          "medium"   => "media",
          "analysis" => "analyses",
          "basis"    => "bases",
          "crisis"   => "crises",
          "thesis"   => "theses",
          "index"    => "indices",
          "matrix"   => "matrices",
          "vertex"   => "vertices",
          "leaf"     => "leaves",
          "wife"     => "wives",
          "life"     => "lives",
          "knife"    => "knives",
          "status"   => "statuses",
          "alias"    => "aliases",
          "quiz"     => "quizzes",
        }
      end

      private def self.reverse_irregular_map : Hash(String, String)
        @@reverse_irregular ||= irregular_map.to_h { |singular, plural| {plural, singular} }
      end

      # Redefines the ORM's suffix-only pluralizer with irregulars first.
      # (Crystal resolves reopened methods last-definition-wins.)
      def self.pluralize(word : String) : String
        return word if word.empty?
        lower = word.downcase
        if irregular = irregular_map[lower]?
          preserve_case(word, irregular)
        elsif (lower.ends_with?("lf") || lower.ends_with?("rf")) && lower.size > 2
          word[0...-1] + "ves"
        elsif lower.ends_with?("s") || lower.ends_with?("x") || lower.ends_with?("z") ||
              lower.ends_with?("ch") || lower.ends_with?("sh")
          word + "es"
        elsif lower.ends_with?("y") && lower.size > 1 && !"aeiou".includes?(lower[-2])
          word[0...-1] + "ies"
        else
          word + "s"
        end
      end

      # `pluralize("post")` / `pluralize("post", 2)`; count 1 keeps the word.
      def self.pluralize(word : String, count : Int) : String
        count == 1 ? word : pluralize(word)
      end

      def self.pluralize(word : String, count : Int64) : String
        count == 1 ? word : pluralize(word)
      end

      def self.plural(word : String) : String
        pluralize(word)
      end

      def self.singularize(word : String) : String
        return word if word.empty?
        lower = word.downcase
        if irregular = reverse_irregular_map[lower]?
          preserve_case(word, irregular)
        elsif lower.ends_with?("ies") && lower.size > 3
          word[0...-3] + "y"
        elsif lower.ends_with?("ives")
          word[0...-1]
        elsif lower.ends_with?("ves") && lower.size > 3
          word[0...-3] + "f"
        elsif lower.ends_with?("ses") || lower.ends_with?("xes") || lower.ends_with?("zes") ||
              lower.ends_with?("ches") || lower.ends_with?("shes")
          word[0...-2]
        elsif lower.ends_with?("ss")
          word
        elsif lower.ends_with?("s")
          word[0...-1]
        else
          word
        end
      end

      # "admin/user" -> "Admin::User"; "active_record" -> "ActiveRecord".
      def self.camelize(term : String, upper : Bool = true) : String
        camel = term.split('/').map do |part|
          part.split('_').map(&.capitalize).join
        end.join("::")
        upper ? camel : (camel.empty? ? camel : camel[0].downcase + camel[1..])
      end

      def self.humanize(term : String, capitalize : Bool = true) : String
        result = term.rchop("_id").gsub('_', ' ').strip
        capitalize ? result.capitalize : result
      end

      def self.titleize(term : String) : String
        humanize(term, capitalize: false).split.map(&.capitalize).join(' ')
      end

      def self.parameterize(term : String, separator : String = "-") : String
        ascii = String.build(term.bytesize) do |io|
          pending_sep = false
          wrote_any = false
          term.each_char do |ch|
            low = ch.downcase
            if ('a'..'z').includes?(low) || ('0'..'9').includes?(low)
              io << separator if pending_sep && wrote_any
              io << low
              wrote_any = true
              pending_sep = false
            else
              pending_sep = true
            end
          end
        end
        ascii.empty? ? separator : ascii
      end

      def self.classify(table_name : String) : String
        dot = table_name.rindex('.')
        slash = table_name.rindex('/')
        cut = if dot && slash
                dot > slash ? dot : slash
              else
                dot || slash
              end
        base = cut ? table_name[(cut + 1)..] : table_name
        camelize(singularize(base))
      end

      # "Admin::User" -> "admin_users" (namespaces become underscores).
      def self.tableize(class_name : String) : String
        pluralize(underscore(class_name).gsub('/', '_'))
      end

      def self.demodulize(class_name : String) : String
        class_name.split("::").last.split('/').last
      end

      def self.ordinalize(number : Int) : String
        abs = number.abs
        suffix = if (11..13).includes?(abs % 100)
                   "th"
                 else
                   case abs % 10
                   when 1 then "st"
                   when 2 then "nd"
                   when 3 then "rd"
                   else        "th"
                   end
                 end
        "#{number}#{suffix}"
      end

      def self.foreign_key(class_name : String, separate_class_id : Bool = false) : String
        base = underscore(demodulize(class_name))
        separate_class_id ? "#{base}_id" : (base.ends_with?("_id") ? base : "#{base}_id")
      end

      private def self.preserve_case(original : String, plural : String) : String
        original[0].ascii_uppercase? ? plural.capitalize : plural
      end
    end
  end
end

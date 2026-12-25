module Saci
  module Record
    module Inflector
      # "SpecAdminUser" -> "spec_admin_user"
      def self.underscore(name : String) : String
        s = name.includes?("::") ? name.gsub("::", "/") : name
        bytes = s.to_slice
        size = bytes.size
        return s if size == 0
        String.build(size + 8) do |io|
          i = 0
          while i < size
            b = bytes[i]
            if 65_u8 <= b <= 90_u8 # 'A'..'Z'
              if i > 0
                prev = bytes[i - 1]
                prev_lower_or_digit = (97_u8 <= prev <= 122_u8) || (48_u8 <= prev <= 57_u8)
                prev_upper_next_lower = (65_u8 <= prev <= 90_u8) && i + 1 < size && (97_u8 <= bytes[i + 1] <= 122_u8)
                io.write_byte(95_u8) if prev_lower_or_digit || prev_upper_next_lower
              end
              io.write_byte(b + 32_u8)
            else
              io.write_byte(b)
            end
            i += 1
          end
        end
      end

      def self.pluralize(word : String) : String
        return word if word.empty?
        if (word.ends_with?("lf") || word.ends_with?("rf")) && word.size > 2
          word[0...-1] + "ves"
        elsif word.ends_with?("s") || word.ends_with?("x") || word.ends_with?("z") || word.ends_with?("ch") || word.ends_with?("sh")
          word + "es"
        elsif word.ends_with?("y") && word.size > 1 && !"aeiou".includes?(word[-2].downcase)
          word[0...-1] + "ies"
        else
          word + "s"
        end
      end

      # "SpecUser" -> "spec_users"
      def self.tableize(class_name : String) : String
        pluralize(underscore(class_name.split("::").last))
      end
    end
  end
end

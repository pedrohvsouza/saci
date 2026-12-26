require "html"

module HTML
  # Most text on a page has nothing to escape: it is returned as it is instead
  # of copied.
  def self.escape(string : String) : String
    return string unless string.to_slice.any? { |byte| byte.unsafe_chr.in?('&', '<', '>', '"', '\'') }
    String.build(string.bytesize + 16) { |io| escape(string.to_slice, io) }
  end
end

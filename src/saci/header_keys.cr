require "http/server"
require "./scratch_buffer"

struct HTTP::Headers
  record Key, name : String do
    # Hashes the case-folded name eight bytes at a time. Every header read or
    # set on a request and its response goes through here.
    def hash(hasher)
      bytes = name.to_unsafe
      size = name.bytesize
      hasher = size.hash(hasher)
      while size >= 8
        word = uninitialized UInt64
        pointerof(word).as(UInt8*).copy_from(bytes, 8)
        hasher = Key.fold(word).hash(hasher)
        bytes += 8
        size -= 8
      end
      if size > 0
        word = 0_u64
        pointerof(word).as(UInt8*).copy_from(bytes, size)
        hasher = Key.fold(word).hash(hasher)
      end
      hasher
    end

    # `A-Z` to `a-z` and `_` to `-` in each byte, as `#==` compares them.
    @[AlwaysInline]
    def self.fold(word : UInt64) : UInt64
      low = word & 0x7f7f7f7f7f7f7f7f_u64
      ascii = ~word & 0x8080808080808080_u64
      upper = ascii & (low &+ 0x3f3f3f3f3f3f3f3f_u64) & ~(low &+ 0x2525252525252525_u64)
      word |= upper >> 2
      other = word ^ 0x5f5f5f5f5f5f5f5f_u64
      underscore = ~(((other & 0x7f7f7f7f7f7f7f7f_u64) &+ 0x7f7f7f7f7f7f7f7f_u64) | other) & 0x8080808080808080_u64
      word ^ ((underscore >> 7) &* 0x72_u64)
    end
  end

  # :nodoc:
  # Sets a header whose name and value were validated before, unless present.
  def __saci_set_default(key : Key, value : String) : Nil
    @hash.put_if_absent(key) { value }
  end

  # :nodoc:
  def __saci_write_to(io : IO) : Nil
    @hash.each do |key, value|
      case value
      in String
        io << key.name << ": " << value << "\r\n"
      in Array(String)
        value.each { |item| io << key.name << ": " << item << "\r\n" }
      end
    end
  end
end

class HTTP::Server::Response
  # The head goes out as one block instead of a write per name and value.
  protected def write_headers
    Saci::ScratchBuffer.open do |head|
      head << @version << ' ' << @status.code << ' ' << status_message << "\r\n"
      headers.__saci_write_to(head)
      head << "\r\n"
      @io.write(head.to_slice)
    end
    @wrote_headers = true
  end
end

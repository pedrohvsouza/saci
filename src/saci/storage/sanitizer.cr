module Saci
  module Storage
    # Pure-Crystal metadata stripping for JPEG, PNG and WebP uploads.
    #
    # Phone photos commonly carry EXIF GPS coordinates, camera details and
    # comments. `sanitize` removes that metadata without shelling out to
    # vips or ImageMagick:
    #
    # * JPEG: drops every APP1 (keeping a minimal Orientation tag when one
    #   was present), APP13 and COM segment;
    # * PNG: drops `eXIf`, `tEXt`, `iTXt` and `zTXt` chunks;
    # * WebP: drops `EXIF` and `XMP ` chunks, clears their VP8X flags and
    #   rewrites the RIFF size.
    #
    # Returns the cleaned bytes plus the displayed width and height (for
    # JPEG orientation 5-8 the axes are swapped, matching how browsers show
    # the image). Bytes that are not a supported image, or are truncated or
    # malformed, are returned unchanged with dimensions when they can be
    # read; parsing never reads out of bounds or loops on hostile input.
    #
    # ```
    # result = Saci::Storage::Sanitizer.sanitize(File.read("uploads/photo.jpg").to_slice)
    # result.bytes  # => gone: GPS, camera, comments; kept: Orientation 6
    # result.width  # displayed width
    # result.height # displayed height
    # ```
    module Sanitizer
      # A corrupt or truncated image segment. Handled internally by falling
      # back to the original bytes.
      private class Malformed < Exception
      end

      # Cleaned image bytes and their displayed dimensions (`nil` when the
      # input was not a recognised image).
      struct Result
        getter bytes : Bytes
        getter width : Int32?
        getter height : Int32?

        def initialize(@bytes : Bytes, @width : Int32?, @height : Int32?)
        end

        def to_tuple : Tuple(Bytes, Int32?, Int32?)
          {bytes, width, height}
        end
      end

      PNG_SIGNATURE = Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]

      # Bytes to remove from PNG images.
      PNG_METADATA_CHUNKS = {"eXIf", "tEXt", "iTXt", "zTXt"}

      # JPEG markers that carry EXIF/XMP metadata, Photoshop/IPTC data or
      # free-form comments.
      JPEG_APP1  = 0xE1_u8
      JPEG_APP13 = 0xED_u8
      JPEG_COM   = 0xFE_u8

      # Strips metadata from *data* and returns the cleaned bytes plus the
      # displayed dimensions. Returns the input unchanged when it is not a
      # JPEG, PNG or WebP, or when it is malformed.
      def self.sanitize(data : String) : Result
        sanitize(data.to_slice)
      end

      def self.sanitize(data : Bytes) : Result
        result = begin
          if jpeg?(data)
            sanitize_jpeg(data)
          elsif png?(data)
            sanitize_png(data)
          elsif webp?(data)
            sanitize_webp(data)
          else
            nil
          end
        rescue
          nil
        end
        return result if result
        if dims = Analysis.image_dimensions(data)
          Result.new(data, dims[0], dims[1])
        else
          Result.new(data, nil, nil)
        end
      end

      private def self.jpeg?(data : Bytes) : Bool
        data.size >= 4 && data[0] == 0xff_u8 && data[1] == 0xd8_u8 && data[2] == 0xff_u8
      end

      private def self.png?(data : Bytes) : Bool
        data.size >= PNG_SIGNATURE.size && data[0, PNG_SIGNATURE.size] == PNG_SIGNATURE
      end

      private def self.webp?(data : Bytes) : Bool
        data.size >= 12 && String.new(data[0, 4]) == "RIFF" && String.new(data[8, 4]) == "WEBP"
      end

      private def self.sanitize_jpeg(data : Bytes) : Result?
        io = IO::Memory.new(data.size)
        io.write_byte(0xff_u8)
        io.write_byte(0xd8_u8)
        pos = 2
        orientation : Int32? = nil
        orientation_emitted = false
        width : Int32? = nil
        height : Int32? = nil
        saw_sof = false

        while pos < data.size
          marker_start = pos
          raise Malformed.new("expected JPEG marker") unless data[pos] == 0xff_u8
          while pos < data.size && data[pos] == 0xff_u8
            pos += 1
          end
          raise Malformed.new("truncated JPEG marker") if pos >= data.size
          marker = data[pos]
          pos += 1
          raise Malformed.new("invalid JPEG marker") if marker == 0x00_u8

          if marker == 0xd9_u8 # EOI
            io.write_byte(0xff_u8)
            io.write_byte(0xd9_u8)
            io.write(data[pos, data.size - pos]) if pos < data.size
            break
          end

          if marker == 0xda_u8 # SOS: entropy-coded data runs to EOI
            len = read_u16_be(data, pos).to_i32
            raise Malformed.new("invalid JPEG SOS length") if len < 2 || pos + len > data.size
            scan_start = pos + len
            raise Malformed.new("truncated JPEG scan") unless contains_eoi?(data, scan_start)
            io.write(data[marker_start, data.size - marker_start])
            pos = data.size
            raise Malformed.new("JPEG has no frame header") unless saw_sof && width && height
            return Result.new(io.to_slice, *displayed_dimensions(width, height, orientation))
          end

          if marker == 0x01_u8 || (0xd0_u8 <= marker <= 0xd7_u8)
            io.write_byte(0xff_u8)
            io.write_byte(marker)
            next
          end

          len = read_u16_be(data, pos).to_i32
          raise Malformed.new("invalid JPEG segment length") if len < 2 || pos + len > data.size
          segment_end = pos + len
          payload = data[pos + 2, len - 2]

          case marker
          when JPEG_APP1
            if found = exif_orientation(payload)
              orientation ||= found
              unless orientation_emitted
                emit_orientation_only_exif(io, found)
                orientation_emitted = true
              end
            end
          when JPEG_APP13, JPEG_COM
            # Dropped.
          else
            if sof_marker?(marker)
              raise Malformed.new("truncated JPEG frame header") if len < 7
              height = read_u16_be(data, pos + 3).to_i32
              width = read_u16_be(data, pos + 5).to_i32
              raise Malformed.new("invalid JPEG dimensions") if width <= 0 || height <= 0
              saw_sof = true
            end
            io.write(data[marker_start, segment_end - marker_start])
          end
          pos = segment_end
        end

        raise Malformed.new("JPEG has no image data") unless saw_sof && width && height
        Result.new(io.to_slice, *displayed_dimensions(width, height, orientation))
      end

      private def self.contains_eoi?(data : Bytes, start : Int32) : Bool
        i = start
        last = data.size - 1
        while i < last
          return true if data[i] == 0xff_u8 && data[i + 1] == 0xd9_u8
          i += 1
        end
        false
      end

      private def self.sof_marker?(marker : UInt8) : Bool
        return false unless 0xc0_u8 <= marker <= 0xcf_u8
        marker != 0xc4_u8 && marker != 0xc8_u8 && marker != 0xcc_u8
      end

      private def self.displayed_dimensions(width : Int32, height : Int32, orientation : Int32?) : Tuple(Int32, Int32)
        if orientation && orientation.in?(5, 6, 7, 8)
          {height, width}
        else
          {width, height}
        end
      end

      # A minimal EXIF APP1 carrying only IFD0 Orientation (big-endian TIFF).
      private def self.emit_orientation_only_exif(io : IO, orientation : Int32) : Nil
        io.write(Bytes[0xff_u8, 0xe1_u8, 0x00_u8, 0x22_u8])
        io.write(Bytes[0x45_u8, 0x78_u8, 0x69_u8, 0x66_u8, 0x00_u8, 0x00_u8]) # "Exif\0\0"
        io.write(Bytes[0x4d_u8, 0x4d_u8, 0x00_u8, 0x2a_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x08_u8])
        io.write(Bytes[0x00_u8, 0x01_u8]) # IFD0: one entry
        io.write(Bytes[0x01_u8, 0x12_u8, 0x00_u8, 0x03_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x01_u8])
        io.write_byte(((orientation >> 8) & 0xff).to_u8)
        io.write_byte((orientation & 0xff).to_u8)
        io.write(Bytes[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8])
      end

      # Orientation (1..8) from an APP1 payload, or nil when the segment is
      # not EXIF or has no usable Orientation tag.
      private def self.exif_orientation(payload : Bytes) : Int32?
        return nil if payload.size < 14
        return nil unless String.new(payload[0, 6]) == "Exif\u0000\u0000"
        little = case {payload[6], payload[7]}
                 when {'I'.ord.to_u8, 'I'.ord.to_u8} then true
                 when {'M'.ord.to_u8, 'M'.ord.to_u8} then false
                 else                                     return nil
                 end
        tiff_start = 6
        return nil unless read_u16(payload, tiff_start + 2, little) == 42
        ifd_offset = read_u32(payload, tiff_start + 4, little).to_i64
        return nil if ifd_offset < 8
        ifd_pos = tiff_start.to_i64 + ifd_offset
        return nil if ifd_pos + 2 > payload.size
        entry_count = read_u16(payload, ifd_pos.to_i32, little).to_i32
        entry_pos = ifd_pos.to_i64 + 2
        count = 0
        while count < entry_count
          break if entry_pos + 12 > payload.size
          ep = entry_pos.to_i32
          tag = read_u16(payload, ep, little)
          type = read_u16(payload, ep + 2, little)
          value_count = read_u32(payload, ep + 4, little).to_i64
          if tag == 0x0112 && type == 3 && value_count >= 1
            value = if value_count * 2 <= 4
                      read_u16(payload, ep + 8, little).to_i32
                    else
                      value_offset = read_u32(payload, ep + 8, little).to_i64
                      abs = tiff_start.to_i64 + value_offset
                      return nil if abs + 2 > payload.size
                      read_u16(payload, abs.to_i32, little).to_i32
                    end
            return value.in?(1..8) ? value : nil
          end
          entry_pos += 12
          count += 1
        end
        nil
      rescue Malformed
        nil
      end

      private def self.sanitize_png(data : Bytes) : Result?
        io = IO::Memory.new(data.size)
        io.write(data[0, PNG_SIGNATURE.size])
        pos = PNG_SIGNATURE.size
        width : Int32? = nil
        height : Int32? = nil
        saw_iend = false

        while pos < data.size
          raise Malformed.new("truncated PNG chunk") if pos + 12 > data.size
          len = read_u32_be(data, pos).to_i64
          data_start = pos + 8
          chunk_end = data_start + len
          raise Malformed.new("truncated PNG chunk data") if chunk_end + 4 > data.size
          type = String.new(data[pos + 4, 4])
          if type == "IHDR"
            raise Malformed.new("truncated PNG IHDR") if len < 13
            w = read_u32_be(data, data_start).to_i64
            h = read_u32_be(data, data_start + 4).to_i64
            raise Malformed.new("invalid PNG dimensions") if w <= 0 || h <= 0 || w > Int32::MAX || h > Int32::MAX
            width = w.to_i32
            height = h.to_i32
          end
          unless PNG_METADATA_CHUNKS.includes?(type)
            io.write(data[pos, (chunk_end + 4 - pos).to_i32])
          end
          pos = (chunk_end + 4).to_i32
          if type == "IEND"
            saw_iend = true
            break
          end
        end

        raise Malformed.new("PNG has no IHDR") unless width && height
        raise Malformed.new("PNG has no IEND") unless saw_iend
        Result.new(io.to_slice, width, height)
      end

      private def self.sanitize_webp(data : Bytes) : Result?
        declared_size = read_u32_le(data, 4).to_i64
        limit = declared_size + 8
        raise Malformed.new("invalid WebP size") if limit < 12 || limit > data.size

        io = IO::Memory.new(data.size)
        io.write(data[0, 4])
        io.write(Bytes[0_u8, 0_u8, 0_u8, 0_u8])
        io.write(data[8, 4])

        pos = 12
        width : Int32? = nil
        height : Int32? = nil
        saw_bitstream = false
        saw_vp8x = false
        limit_i = limit.to_i32

        while pos < limit_i
          raise Malformed.new("truncated WebP chunk") if pos + 8 > limit_i
          fourcc = String.new(data[pos, 4])
          size = read_u32_le(data, pos + 4).to_i64
          data_start = pos + 8
          data_end = data_start + size
          raise Malformed.new("truncated WebP chunk data") if data_end > limit
          size_i = size.to_i32
          payload = data[data_start, size_i]

          case fourcc
          when "VP8X"
            raise Malformed.new("truncated WebP VP8X") if size_i < 10
            saw_vp8x = true
            width = read_u24_le(payload, 4) + 1
            height = read_u24_le(payload, 7) + 1
            flags = payload[0] & ~(0x08_u8 | 0x04_u8)
            io.write(data[pos, 4])
            write_u32_le(io, size_i.to_u32)
            io.write_byte(flags)
            io.write(payload[1, size_i - 1])
            io.write_byte(0_u8) if size_i.odd?
          when "EXIF", "XMP "
            # Dropped; VP8X flags are cleared above when present.
          else
            if fourcc == "VP8 " || fourcc == "VP8L"
              saw_bitstream = true
              if width.nil? || height.nil?
                if dims = webp_bitstream_dimensions(fourcc, payload)
                  width ||= dims[0]
                  height ||= dims[1]
                end
              end
            end
            io.write(data[pos, data_end.to_i32 - pos])
            io.write_byte(0_u8) if size_i.odd?
          end

          pos = next_webp_chunk_pos(data, data_end, limit_i, size)
        end

        raise Malformed.new("WebP has no image data") unless saw_bitstream || saw_vp8x
        raise Malformed.new("WebP has no dimensions") unless width && height
        result = io.to_slice
        riff_size = (result.size - 8).to_u32
        result[4] = (riff_size & 0xff_u32).to_u8
        result[5] = ((riff_size >> 8) & 0xff_u32).to_u8
        result[6] = ((riff_size >> 16) & 0xff_u32).to_u8
        result[7] = ((riff_size >> 24) & 0xff_u32).to_u8
        Result.new(result, width, height)
      end

      private def self.next_webp_chunk_pos(data : Bytes, data_end : Int64, limit : Int32, size : Int64) : Int32
        return data_end.to_i32 if (size & 1) == 0
        padded = data_end + 1
        unpadded = data_end
        if padded <= limit && (padded == limit || webp_chunk_fits?(data, padded.to_i32, limit))
          padded.to_i32
        elsif unpadded <= limit && (unpadded == limit || webp_chunk_fits?(data, unpadded.to_i32, limit))
          unpadded.to_i32
        elsif padded <= limit
          padded.to_i32
        elsif unpadded <= limit
          unpadded.to_i32
        else
          raise Malformed.new("WebP chunk extends past RIFF size")
        end
      end

      private def self.webp_chunk_fits?(data : Bytes, pos : Int32, limit : Int32) : Bool
        return false if pos < 12 || pos + 8 > limit
        size = read_u32_le(data, pos + 4).to_i64
        data_end = pos.to_i64 + 8 + size
        return false if data_end > limit
        return true if (size & 1) == 0 || data_end == limit
        data_end + 1 <= limit
      end

      private def self.webp_bitstream_dimensions(fourcc : String, payload : Bytes) : Tuple(Int32, Int32)?
        case fourcc
        when "VP8L"
          return nil if payload.size < 5
          bits = read_u32_le(payload, 1)
          w = ((bits & 0x3fff_u32) + 1).to_i32
          h = (((bits >> 14) & 0x3fff_u32) + 1).to_i32
          {w, h}
        when "VP8 "
          return nil if payload.size < 10
          i = 0
          while i + 7 <= payload.size
            if payload[i] == 0x9d_u8 && payload[i + 1] == 0x01_u8 && payload[i + 2] == 0x2a_u8
              w = read_u16_le(payload, i + 3) & 0x3fff
              h = read_u16_le(payload, i + 5) & 0x3fff
              return w > 0 && h > 0 ? {w, h} : nil
            end
            i += 1
          end
          nil
        else
          nil
        end
      end

      private def self.read_u16(data : Bytes, offset : Int32, little : Bool) : UInt16
        ensure_range(data, offset, 2)
        b0 = data[offset].to_u16
        b1 = data[offset + 1].to_u16
        little ? (b0 | (b1 << 8)) : ((b0 << 8) | b1)
      end

      private def self.read_u32(data : Bytes, offset : Int32, little : Bool) : UInt32
        ensure_range(data, offset, 4)
        b0 = data[offset].to_u32
        b1 = data[offset + 1].to_u32
        b2 = data[offset + 2].to_u32
        b3 = data[offset + 3].to_u32
        little ? (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) : ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
      end

      private def self.read_u16_be(data : Bytes, offset : Int32) : UInt16
        ensure_range(data, offset, 2)
        (data[offset].to_u16 << 8) | data[offset + 1].to_u16
      end

      private def self.read_u16_le(data : Bytes, offset : Int32) : Int32
        ensure_range(data, offset, 2)
        (data[offset].to_i32 | (data[offset + 1].to_i32 << 8))
      end

      private def self.read_u24_le(data : Bytes, offset : Int32) : Int32
        ensure_range(data, offset, 3)
        data[offset].to_i32 | (data[offset + 1].to_i32 << 8) | (data[offset + 2].to_i32 << 16)
      end

      private def self.read_u32_be(data : Bytes, offset : Int32) : UInt32
        ensure_range(data, offset, 4)
        (data[offset].to_u32 << 24) | (data[offset + 1].to_u32 << 16) |
          (data[offset + 2].to_u32 << 8) | data[offset + 3].to_u32
      end

      private def self.read_u32_le(data : Bytes, offset : Int32) : UInt32
        ensure_range(data, offset, 4)
        data[offset].to_u32 | (data[offset + 1].to_u32 << 8) |
          (data[offset + 2].to_u32 << 16) | (data[offset + 3].to_u32 << 24)
      end

      private def self.write_u32_le(io : IO, value : UInt32) : Nil
        io.write_byte((value & 0xff_u32).to_u8)
        io.write_byte(((value >> 8) & 0xff_u32).to_u8)
        io.write_byte(((value >> 16) & 0xff_u32).to_u8)
        io.write_byte(((value >> 24) & 0xff_u32).to_u8)
      end

      private def self.ensure_range(data : Bytes, offset : Int32, length : Int32) : Nil
        if offset < 0 || length < 0 || offset.to_i64 + length > data.size
          raise Malformed.new("read past end of image")
        end
      end
    end
  end
end

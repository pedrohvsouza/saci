require "spec"
require "file_utils"
require "compress/zlib"
require "digest/crc32"
require "../src/saci"
require "../src/saci/storage"
require "./support/spec_tmp"

SANITIZER_TMP = "#{SPEC_TMP}/saci-storage-sanitizer"
SANITIZER_DB  = "#{SPEC_TMP}/saci_storage_sanitizer_test.db"

class CreateSanitizerTables < Saci::Record::Migration
  def change
    create_table :sanitizer_posts do |t|
      t.string :title
      t.timestamps
    end

    create_table :active_storage_blobs do |t|
      t.string :key, null: false
      t.string :filename, null: false
      t.string :content_type, null: false
      t.bigint :byte_size, null: false
      t.string :checksum, null: false
      t.string :service_name, null: false
      t.json :metadata
      t.datetime :created_at
    end

    create_table :active_storage_attachments do |t|
      t.string :record_type, null: false
      t.bigint :record_id, null: false
      t.string :name, null: false
      t.bigint :blob_id, null: false
      t.datetime :created_at
    end
  end
end

class SanitizerPost < Saci::Record::Base
  table "sanitizer_posts"

  column id : Int64, primary: true
  column title : String
  timestamps

  has_one_attached :photo, sanitize: true
  has_one_attached :raw
  has_many_attached :gallery, sanitize: true
end

def sanitizer_u16_be(value : Int32) : Bytes
  Bytes[((value >> 8) & 0xff).to_u8, (value & 0xff).to_u8]
end

def sanitizer_u16_le(value : Int32) : Bytes
  Bytes[(value & 0xff).to_u8, ((value >> 8) & 0xff).to_u8]
end

def sanitizer_u24_le(value : Int32) : Bytes
  Bytes[(value & 0xff).to_u8, ((value >> 8) & 0xff).to_u8, ((value >> 16) & 0xff).to_u8]
end

def sanitizer_jpeg_segment(io : IO, marker : UInt8, payload : Bytes) : Nil
  io.write_byte(0xff_u8)
  io.write_byte(marker)
  io.write(sanitizer_u16_be(payload.size + 2).to_slice)
  io.write(payload)
end

def sanitizer_jpeg_fixture : Bytes
  exif = IO::Memory.new
  exif.write(Bytes[0x45_u8, 0x78_u8, 0x69_u8, 0x66_u8, 0x00_u8, 0x00_u8]) # Exif\0\0
  exif.write(Bytes[0x4d_u8, 0x4d_u8, 0x00_u8, 0x2a_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x08_u8])
  exif.write(Bytes[0x00_u8, 0x01_u8]) # IFD0: one entry
  exif.write(Bytes[0x01_u8, 0x12_u8, 0x00_u8, 0x03_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x01_u8])
  exif.write(Bytes[0x00_u8, 0x06_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8])
  exif.write("GPS-LATITUDE-SECRET".to_slice)

  sof = IO::Memory.new
  sof.write_byte(8_u8)                       # precision
  sof.write(sanitizer_u16_be(800).to_slice)  # height
  sof.write(sanitizer_u16_be(1200).to_slice) # width
  sof.write_byte(3_u8)
  sof.write(Bytes[1_u8, 0x11_u8, 0_u8, 2_u8, 0x11_u8, 0_u8, 3_u8, 0x11_u8, 0_u8])

  sos = IO::Memory.new
  sos.write(Bytes[3_u8, 1_u8, 0_u8, 2_u8, 0x11_u8, 3_u8, 0x11_u8, 0_u8, 0x3f_u8, 0_u8])

  io = IO::Memory.new
  io.write(Bytes[0xff_u8, 0xd8_u8])
  sanitizer_jpeg_segment(io, 0xe0_u8, Bytes[0x4a_u8, 0x46_u8, 0x49_u8, 0x46_u8, 0x00_u8, 1_u8, 1_u8, 0_u8, 0_u8, 1_u8, 0_u8, 1_u8, 0_u8, 0_u8])
  sanitizer_jpeg_segment(io, 0xe1_u8, exif.to_slice)
  sanitizer_jpeg_segment(io, 0xed_u8, "PHOTOSHOP-IPTC-SECRET".to_slice)
  sanitizer_jpeg_segment(io, 0xfe_u8, "COMMENT-SECRET".to_slice)
  sanitizer_jpeg_segment(io, 0xc0_u8, sof.to_slice)
  sanitizer_jpeg_segment(io, 0xda_u8, sos.to_slice)
  io.write(Bytes[0x12_u8, 0x34_u8, 0xff_u8, 0x00_u8, 0x56_u8])
  io.write(Bytes[0xff_u8, 0xd9_u8])
  io.to_slice
end

def sanitizer_jpeg_orientation(bytes : Bytes) : Int32?
  return nil unless bytes.size >= 4 && bytes[0] == 0xff_u8 && bytes[1] == 0xd8_u8
  pos = 2
  while pos + 1 < bytes.size
    break unless bytes[pos] == 0xff_u8
    while pos < bytes.size && bytes[pos] == 0xff_u8
      pos += 1
    end
    break if pos >= bytes.size
    marker = bytes[pos]
    pos += 1
    break if marker == 0xd9_u8 || marker == 0xda_u8
    next if marker == 0x01_u8 || (0xd0_u8 <= marker <= 0xd7_u8)
    break if pos + 2 > bytes.size
    len = (bytes[pos].to_i32 << 8) | bytes[pos + 1].to_i32
    break if len < 2 || pos + len > bytes.size
    payload = bytes[pos + 2, len - 2]
    if marker == 0xe1_u8 && payload.size >= 14 && String.new(payload[0, 6]) == "Exif\u0000\u0000"
      little = payload[6] == 'I'.ord.to_u8
      ifd_offset = if little
                     (payload[10].to_i32 | (payload[11].to_i32 << 8) | (payload[12].to_i32 << 16) | (payload[13].to_i32 << 24))
                   else
                     ((payload[10].to_i32 << 24) | (payload[11].to_i32 << 16) | (payload[12].to_i32 << 8) | payload[13].to_i32)
                   end
      ifd_pos = 6 + ifd_offset
      return nil if ifd_pos + 2 > payload.size
      count = little ? (payload[ifd_pos].to_i32 | (payload[ifd_pos + 1].to_i32 << 8)) : ((payload[ifd_pos].to_i32 << 8) | payload[ifd_pos + 1].to_i32)
      entry = ifd_pos + 2
      count.times do
        break if entry + 12 > payload.size
        tag = little ? (payload[entry].to_i32 | (payload[entry + 1].to_i32 << 8)) : ((payload[entry].to_i32 << 8) | payload[entry + 1].to_i32)
        if tag == 0x0112
          return little ? (payload[entry + 8].to_i32 | (payload[entry + 9].to_i32 << 8)) : ((payload[entry + 8].to_i32 << 8) | payload[entry + 9].to_i32)
        end
        entry += 12
      end
    end
    pos += len
  end
  nil
end

def sanitizer_png_chunk(io : IO, type : String, data : Bytes) : Nil
  io.write_bytes(data.size.to_u32, IO::ByteFormat::BigEndian)
  body = IO::Memory.new
  body << type
  body.write(data)
  io.write(body.to_slice)
  io.write_bytes(Digest::CRC32.checksum(body.to_slice), IO::ByteFormat::BigEndian)
end

def sanitizer_png_fixture : Bytes
  raw = IO::Memory.new
  3.times do
    raw.write_byte(0_u8)
    2.times do
      raw.write(Bytes[10_u8, 20_u8, 30_u8])
    end
  end
  deflated = IO::Memory.new
  Compress::Zlib::Writer.open(deflated) { |zlib| zlib.write(raw.to_slice) }

  ihdr = IO::Memory.new
  ihdr.write_bytes(2_u32, IO::ByteFormat::BigEndian)
  ihdr.write_bytes(3_u32, IO::ByteFormat::BigEndian)
  ihdr.write(Bytes[8_u8, 2_u8, 0_u8, 0_u8, 0_u8])

  ztxt = IO::Memory.new
  ztxt << "Comment\u0000\u0000"
  Compress::Zlib::Writer.open(ztxt) { |zlib| zlib << "GPS-SECRET-ZTXT" }

  io = IO::Memory.new
  io.write(Bytes[0x89_u8, 0x50_u8, 0x4e_u8, 0x47_u8, 0x0d_u8, 0x0a_u8, 0x1a_u8, 0x0a_u8])
  sanitizer_png_chunk(io, "IHDR", ihdr.to_slice)
  sanitizer_png_chunk(io, "tEXt", "Comment\u0000GPS-SECRET-TEXT".to_slice)
  sanitizer_png_chunk(io, "eXIf", "Exif\u0000\u0000GPS-SECRET-EXIF".to_slice)
  sanitizer_png_chunk(io, "IDAT", deflated.to_slice)
  sanitizer_png_chunk(io, "iTXt", "Comment\u0000\u0000\u0000\u0000\u0000GPS-SECRET-ITXT".to_slice)
  sanitizer_png_chunk(io, "zTXt", ztxt.to_slice)
  sanitizer_png_chunk(io, "IEND", Bytes.empty)
  io.to_slice
end

def sanitizer_png_chunks(bytes : Bytes) : Array(Tuple(String, Bytes))
  chunks = [] of Tuple(String, Bytes)
  return chunks unless bytes.size >= 8
  pos = 8
  while pos + 12 <= bytes.size
    len = ((bytes[pos].to_i32 << 24) | (bytes[pos + 1].to_i32 << 16) | (bytes[pos + 2].to_i32 << 8) | bytes[pos + 3].to_i32)
    break if len < 0 || pos + 12 + len > bytes.size
    chunks << {String.new(bytes[pos + 4, 4]), bytes[pos + 8, len]}
    pos += 12 + len
  end
  chunks
end

def sanitizer_webp_chunk(io : IO, fourcc : String, payload : Bytes) : Nil
  io << fourcc
  io.write_bytes(payload.size.to_u32, IO::ByteFormat::LittleEndian)
  io.write(payload)
  io.write_byte(0_u8) if payload.size.odd?
end

def sanitizer_webp_fixture(*, extended : Bool = true) : Bytes
  width = 300
  height = 200
  io = IO::Memory.new
  io << "RIFF"
  io.write_bytes(0_u32, IO::ByteFormat::LittleEndian)
  io << "WEBP"

  if extended
    vp8x = IO::Memory.new
    vp8x.write_byte(0x10_u8 | 0x08_u8 | 0x04_u8) # alpha + EXIF + XMP
    vp8x.write(Bytes[0_u8, 0_u8, 0_u8])
    vp8x.write(sanitizer_u24_le(width - 1))
    vp8x.write(sanitizer_u24_le(height - 1))
    sanitizer_webp_chunk(io, "VP8X", vp8x.to_slice)
  end

  vp8 = IO::Memory.new
  vp8.write(Bytes[0x10_u8, 0x00_u8, 0x00_u8, 0x9d_u8, 0x01_u8, 0x2a_u8])
  vp8.write(sanitizer_u16_le(width))
  vp8.write(sanitizer_u16_le(height))
  vp8.write(Bytes[0_u8, 0_u8])
  sanitizer_webp_chunk(io, "VP8 ", vp8.to_slice)
  sanitizer_webp_chunk(io, "EXIF", "Exif\u0000\u0000GPS-LATITUDE-SECRET".to_slice)
  sanitizer_webp_chunk(io, "XMP ", "<x:xmpmeta>GPS-XMP-SECRET</x:xmpmeta>".to_slice)

  bytes = io.to_slice
  size = (bytes.size - 8).to_u32
  bytes[4] = (size & 0xff_u32).to_u8
  bytes[5] = ((size >> 8) & 0xff_u32).to_u8
  bytes[6] = ((size >> 16) & 0xff_u32).to_u8
  bytes[7] = ((size >> 24) & 0xff_u32).to_u8
  bytes
end

def sanitizer_webp_chunks(bytes : Bytes) : Array(Tuple(String, Bytes))
  chunks = [] of Tuple(String, Bytes)
  return chunks unless bytes.size >= 12
  pos = 12
  while pos + 8 <= bytes.size
    fourcc = String.new(bytes[pos, 4])
    size = bytes[pos + 4].to_i32 | (bytes[pos + 5].to_i32 << 8) | (bytes[pos + 6].to_i32 << 16) | (bytes[pos + 7].to_i32 << 24)
    break if size < 0 || pos + 8 + size > bytes.size
    chunks << {fourcc, bytes[pos + 8, size]}
    pos += 8 + size + (size & 1)
  end
  chunks
end

describe Saci::Storage::Sanitizer do
  it "strips JPEG metadata, keeps a minimal Orientation tag and reports displayed dimensions" do
    jpeg = sanitizer_jpeg_fixture
    result = Saci::Storage::Sanitizer.sanitize(jpeg)
    clean = result.bytes

    result.width.should eq(800)
    result.height.should eq(1200)
    Saci::Storage::Analysis.image_dimensions(clean).should eq({1200, 800})
    sanitizer_jpeg_orientation(clean).should eq(6)
    String.new(clean).should_not contain("GPS")
    String.new(clean).should_not contain("SECRET")
    clean.size.should be < jpeg.size
    clean[0].should eq(0xff_u8)
    clean[1].should eq(0xd8_u8)
    clean[-2].should eq(0xff_u8)
    clean[-1].should eq(0xd9_u8)
    String.new(clean).should contain("Exif")
  end

  it "reads little-endian EXIF Orientation tags" do
    exif = IO::Memory.new
    exif.write(Bytes[0x45_u8, 0x78_u8, 0x69_u8, 0x66_u8, 0x00_u8, 0x00_u8])
    exif.write(Bytes[0x49_u8, 0x49_u8, 0x2a_u8, 0x00_u8, 0x08_u8, 0x00_u8, 0x00_u8, 0x00_u8])
    exif.write(Bytes[0x01_u8, 0x00_u8])
    exif.write(Bytes[0x12_u8, 0x01_u8, 0x03_u8, 0x00_u8, 0x01_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x03_u8, 0x00_u8, 0x00_u8, 0x00_u8])
    exif.write(Bytes[0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8])
    exif.write("GPS-SECRET-LE".to_slice)

    sof = IO::Memory.new
    sof.write_byte(8_u8)
    sof.write(sanitizer_u16_be(500).to_slice)
    sof.write(sanitizer_u16_be(700).to_slice)
    sof.write(Bytes[1_u8, 1_u8, 0x11_u8, 0_u8])
    sos = IO::Memory.new
    sos.write(Bytes[1_u8, 1_u8, 0_u8, 0_u8, 0x3f_u8, 0_u8])

    io = IO::Memory.new
    io.write(Bytes[0xff_u8, 0xd8_u8])
    sanitizer_jpeg_segment(io, 0xe1_u8, exif.to_slice)
    sanitizer_jpeg_segment(io, 0xc0_u8, sof.to_slice)
    sanitizer_jpeg_segment(io, 0xda_u8, sos.to_slice)
    io.write(Bytes[0x11_u8, 0xff_u8, 0x00_u8, 0x22_u8])
    io.write(Bytes[0xff_u8, 0xd9_u8])

    result = Saci::Storage::Sanitizer.sanitize(io.to_slice)
    result.width.should eq(700)
    result.height.should eq(500)
    sanitizer_jpeg_orientation(result.bytes).should eq(3)
    String.new(result.bytes).should_not contain("GPS")
    String.new(result.bytes).should contain("Exif")
  end

  it "strips PNG metadata chunks while keeping the image valid" do
    png = sanitizer_png_fixture
    result = Saci::Storage::Sanitizer.sanitize(png)
    clean = result.bytes

    result.width.should eq(2)
    result.height.should eq(3)
    Saci::Storage::Analysis.image_dimensions(clean).should eq({2, 3})
    chunks = sanitizer_png_chunks(clean)
    chunks.map(&.[0]).should eq(["IHDR", "IDAT", "IEND"])
    String.new(clean).should_not contain("GPS")
    String.new(clean).should_not contain("eXIf")
    String.new(clean).should_not contain("tEXt")
    String.new(clean).should_not contain("iTXt")
    String.new(clean).should_not contain("zTXt")
    decompressed = Compress::Zlib::Reader.open(IO::Memory.new(chunks[1][1])) { |zlib| zlib.getb_to_end }
    decompressed.size.should eq(3 * (1 + 2 * 3))
  end

  it "strips WebP EXIF/XMP chunks, clears VP8X flags and fixes the RIFF size" do
    webp = sanitizer_webp_fixture
    result = Saci::Storage::Sanitizer.sanitize(webp)
    clean = result.bytes

    result.width.should eq(300)
    result.height.should eq(200)
    Saci::Storage::Analysis.image_dimensions(clean).should eq({300, 200})
    declared = clean[4].to_i32 | (clean[5].to_i32 << 8) | (clean[6].to_i32 << 16) | (clean[7].to_i32 << 24)
    declared.should eq(clean.size - 8)
    chunks = sanitizer_webp_chunks(clean)
    chunks.map(&.[0]).should eq(["VP8X", "VP8 "])
    chunks[0][1][0].should eq(0x10_u8) # alpha kept, EXIF (0x08) and XMP (0x04) cleared
    String.new(clean).should_not contain("GPS")
    String.new(clean).should_not contain("xmpmeta")
    String.new(clean).should_not contain("Exif")

    simple = sanitizer_webp_fixture(extended: false)
    simple_result = Saci::Storage::Sanitizer.sanitize(simple)
    simple_result.width.should eq(300)
    simple_result.height.should eq(200)
    sanitizer_webp_chunks(simple_result.bytes).map(&.[0]).should eq(["VP8 "])
    simple_declared = simple_result.bytes[4].to_i32 | (simple_result.bytes[5].to_i32 << 8) | (simple_result.bytes[6].to_i32 << 16) | (simple_result.bytes[7].to_i32 << 24)
    simple_declared.should eq(simple_result.bytes.size - 8)
  end

  it "returns non-images and truncated or malformed inputs unchanged" do
    plain = "not an image at all".to_slice
    result = Saci::Storage::Sanitizer.sanitize(plain)
    result.bytes.to_a.should eq(plain.to_a)
    result.width.should be_nil
    result.height.should be_nil

    jpeg = sanitizer_jpeg_fixture
    png = sanitizer_png_fixture
    webp = sanitizer_webp_fixture
    [jpeg, png, webp].each do |fixture|
      cuts = [0, 1, 2, 3, 4, 6, 8, 10, 12, 16, fixture.size // 3, fixture.size // 2, fixture.size - 12, fixture.size - 1]
      cuts.each do |cut|
        next unless cut >= 0 && cut < fixture.size
        input = fixture[0, cut]
        out = Saci::Storage::Sanitizer.sanitize(input)
        out.bytes.to_a.should eq(input.to_a)
      end
    end

    malformed = [
      Bytes[0xff_u8, 0xd8_u8, 0xff_u8, 0xe1_u8, 0xff_u8, 0xff_u8],
      Bytes[0xff_u8, 0xd8_u8, 0xff_u8, 0xe1_u8, 0x7f_u8, 0xff_u8, 0xff_u8, 0xd9_u8],
      Bytes[0x89_u8, 0x50_u8, 0x4e_u8, 0x47_u8, 0x0d_u8, 0x0a_u8, 0x1a_u8, 0x0a_u8, 0xff_u8, 0xff_u8, 0xff_u8, 0xff_u8],
      "RIFF8\u0000\u0000\u0000WEBPVP8X\u0000\u0000\u0000\u0000\u0000\u0000\u0000\u0000\u0000\u0000".to_slice,
    ]
    malformed.each do |input|
      out = Saci::Storage::Sanitizer.sanitize(input)
      out.bytes.to_a.should eq(input.to_a)
    end

    random = Random.new(20261221)
    100.times do
      size = random.rand(0..64)
      input = Bytes.new(size) { random.rand(256).to_u8 }
      out = Saci::Storage::Sanitizer.sanitize(input)
      out.bytes.to_a.should eq(input.to_a)
    end
  end
end

describe "has_one_attached sanitize: true" do
  before_all do
    File.delete(SANITIZER_DB) if File.exists?(SANITIZER_DB)
    Saci::Record::Base.connection = DB.open("sqlite3://#{SANITIZER_DB}")
    Saci::Record::Migrator.migrate(
      Saci::Record::Base.connection.as(DB::Database),
      [CreateSanitizerTables] of Saci::Record::Migration.class
    )
  end

  after_all do
    Saci::Storage.reset_services!
    Saci::Storage.reset_signing_keys!
    Saci::Record::Base.connection.as(DB::Database).close
    File.delete(SANITIZER_DB) if File.exists?(SANITIZER_DB)
    FileUtils.rm_rf(SANITIZER_TMP)
  end

  before_each do
    Saci::Record.clean_database!
    FileUtils.rm_rf(SANITIZER_TMP)
    Dir.mkdir_p(SANITIZER_TMP)
    Saci::Storage.reset_services!
    Saci::Storage.reset_signing_keys!
    Saci::Storage.service = Saci::Storage::DiskService.new(SANITIZER_TMP)
  end

  it "sanitizes uploads on declared attachments and records displayed dimensions" do
    jpeg = sanitizer_jpeg_fixture
    png = sanitizer_png_fixture
    post = SanitizerPost.create!(title: "photos")

    post.photo.attach(jpeg, filename: "phone.jpg", content_type: "image/jpeg")
    blob = post.photo.blob.not_nil!
    clean = blob.download
    String.new(clean).should_not contain("GPS")
    String.new(clean).should_not contain("COMMENT-SECRET")
    sanitizer_jpeg_orientation(clean).should eq(6)
    blob.byte_size.should eq(clean.size.to_i64)
    blob.metadata["width"].as_i64.should eq(800)
    blob.metadata["height"].as_i64.should eq(1200)

    post.raw.attach(jpeg, filename: "raw.jpg", content_type: "image/jpeg")
    post.raw.blob.not_nil!.download.size.should eq(jpeg.size)

    uploaded = Saci::Params::UploadedFile.new("photo", "upload.png", String.new(png), "image/png")
    post.photo.attach(uploaded)
    cleaned_png = post.photo.blob.not_nil!.download
    String.new(cleaned_png).should_not contain("GPS")
    sanitizer_png_chunks(cleaned_png).map(&.[0]).should eq(["IHDR", "IDAT", "IEND"])

    post.gallery.attach(png, filename: "gallery.png", content_type: "image/png")
    gallery = post.gallery.blobs.first
    String.new(gallery.download).should_not contain("GPS")
    gallery.metadata["width"].as_i64.should eq(2)
  end
end

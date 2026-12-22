# Storage and attachments

`Saci::Storage` provides ActiveStorage-style file uploads with pluggable storage services (local disk, S3-compatible object storage, and mirrors), model attachments (`has_one_attached` and `has_many_attached`), signed direct uploads, image/PDF/video variants and previews, pure-Crystal image dimension analysis, EXIF/metadata stripping, and expiring HMAC-signed URLs.

Storage is an opt-in feature and is not loaded by `require "saci"`:

```crystal
require "saci"
require "saci/storage"
```

Requiring `saci/storage` also loads `saci/job` (used for asynchronous `purge_later` and `analyze_later` jobs) and `saci/action_text`. Referencing `Saci::Storage`, `has_one_attached`, or `has_many_attached` without `require "saci/storage"` raises a compile-time error pointing to the missing require.

## Configuration and services

By default, `Saci::Storage.service` lazily creates a `DiskService` rooted at `storage/` named `"local"`. Generated applications include a `config/storage.yml` file documenting per-environment settings:

```yaml
# config/storage.yml
development:
  service: local
  root: storage

production:
  service: s3
  bucket: <%= ENV["S3_BUCKET"] %>
  region: <%= ENV.fetch("S3_REGION", "us-east-1") %>
```

`config/storage.yml` is not auto-loaded at boot; read it with `Saci.config_for(:storage)` in an initializer and register or assign your storage services explicitly (see [Configuration reference](../reference/configuration.md)):

```crystal
cfg = Saci.config_for(:storage)
case cfg["service"]?.try(&.as_s?)
when "s3"
  s3 = Saci::Storage::S3Service.new(
    bucket: cfg["bucket"].as_s,
    region: cfg["region"]?.try(&.as_s?) || "us-east-1",
  )
  Saci::Storage.service = s3
else
  root = cfg["root"]?.try(&.as_s?) || "storage"
  Saci::Storage.service = Saci::Storage::DiskService.new(root)
end
```

Register additional named services without changing the default using `Saci::Storage.register_service(name, service)`, and retrieve them with `Saci::Storage.service_named(name)`.

### Local disk (`DiskService`)

`Saci::Storage::DiskService` stores files under two-level sharded hex keys (`ab/cd/<rest>`) alongside a `.meta` JSON sidecar containing the sanitized filename, content type, and byte size.

```crystal
disk = Saci::Storage::DiskService.new(
  "storage",
  public: false,
  name: "local",
)
Saci::Storage.service = disk
```

| Option (`DiskService.new`) | Default | Description |
|---|---|---|
| `root` | `"storage"` | Root directory on disk. |
| `public` | `false` | Default visibility for uploads to this service. When `true`, keys are generated under `public/` and served unsigned; individual `upload` / `attach` calls can override with `public: true` or `false`. |
| `name` | `"local"` | Service registry name stored in `Blob#service_name`. Non-`"local"` disk services include `?service=<name>` in generated URLs. |

### S3-compatible object storage (`S3Service`)

`Saci::Storage::S3Service` talks to AWS S3, MinIO, Cloudflare R2, and other S3-compatible stores using built-in AWS Signature Version 4 signing over `HTTP::Client` (no external shard dependency). It uses path-style addressing (`<endpoint>/<bucket>/<key>`).

```crystal
s3 = Saci::Storage::S3Service.new(
  bucket: ENV["AWS_BUCKET"]?,
  region: ENV.fetch("AWS_REGION", "us-east-1"),
  access_key_id: ENV["AWS_ACCESS_KEY_ID"]?,
  secret_access_key: ENV["AWS_SECRET_ACCESS_KEY"]?,
  endpoint: ENV["AWS_ENDPOINT_URL"]?,
  name: "s3",
)
Saci::Storage.register_service("s3", s3)
```

| Option (`S3Service.new`) | Default | Description |
|---|---|---|
| `bucket` | `ENV["AWS_BUCKET"]?` | Bucket name. |
| `region` | `ENV.fetch("AWS_REGION", "us-east-1")` | AWS region used in SigV4 scope and default endpoint. |
| `access_key_id` | `ENV["AWS_ACCESS_KEY_ID"]?` | Access key ID. |
| `secret_access_key` | `ENV["AWS_SECRET_ACCESS_KEY"]?` | Secret access key. |
| `session_token` | `ENV["AWS_SESSION_TOKEN"]?` | Optional STS temporary session token. |
| `endpoint` | `ENV["AWS_ENDPOINT_URL"]?` or `"https://s3.<region>.amazonaws.com"` | Service root URL (override for MinIO, R2, or custom S3 endpoints). |
| `name` | `"s3"` | Registry name stored in `Blob#service_name`. |

Missing bucket or credentials raise `Saci::Storage::NotConfigured` on first use rather than at boot. `S3Service#url` (and `presigned_url`) returns a SigV4 pre-signed GET URL valid for `expires_in` (clamped to `1` second through `7` days). `locate` returns `nil` because objects are remote.

### Mirror service (`MirrorService`)

`Saci::Storage::MirrorService` writes every upload to a primary service and one or more mirror services under the same key, deletes from all of them, and reads/serves from the primary:

```crystal
primary = Saci::Storage::DiskService.new("/srv/files", name: "local")
backup = Saci::Storage::DiskService.new("/mnt/backup", name: "backup")
mirror = Saci::Storage::MirrorService.new(primary, backup, name: "mirror")
Saci::Storage.register_service("local", mirror)

# Or build from already-registered service names:
mirror2 = Saci::Storage.mirror_service("local", ["backup", "s3"])
```

If a mirror upload fails, `MirrorService` deletes the primary copy best-effort and re-raises so callers never assume a file is mirrored when it is not.

## Direct storage API

For applications that store keys directly in a string column without `Blob` / `Attachment` tables, use the module-level helpers on `Saci::Storage`:

```crystal
key = Saci::Storage.upload(
  File.read("pic.png"),
  filename: "pic.png",
  content_type: "image/png",
)

Saci::Storage.exists?(key)                          # => true
bytes = Saci::Storage.download(key)                 # => Bytes
url = Saci::Storage.signed_url(key, expires_in: 10.minutes)
Saci::Storage.delete(key)

# Public key (unsigned, non-expiring URL):
pub_key = Saci::Storage.upload(bytes, filename: "logo.png", content_type: "image/png", public: true)
Saci::Storage.public_url(pub_key)                   # => "/files/public/ab/cd/..."
```

Note that `Saci::Storage.upload` is a low-level service wrapper and does not run `validate_upload!` (size/content-type checks are enforced by `Blob.create_and_upload!`, model attachments, and direct uploads).

## Model attachments

### Database schema

Model attachments use two tables: `active_storage_blobs` and `active_storage_attachments`. Create them in a migration (see [Migrations](migrations.md)):

```crystal
class CreateActiveStorageTables < Saci::Record::Migration
  def change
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

    add_index :active_storage_blobs, :key, unique: true
    add_index :active_storage_attachments, [:record_type, :record_id, :name]
    add_index :active_storage_attachments, :blob_id
  end
end
```

### `has_one_attached` and `has_many_attached`

Declare single or multiple attachments on any `Saci::Record::Base` subclass:

```crystal
class User < ApplicationRecord
  column id : Int64, primary: true
  column name : String

  has_one_attached :avatar, sanitize: true
  has_one_attached :backup_copy, service: :local, mirror: :s3
  has_many_attached :documents
end
```

| Macro option | Default | Description |
|---|---|---|
| `service` | `nil` (active `Storage.service`) | Registered service name (`Symbol` or `String`) used for uploads. |
| `mirror` | `nil` | One service name or array of service names to mirror uploads to (recorded in `blob.metadata["mirror_services"]` so `purge` deletes every copy). |
| `sanitize` | `false` | When `true`, strips EXIF/XMP/IPTC/comment metadata from JPEG, PNG, and WebP uploads via `Saci::Storage::Sanitizer` before storing. |

### Attaching, reading, and purging

The owner record must be persisted (with a numeric primary key) before attaching files:

```crystal
user = User.create!(name: "Alice")

# Attach from IO, Bytes, String, or Params::UploadedFile (from multipart params)
user.avatar.attach(File.open("me.png"), filename: "me.png")
user.avatar.attach(params.file("avatar").not_nil!)
user.avatar.attach(bytes, filename: "public.png", content_type: "image/png", public: true)

# Attach an existing Blob or signed direct-upload ID
user.avatar.attach(blob)
user.avatar.attach_signed(params["avatar_signed_id"])

# Inspect and download
user.avatar.attached?    # => true (also `user.avatar_attached?`)
user.avatar.filename     # => "me.png"
user.avatar.content_type # => "image/png"
user.avatar.byte_size    # => Int64?
user.avatar.checksum     # => SHA-256 hex digest
user.avatar.metadata     # => {"width" => ..., "height" => ...}
user.avatar.url          # => expiring signed URL (or unsigned public URL)
user.avatar.download     # => Bytes?
user.avatar.open { |io| io.gets_to_end }

# Remove immediately or via background job (queue :storage)
user.avatar.purge
user.avatar.purge_later
```

For `has_many_attached`, `user.documents` returns an `Attached::Many` proxy with `attach`, `attachments`, `blobs`, `attached?`, `empty?`, `size`, `each`, `first`, `last`, `purge`, and `purge_later`.

Replacing a `has_one_attached` file deletes the previous attachment row and purges its blob if no other attachment references it. Purging a blob deletes all of its variants, attachment rows, primary file, and mirrored copies.

### Blobs and metadata analysis

`Saci::Storage::Blob.create_and_upload!` computes a SHA-256 checksum, sniffs the content type when omitted, validates size and content type, optionally runs `Sanitizer`, and runs pure-Crystal `Analysis.analyze` (when `identify: true`, the default) to extract `width` and `height` from PNG, GIF, JPEG, and WebP headers into `blob.metadata`. Call `blob.analyze` or `blob.analyze_later` to re-analyze an existing blob.

## Direct uploads

Direct uploads accept browser file uploads on a signed endpoint and return a `signed_id` that your form submits instead of multipart file bytes, keeping storage credentials on the server.

Mount `DirectUploadsController`:

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/files/*key", Saci::Storage::FilesController, :show
  r.post "/direct_uploads", Saci::Storage::DirectUploadsController, :create
end
```

1. Generate a signed one-shot upload URL from a controller (using the `Controller#direct_upload_url` helper or `Saci::Storage.direct_upload_url`):

```crystal
upload_url = direct_upload_url(
  filename: "avatar.png",
  content_type: "image/png",
  byte_size: 12_345_i64,     # optional exact size check (0 skips exact match)
  service_name: "local",     # optional target service
  expires_in: 15.minutes,    # default 15.minutes
)
```

2. From browser JavaScript, `POST` the file in multipart field `file` to `upload_url`:

```javascript
const form = new FormData();
form.append("file", fileInput.files[0]);
const res = await fetch(uploadUrl, { method: "POST", body: form });
const data = await res.json(); // { id, key, signed_id, filename, content_type, byte_size, checksum, url }
```

`DirectUploadsController#create` verifies the token, checks that the uploaded size and content type match the signed claims and policy limits, prevents token replay (rejects if the pre-generated key already exists), creates the `Blob`, and returns `201 Created` JSON (or `422 Unprocessable Entity` on failure).

3. Submit `data.signed_id` in a hidden form field and attach it in your controller:

```crystal
user.avatar.attach_signed(params["avatar_signed_id"])
```

## Image variants and media previews

Variants and previews require configuring `Saci::Storage.variant_processor`. Without a processor, `variant(...)` and `preview(...)` are pass-throughs that return the original blob unchanged.

Two command-line processors are bundled so Saci links no C image libraries:

```crystal
Saci::Storage.variant_processor = Saci::Storage::Processors::Vips.new        # requires `vipsthumbnail` (libvips-tools)
Saci::Storage.variant_processor = Saci::Storage::Processors::ImageMagick.new # requires `magick` or `convert` (imagemagick)
Saci::Storage.variant_processor = Saci::Storage::Processors.detect           # picks Vips, else ImageMagick, else nil
```

| Processor option (`Vips.new` / `ImageMagick.new`) | Default | Description |
|---|---|---|
| `timeout` | `30.seconds` | Kills the subprocess and raises `Processors::CommandError` if exceeded. |
| `max_pixels` | `50_000_000` (50 MP) | Refuses images exceeding this pixel count before invoking the tool (`Processors::UnsupportedType`). |
| `pdftoppm` | `"pdftoppm"` | Executable for PDF first-page previews (`poppler-utils`). |
| `ffmpeg` | `"ffmpeg"` | Executable for video first-frame previews (`ffmpeg`). |
| `vipsthumbnail` (`Vips` only) | `"vipsthumbnail"` | Path/name of the `vipsthumbnail` executable. |
| `binary` (`ImageMagick` only) | Auto-detect (`"magick"` or `"convert"`) | Path/name of the ImageMagick executable. |

### Transformations and previews

```crystal
# Image variants (PNG, JPEG, GIF, WebP inputs; auto-oriented; animated GIFs keep frame 1)
user.avatar.variant(resize_to_limit: [300, 300]).try(&.url)
user.avatar.variant(resize_to_fit: [200, 200], strip: true).try(&.url)
user.avatar.variant(resize_to_fill: [64, 64], format: "webp", quality: 80).try(&.url)

# Document and video previews (PDF page 1 via pdftoppm; MP4/QuickTime/WebM/MKV frame 1 via ffmpeg)
doc.file.preview(resize_to_limit: [400, 400]).try(&.url)

# Capability checks
user.avatar.variable?    # => true if processor handles this image type
doc.file.previewable?    # => true if pdftoppm/ffmpeg is installed and type is supported
```

| Transformation option | Description |
|---|---|
| `resize_to_limit: [w, h]` | Shrinks proportionally to fit inside `w x h`; never enlarges. |
| `resize_to_fit: [w, h]` | Scales proportionally to fit inside `w x h`, enlarging if smaller. |
| `resize_to_fill: [w, h]` | Scales to cover `w x h` and crops to the exact dimensions. |
| `format:` | Output format: `"png"`, `"jpeg"`/`"jpg"`, `"gif"`, `"webp"`, or `"avif"`. Previews default to `"png"`. |
| `quality:` | Output quality (`1..100`). |
| `strip:` | `true` strips metadata from the output variant. |

Only one resize mode (`resize_to_limit`, `resize_to_fit`, or `resize_to_fill`) may be specified per variant.

Variants are processed lazily on first `processed`, `url`, `download`, or `byte_size` call and persisted as a `Blob` under a deterministic key derived from the original key and options (inheriting its `public/` prefix if public). Subsequent requests reuse the stored variant blob across processes, and `Blob#purge` deletes all variants alongside the original.

To implement a custom processor, subclass `Saci::Storage::Variant::Processor` and implement `process(data : Bytes, transformations : Variant::Transformations, content_type : String) : Bytes`.

## Serving files and signing key rotation

Mount `Saci::Storage::FilesController` to serve local disk uploads:

```crystal
router = Saci::Router.new.draw do |r|
  r.get "/files/*key", Saci::Storage::FilesController, :show
end
```

- Private keys require valid `expires` and `sig` query parameters verified in constant time with HMAC-SHA256 (`Storage.verified_url?`). Invalid, expired, or missing keys return `404 Not Found`.
- Public keys (`public/...`) are served without a signature or expiry.
- By default, URLs are signed with `Saci::Secrets.secret_key_base`. Rotate signing keys without breaking in-flight URLs:

```crystal
# New URLs sign with the new key; older URLs verify against previous keys until expiry
Saci::Storage.rotate_signing_key!(ENV["NEW_STORAGE_KEY"])

# Or set an explicit key list (first key signs, all keys verify):
Saci::Storage.signing_keys = [ENV["CURRENT_KEY"], ENV["PREVIOUS_KEY"]]
```

## Security

`Saci::Storage` enforces several upload and serving safeguards by default (see also [Security](security.md)):

- **Key validation**: `Storage.valid_key?` restricts keys to sharded lowercase hex (`\A(public\/)?[0-9a-f\/]+\z`) with no `..` traversal. Filenames are stripped of directory components and control characters (`Storage.sanitize_filename`) and capped at 200 characters.
- **Upload size limit**: `Blob.create_and_upload!` and direct uploads enforce `Saci::Storage.max_upload_size` (default 100 MiB), raising `Saci::Storage::UploadTooLarge` when exceeded.
- **Executable content-type blocking (including SVG)**: `Saci::Storage.block_unsafe_content_types` defaults to `true`, rejecting `text/html`, `application/xhtml+xml`, `image/svg+xml`, `application/javascript`, `text/javascript`, `application/x-javascript`, `application/xml`, and `text/xml` with `Saci::Storage::UnsafeContentType`. If you set `block_unsafe_content_types = false`, `FilesController` still forces `Content-Disposition: attachment` for any content type in `UNSAFE_CONTENT_TYPES` so browsers download rather than execute them inline.
- **Image metadata stripping (`Saci::Storage::Sanitizer`)**: Pass `sanitize: true` to `has_one_attached`, `has_many_attached`, or `Blob.create_and_upload!` (or call `Saci::Storage::Sanitizer.sanitize(bytes)` directly) to strip EXIF GPS, camera info, XMP, IPTC, and comments from JPEG, PNG, and WebP images in pure Crystal while preserving JPEG orientation.
- **Variant processor isolation**: Bundled processors sniff input types from file magic bytes (allowing only PNG, JPEG, GIF, WebP for variants and PDF, MP4/QuickTime, WebM/MKV for previews), pass explicit coders/demuxers to ImageMagick and `ffmpeg`, enforce `max_pixels` before decoding, and terminate subprocesses after `timeout`.

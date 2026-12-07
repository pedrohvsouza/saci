require "html"
require "./configuration"
require "./framework_assets"

module Saci
  # Turbo Drive addition on top of `Saci::Turbo` (frames/streams).
  #
  # The vendored script is a dependency-free subset: same-origin link and
  # form interception, `<body>`/`<title>` swapping through `DOMParser`,
  # `pushState`/`replaceState` + `popstate`, per-entry scroll restoration,
  # and `turbo:before-fetch-request` / `turbo:before-render` / `turbo:render`
  # / `turbo:load` CustomEvents. Any failure (network, non-HTML response,
  # disabled support) falls back to ordinary browser navigation.
  #
  # ```
  # # in a layout (rendered only when enabled):
  # <%= turbo_drive_tags %>
  #
  # # config/application.cr
  # Saci.configure { |config| config.turbo_drive = false } # opt out globally
  # ```
  #
  # `data-turbo="false"` on a link/form (or any ancestor) opts that element
  # out. The script honours `data-turbo="false"` on `<html>` too.
  #
  # The script is an external, fingerprinted file served by Saci
  # (`/saci/turbo_drive-<sha256>.js`, see `Saci::FrameworkAssets`), cached
  # by the browser and allowed by the default `default-src 'self'` policy.
  # `inline: true` embeds it in the page instead (the earlier output).
  # `nonce:` adds a CSP nonce to the tag; the controller helper passes the
  # request's nonce whenever the response's policy uses one. Inline
  # `<script>` tags inside a swapped `<body>` are re-run with the nonce from
  # `<meta name="csp-nonce">` (`csp_meta_tag`), so render that in the
  # layout's `<head>` when such scripts need a nonce.
  module TurboDrive
    JS = {{ read_file("#{__DIR__}/assets/turbo_drive.js") }}

    META_NAME = "turbo-drive"

    # True when the global config enables Turbo Drive. Calling
    # `turbo_drive_tags` also expresses intent, so the default is on.
    def self.enabled? : Bool
      Saci.config.turbo_drive?
    end

    def self.turbo_drive? : Bool
      enabled?
    end

    # Returns the meta marker plus the module script, or "" when disabled.
    # `enabled:` overrides the global config for one layout.
    def self.turbo_drive_tags(enabled : Bool? = nil, *, nonce : String? = nil, inline : Bool = false) : String
      active = enabled.nil? ? enabled? : enabled.not_nil!
      return "" unless active

      String.build do |io|
        io << %(<meta name=") << META_NAME << %(" content="enabled">)
        if inline
          io << %(\n<script type="module" data-turbo-drive)
          Saci.nonce_attribute(io, nonce)
          io << '>' << JS << %(</script>)
        else
          io << %(\n<script type="module" src=") << FrameworkAssets.turbo_drive.path << %(" data-turbo-drive)
          Saci.nonce_attribute(io, nonce)
          io << %(></script>)
        end
      end
    end
  end

  class Configuration
    property turbo_drive : Bool = true

    def turbo_drive? : Bool
      @turbo_drive
    end
  end

  def self.turbo_drive? : Bool
    config.turbo_drive?
  end

  # Appends ` nonce="..."` to a tag being built (nothing for nil/empty).
  def self.nonce_attribute(io : IO, nonce : String?) : Nil
    return if nonce.nil? || nonce.empty?
    io << %( nonce=") << HTML.escape(nonce) << '"'
  end

  def self.turbo_drive=(value : Bool) : Bool
    config.turbo_drive = value
  end
end

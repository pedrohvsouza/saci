require "html"
require "./configuration"
require "./framework_assets"

module Saci
  # Turbo Drive addition on top of `Saci::Turbo`: same-origin link/form
  # interception, body/title swapping, history + scroll restoration and
  # `turbo:*` CustomEvents; failures fall back to normal navigation.
  #
  # ```
  # <%= turbo_drive_tags %> # layout
  # Saci.configure { |config| config.turbo_drive = false } # opt out
  # ```
  #
  # `data-turbo="false"` opts out per element. The script is an external
  # fingerprinted file (`inline: true` embeds it); `nonce:` adds a CSP nonce.
  # Inline scripts in a swapped body re-run with the nonce from
  # `<meta name="csp-nonce">`.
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

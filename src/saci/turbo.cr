module Saci
  # Hotwire Turbo primitives, server-side only (frames and streams as HTML
  # strings; browser behavior comes from the Turbo script).
  #
  # Escaping contract: `id`/`target`/`targets`/`src`/`loading` attributes are
  # HTML-escaped by builders. `html` payloads go into `<template>` raw; escape
  # user input yourself with `h()` before composing them.
  #
  # Morph/page-refresh (`turbo-refresh-method`, `turbo:morph`) are out of scope.
  module Turbo
    # Turbo Stream response media type.
    STREAM_CONTENT_TYPE = "text/vnd.turbo-stream.html"

    # Wraps the block's HTML in a `<turbo-frame>` element. `src` (remote
    # URL, lazy-loads on visibility) and `loading: "lazy"` are optional
    # (both escaped). Block content is inserted RAW (same contract as
    # stream payloads — escape user input with `h()` yourself).
    def self.turbo_frame_tag(id : String, src : String? = nil, loading : String? = nil, & : -> String) : String
      String.build do |io|
        io << %(<turbo-frame id=") << HTML.escape(id) << %(")
        io << %( src=") << HTML.escape(src) << %(") if src
        io << %( loading=") << HTML.escape(loading) << %(") if loading
        io << ">" << yield << "</turbo-frame>"
      end
    end

    # `targets:` emits `targets="..."` instead of `target="..."`; both are
    # escaped. `html` is raw.

    def self.append(target : String, html : String, targets : String? = nil) : String
      stream("append", target, html, targets)
    end

    def self.prepend(target : String, html : String, targets : String? = nil) : String
      stream("prepend", target, html, targets)
    end

    def self.replace(target : String, html : String, targets : String? = nil) : String
      stream("replace", target, html, targets)
    end

    def self.update(target : String, html : String, targets : String? = nil) : String
      stream("update", target, html, targets)
    end

    def self.before(target : String, html : String, targets : String? = nil) : String
      stream("before", target, html, targets)
    end

    def self.after(target : String, html : String, targets : String? = nil) : String
      stream("after", target, html, targets)
    end

    # `remove` carries no content (no `<template>` element).
    def self.remove(target : String, targets : String? = nil) : String
      if sel = targets
        %(<turbo-stream action="remove" targets="#{HTML.escape(sel)}"></turbo-stream>)
      else
        %(<turbo-stream action="remove" target="#{HTML.escape(target)}"></turbo-stream>)
      end
    end

    private def self.stream(action : String, target : String, html : String, targets : String?) : String
      if sel = targets
        %(<turbo-stream action="#{action}" targets="#{HTML.escape(sel)}"><template>#{html}</template></turbo-stream>)
      else
        %(<turbo-stream action="#{action}" target="#{HTML.escape(target)}"><template>#{html}</template></turbo-stream>)
      end
    end

    # Broadcasts the rendered `<turbo-stream>` element as the message
    # payload on `stream` (clients subscribed to that stream receive the
    # HTML string and apply it via a `<turbo-cable-stream-source>` /
    # custom consumer — see README for the wiring + CDN snippet).

    def self.broadcast_append(stream : String, target : String, html : String, server : Cable::Server = Cable.server) : Nil
      server.broadcast(stream, append(target, html))
    end

    def self.broadcast_prepend(stream : String, target : String, html : String, server : Cable::Server = Cable.server) : Nil
      server.broadcast(stream, prepend(target, html))
    end

    def self.broadcast_replace(stream : String, target : String, html : String, server : Cable::Server = Cable.server) : Nil
      server.broadcast(stream, replace(target, html))
    end

    def self.broadcast_update(stream : String, target : String, html : String, server : Cable::Server = Cable.server) : Nil
      server.broadcast(stream, update(target, html))
    end

    def self.broadcast_remove(stream : String, target : String, server : Cable::Server = Cable.server) : Nil
      server.broadcast(stream, remove(target))
    end

    def self.broadcast_before(stream : String, target : String, html : String, server : Cable::Server = Cable.server) : Nil
      server.broadcast(stream, before(target, html))
    end

    def self.broadcast_after(stream : String, target : String, html : String, server : Cable::Server = Cable.server) : Nil
      server.broadcast(stream, after(target, html))
    end
  end

  # Controller helpers (all take parameters, so dispatcher codegen ignores
  # them; only public zero-argument methods are dispatchable).
  class Controller
    # Frame helper in template/action context (block content RAW — `h()`
    # user input yourself).
    def turbo_frame_tag(id : String, src : String? = nil, loading : String? = nil, & : -> String) : String
      Turbo.turbo_frame_tag(id, src: src, loading: loading) { yield }
    end

    # Keyword render for streams:
    # `render turbo_stream: Turbo.append("msgs", "<p>hi</p>")`. Replies with
    # `Turbo::STREAM_CONTENT_TYPE` unless `content_type:` is given.
    def render(*, turbo_stream : String | Array(String), status : Int32 | Symbol = 200, content_type : String? = nil) : Nil
      body = turbo_stream.is_a?(Array) ? turbo_stream.join : turbo_stream
      render html: body, status: status, content_type: content_type || Turbo::STREAM_CONTENT_TYPE
    end

    # Explicit method form (`render_turbo_stream Turbo.append(...)`).
    def render_turbo_stream(streams : String | Array(String), status : Int32 | Symbol = 200, content_type : String? = nil) : Nil
      render turbo_stream: streams, status: status, content_type: content_type
    end
  end
end

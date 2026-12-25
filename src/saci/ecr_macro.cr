require "ecr/macros"

# Pure-Crystal macro ECR compiler.
#
# Loaded before `http/server` so `HTTP::StaticFileHandler` (which invokes
# `ECR.def_to_s` during parse/semantic) and Saci's own `render_template` /
# `render_partial` macros expand `.ecr` templates directly in the macro
# interpreter instead of compiling and forking `ecr/process.cr` and
# `saci/ecr_process.cr` on every cold build (saving ~10-20s on cold cache).
#
# Preserves `ECR.embed` tag semantics (`<%`, `<%=`, `<%-`, `-%>`, `<%%`)
# plus Saci's whitespace suppression between `<% case %>` and `<% when %>`.
module ECR
  macro embed(filename, io_name)
    {% __saci_buf = io_name.id %}
    {% __saci_parts = read_file(filename).split("<%") %}
    {% __saci_pending = __saci_parts[0] %}
    {% __saci_prev_is_case = false %}
    {% for __saci_part, __saci_idx in __saci_parts %}
      {% if __saci_idx > 0 %}
        {% __saci_seg = __saci_part.split("%>") %}
        {% if __saci_seg.size < 2 %}
          {% raise "Unexpected end of file inside <% ... in #{filename}" %}
        {% end %}
        {% __saci_tag = __saci_seg[0] %}
        {% __saci_after = __saci_seg[1..-1].join("%>") %}
        {% __saci_suppress_leading = __saci_tag.starts_with?("-") %}
        {% __saci_body = __saci_suppress_leading ? __saci_tag[1..-1] : __saci_tag %}
        {% if __saci_body.starts_with?("%") %}
          {% __saci_head = __saci_suppress_leading ? "<%-" : "<%" %}
          {% __saci_pending = __saci_pending + __saci_head + __saci_body[1..-1] + "%>" + __saci_after %}
        {% else %}
          {% __saci_is_output = __saci_body.starts_with?("=") %}
          {% __saci_code = __saci_is_output ? __saci_body[1..-1] : __saci_body %}
          {% __saci_suppress_trailing = __saci_code.ends_with?("-") %}
          {% __saci_code = __saci_suppress_trailing ? __saci_code[0...-1] : __saci_code %}
          {% __saci_trimmed = __saci_code.strip %}
          {% __saci_skip_case_ws = !__saci_is_output && __saci_prev_is_case && __saci_pending.strip.empty? && (__saci_trimmed == "when" || __saci_trimmed.starts_with?("when ")) %}
          {% if __saci_suppress_leading && !__saci_pending.empty? && !__saci_skip_case_ws %}
            {% __saci_pending = __saci_pending.gsub(/(\A|\n)[ \t\r\f\v]+\z/, "\\1") %}
          {% end %}
          {% unless __saci_pending.empty? || __saci_skip_case_ws %}
            {{__saci_buf}} << {{__saci_pending}}
          {% end %}
          {% if __saci_is_output %}
            ({{__saci_code.id}}
            ).to_s({{__saci_buf}})
            {% __saci_prev_is_case = false %}
          {% else %}
            {{__saci_code.id}}
            {% __saci_prev_is_case = (__saci_trimmed == "case" || __saci_trimmed.starts_with?("case ")) %}
          {% end %}
          {% if __saci_suppress_trailing %}
            {% __saci_after = __saci_after.gsub(/\A[^\n]*\n/, "") %}
          {% end %}
          {% __saci_pending = __saci_after %}
        {% end %}
      {% end %}
    {% end %}
    {% unless __saci_pending.empty? %}
      {{__saci_buf}} << {{__saci_pending}}
    {% end %}
  end
end

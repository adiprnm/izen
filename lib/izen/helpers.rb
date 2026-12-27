# frozen_string_literal: true

require "securerandom"

module Izen
  # Generic view/controller helpers included in Izen::Application. Mirrors the
  # `Helpers` module the native runtime ships, so an app sees the same helper
  # surface on CRuby and in the native build.
  module Helpers
    def h(text)
      Rack::Utils.escape_html(text.to_s)
    end

    # --- CSRF -------------------------------------------------------------

    def csrf_token
      session["csrf"] ||= SecureRandom.hex(32)
    end

    def csrf_field
      %(<input type="hidden" name="_csrf" value="#{h csrf_token}">)
    end
    alias csrf_tag csrf_field
    alias csrf_token_field csrf_field

    def csrf_meta_tag
      %(<meta name="csrf-token" content="#{h csrf_token}">)
    end

    # Enforces the session CSRF token on state-changing requests. Call it at the
    # top of the route block:
    #
    #   App.route do |r|
    #     verify_csrf!(r)
    #     ...
    #   end
    #
    # Safe methods pass; otherwise the token must arrive as `_csrf` (or the
    # `X-CSRF-Token` header) and match the session token. A body that cannot be
    # parsed (e.g. a truncated multipart upload) answers 400 instead of raising.
    def verify_csrf!(request_object)
      return if csrf_exempt?(request_object.path)
      return unless %w[POST PUT PATCH DELETE].include?(request_object.request_method)

      begin
        token = request_object.params["_csrf"] || request_object.env["HTTP_X_CSRF_TOKEN"]
      rescue StandardError
        request_object.halt(400, "Bad request")
      end
      expected = session["csrf"]
      return if expected && token && Rack::Utils.secure_compare(token.to_s, expected.to_s)

      request_object.halt(403, "Invalid CSRF token")
    end

    # Override in the app to exempt server-to-server webhook paths.
    def csrf_exempt?(_path)
      false
    end

    # --- formatting -------------------------------------------------------

    def presence(value)
      text = value.to_s.strip
      text unless text.empty?
    end

    def simple_format(text)
      escaped = h(text)
      escaped.split(/\n{2,}/).map { |block| "<p>#{block.gsub("\n", "<br>")}</p>" }.join
    end

    def format_datetime(time)
      time&.getlocal&.strftime("%d/%m/%Y %H:%M")
    end

    def format_date(time)
      time&.getlocal&.strftime("%d/%m/%Y")
    end

    # Parses admin-form "YYYY-MM-DD[ HH:MM[:SS]]" values as UTC without
    # Time.parse, which the native (Spinel) runtime does not provide.
    def parse_datetime(value)
      string = value.to_s.strip
      match  = string.match(/\A(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?/)
      return nil unless match

      Time.utc(
        match[1].to_i,
        match[2].to_i,
        match[3].to_i,
        (match[4] || 0).to_i,
        (match[5] || 0).to_i,
        (match[6] || 0).to_i
      )
    rescue StandardError
      nil
    end

    # --- URLs -------------------------------------------------------------

    # Absolute URL for a path, using APP_URL as the canonical host and falling
    # back to the request host when it is unset.
    def absolute_url(path)
      value = path.to_s
      return value if value.match?(%r{\Ahttps?://}i)

      base = ENV["APP_URL"].to_s.strip
      base = "#{request.scheme}://#{request.host_with_port}" if base.empty?
      "#{base.chomp("/")}/#{value.sub(%r{\A/}, "")}"
    end

    def canonical_url
      path = request.path_info.to_s
      path = "/" if path.empty?
      absolute_url(path)
    end

    # Host without the port. The native Request has no #host, so derive it
    # from #host_with_port, which both runtimes provide.
    def request_host
      request.host_with_port.to_s.downcase.sub(/:\d+\z/, "")
    end

    # --- rendering --------------------------------------------------------

    # Captures the output of an Erubi block rendered inside a view. Roda's
    # render plugin compiles templates with outvar `@_out_buf`, so swap that
    # buffer while the block runs.
    def capture
      previous  = @_out_buf
      @_out_buf = +""
      yield
      captured  = @_out_buf
      @_out_buf = previous
      captured
    end

    # Renders a <form> with the CSRF field and a `_method` override for verbs
    # HTML forms cannot send. Views call it as `<% form_tag ... do %>`, so it
    # writes straight to the Erubi buffer when one is active.
    def form_tag(action, options = {})
      method      = (options.delete(:method) || :post).to_s
      html_method = %w[get post].include?(method) ? method : "post"
      attrs       = [ %(action="#{h action}"), %(method="#{html_method}") ]
      attrs << %(enctype="multipart/form-data") if options.delete(:multipart)
      %i[class style id].each { |key| attrs << %(#{key}="#{h options[key]}") if options[key] }
      %i[hx_post hx_patch hx_encoding hx_swap hx_disabled_elt].each do |key|
        attrs << %(#{key.to_s.tr("_", "-")}="#{h options[key]}") if options[key]
      end

      hidden = +csrf_field
      hidden << %(<input type="hidden" name="_method" value="#{h method}">) unless html_method == method
      inner  = capture { yield }
      html   = %(<form #{attrs.join(" ")}>#{hidden}#{inner}</form>)

      if defined?(@_out_buf) && @_out_buf
        @_out_buf << html
        nil
      else
        html
      end
    end

    # Custom CSS is admin-authored and inserted inside a <style> element;
    # neutralize a closing tag so it cannot break out into markup.
    def safe_custom_css(css)
      css.to_s.gsub(%r{</style}i, "<\\/style")
    end
  end
end

# frozen_string_literal: true

require_relative "base64"
require_relative "secure_random"
require_relative "rack_utils"

# Generic view helpers for the generated application. The render scope is the
# App instance, so templates and controllers share these methods. App-specific
# helpers live in the generated AppHelpers module.
module Helpers
  def h(text)
    Rack::Utils.escape_html(text.to_s)
  end

  # Public URL for a built asset from `public/assets/manifest.json`, mirroring
  # Izen::Application#asset_path on CRuby.
  def asset_path(name)
    root     = Izen.root
    manifest = root == "." ? "public/assets/manifest.json" : "#{root}/public/assets/manifest.json"
    raise "asset manifest not found at #{manifest} — run `izen assets build`" unless File.file?(manifest)

    mapping = SessionCodec.parse_json(File.read(manifest))
    key     = name.to_s
    url     = mapping[key]
    raise "asset not found: #{key} — run `izen assets build`" if url.nil?

    url
  end

  def params
    request.params
  end

  def csrf_token
    session["csrf"] ||= SecureRandom.hex(32)
  end

  def csrf_field
    %(<input type="hidden" name="_csrf" value="#{h csrf_token}">)
  end

  # Roda's route_csrf names its hidden field helper `csrf_tag`; the copied
  # `csrf_token_field` view helper calls it.
  def csrf_tag
    csrf_field
  end

  def csrf_token_field
    csrf_field
  end

  def csrf_meta_tag
    %(<meta name="csrf-token" content="#{h csrf_token}">)
  end

  # Override in the app (class App) to exempt server-to-server webhook paths.
  def csrf_exempt?(_path)
    false
  end

  # App-wide CSRF guard, mirroring Izen::Helpers#verify_csrf! on CRuby. Call it
  # at the top of routes.rb: verify_csrf!(r). Safe methods pass; otherwise the
  # token must arrive as _csrf or X-CSRF-Token and match the session token.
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

  # The generated route table calls this guard on every non-`/api/` request
  # (mirroring `check_csrf! unless r.path_info.start_with?("/api/")` in
  # `app.rb`), so this is where the native server enforces CSRF. It matches the
  # app's `plugin :route_csrf, field: "authenticity_token", check_header: true,
  # require_request_specific_tokens: false`: safe methods pass, otherwise the
  # token must arrive as the hidden field (`_csrf`, the name `csrf_field`
  # emits, or `authenticity_token`) or the `X-CSRF-Token` header and equal the
  # session token. Failure halts with an empty 403 (`csrf_failure: :empty_403`).
  def check_csrf!
    method = request.request_method
    return if method == "GET" || method == "HEAD" || method == "OPTIONS" || method == "TRACE"

    expected = session["csrf"].to_s
    provided = (params["_csrf"] || params["authenticity_token"] || request.header("x-csrf-token")).to_s
    return if !expected.empty? && !provided.empty? && Rack::Utils.secure_compare(expected, provided)

    request.halt(403, "")
  end

  # Roda's render: like `view` but without the layout (htmx fragments).
  def render(template, locals: {}, **kwargs)
    view(template, locals: locals.merge(kwargs), layout: false)
  end

  def simple_format(text)
    escaped = h(text)
    escaped.split(/\n{2,}/).map { |block| "<p>#{block.gsub("\n", "<br>")}</p>" }.join
  end

  def presence(value)
    text = value.to_s.strip
    text unless text.empty?
  end

  def format_datetime(time)
    time&.getlocal&.strftime("%d/%m/%Y %H:%M")
  end

  def format_date(time)
    time&.getlocal&.strftime("%d/%m/%Y")
  end

  # Parses admin-form "YYYY-MM-DD[ HH:MM[:SS]]" values as UTC without
  # Time.parse, which the native runtime does not provide.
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

  # Host without the port. Request has no #host in the native runtime.
  def request_host
    request.host_with_port.to_s.downcase.sub(/:\d+\z/, "")
  end

  # Captures the output of an Erubi block rendered inside a view.
  def capture
    previous  = @_out_buf
    @_out_buf = +""
    yield
    captured  = @_out_buf
    @_out_buf = previous
    captured
  end

  # Renders a <form> with the CSRF field and a _method override for verbs HTML
  # forms cannot send. Writes straight to the Erubi buffer when one is active.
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

  # Custom CSS is admin-authored inside a <style> element; neutralize a closing
  # tag so it cannot break out into markup.
  def safe_custom_css(css)
    css.to_s.gsub(%r{</style}i, "<\\/style")
  end

  # Deployed revision reported by #health. Mirrors Izen::Application#revision.
  def revision
    value = ENV["KAMAL_VERSION"].to_s.strip
    value.empty? ? "unknown" : value
  end

  # Liveness/readiness probe, mirroring `Izen::Application#health`. Expose it
  # with `r.get("health") { health }` in app.rb.
  def health
    current_revision = revision
    healthy          = Database.connection.get_first_value("SELECT 1") == 1
    result           = {
      "status"   => healthy ? "ok" : "degraded",
      "revision" => current_revision
    }

    response["Content-Type"] = "application/json; charset=utf-8"
    response.status          = healthy ? 200 : 503
    SessionCodec.generate_json(result)
  rescue StandardError => error
    response["Content-Type"] = "application/json; charset=utf-8"
    response.status          = 503
    SessionCodec.generate_json(
      { "status" => "error", "revision" => current_revision, "error" => error.class.name }
    )
  end

  # The real client IP behind a reverse proxy (Kamal, Cloudflare, ...):
  # honors CF-Connecting-IP when the edge is trusted and walks X-Forwarded-For
  # behind a trusted proxy. Use this instead of request.ip for rate limiting
  # and logging.
  def client_ip
    ClientIp.call(request.env)
  end
end

# frozen_string_literal: true

module Base
  # Base controller, lowered from `Izen::Base::Controller`.
  #
  # Controllers receive the generated App instance and delegate rendering and
  # request context to it. App-specific helpers are reached through
  # `method_missing`, which forwards to the App (so this class stays generic).
  class Controller
    attr_reader :app

    def initialize(app)
      @app = app
    end

    private

    def render(template, locals = {}, layout: nil, **kwargs)
      locals = locals.merge(kwargs)
      app.view(template, locals: locals, layout: layout)
    end

    # Layout-less render for htmx fragments (Roda's `render`).
    def fragment(template, locals = {}, **kwargs)
      locals = locals.merge(kwargs)
      app.render(template, locals: locals)
    end

    def session = app.session
    def params = app.request.params
    def request = app.request
    def response = app.response
    def h(text) = app.h(text)
    def asset_path(name) = app.asset_path(name)
    def csrf_token = app.csrf_token
    def csrf_field = app.csrf_field
    def presence(value) = app.presence(value)
    def parse_datetime(value) = app.parse_datetime(value)
    def absolute_url(path) = app.absolute_url(path)
    def canonical_url = app.canonical_url
    def simple_format(text) = app.simple_format(text)
    def format_datetime(time) = app.format_datetime(time)
    def format_date(time) = app.format_date(time)
    def request_host = app.request_host
    def safe_custom_css(css) = app.safe_custom_css(css)
    def logger = app.logger
    def headers = app.response.headers

    # Roda's `r.halt`: the message defaults to nil so a body already written
    # (e.g. `json_response`) is not cleared by the dispatcher's rescue.
    def halt(status = nil, message = nil)
      request.halt(status, message)
    end

    def content_type(value)
      app.response["Content-Type"] = value
    end

    def status(value)
      app.response.status = value
    end

    def flash(key, message)
      app.flash[key.to_s] = message
    end

    def flash_now(key, message)
      app.flash.now[key.to_s] = message
    end

    def not_found(message = "Not found")
      app.response.status = 404
      message
    end

    # Forwards app-provided helpers to the App instance.
    def method_missing(name, *args, &block)
      return super unless app.respond_to?(name)

      app.public_send(name, *args, &block)
    end

    def respond_to_missing?(name, include_private = false)
      app.respond_to?(name) || super
    end
  end
end

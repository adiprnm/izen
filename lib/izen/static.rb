# frozen_string_literal: true

begin
  require "rack/files"
rescue LoadError
  require "rack/file"
end

module Izen
  # Serves files from +root+ under +url_prefix+ for GET/HEAD requests, falling
  # through to the wrapped Rack app when the file is missing. Used for the
  # public directory mounted at "/" and for local storage under "/uploads".
  class Static
    FILE_SERVER = defined?(Rack::Files) ? Rack::Files : Rack::File

    def initialize(app, root:, url_prefix: "/")
      @app   = app
      @url   = "/#{url_prefix.to_s.sub(%r{\A/+}, "").sub(%r{/+\z}, "")}"
      @root  = root
      @files = FILE_SERVER.new(root)
    end

    def call(env)
      return @app.call(env) unless %w[GET HEAD].include?(env["REQUEST_METHOD"])

      relative = relative_path(env["PATH_INFO"].to_s)
      return @app.call(env) if relative.nil? || relative.empty?
      return @app.call(env) if relative.include?("\0") || relative.split("/").include?("..")
      return @app.call(env) unless File.file?(File.join(@root, relative))

      env              = env.dup
      env["PATH_INFO"] = "/#{relative}"
      @files.call(env)
    rescue ArgumentError
      @app.call(env)
    end

    private

    def relative_path(path)
      if @url == "/"
        return nil unless path.start_with?("/")

        path.sub(%r{\A/+}, "")
      else
        return nil unless path.start_with?("#{@url}/")

        path[@url.length, path.length].to_s.sub(%r{\A/+}, "")
      end
    end
  end
end

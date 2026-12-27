# frozen_string_literal: true

# Rack-lite response.
class Response
  attr_accessor :status, :body
  attr_accessor :file_path, :file_offset, :file_length
  attr_reader :headers

  def initialize
    @status      = 200
    @headers     = {}
    @body        = ""
    @file_path   = nil
    @file_offset = 0
    @file_length = 0
  end

  def [](key)
    @headers[key]
  end

  def []=(key, value)
    @headers[key] = value
  end

  # True when the body is a file on disk that the server should stream,
  # rather than the in-memory string in #body.
  def file?
    !@file_path.nil?
  end

  def redirect(location, status = 302)
    @status              = status
    @headers["Location"] = location
    @body                = ""
  end

  # Rack::Response#write appends to the body; helpers that build a response
  # incrementally (e.g. `json_response(401, ...)`) rely on it.
  def write(chunk)
    text  = chunk.to_s
    @body = "#{@body}#{text}"
    text
  end
end

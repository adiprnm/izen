# frozen_string_literal: true

require_relative "storage"
require_relative "compression"

# Serves files from `public/` (Roda's `plugin :public` + `r.public`) and the
# local storage directory under /uploads (`Storage.public_dir`), matching the
# CRuby app's Rack::Static mount.
#
# Supports GET and HEAD, ETag/If-None-Match (304), single-range requests
# (206/416), and precompressed `.gz` siblings for text assets (built by
# `izen assets build`). Bodies are streamed by the server from the file path,
# never loaded whole into memory.
module StaticFile
  TYPES = {
    ".css"   => "text/css; charset=utf-8",
    ".js"    => "application/javascript; charset=utf-8",
    ".mjs"   => "application/javascript; charset=utf-8",
    ".json"  => "application/json",
    ".txt"   => "text/plain; charset=utf-8",
    ".svg"   => "image/svg+xml",
    ".png"   => "image/png",
    ".jpg"   => "image/jpeg",
    ".jpeg"  => "image/jpeg",
    ".gif"   => "image/gif",
    ".webp"  => "image/webp",
    ".ico"   => "image/x-icon",
    ".woff"  => "font/woff",
    ".woff2" => "font/woff2",
    ".map"   => "application/json"
  }.freeze

  module_function

  # Returns a Response for an existing file under `public/` or the local
  # storage directory, or nil to fall through to the application.
  def serve(request)
    method = request.request_method
    return nil unless method == "GET" || method == "HEAD"

    path = request.path_info.to_s
    return nil unless safe_path?(path)
    return nil if path == "/"

    file = resolve(path)
    return nil unless file && File.file?(file)

    response                  = Response.new
    response.status           = 200
    response["Content-Type"]  = content_type(file)
    response["Cache-Control"] = if path.start_with?("/assets/")
      "public, max-age=31536000, immutable"
    else
      "public, max-age=3600"
    end
    # Vendored assets under /vendor/ are files, not pages; keep crawlers from
    # indexing their URLs (CRuby Izen::Static stamps the same header).
    response["X-Robots-Tag"]  = "noindex" if path.start_with?("/vendor/")

    size        = File.size(file)
    mtime       = File.mtime(file)
    gzip_file   = "#{file}.gz"
    has_gzip    = File.file?(gzip_file)
    range_raw   = request.header("range").to_s
    use_gzip    = has_gzip && range_raw.empty? && Compression.accepts_gzip?(request.header("accept-encoding"))
    served      = use_gzip ? gzip_file : file
    served_size = use_gzip ? File.size(gzip_file) : size

    if use_gzip
      response["Content-Encoding"] = "gzip"
    end
    response["Vary"] = "Accept-Encoding" if has_gzip

    etag                      = etag_for(served, served_size)
    response["ETag"]          = etag
    response["Last-Modified"] = http_date(mtime)
    response["Accept-Ranges"] = "bytes"

    if not_modified?(request, etag)
      response.status = 304
      response.body   = ""
      return response
    end

    if !use_gzip && !range_raw.empty?
      range = parse_range(range_raw, served_size)
      if range == :unsatisfiable
        response.status            = 416
        response["Content-Range"]  = "bytes */#{served_size}"
        response.body              = ""
        return response
      end
      if range
        start_offset              = range[0]
        end_offset                = range[1]
        length                    = end_offset - start_offset + 1
        response.status           = 206
        response["Content-Range"] = "bytes #{start_offset}-#{end_offset}/#{served_size}"
        response.file_path        = served
        response.file_offset      = start_offset
        response.file_length      = length
        return response
      end
    end

    response.file_path   = served
    response.file_offset = 0
    response.file_length = served_size
    response
  end

  # Maps /uploads/<key> onto Storage.public_dir and everything else onto
  # public/<path>. Returns nil for a path the app should handle.
  def resolve(path)
    upload = Storage.public_url
    if upload && (path == upload || path.start_with?("#{upload}/"))
      rest = path[upload.length, path.length - upload.length].to_s.sub(/\A\/+/, "")
      return nil unless safe_relative?(rest)

      "#{Storage.public_dir}/#{rest}"
    else
      "public#{path}"
    end
  end

  def safe_path?(path)
    return false unless path.start_with?("/")
    return false if path.include?("\0")

    path.split("/").each do |segment|
      return false if segment == ".."
    end
    true
  end

  def safe_relative?(rest)
    return false if rest.empty? || rest.include?("\0")

    rest.split("/").each do |segment|
      return false if segment == ".."
    end
    true
  end

  def content_type(file)
    extension = ""
    index     = file.rindex(".")
    extension = file[index, file.length] if index
    TYPES[extension.to_s.downcase] || "application/octet-stream"
  end

  def etag_for(file, size)
    mtime = File.mtime(file).to_i
    "\"#{size.to_s(16)}-#{mtime.to_s(16)}\""
  end

  def not_modified?(request, etag)
    header = request.header("if-none-match")
    return false if header.nil? || header.empty?

    header.split(",").each do |tag|
      value = tag.strip
      return true if value == "*" || value == etag || value == "W/#{etag}"
    end
    false
  end

  # Parses a single `bytes=start-end` range. Returns [start, end],
  # :unsatisfiable, or nil when the header is not a single byte range (serve
  # the full file instead).
  def parse_range(header, size)
    text = header.to_s.strip
    return nil unless text.start_with?("bytes=")

    spec = text[6, text.length - 6].to_s.strip
    return nil if spec.include?(",")

    dash = spec.index("-")
    return nil if dash.nil?

    first = spec[0, dash].to_s.strip
    last  = spec[(dash + 1), spec.length - dash - 1].to_s.strip
    return nil if first.empty? && last.empty?

    if first.empty?
      suffix = last.to_i
      return :unsatisfiable if suffix <= 0 || size <= 0

      start_offset = size - suffix
      start_offset = 0 if start_offset < 0
      return [ start_offset, size - 1 ]
    end

    start_offset = first.to_i
    end_offset   = last.empty? ? size - 1 : last.to_i
    end_offset   = size - 1 if end_offset >= size
    return :unsatisfiable if start_offset >= size || start_offset > end_offset

    [ start_offset, end_offset ]
  end

  def http_date(time)
    time.utc.strftime("%a, %d %b %Y %H:%M:%S GMT")
  end
end

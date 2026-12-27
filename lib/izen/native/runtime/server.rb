# frozen_string_literal: true

require "socket"
require_relative "compression"

# Raised while reading a request that cannot be served (malformed, too large,
# unsupported framing). Carries the HTTP status the server should answer with.
class HttpError < StandardError
  attr_reader :status

  def initialize(status, message)
    @status = status
    super(message)
  end
end

class HttpTimeout < StandardError
end

# Buffered, deadline-aware reader over one accepted socket. Reads in slices
# with IO.select so a slow or stalled peer cannot pin a worker thread forever.
class SocketReader
  READ_CHUNK    = 16_384
  POLL_INTERVAL = 0.2

  attr_reader :bytes_received

  def initialize(socket)
    @socket         = socket
    @buffer         = "".b
    @eof            = false
    @bytes_received = 0
  end

  # Reads one CRLF (or LF) terminated line without the terminator. Returns nil
  # at end of file, or when the connection is idle and the server is stopping.
  # +max_bytes+ bounds the unterminated line.
  def read_line(deadline, max_bytes, stop_when_idle)
    loop do
      newline = @buffer.index("\n")
      if newline
        raw     = @buffer.byteslice(0, newline).to_s
        tail    = @buffer.byteslice(newline + 1, @buffer.bytesize - newline - 1).to_s
        @buffer = tail
        raw     = raw.byteslice(0, raw.bytesize - 1) if raw.end_with?("\r")
        return raw
      end
      raise HttpError.new(431, "Request Header Fields Too Large") if @buffer.bytesize > max_bytes

      status = read_more(deadline, stop_when_idle, true)
      return nil if status == :stopped
      return nil if status == :eof
    end
  end

  # Reads exactly +count+ bytes (the caller has already bounded it). A peer
  # that closes early has sent a malformed request.
  def read_bytes(count, deadline)
    out = "".b
    return out if count <= 0

    while out.bytesize < count
      if !@buffer.empty?
        take = count - out.bytesize
        take = @buffer.bytesize if @buffer.bytesize < take
        out << @buffer.byteslice(0, take).to_s
        @buffer = @buffer.byteslice(take, @buffer.bytesize - take).to_s
        next
      end
      status = read_more(deadline, false, false)
      raise HttpError.new(400, "Bad Request") if status == :eof || status == :stopped
    end

    out
  end

  private

  # :ok, :eof or :stopped; raises HttpTimeout when the deadline passes.
  def read_more(deadline, stop_when_idle, stop_at_empty)
    return :eof if @eof

    loop do
      remaining = deadline - Server.monotonic_now
      raise HttpTimeout, "read timeout" if remaining <= 0

      result = @socket.read_nonblock(READ_CHUNK, exception: false)
      if result.nil?
        @eof = true
        return :eof
      end
      if result.is_a?(String)
        @bytes_received += result.bytesize
        @buffer << result
        return :ok
      end

      wait  = remaining
      if stop_when_idle && wait > POLL_INTERVAL
        wait = POLL_INTERVAL
      end
      ready = IO.select([ @socket ], nil, nil, wait)
      if ready.nil? && stop_when_idle && stop_at_empty && @buffer.empty? && !Server.running?
        return :stopped
      end
    end
  end
end

# Minimal HTTP/1.1 server: one green thread per connection. Under Spinel this
# runs on the runtime's own scheduler (Thread is M:N, no GVL); on CRuby it is a
# plain thread. Replaces Puma.
#
# Defences: header/body deadlines, header and body size limits, connection cap,
# strict request parsing (HTTP/1.0 and 1.1, no chunked bodies), case-insensitive
# headers, 400/408/413/431/500/501/505 error responses, and a structured access
# log line per request.
#
# Shutdown: SIGTERM/SIGINT close the listener (which unblocks accept), wait
# up to GRACE seconds for in-flight requests, close what is left, then flush
# write-behind batches and checkpoint the SQLite connection. This is what lets
# Kamal stop the container cleanly instead of killing it mid-request.
#
# Note: the accepted socket is captured by a method-local and passed to
# `serve`, rather than handed to the thread as a block argument. Spinel types a
# Thread block parameter too loosely to resolve socket methods like `gets` on
# it; a method parameter typed from the call site does resolve.
module Server
  STATUS_TEXT = {
    100 => "Continue",
    200 => "OK",
    201 => "Created",
    204 => "No Content",
    206 => "Partial Content",
    301 => "Moved Permanently",
    302 => "Found",
    303 => "See Other",
    304 => "Not Modified",
    307 => "Temporary Redirect",
    308 => "Permanent Redirect",
    400 => "Bad Request",
    401 => "Unauthorized",
    403 => "Forbidden",
    404 => "Not Found",
    405 => "Method Not Allowed",
    408 => "Request Timeout",
    411 => "Length Required",
    413 => "Payload Too Large",
    414 => "URI Too Long",
    416 => "Range Not Satisfiable",
    422 => "Unprocessable Entity",
    429 => "Too Many Requests",
    431 => "Request Header Fields Too Large",
    500 => "Internal Server Error",
    501 => "Not Implemented",
    502 => "Bad Gateway",
    503 => "Service Unavailable",
    505 => "HTTP Version Not Supported"
  }.freeze

  GRACE              = 5   # seconds to let in-flight requests finish on shutdown
  HEADER_TIMEOUT     = 5   # seconds to send the request line and headers
  BODY_TIMEOUT       = 30  # seconds to send the request body
  KEEP_ALIVE_TIMEOUT = 5   # idle seconds between keep-alive requests
  WRITE_TIMEOUT      = 30  # seconds to write one response
  MAX_HEADER_BYTES   = 16 * 1024
  MAX_HEADER_COUNT   = 100
  MAX_TARGET_BYTES   = 8 * 1024
  MAX_BODY_BYTES     = 25 * 1024 * 1024
  MAX_CONNECTIONS    = 256
  FILE_WRITE_CHUNK   = 32_768

  @running  = true
  @active   = 0
  @mutex    = Mutex.new
  @listener = nil
  @sockets  = {}

  module_function

  def run(port = ENV.fetch("PORT", "3000").to_i)
    Database.connection # create the db dir + enable WAL once, before workers
    @running  = true
    @sockets  = {}
    @listener = TCPServer.new("0.0.0.0", port)
    set_nodelay(@listener)
    install_signal_handlers
    $stderr.puts("listening on 0.0.0.0:#{port}")

    while @running
      begin
        ready = IO.select([ @listener ], nil, nil, 0.25)
        next if ready.nil?

        socket = @listener.accept_nonblock(exception: false)
        next if socket == :wait_readable || socket.nil?
      rescue StandardError => error
        break unless @running

        $stderr.puts("accept error: #{error.class.name}: #{error.message}")
        sleep 0.05
        next
      end
      break unless @running

      track_and_serve(socket)
    end

    close_quietly(@listener)
    @listener = nil
    shutdown
  end

  def running?
    @running
  end

  def install_signal_handlers
    %w[TERM INT].each do |signal|
      begin
        Signal.trap(signal) { stop! }
      rescue ArgumentError
        # Signal not available on this platform; skip it.
      end
    end
  end

  # Called from the signal handler: stop accepting. Only assigns state (no
  # mutex, no IO in trap context); the accept loop polls with a 250 ms select
  # timeout, so it notices the flag promptly and closes the listener itself.
  def stop!
    @running = false
  end

  # Disable Nagle on every connection. Responses are written in one go, but
  # keep this too: without TCP_NODELAY a split write plus the peer's delayed
  # ACK stalls each keep-alive request by tens of ms.
  def set_nodelay(socket)
    socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
  rescue StandardError
    nil
  end

  def track_and_serve(socket)
    set_nodelay(socket)
    admitted = false
    @mutex.synchronize do
      if @active < max_connections
        @active         += 1
        @sockets[socket] = true
        admitted         = true
      end
    end
    unless admitted
      write_simple_response(socket, 503, "Service Unavailable")
      close_quietly(socket)
      return
    end

    Thread.new do
      begin
        serve(socket)
      ensure
        @mutex.synchronize do
          @sockets.delete(socket)
          @active -= 1
        end
      end
    end
  end

  def serve(socket)
    reader = SocketReader.new(socket)
    first  = true
    loop do
      request = nil
      begin
        request = read_request(reader, socket, first)
      rescue HttpError => error
        write_simple_response(socket, error.status, error.message)
        break
      rescue HttpTimeout
        write_simple_response(socket, 408, "Request Timeout") if reader.bytes_received.positive?
        break
      end
      break unless request

      first    = false
      started  = monotonic_now
      response = nil
      begin
        response = StaticFile.serve(request) || App.new.call(request)
      rescue StandardError => error
        log_exception(error, request)
        write_simple_response(socket, 500, "Internal Server Error")
        break
      end

      keep_alive = keep_alive?(request)
      bytes      = 0
      begin
        bytes = write_response(socket, response, request, keep_alive)
      rescue StandardError => error
        $stderr.puts("write error: #{error.class.name}: #{error.message}")
        break
      end
      log_request(request, response, started, bytes)
      break unless keep_alive
    end
  rescue StandardError => error
    $stderr.puts("server error: #{error.class.name}: #{error.message}")
    write_backtrace(error)
  ensure
    close_quietly(socket)
    Database.disconnect
  end

  def shutdown
    deadline = monotonic_now + grace_period
    while active_connections.positive? && monotonic_now < deadline
      sleep 0.05
    end

    close_active_sockets
    drain = monotonic_now + 1.0
    while active_connections.positive? && monotonic_now < drain
      sleep 0.05
    end

    Base::Batcher.flush_all # persist buffered write-behind items before closing
    Izen::Scheduler.stop    # stop the recurring task thread
    Database.disconnect
    $stderr.puts("shutdown complete")
  end

  def active_connections
    @mutex.synchronize { @active }
  end

  def close_active_sockets
    sockets                      = nil
    @mutex.synchronize { sockets = @sockets.keys }
    return if sockets.nil?

    sockets.each { |socket| close_quietly(socket) }
  end

  def close_quietly(socket)
    socket.close
  rescue StandardError
    nil
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def max_body_bytes
    value  = ENV["MAX_REQUEST_BYTES"].to_s
    number = value.to_i
    number.positive? ? number : MAX_BODY_BYTES
  end

  def header_timeout
    env_seconds("HEADER_TIMEOUT", HEADER_TIMEOUT)
  end

  def body_timeout
    env_seconds("BODY_TIMEOUT", BODY_TIMEOUT)
  end

  def keep_alive_timeout
    env_seconds("KEEP_ALIVE_TIMEOUT", KEEP_ALIVE_TIMEOUT)
  end

  def write_timeout
    env_seconds("WRITE_TIMEOUT", WRITE_TIMEOUT)
  end

  def grace_period
    env_seconds("GRACE", GRACE)
  end

  def env_seconds(name, default)
    value  = ENV[name].to_s
    number = value.to_f
    number.positive? ? number : default
  end

  def max_connections
    value  = ENV["MAX_CONNECTIONS"].to_s
    number = value.to_i
    number.positive? ? number : MAX_CONNECTIONS
  end

  # --- request parsing ------------------------------------------------------

  def read_request(reader, socket, first)
    deadline = monotonic_now + (first ? header_timeout : keep_alive_timeout)
    line     = reader.read_line(deadline, MAX_HEADER_BYTES, !first)
    return nil if line.nil?

    parts = line.split(" ")
    raise HttpError.new(400, "Bad Request") unless parts.length == 3

    method  = parts[0].to_s
    target  = parts[1].to_s
    version = parts[2].to_s
    raise HttpError.new(400, "Bad Request") unless method.match?(/\A[A-Z]+\z/)
    raise HttpError.new(505, "HTTP Version Not Supported") unless version == "HTTP/1.1" || version == "HTTP/1.0"
    raise HttpError.new(414, "URI Too Long") if target.bytesize > MAX_TARGET_BYTES
    raise HttpError.new(400, "Bad Request") unless target == "*" || target.start_with?("/")

    path, query = target.split("?", 2)

    headers          = {}
    header_deadline  = monotonic_now + header_timeout
    header_bytes     = line.bytesize + 2
    header_count     = 0
    loop do
      raw = reader.read_line(header_deadline, MAX_HEADER_BYTES, false)
      raise HttpError.new(400, "Bad Request") if raw.nil?

      header_bytes += raw.bytesize + 2
      raise HttpError.new(431, "Request Header Fields Too Large") if header_bytes > MAX_HEADER_BYTES
      break if raw.empty?

      header_count += 1
      raise HttpError.new(431, "Request Header Fields Too Large") if header_count > MAX_HEADER_COUNT
      raise HttpError.new(400, "Bad Request") if raw.start_with?(" ") || raw.start_with?("\t")

      name, value = raw.split(":", 2)
      raise HttpError.new(400, "Bad Request") if value.nil?

      name = name.to_s
      raise HttpError.new(400, "Bad Request") if name.empty? || name.include?(" ") || name.include?("\t")
      if value.to_s.include?("\0")
        raise HttpError.new(400, "Bad Request")
      end

      add_header(headers, name.downcase, value.to_s.strip)
    end

    if version == "HTTP/1.1" && headers["host"].to_s.empty?
      raise HttpError.new(400, "Bad Request")
    end
    if headers.key?("transfer-encoding") && headers["transfer-encoding"].to_s.downcase != "identity"
      raise HttpError.new(501, "Transfer-Encoding Not Supported")
    end

    length = 0
    if headers.key?("content-length")
      raw_length = headers["content-length"].to_s
      raise HttpError.new(400, "Bad Request") unless raw_length.match?(/\A[0-9]{1,19}\z/)
      length     = raw_length.to_i
    end
    raise HttpError.new(413, "Payload Too Large") if length > max_body_bytes

    if length.positive? && version == "HTTP/1.1" && headers["expect"].to_s.downcase.include?("100-continue")
      write_all(socket, "HTTP/1.1 100 Continue\r\n\r\n")
    end

    body = ""
    if length.positive?
      body = reader.read_bytes(length, monotonic_now + body_timeout)
    end

    Request.new(method, path.to_s, query.to_s, body, headers, version, remote_ip(socket))
  end

  def add_header(headers, name, value)
    existing = headers[name]
    if existing.nil?
      headers[name] = value
    elsif name == "content-length"
      raise HttpError.new(400, "Bad Request") unless existing.to_s == value
    elsif name == "cookie"
      headers[name] = "#{existing}; #{value}"
    else
      headers[name] = "#{existing}, #{value}"
    end
  end

  def remote_ip(socket)
    socket.remote_address.ip_address.to_s
  rescue StandardError
    "127.0.0.1"
  end

  def keep_alive?(request)
    connection = request.header("connection").to_s.downcase
    return false if connection.include?("close")
    return connection.include?("keep-alive") if request.http_version == "HTTP/1.0"

    true
  end

  # --- response writing -----------------------------------------------------

  def write_response(socket, response, request, keep_alive)
    file       = response.file?
    body       = ""
    unless file
      body = response.body.to_s
      body = Compression.encode(response, body, request.header("accept-encoding"))
    end

    status = response.status.to_i
    head   = "".dup
    head << "HTTP/1.1 #{status} #{STATUS_TEXT.fetch(status, "OK")}\r\n"

    has_content_type = false
    has_date         = false
    response.headers.each do |key, value|
      name    = key.to_s
      lowered = name.downcase
      next if lowered == "content-length" || lowered == "connection" || lowered == "transfer-encoding"

      has_content_type = true if lowered == "content-type"
      has_date         = true if lowered == "date"
      head << "#{sanitize_header(name)}: #{sanitize_header(value)}\r\n"
    end
    head << "Content-Type: text/html; charset=utf-8\r\n" unless has_content_type
    head << "Date: #{http_date}\r\n" unless has_date
    head << "Connection: #{keep_alive ? "keep-alive" : "close"}\r\n"

    length = file ? response.file_length.to_i : body.bytesize
    head << "Content-Length: #{length}\r\n"
    head << "\r\n"

    if request.request_method == "HEAD" || status == 204 || status == 304
      write_all(socket, head)
      return 0
    end

    if file
      write_all(socket, head)
      stream_file(socket, response.file_path.to_s, response.file_offset.to_i, length)
    else
      head << body
      write_all(socket, head)
    end
    length
  end

  def stream_file(socket, path, offset, length)
    return if length <= 0

    File.open(path, "rb") do |file|
      file.seek(offset) if offset.positive?
      remaining = length
      while remaining.positive?
        size  = remaining < FILE_WRITE_CHUNK ? remaining : FILE_WRITE_CHUNK
        chunk = file.read(size)
        break if chunk.nil? || chunk.empty?

        write_all(socket, chunk)
        remaining -= chunk.bytesize
      end
    end
  end

  def write_simple_response(socket, status, message)
    body = "#{message}\n"
    head = "".dup
    head << "HTTP/1.1 #{status} #{STATUS_TEXT.fetch(status, "Error")}\r\n"
    head << "Content-Type: text/plain; charset=utf-8\r\n"
    head << "Content-Length: #{body.bytesize}\r\n"
    head << "Connection: close\r\n"
    head << "Date: #{http_date}\r\n"
    head << "\r\n"
    head << body
    write_all(socket, head)
  rescue StandardError
    nil
  end

  def write_all(socket, data)
    deadline = monotonic_now + write_timeout
    text     = data.to_s
    total    = text.bytesize
    offset   = 0
    while offset < total
      remaining = deadline - monotonic_now
      raise HttpTimeout, "write timeout" if remaining <= 0

      result = socket.write_nonblock(text.byteslice(offset, total - offset), exception: false)
      if result.is_a?(Integer) && result.positive?
        offset += result
      else
        ready = IO.select(nil, [ socket ], nil, remaining)
        raise HttpTimeout, "write timeout" if ready.nil?
      end
    end
  end

  def sanitize_header(value)
    value.to_s.gsub("\r", " ").gsub("\n", " ")
  end

  def http_date
    Time.now.utc.strftime("%a, %d %b %Y %H:%M:%S GMT")
  end

  # --- logging --------------------------------------------------------------

  def log_request(request, response, started, bytes)
    duration = (monotonic_now - started) * 1000.0
    message  = "request method=#{request.request_method} path=#{log_escape(request.fullpath)} " +
               "status=#{response.status.to_i} duration_ms=#{duration.round(1)} bytes=#{bytes} " +
               "ip=#{log_escape(request.env["REMOTE_ADDR"].to_s)}"
    $stdout.puts(message)
    $stdout.flush
  end

  def log_exception(error, request)
    message = "request error: #{request.request_method} #{log_escape(request.fullpath)}: " +
              "#{error.class.name}: #{error.message}"
    $stderr.puts(message)
    write_backtrace(error)
  end

  def write_backtrace(error)
    trace = error.backtrace
    return if trace.nil?

    trace.each { |line| $stderr.puts("  #{line}") }
  end

  def log_escape(value)
    value.to_s
         .gsub("\r", "%0D")
         .gsub("\n", "%0A")
         .gsub(" ", "%20")
         .gsub('"', "%22")
  end
end

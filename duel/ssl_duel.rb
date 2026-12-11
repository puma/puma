# frozen_string_literal: true

require_relative "duel_helper"
require "openssl"
require "puma/binder"
require "puma/configuration"

# End-to-end HTTPS requests through Puma::Server over loopback TLS
# connections, configured solely through Puma::Configuration#ssl_bind
# and Puma::Binder so the benchmarks stay independent of the underlying
# TLS engine. System calls and crypto over loopback time unsteadily, so
# these are judged on their counts.

SSL_CERT = File.expand_path("../test/ssl/cert_puma.pem", __dir__)
SSL_KEY  = File.expand_path("../test/ssl/puma_keypair.pem", __dir__)

SSL_HELLO_APP = ->(_env) { [200, { "content-type" => "text/plain" }, ["Hello World"]] }

SSL_LARGE_BODY = text_of(64 * 1024).freeze
SSL_LARGE_APP = ->(_env) { [200, { "content-type" => "text/plain" }, [SSL_LARGE_BODY]] }

SSL_ECHO_APP = lambda do |env|
  body = env["rack.input"].read
  [201, { "content-type" => "application/json" }, [body]]
end

def start_ssl_duel_server(app)
  log_writer = Puma::LogWriter.null
  config = Puma::Configuration.new do |c|
    c.ssl_bind "127.0.0.1", 0, cert: SSL_CERT, key: SSL_KEY, verify_mode: "none"
  end
  config.clamp

  @binder = Puma::Binder.new(log_writer, config.options)
  @binder.parse(config.options[:binds], log_writer)

  @server = Puma::Server.new(app, nil, server_options)
  @server.inherit_binder(@binder)
  @port = @server.connected_ports[0]
  @server.run

  @client_ctx = OpenSSL::SSL::SSLContext.new
  @client_ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
end

def stop_ssl_duel_server
  @keepalive_socket&.close unless @keepalive_socket&.closed?
  @keepalive_socket = nil
  @server&.stop(true)
  @binder&.close
end

def connect_ssl_duel_client
  tcp = TCPSocket.new("127.0.0.1", @port)
  tcp.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
  ssl = OpenSSL::SSL::SSLSocket.new(tcp, @client_ctx)
  ssl.sync_close = true
  ssl.connect
  ssl
end

def read_ssl_http_response(ssl)
  buf = +""
  buf << ssl.readpartial(16_384) until (sep = buf.index("\r\n\r\n"))
  headers = buf.byteslice(0, sep)
  length = headers[/^Content-Length:\s*(\d+)/i, 1].to_i
  total = sep + 4 + length
  buf << ssl.readpartial(16_384) while buf.bytesize < total
  buf
end

if Puma::HAS_SSL && !Puma.jruby?
  duel "ssl: a GET on a new TLS connection", judge: :counted,
       setup: -> { start_ssl_duel_server(SSL_HELLO_APP) },
       teardown: -> { stop_ssl_duel_server } do
    once do
      @request = http_request("GET", "/", headers: curl_headers.merge("Connection" => "close"))
    end
    ssl = connect_ssl_duel_client
    ssl.syswrite(@request)
    ssl.read
    ssl.close
  end

  duel "ssl: 10 keep-alive GETs on one TLS connection", judge: :counted,
       setup: -> { start_ssl_duel_server(SSL_HELLO_APP) },
       teardown: -> { stop_ssl_duel_server } do
    once do
      @request = http_request("GET", "/", headers: curl_headers)
      @keepalive_socket = connect_ssl_duel_client
    end
    10.times do
      @keepalive_socket.syswrite(@request)
      read_ssl_http_response(@keepalive_socket)
    end
  end

  duel "ssl: a 64 KB GET over TLS", judge: :counted,
       setup: -> { start_ssl_duel_server(SSL_LARGE_APP) },
       teardown: -> { stop_ssl_duel_server } do
    once do
      @request = http_request("GET", "/", headers: curl_headers)
      @keepalive_socket = connect_ssl_duel_client
    end
    @keepalive_socket.syswrite(@request)
    read_ssl_http_response(@keepalive_socket)
  end

  duel "ssl: a POST with a JSON body over TLS", judge: :counted,
       setup: -> { start_ssl_duel_server(SSL_ECHO_APP) },
       teardown: -> { stop_ssl_duel_server } do
    once do
      @request = http_request("POST", "/api/v1/users", headers: api_headers, body: json_document(10))
      @keepalive_socket = connect_ssl_duel_client
    end
    @keepalive_socket.syswrite(@request)
    read_ssl_http_response(@keepalive_socket)
  end
end

# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

class TestPluginSystemdJruby < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  def test_systemd_plugin_not_loaded
    skip_unless :linux
    skip_unless :jruby

    Dir.mktmpdir("puma_systemd_jruby_") do |dir|
      sock_path = File.join(dir, "notify.sock")
      notify_socket = Socket.new(:UNIX, :DGRAM, 0)
      notify_socket.bind(Addrinfo.unix(sock_path))

      begin
        with_puma_server(
          env: { "NOTIFY_SOCKET" => sock_path },
          rackup_source: "run ->(_env) { [200, {}, ['OK']] }\n"
        ) do |server|
          response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
          assert_equal 200, response.status
          assert_equal "OK", response.body

          refute notify_socket.wait_readable(0.2),
            "Expected no systemd READY notification on JRuby"
        end

        refute notify_socket.wait_readable(0.2),
          "Expected no systemd STOPPING notification on JRuby"
      ensure
        notify_socket.close
      end
    end
  end
end

# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

class TestPluginSystemdJruby < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  # JRuby's socket implementation cannot bind UNIX/DGRAM sockets (which is why
  # Puma skips loading the systemd plugin on JRuby), so verify that setting
  # NOTIFY_SOCKET boots cleanly without registering the plugin.
  def test_systemd_plugin_not_loaded
    skip_unless :linux
    skip_unless :jruby

    config = <<~'RUBY'
      date_header false
      app do |_env|
        [200, {}, [Puma::Plugins.instance_variable_get(:@plugins)["systemd"].to_s]]
      end
    RUBY

    with_puma_server(env: { "NOTIFY_SOCKET" => "/tmp/doesntmatter" }, config: config) do |server|
      stderr_before = server.stderr_line_count
      response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
      assert_equal 200, response.status
      assert_empty response.body
      assert_empty server.stderr_since(stderr_before)
    end
  end
end

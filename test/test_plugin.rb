# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

class TestPlugin < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  def test_plugin
    Dir.mktmpdir("puma_tmp_restart_") do |dir|
      FileUtils.mkdir_p(File.join(dir, "tmp"))
      restart_file = File.join(dir, "tmp", "restart.txt")

      with_puma_server(
        chdir: dir,
        bind: "tcp://#{BlackBox::HOST}:#{UniquePort.call}",
        control: true,
        env: {
          "BUNDLE_GEMFILE" => File.join(PROJECT_ROOT, "Gemfile"),
          "BUNDLER_ORIG_BUNDLE_GEMFILE" => nil
        },
        config: "plugin 'tmp_restart'\n",
        rackup_source: "run ->(_env) { [200, { 'content-type' => 'text/plain' }, ['Hello World']] }\n"
      ) do |server|
        cursor = server.stdout_line_count
        File.write(restart_file, "Restart #{Time.now}\n")
        future = Time.now + 2
        File.utime(future, future, restart_file)

        server.wait_for_stdout("Restarting...")
        server.wait_for_restart(after_line: cursor)

        response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal 200, response.status
        assert_equal "Hello World", response.body

        stop_response = server.control_request("/stop")
        assert_equal 200, stop_response.status

        server.wait_for_stdout("Goodbye")
        status = server.wait_for_exit(timeout: 15)
        assert status&.success?, server.failure_context("Expected clean exit after control /stop")
      end
    end
  end
end

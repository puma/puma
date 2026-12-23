# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

class TestRedirectIO < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  FILE_STR = "puma startup"

  def test_sighup_redirects_io_single
    skip_unless_signal_exist? :HUP
    skip_if :jruby # Server isn't coming up in CI, TODO Fix

    assert_sighup_reopens_logs(workers: 0)
  end

  def test_sighup_redirects_io_cluster
    skip_unless_signal_exist? :HUP
    skip_unless :fork

    assert_sighup_reopens_logs(workers: 1)
  end

  private

  def assert_sighup_reopens_logs(workers:)
    Dir.mktmpdir("puma_redirect_io_") do |dir|
      out_path = File.join(dir, "puma.out.log")
      err_path = File.join(dir, "puma.err.log")

      # In cluster mode, `redirect_io` runs before worker fork, so worker boot
      # lines go to the redirected stdout file rather than the parent pipe.
      with_puma_server(
        workers: workers,
        wait_for_boot: false,
        argv: ["--redirect-stdout", out_path, "--redirect-stderr", err_path],
        rackup_source: "run ->(_env) { [200, {}, ['Hello World']] }\n"
      ) do |server|
        server.wait_for_stdout("Use Ctrl-C to stop")
        assert_file_contains(out_path, FILE_STR)
        assert_file_contains(out_path, "booted in") if workers > 0
        assert_file_contains(err_path, FILE_STR)

        rotate_log_files(out_path, err_path)
        server.send_signal(:HUP)

        assert_file_contains(out_path, FILE_STR)
        assert_file_contains(err_path, FILE_STR)
      end
    end
  end

  def rotate_log_files(out_path, err_path)
    File.rename(out_path, "#{out_path}.old")
    File.rename(err_path, "#{err_path}.old")
    File.write(out_path, "")
    File.write(err_path, "")
  end

  def assert_file_contains(path, expected)
    assert poll_until(timeout: 5) { File.exist?(path) && File.read(path).include?(expected) },
      "File #{File.basename(path)} does not include #{expected.inspect}"
  end
end

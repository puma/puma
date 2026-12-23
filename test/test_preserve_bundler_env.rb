# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"

# Black-box end-to-end tests verifying that `--prune-bundler` preserves Bundler
# environment variables (`BUNDLE_GEMFILE`, `BUNDLE_APP_CONFIG`) across worker
# forking, `USR2` hot restarts, and `USR1` Capistrano-style phased restarts.
class TestPreserveBundlerEnv < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  def test_usr2_restart_preserves_bundler_environment
    skip_unless :fork
    skip_unless_signal_exist? :USR2

    Dir.mktmpdir("puma_bundle_env_") do |dir|
      File.write(File.join(dir, "Gemfile.custom"), "gem \"puma\", path: #{PROJECT_ROOT.inspect}\n")
      File.write(
        File.join(dir, "config.ru"),
        "run ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [ENV[\"BUNDLE_GEMFILE\"].inspect]] }\n"
      )

      env = {
        "BUNDLE_GEMFILE" => "Gemfile.custom",
        "BUNDLER_ORIG_BUNDLE_GEMFILE" => nil
      }

      with_puma_server(
        chdir: dir,
        workers: 2,
        threads: "1:2",
        bind: "tcp://#{BlackBox::HOST}:#{UniquePort.call}",
        argv: ["--prune-bundler"],
        env: env
      ) do |server|
        before = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_includes before.body, "Gemfile.custom"

        cursor = server.stdout_line_count
        server.send_signal(:USR2)
        server.wait_for_stdout("Restarting", timeout: 15)
        server.wait_for_restart(after_line: cursor, timeout: 20)

        after = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_includes after.body, "Gemfile.custom"
      end
    end
  end

  def test_worker_forking_preserves_bundler_config_path
    skip_unless :fork

    Dir.mktmpdir("puma_bundle_cfg_") do |dir|
      # Place a deliberately broken vendor/bundle config in .bundle/config;
      # BUNDLE_APP_CONFIG=/dev/null must survive worker forking so it is ignored.
      FileUtils.mkdir_p(File.join(dir, ".bundle"))
      File.write(File.join(dir, ".bundle/config"), "---\nBUNDLE_PATH: \"vendor/bundle\"\n")
      File.write(File.join(dir, "Gemfile"), "gem \"puma\", path: #{PROJECT_ROOT.inspect}\n")
      File.write(
        File.join(dir, "config.ru"),
        "run ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [\"Hello World\"]] }\n"
      )

      env = {
        "BUNDLE_APP_CONFIG" => "/dev/null",
        "BUNDLE_GEMFILE" => nil,
        "BUNDLER_ORIG_BUNDLE_GEMFILE" => nil
      }

      with_puma_server(chdir: dir, workers: 1, threads: "1:2", argv: ["--prune-bundler"], env: env) do |server|
        response = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal "Hello World", response.body
      end
    end
  end

  def test_phased_restart_preserves_unspecified_bundle_gemfile
    skip_unless :fork
    skip_unless_signal_exist? :USR1

    Dir.mktmpdir("puma_bundle_phased_") do |dir|
      real_dir = File.realpath(dir)
      current = File.join(real_dir, "current")
      version1 = File.join(real_dir, "version1")
      version2 = File.join(real_dir, "version2")

      [version1, version2].each do |release_dir|
        FileUtils.mkdir_p(File.join(release_dir, "config"))
        File.write(File.join(release_dir, "Gemfile"), "gem \"puma\", path: #{PROJECT_ROOT.inspect}\n")
        File.write(
          File.join(release_dir, "config.ru"),
          "run ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [ENV[\"BUNDLE_GEMFILE\"].inspect]] }\n"
        )
        File.write(File.join(release_dir, "config/puma.rb"), "directory #{current.inspect}\n")
      end

      File.symlink(version1, current)

      env = {
        "BUNDLE_GEMFILE" => nil,
        "BUNDLER_ORIG_BUNDLE_GEMFILE" => nil
      }

      with_puma_server(chdir: current, workers: 1, threads: "1:2", argv: ["--prune-bundler"], env: env) do |server|
        before = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal File.join(version1, "Gemfile").inspect, before.body

        FileUtils.rm(current, force: true)
        File.symlink(version2, current)

        cursor = server.stdout_line_count
        server.send_signal(:USR1)
        server.wait_for_worker_pids(phase: 1, count: 1, timeout: 15, after_line: cursor)

        after = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal File.join(version2, "Gemfile").inspect, after.body
      end
    end
  end
end

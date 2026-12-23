# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/black_box"
require "open3"

# Black-box end-to-end tests verifying that workers spawned under `--prune-bundler`
# can switch `nio4r` or `json` gem versions across a `USR1` phased restart — even
# after the control server (`/stats`, `/gc-stats`, `/thread-backtraces`) or
# `after_worker_fork { Puma.stats }` has run in the previous phase.
class TestWorkerGemIndependence < PumaTest
  parallelize_me!

  include BlackBox::TestHelper

  # Builds each distinct gem bundle at most once in an isolated temp directory
  # outside the repository so parallel tests do not mutate the working tree.
  module BundleCache
    @lock = Mutex.new
    @key_locks = {}
    @cache_root = nil
    @bundles = {}

    def self.fetch(gem_name, version)
      key = "#{gem_name}-#{version}"
      key_lock = @lock.synchronize do
        @cache_root ||= begin
          root = Dir.mktmpdir("puma_gem_indep_cache_")
          Minitest.after_run { FileUtils.rm_rf(root) }
          root
        end
        @key_locks[key] ||= Mutex.new
      end

      key_lock.synchronize do
        existing = @lock.synchronize { @bundles[key] }
        return existing if existing

        dir = File.join(@cache_root, key)
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "Gemfile"), gemfile_for(gem_name, version))

        clean_env = Bundler.unbundled_env
        run_checked!(clean_env, ["bundle", "config", "--local", "path", "vendor/bundle"], chdir: dir)
        run_checked!(clean_env, ["bundle", "install"], chdir: dir)

        @lock.synchronize { @bundles[key] = dir }
      end
    end

    def self.gemfile_for(gem_name, version)
      extra = gem_name == "json" && RUBY_VERSION > "3.4" ? "\ngem \"ostruct\", \">= 0.6.0\"\n" : ""
      <<~RUBY
        source "https://rubygems.org"
        gem "puma", path: #{PumaTest::PROJECT_ROOT.inspect}
        gem #{gem_name.inspect}, "= #{version}"
        #{extra}
      RUBY
    end

    def self.run_checked!(env, cmd, chdir:)
      out, status = Open3.capture2e(env, *cmd, chdir: chdir, unsetenv_others: true)
      raise "#{cmd.join(' ')} failed (status #{status.exitstatus}):\n#{out}" unless status.success?
    end
  end

  def test_changing_nio4r_version_during_phased_restart
    skip_unless :fork

    assert_gem_version_change_during_phased_restart(
      gem_name: "nio4r",
      old_version: "2.7.1",
      new_version: "2.7.2",
      rackup_source: "run ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [NIO::VERSION]] }\n"
    )
  end

  def test_changing_json_version_during_phased_restart
    skip_unless :fork

    assert_gem_version_change_during_phased_restart(
      gem_name: "json",
      old_version: "2.7.1",
      new_version: "2.7.0",
      rackup_source: "require \"json\"\nrun ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [JSON::VERSION]] }\n"
    )
  end

  def test_changing_json_version_during_phased_restart_after_querying_stats_from_status_server
    skip_unless :fork

    assert_gem_version_change_during_phased_restart(
      gem_name: "json",
      old_version: "2.7.1",
      new_version: "2.7.0",
      rackup_source: "require \"json\"\nrun ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [JSON::VERSION]] }\n",
      control: true
    ) do |server|
      assert_equal 200, server.control_request("/stats").status
    end
  end

  def test_changing_json_version_during_phased_restart_after_querying_gc_stats_from_status_server
    skip_unless :fork

    assert_gem_version_change_during_phased_restart(
      gem_name: "json",
      old_version: "2.7.1",
      new_version: "2.7.0",
      rackup_source: "require \"json\"\nrun ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [JSON::VERSION]] }\n",
      control: true
    ) do |server|
      assert_equal 200, server.control_request("/gc-stats").status
    end
  end

  def test_changing_json_version_during_phased_restart_after_querying_thread_backtraces_from_status_server
    skip_unless :fork

    assert_gem_version_change_during_phased_restart(
      gem_name: "json",
      old_version: "2.7.1",
      new_version: "2.7.0",
      rackup_source: "require \"json\"\nrun ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [JSON::VERSION]] }\n",
      control: true
    ) do |server|
      assert_equal 200, server.control_request("/thread-backtraces").status
    end
  end

  def test_changing_json_version_during_phased_restart_after_accessing_puma_stats_directly
    skip_unless :fork

    assert_gem_version_change_during_phased_restart(
      gem_name: "json",
      old_version: "2.7.1",
      new_version: "2.7.0",
      rackup_source: "require \"json\"\nrun ->(_env) { [200, { \"content-type\" => \"text/plain\" }, [JSON::VERSION]] }\n",
      extra_puma_config: "after_worker_fork { Puma.stats }\n"
    )
  end

  private

  def assert_gem_version_change_during_phased_restart(
    gem_name:,
    old_version:,
    new_version:,
    rackup_source:,
    control: false,
    extra_puma_config: ""
  )
    old_bundle = BundleCache.fetch(gem_name, old_version)
    new_bundle = BundleCache.fetch(gem_name, new_version)

    Dir.mktmpdir("puma_gem_indep_run_") do |dir|
      real_dir = File.realpath(dir)
      current = File.join(real_dir, "current")
      old_release = stage_release(
        File.join(real_dir, "old_#{gem_name}"),
        bundle_dir: old_bundle,
        current_symlink: current,
        rackup_source: rackup_source,
        extra_puma_config: extra_puma_config
      )
      new_release = stage_release(
        File.join(real_dir, "new_#{gem_name}"),
        bundle_dir: new_bundle,
        current_symlink: current,
        rackup_source: rackup_source,
        extra_puma_config: extra_puma_config
      )

      File.symlink(old_release, current)

      with_puma_server(
        chdir: current,
        workers: 1,
        threads: "1:2",
        control: control,
        argv: ["--prune-bundler"],
        unbundled_env: true,
        env: { "RUBYOPT" => ENV["RUBYOPT"] }
      ) do |server|
        before = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal old_version, before.body
        assert_includes process_command_line(server.pid), File.basename(old_release)

        yield server if block_given?

        FileUtils.rm(current, force: true)
        File.symlink(new_release, current)

        cursor = server.stdout_line_count
        server.send_signal(:USR1)
        server.wait_for_worker_pids(phase: 1, count: 1, timeout: 15, after_line: cursor)

        after = server.request("GET / HTTP/1.1\r\nHost: test.com\r\nConnection: close\r\n\r\n")
        assert_equal new_version, after.body
        assert_includes process_command_line(server.pid), File.basename(new_release)
      end
    end
  end

  def stage_release(release_dir, bundle_dir:, current_symlink:, rackup_source:, extra_puma_config:)
    FileUtils.mkdir_p(File.join(release_dir, "config"))
    FileUtils.cp(File.join(bundle_dir, "Gemfile"), release_dir)
    FileUtils.cp(File.join(bundle_dir, "Gemfile.lock"), release_dir)
    FileUtils.cp_r(File.join(bundle_dir, ".bundle"), release_dir)
    File.symlink(File.join(bundle_dir, "vendor"), File.join(release_dir, "vendor"))
    File.write(File.join(release_dir, "config.ru"), rackup_source)
    File.write(File.join(release_dir, "config/puma.rb"), "directory #{current_symlink.inspect}\n#{extra_puma_config}")
    release_dir
  end

  def process_command_line(pid)
    out, = Open3.capture2("ps", "-p", pid.to_s, "-o", "args=")
    out.strip
  end
end

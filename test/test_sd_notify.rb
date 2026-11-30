# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/tmp_path"

require "puma/sd_notify"

class TestSdNotify < PumaTest
  include TmpPath

  def setup
    # JRuby and Windows both implement AF_UNIX for stream sockets only
    skip_if :jruby, :windows

    @sockaddr = tmp_path '.systemd'
    @socket = Socket.new(:UNIX, :DGRAM, 0)
    @socket.bind Addrinfo.unix(@sockaddr)
  end

  def teardown
    @socket&.close
    @socket = nil
    super
  end

  def test_ready_without_watchdog
    with_temp_env("NOTIFY_SOCKET" => @sockaddr, "WATCHDOG_USEC" => nil) do
      Puma::SdNotify.ready
    end

    assert_equal "READY=1", read_datagram
  end

  def test_ready_with_watchdog_sends_immediate_ping
    with_temp_env("NOTIFY_SOCKET" => @sockaddr, "WATCHDOG_USEC" => "60000000") do
      Puma::SdNotify.ready
    end

    assert_equal "READY=1\nWATCHDOG=1", read_datagram
  end

  def test_ready_with_watchdog_and_unset_env
    with_temp_env("NOTIFY_SOCKET" => @sockaddr, "WATCHDOG_USEC" => "60000000") do
      Puma::SdNotify.ready true

      refute ENV.key?("NOTIFY_SOCKET"), "ready(true) should unset NOTIFY_SOCKET"
    end

    assert_equal "READY=1\nWATCHDOG=1", read_datagram
  end

  def test_extend_timeout_usec_reads_seconds
    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => "30") do
      assert_equal 30_000_000, Puma::SdNotify.extend_timeout_usec
    end

    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => "0.5") do
      assert_equal 500_000, Puma::SdNotify.extend_timeout_usec
    end
  end

  def test_extend_timeout_usec_defaults_to_zero
    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => nil) do
      assert_equal 0, Puma::SdNotify.extend_timeout_usec
    end
  end

  def test_extend_timeout_usec_invalid
    %w[nope 30s -5 0 NaN].each do |value|
      with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => value) do
        assert_equal 0, Puma::SdNotify.extend_timeout_usec, value
      end
    end
  end

  def test_extend_timeout_max_usec
    with_temp_env("PUMA_EXTEND_TIMEOUT_MAX_SEC" => "600") do
      assert_equal 600_000_000, Puma::SdNotify.extend_timeout_max_usec
    end

    with_temp_env("PUMA_EXTEND_TIMEOUT_MAX_SEC" => nil) do
      assert_equal 0, Puma::SdNotify.extend_timeout_max_usec
    end
  end

  def test_extend_timeout_predicate
    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => "90") do
      assert Puma::SdNotify.extend_timeout?
    end

    with_temp_env("PUMA_EXTEND_TIMEOUT_SEC" => nil) do
      refute Puma::SdNotify.extend_timeout?
    end
  end

  private

  # systemd accepts several newline-separated pairs in one datagram, so read
  # the whole datagram rather than a fixed number of bytes
  def read_datagram
    assert @socket.wait_readable(1), "timed out waiting for a notification"
    @socket.sysread 1024
  end
end

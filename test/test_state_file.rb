# frozen_string_literal: true

require_relative "helper"
require_relative "helpers/tmp_path"

require 'psych'
require 'tmpdir'
require 'puma/state_file'

class TestStateFile < PumaTest
  include TmpPath

  def test_load_empty_value_as_nil
    state_path = tmp_path('.state')
    File.write state_path, <<-STATE
---
pid: 123456
control_url:
control_auth_token:
running_from: "/path/to/app"
    STATE

    sf = Puma::StateFile.new
    sf.load(state_path)
    assert_equal 123456, sf.pid
    assert_equal '/path/to/app', sf.running_from
    assert_nil sf.control_url
    assert_nil sf.control_auth_token

  end

  def test_numeric_looking_control_auth_token_round_trips_as_string
    state_path = tmp_path('.state')
    %w[0123 1234 1.50 a1b2].each do |token|
      sf = Puma::StateFile.new
      sf.pid = 123
      sf.control_auth_token = token
      sf.save(state_path)

      loaded = Puma::StateFile.new
      loaded.load(state_path)
      yaml = Psych.load_file(state_path)

      assert_equal token, loaded.control_auth_token
      assert_equal token, yaml['control_auth_token']
      assert_equal 123, loaded.pid
    end

    assert_includes File.read(state_path), "control_auth_token: a1b2\n"
  end

  def test_save_applies_permission_to_new_and_existing_file
    skip_if :windows

    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      sf = Puma::StateFile.new
      sf.pid = Process.pid

      sf.save(state_path, 0o600)
      assert_equal 0o600, File.stat(state_path).mode & 0o777

      File.chmod(0o644, state_path)
      sf.save(state_path, 0o600)
      assert_equal 0o600, File.stat(state_path).mode & 0o777

      sf.save(state_path, 0o640)
      assert_equal 0o640, File.stat(state_path).mode & 0o777

      sf.save(state_path, 0o400)
      assert_equal 0o400, File.stat(state_path).mode & 0o777

      sf.save(state_path, 0o600)
      assert_equal 0o600, File.stat(state_path).mode & 0o777
    end
  end

  def test_save_applies_exact_permission_ignoring_umask
    skip_if :windows

    old_umask = File.umask(0o077)
    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      sf = Puma::StateFile.new
      sf.pid = Process.pid

      sf.save(state_path, 0o640)
      assert_equal 0o640, File.stat(state_path).mode & 0o777

      sf.save(state_path, 0o660)
      assert_equal 0o660, File.stat(state_path).mode & 0o777
    end
  ensure
    File.umask(old_umask) if old_umask
  end

  def test_save_without_permission_uses_normal_file_creation_permissions
    skip_if :windows

    old_umask = File.umask(0o027)
    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      reference = File.join(dir, 'reference')
      File.write(reference, '')

      Puma::StateFile.new.save(state_path)

      assert_equal File.stat(reference).mode & 0o777, File.stat(state_path).mode & 0o777
    end
  ensure
    File.umask(old_umask) if old_umask
  end

  def test_save_without_permission_preserves_existing_mode
    skip_if :windows

    old_umask = File.umask(0o022)
    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      sf = Puma::StateFile.new
      sf.pid = 123

      File.write(state_path, "old contents that should be truncated")
      File.chmod(0o600, state_path)
      sf.save(state_path)
      assert_equal 0o600, File.stat(state_path).mode & 0o777
      assert_equal "---\npid: 123\n", File.read(state_path)

      File.umask(0o077)
      File.chmod(0o640, state_path)
      sf.save(state_path, nil)
      assert_equal 0o640, File.stat(state_path).mode & 0o777
    end
  ensure
    File.umask(old_umask) if old_umask
  end

  def test_save_preserves_existing_group_and_inode
    skip_if :windows

    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      File.write(state_path, 'old contents')
      File.chmod(0o600, state_path)
      before = File.stat(state_path)
      sf = Puma::StateFile.new

      [0o640, nil, 0o400, 0o600].each do |permission|
        sf.save(state_path, permission)
        after = File.stat(state_path)
        assert_equal before.gid, after.gid
        # The original inode also retains any file-specific ACL entries.
        assert_equal before.ino, after.ino
        assert_equal permission, after.mode & 0o777 if permission
      end
    end
  end

  def test_save_accepts_octal_string_permission
    skip_if :windows

    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      sf = Puma::StateFile.new
      sf.pid = Process.pid

      sf.save(state_path, '0600')
      assert_equal 0o600, File.stat(state_path).mode & 0o777

      sf.save(state_path, '0o640')
      assert_equal 0o640, File.stat(state_path).mode & 0o777

      sf.save(state_path, '640')
      assert_equal 0o640, File.stat(state_path).mode & 0o777
    end
  end

  def test_save_replaces_symlink_without_modifying_target
    skip_if :windows

    Dir.mktmpdir do |dir|
      target = File.join(dir, 'target')
      link = File.join(dir, 'puma.state')
      File.write(target, 'original')
      File.chmod(0o644, target)
      File.symlink(target, link)

      sf = Puma::StateFile.new
      sf.pid = Process.pid
      sf.save(link, 0o600)

      refute File.symlink?(link)
      assert_equal 0o600, File.stat(link).mode & 0o777
      assert_equal 'original', File.read(target)
      assert_equal 0o644, File.stat(target).mode & 0o777
    end
  end

  def test_save_cleans_up_temp_file_on_error
    Dir.mktmpdir do |dir|
      target_dir = File.join(dir, 'puma.state')
      Dir.mkdir(target_dir)

      sf = Puma::StateFile.new
      sf.pid = Process.pid

      assert_raises(SystemCallError) do
        sf.save(target_dir, 0o600)
      end

      assert_equal ['puma.state'], Dir.children(dir)
    end
  end

  def test_parse_permission_valid_inputs
    assert_nil Puma::StateFile.parse_permission(nil)
    assert_equal 0o600, Puma::StateFile.parse_permission(0o600)
    assert_equal 0o640, Puma::StateFile.parse_permission(0640)
    assert_equal 0, Puma::StateFile.parse_permission(0)
    assert_equal 0o777, Puma::StateFile.parse_permission(0o777)
    assert_equal 0o600, Puma::StateFile.parse_permission('0600')
    assert_equal 0o640, Puma::StateFile.parse_permission('0o640')
    assert_equal 0o640, Puma::StateFile.parse_permission('0O640')
    assert_equal 0o640, Puma::StateFile.parse_permission('640')
    assert_equal 0, Puma::StateFile.parse_permission('0')
    assert_equal 0o777, Puma::StateFile.parse_permission('0777')
  end

  def test_parse_permission_rejects_invalid_inputs
    invalid_values = [600, 640, 644, 755, -1, 0o1000, '01000', '0888', 'abc', '', '-0600', '0x600', false, :rwx, 0.6]

    invalid_values.each do |value|
      assert_raises(ArgumentError, "Expected ArgumentError for #{value.inspect}") do
        Puma::StateFile.parse_permission(value)
      end
    end

    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      sf = Puma::StateFile.new
      sf.pid = Process.pid

      assert_raises(ArgumentError) { sf.save(state_path, 600) }
      refute File.exist?(state_path)
    end
  end

  def test_save_warns_when_permission_unset_and_file_is_group_or_world_readable
    skip_if :windows

    old_umask = File.umask(0o022)
    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'puma.state')
      sf = Puma::StateFile.new
      sf.pid = Process.pid

      _, err = capture_io { sf.save(state_path) }
      assert_match(/has permissions 0644/, err)
      assert_match(/default to 0600/, err)

      # Explicit state_permission does not warn even if group/world readable
      _, err_explicit = capture_io { sf.save(state_path, 0o644) }
      assert_empty err_explicit

      # Unset permission with restrictive existing mode (0600) does not warn
      File.chmod(0o600, state_path)
      _, err_restrictive = capture_io { sf.save(state_path) }
      assert_empty err_restrictive
    end
  ensure
    File.umask(old_umask) if old_umask
  end
end

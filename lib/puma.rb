# frozen_string_literal: true

# Standard libraries
require 'socket'
require 'tempfile'
require 'uri'
require 'stringio'

require_relative 'puma/http_parser_error'

# The puma_http11 extension provides `Puma::HttpParser` and `MiniSSL::Engine`.
# Puma loads without it, and a server then needs a parser class or factory
# from the `http_parser` option.
begin
  # use require, see https://github.com/puma/puma/pull/2381
  require 'puma/puma_http11'
rescue LoadError => e
  Puma.instance_variable_set(:@http11_load_error, e)
end

require_relative 'puma/detect'
require_relative 'puma/json_serialization'

module Puma
  @http11_load_error ||= nil

  # Returns the default HTTP parser class from the `puma_http11` extension,
  # or raises `LoadError` (preserving the original cause) if it could not be loaded.
  def self.default_http_parser
    return HttpParser if const_defined?(:HttpParser, false)

    message = "Puma's puma_http11 extension could not be loaded, so there is no default HTTP parser. " \
      "Reinstall Puma with a compiler, or set the http_parser option."
    message = "#{message} (#{@http11_load_error.message})" if @http11_load_error
    raise LoadError, message, cause: @http11_load_error
  end
  # when Puma is loaded via `Puma::CLI`, all files are loaded via
  # `require_relative`.  The below are for non-standard loading
  autoload :Const,     "#{__dir__}/puma/const"
  autoload :Server,    "#{__dir__}/puma/server"
  autoload :Launcher,  "#{__dir__}/puma/launcher"
  autoload :LogWriter, "#{__dir__}/puma/log_writer"

  # at present, MiniSSL::Engine is only defined in extension code (puma_http11),
  # not in minissl.rb
  HAS_SSL = const_defined?(:MiniSSL, false) && MiniSSL.const_defined?(:Engine, false)

  HAS_UNIX_SOCKET = Object.const_defined?(:UNIXSocket) && !IS_WINDOWS

  if HAS_SSL
    require_relative 'puma/minissl'
  else
    module MiniSSL
      # this class is defined so that it exists when Puma is compiled
      # without ssl support, as Server and Reactor use it in rescue statements.
      class SSLError < StandardError ; end
    end
  end

  def self.ssl?
    HAS_SSL
  end

  def self.abstract_unix_socket?
    @abstract_unix ||=
      if HAS_UNIX_SOCKET
        begin
          ::UNIXServer.new("\0puma.temp.unix").close
          true
        rescue ArgumentError  # darwin
          false
        end
      else
        false
      end
  end

  # @!attribute [rw] stats_object=
  def self.stats_object=(val)
    @get_stats = val
  end

  # @!attribute [rw] stats_object
  def self.stats
    Puma::JSONSerialization.generate @get_stats.stats
  end

  # @!attribute [r] stats_hash
  # @version 5.0.0
  def self.stats_hash
    @get_stats.stats
  end

  def self.set_thread_name(name)
    Thread.current.name = "puma #{name}"
  end

  # Shows deprecated warning for renamed methods.
  # @example
  #   Puma.deprecate_method_change :on_booted, __callee__, __method__
  #
  def self.deprecate_method_change(method_old, method_caller, method_new)
    if method_old == method_caller
      warn "Use '#{method_new}', '#{method_caller}' is deprecated and will be removed in Puma v9"
    end
  end
end

# frozen_string_literal: true

module Puma
  # Provides an IO-like object that always appears to contain no data.
  # Used as the value for rack.input when the request has no body.
  #
  class NullIO
    def gets
      nil
    end

    def string
      ""
    end

    def each
    end

    def pos
      0
    end

    # Mimics IO#read with no data.
    #
    def read(length = nil, buffer = nil)
      if length.to_i < 0
        raise ArgumentError, "(negative length #{length} given)"
      end

      buffer = if buffer.nil?
        "".b
      else
        String.try_convert(buffer) or raise TypeError, "no implicit conversion of #{buffer.class} into String"
      end
      buffer.clear
      if length.to_i > 0
        nil
      else
        buffer
      end
    end

    def rewind
    end

    def seek(pos, whence = 0)
      raise ArgumentError, "negative length #{pos} given" if pos.negative?
      0
    end

    def close
    end

    def size
      0
    end

    def eof?
      true
    end

    def sync
      true
    end

    def sync=(v)
    end

    def puts(*ary)
    end

    def write(*ary)
    end

    def flush
      self
    end

    # This is used as singleton class, so can't have state.
    def closed?
      false
    end

    def set_encoding(enc)
      self
    end

    # per rack spec
    def external_encoding
      Encoding::ASCII_8BIT
    end

    def binmode
      self
    end

    def binmode?
      true
    end
  end

  # The +rack.input+ of a request with no body under Rack 3.1 and later,
  # until leaving it unset becomes the default. Warns once per process,
  # the first time an app reads from it via +read+, +gets+, or +each+.
  #
  class DeprecatedNullIO < NullIO
    WARNING = "Puma: `rack.input` came from an empty body. A temporary null object " \
      "has been placed there instead. In a future major version `rack.input` will " \
      "be left unset, so check for nil before using it. If you already do, set " \
      "`nil_rack_input_on_empty_body` in your Puma config. If you rely on this " \
      "object, tell us why at https://github.com/puma/puma/issues/3523"

    @warned = false

    def self.warn_once
      return if @warned
      @warned = true
      warn WARNING
    end

    def gets
      DeprecatedNullIO.warn_once
      super
    end

    def each
      DeprecatedNullIO.warn_once
      super
    end

    def read(length = nil, buffer = nil)
      DeprecatedNullIO.warn_once
      super
    end
  end
end

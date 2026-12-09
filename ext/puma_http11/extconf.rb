require 'mkmf'

dir_config("puma_http11")

if $mingw
  append_cflags  '-fstack-protector-strong -D_FORTIFY_SOURCE=2'
  append_ldflags '-fstack-protector-strong -l:libssp.a'
  have_library 'ssp'
end

$defs << '-DNDEBUG' unless ENV["PUMA_DEBUG"]

have_func "prctl(PR_SET_CHILD_SUBREAPER, 1)", "sys/prctl.h"
have_func "rb_hash_new_capa", "ruby.h"
have_func "rb_hash_bulk_insert", "ruby.h"
have_func "rb_io_descriptor", "ruby/io.h"
have_func "rb_io_closed_p", "ruby/io.h"
have_func "rb_io_read_pending", "ruby/io.h"
have_func "gmtime_r", "time.h"

have_header "sys/socket.h"
have_header "sys/uio.h"
have_header "netinet/in.h"
have_header "netinet/tcp.h"
have_header "arpa/inet.h"

have_func "sendmsg", "sys/socket.h"
have_macro "MSG_NOSIGNAL", "sys/socket.h"
have_macro "TCP_INFO", "netinet/tcp.h"
have_func "kqueue", "sys/event.h"
have_func "epoll_create1", "sys/epoll.h"
have_func "eventfd", "sys/eventfd.h"

has_ssl = false

unless ENV["PUMA_DISABLE_SSL"]
  # don't use pkg_config('openssl') if '--with-openssl-dir' is used
  has_openssl_dir = dir_config('openssl').any? ||
    RbConfig::CONFIG['configure_args']&.include?('openssl')

  found_pkg_config = !has_openssl_dir && pkg_config('openssl')

  found_ssl = if !$mingw && found_pkg_config
    puts '──── Using OpenSSL pkgconfig (openssl.pc) ────'
    true
  elsif have_library('libcrypto', 'BIO_read') && have_library('libssl', 'SSL_CTX_new')
    true
  elsif %w'crypto libeay32'.find {|crypto| have_library(crypto, 'BIO_read')} &&
      %w'ssl ssleay32'.find {|ssl| have_library(ssl, 'SSL_CTX_new')}
    true
  else
    puts '** Puma will be compiled without SSL support'
    false
  end

  if found_ssl && have_header("openssl/bio.h")
    has_ssl = true
    ssl_h = "openssl/ssl.h".freeze

    puts "\n──── Below are yes for 1.0.2 & later ────"
    have_func "DTLS_method"                            , ssl_h
    have_func "SSL_CTX_set_session_cache_mode(NULL, 0)", ssl_h

    puts "\n──── Below are yes for 1.1.0 & later ────"
    have_func "TLS_server_method"                      , ssl_h
    have_func "SSL_CTX_set_min_proto_version(NULL, 0)" , ssl_h

    puts "\n──── Below is yes for 1.1.0 and later, but isn't documented until 3.0.0 ────"
    # https://github.com/openssl/openssl/blob/OpenSSL_1_1_0/include/openssl/ssl.h#L1159
    have_func "SSL_CTX_set_dh_auto(NULL, 0)"           , ssl_h

    puts "\n──── Below is yes for 1.1.1 & later ────"
    have_func "SSL_CTX_set_ciphersuites(NULL, \"\")"   , ssl_h

    puts "\n──── Below is yes for 3.0.0 & later ────"
    have_func "SSL_get1_peer_certificate"              , ssl_h

    puts ''
  end
end

$srcs = %w[http11_parser.c puma_http11.c response_io.c native_selector.c] unless has_ssl

if ENV["PUMA_MAKE_WARNINGS_INTO_ERRORS"]
  append_cflags(config_string('WERRORFLAG') || '-Werror')
  append_cflags '-Wno-implicit-fallthrough'
  append_cflags '-Wno-error=type-limits'
end

create_makefile("puma/puma_http11")

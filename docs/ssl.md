# HTTPS with Puma

There are two common setups:

1. **TLS terminates at a reverse proxy** (nginx, a load balancer, a CDN). The proxy holds the certificate and talks plain HTTP to Puma over TCP or a Unix socket. Puma needs no SSL configuration.
2. **TLS terminates in Puma** with an `ssl://` bind or `ssl_bind`. Useful for local HTTPS, or when nothing sits in front of Puma.

## TLS at a reverse proxy

Bind Puma to a plain socket:

```ruby
# config/puma.rb
bind 'unix:///myapp/tmp/puma.sock'
# Or, when the proxy cannot share a filesystem with Puma (for example, separate containers):
# bind 'tcp://0.0.0.0:9292'
```

Terminate TLS in nginx and tell the app the original request was HTTPS:

```nginx
upstream myapp {
  server unix:///myapp/tmp/puma.sock;
}

server {
  listen 443 ssl;
  server_name myapp.com;

  ssl_certificate     /etc/nginx/certs/cert.pem;
  ssl_certificate_key /etc/nginx/certs/key.pem;

  location / {
    proxy_pass http://myapp;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto https;
  }
}
```

Puma passes `X-Forwarded-Proto` through to the Rack env, and frameworks such as Rails use it to treat the request as HTTPS. If your proxy cannot set the header, `rack_url_scheme 'https'` in the Puma config sets `env['rack.url_scheme']` instead.

## TLS in Puma

From the command line:

```
$ puma -b 'ssl://127.0.0.1:9292?key=path_to_key&cert=path_to_cert'
```

Or in `config/puma.rb`:

```ruby
ssl_bind '127.0.0.1', '9292', {
  key: 'path_to_key',
  cert: 'path_to_cert'
}
```

Bind URLs name a socket type, not an HTTP scheme, so use `ssl://`. Puma accepts `tcp://`, `unix://`, and `ssl://`; `https://` is not a valid bind.

`verify_mode` controls client certificates, not whether HTTPS is on. The default, `none`, is right for an ordinary HTTPS server. `peer` and `force_peer` are for mutual TLS, usually together with `ca`.

## Post-Quantum TLS

Most apps do not need to configure post-quantum TLS in Puma:

- If TLS terminates at a reverse proxy, CDN, or load balancer, configure post-quantum key exchange there.
- If TLS terminates in Puma and Puma is linked against **OpenSSL 3.5+**, OpenSSL already includes and prioritizes the hybrid post-quantum group `X25519MLKEM768` by default, falling back to classical curves for older clients.

Use the `ssl_groups` option (MRI/OpenSSL only) only when you need to override OpenSSL's defaults:

- **Require post-quantum key exchange and reject classical-only clients:**

  ```ruby
  ssl_bind '0.0.0.0', '9292', {
    key: 'path_to_key',
    cert: 'path_to_cert',
    ssl_groups: 'X25519MLKEM768'
  }
  ```

- **Restrict to a specific compliance profile (for example, CNSA 2.0 / FIPS):**

  ```ruby
  ssl_bind '0.0.0.0', '9292', {
    key: 'path_to_key',
    cert: 'path_to_cert',
    ssl_groups: %w[SecP384r1MLKEM1024 secp384r1]
  }
  ```

- **Disable post-quantum key exchange** (for example, if a middlebox or firewall drops the larger ~1.2 KB hybrid handshake):

  ```ruby
  ssl_bind '0.0.0.0', '9292', {
    key: 'path_to_key',
    cert: 'path_to_cert',
    ssl_groups: %w[X25519 prime256v1]
  }
  ```

- **Enable provider-supplied groups** (such as `oqsprovider` on OpenSSL 3.0–3.4) or use different group lists per listener.

`ssl_groups` accepts either an OpenSSL `SSL_CTX_set1_groups_list` string or an `Array` of group names, and raises `Puma::MiniSSL::SSLError` at boot if any requested group is invalid or unsupported by the linked OpenSSL.

See [`Puma::DSL#ssl_bind`](../lib/puma/dsl.rb) for every option, and [Binding TCP / Sockets and SSL](binding.md) for self-signed development certificates, cipher suites, key-exchange groups, and encrypted keys.

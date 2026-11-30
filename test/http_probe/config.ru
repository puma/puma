# frozen_string_literal: true

# Rack application matching http-arena/Http11Probe's src/Servers/PumaServer/config.ru.
# Used by CI (.github/workflows/http_probe.yml) to run RFC 9110/9112 compliance probes
# against Puma.

app = proc do |env|
  if env['PATH_INFO'] == '/echo'
    headers = env.select { |k, _| k.start_with?('HTTP_') }
    body = headers.map do |k, v|
      "#{k.delete_prefix('HTTP_').split('_').map(&:capitalize).join('-')}: #{v}"
    end.join("\n") + "\n"
    body += "Content-Type: #{env['CONTENT_TYPE']}\n" if env['CONTENT_TYPE']
    body += "Content-Length: #{env['CONTENT_LENGTH']}\n" if env['CONTENT_LENGTH']
    [200, { 'content-type' => 'text/plain' }, [body]]
  elsif env['PATH_INFO'] == '/cookie'
    body = +""
    if env['HTTP_COOKIE']
      env['HTTP_COOKIE'].split(';').each do |pair|
        trimmed = pair.lstrip
        eq = trimmed.index('=')
        if eq && eq > 0
          body << "#{trimmed[0...eq]}=#{trimmed[(eq + 1)..]}\n"
        end
      end
    end
    [200, { 'content-type' => 'text/plain' }, [body]]
  elsif env['REQUEST_METHOD'] == 'POST'
    body = env['rack.input'].read
    [200, { 'content-type' => 'text/plain' }, [body]]
  else
    [200, { 'content-type' => 'text/plain' }, ['OK']]
  end
end

run app

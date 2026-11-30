# frozen_string_literal: true

# Rack application matching http-arena/Http11Probe's src/Servers/PumaServer/config.ru.
# Used by CI (.github/workflows/http_probe.yml) to run RFC 9110/9112 compliance probes
# against Puma.

run ->(env) {
  body = case env['PATH_INFO']
         when '/echo'
           lines = env.filter_map do |k, v|
             next unless k.start_with?('HTTP_')

             "#{k.delete_prefix('HTTP_').split('_').map(&:capitalize).join('-')}: #{v}"
           end
           lines << "Content-Type: #{env['CONTENT_TYPE']}" if env['CONTENT_TYPE']
           lines << "Content-Length: #{env['CONTENT_LENGTH']}" if env['CONTENT_LENGTH']
           "#{lines.join("\n")}\n"
         when '/cookie'
           env['HTTP_COOKIE'].to_s.split(';').filter_map do |pair|
             name, value = pair.lstrip.split('=', 2)
             "#{name}=#{value}\n" if value && !name.empty?
           end.join
         else
           env['REQUEST_METHOD'] == 'POST' ? env['rack.input'].read : 'OK'
         end

  [200, { 'content-type' => 'text/plain' }, [body]]
}

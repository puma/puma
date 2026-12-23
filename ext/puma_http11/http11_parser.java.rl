package org.jruby.puma;

import org.jruby.Ruby;
import org.jruby.RubyHash;
import org.jruby.RubyString;
import org.jruby.util.ByteList;

public class Http11Parser {

/** Machine **/

%%{

  machine puma_parser;

  action mark { this.mark = fpc - beg; }

  action start_field { this.field_start = fpc - beg; }
  action snake_upcase_field { /* done lazily as needed */ }
  action write_field { 
    this.field_len = (fpc - beg) - this.field_start;
  }

  action start_value { this.mark = fpc - beg; }
  action write_value {
    Http11.http_field(runtime, envStrings, this, (fpc - beg) - this.mark);
  }
  action request_method {
    Http11.request_method(runtime, envStrings, this, (fpc - beg) - this.mark);
  }
  action request_uri {
    Http11.request_uri(runtime, envStrings, this, (fpc - beg) - this.mark);
  }
  
  action reject_fragment { fgoto *puma_parser_error; }

  action start_query { this.query_start = fpc - beg; }
  action query_string {
    Http11.query_string(runtime, envStrings, this, (fpc - beg) - this.query_start);
  }

  action server_protocol {
    Http11.server_protocol(runtime, envStrings, this, (fpc - beg) - this.mark);
  }

  action request_path {
    Http11.request_path(runtime, envStrings, this, (fpc - beg) - this.mark);
  }

  action done { 
    this.body_start = (fpc - beg) + 1;
    http.header_done(runtime, this, fpc + 1, pe - fpc - 1);
    fbreak;
  }

  include puma_parser_common "http11_parser_common.rl";

}%%

/** Data **/
%% write data noentry;

   int cs;
   int body_start;
   int nread;
   int mark;
   int field_start;
   int field_len;
   int query_start;
   int beg;

   RubyHash data;
   byte[] buffer;

   public void init() {

       %% write init;

       body_start = 0;
       mark = 0;
       nread = 0;
       field_len = 0;
       field_start = 0;
       query_start = 0;
       beg = 0;
   }

   public int execute(Ruby runtime, Http11 http, ByteList buffer, int off) {
     int p, pe;
     int cs = this.cs;
     int len = buffer.length();
     int beg = buffer.begin();
     RubyString[] envStrings = http.envStrings;
     assert off<=len : "offset past end of buffer";

     p = beg + off;
     pe = beg + len;
     byte[] data = buffer.unsafeBytes();
     this.buffer = data;
     this.beg = beg;

     %% write exec;

     if (!has_error()) {
       this.cs = cs;
     }
     this.nread += (p - (beg + off));
     
     assert p <= pe                  : "buffer overflow after parsing execute";
     assert this.nread <= len      : "nread longer than length";
     assert this.body_start <= len : "body starts after buffer end";
     assert this.mark < len        : "mark is after buffer end";
     assert this.field_len <= len  : "field has length longer than whole buffer";
     assert this.field_start < len : "field starts after buffer end";

     return this.nread;
   }

   public int finish() {
    if(has_error()) {
      return -1;
    } else if(is_finished()) {
      return 1;
    } else {
      return 0;
    }
  }

  public boolean has_error() {
    return this.cs == puma_parser_error;
  }

  public boolean is_finished() {
    return this.cs == puma_parser_first_final;
  }
}

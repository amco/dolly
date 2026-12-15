# frozen_string_literal: true

# Loads only CGI.escape / CGI.unescape. Ruby 4.0 removed the rest of the cgi
# library (and warns on `require 'cgi'`); cgi/escape alone is incomplete
# before 3.5, where cgi/util is the light-weight entry point.
if RUBY_VERSION >= '3.5'
  require 'cgi/escape'
else
  require 'cgi/util'
end

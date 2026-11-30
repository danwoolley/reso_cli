source "https://rubygems.org"

ruby ">= 3.1"

gem "csv"
gem "reso_transport", git: "https://github.com/danwoolley/reso_transport"
# Used by reso_transport's persistent connections; version 3 needs Ruby 3.2, and we support 3.1
gem "connection_pool", "< 3"

group :test do
  gem "minitest", "~> 5.0"
  gem "rake"
end

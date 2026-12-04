# Unreleased

# 1.0.3

- Split lines without StringScanner, so strscan is no longer loaded

# 1.0.2

- Skip retry values that do not fit in 64 bits
- Parse a chunk of many short lines in linear time
- Keep an LF that follows a CRLF split across chunks

# 1.0.1

- Avoid repeated scans of incomplete lines across chunks

# 1.0.0

- Fix example in README and deem public contract stable

# 0.3.0

- Add support for Ruby 2.6, drop rubocop-shopify

# 0.2.0

- Remove BOM stripping from parser

# 0.1.0

Initial release

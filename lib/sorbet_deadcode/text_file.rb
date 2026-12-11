# frozen_string_literal: true

module SorbetDeadcode
  # Reads source text for the regex-driven scanners and for external-command output.
  #
  # File.read and IO.popen tag their result with Encoding.default_external, which is US-ASCII
  # whenever LANG/LC_ALL are unset (cron, CI images, agent shells). Matching a regex against a
  # non-ASCII byte in such a string raises "invalid byte sequence", which either aborts the run or,
  # in a scanner that rescues, silently drops every reference in the file. Source trees and git
  # output are UTF-8 in practice, so read as UTF-8 and scrub any genuinely invalid bytes.
  module TextFile
    module_function

    # @return [String, nil] the file's contents as valid UTF-8, or nil if it can't be read.
    def read(path)
      utf8(File.binread(path))
    rescue SystemCallError
      nil
    end

    # @return [String] a valid-UTF-8 copy of +string+ (invalid bytes replaced with U+FFFD).
    def utf8(string)
      string.dup.force_encoding(Encoding::UTF_8).scrub
    end
  end
end

# frozen_string_literal: true

require_relative "../../spec_helper"

module SorbetDeadcode
  module Scanners
    # The non-Ruby scanners read files with File.read, which tags the text with
    # Encoding.default_external. Under LANG=C / LC_ALL unset that is US-ASCII, and a regex match
    # on a multibyte character then raises "invalid byte sequence in US-ASCII". Every scanner must
    # still return its references with a US-ASCII default and with stray invalid bytes in a file.
    class EncodingSpec < Minitest::Test
      MULTIBYTE = "café — naïve"
      INVALID = "\xFF\xFE".b

      def setup
        @dir = Dir.mktmpdir
        @saved_external = Encoding.default_external
        @saved_internal = Encoding.default_internal
        silence_warnings do
          Encoding.default_external = Encoding::US_ASCII
          Encoding.default_internal = nil
        end
      end

      def teardown
        silence_warnings do
          Encoding.default_external = @saved_external
          Encoding.default_internal = @saved_internal
        end
        FileUtils.remove_entry(@dir)
      end

      def write(rel, *chunks)
        path = File.join(@dir, rel)
        FileUtils.mkdir_p(File.dirname(path))
        File.binwrite(path, chunks.map(&:b).join)
        path
      end

      def method_names(scanner)
        scanner.references.select { |r| r.kind == :method }.map(&:name)
      end

      def test_yaml_scanner_reads_multibyte_and_invalid_bytes
        write("config/widget.yml",
              "# #{MULTIBYTE}\n", "label: \"", INVALID, "\"\n",
              "sanitizer:\n  method: Sanitizers::WidgetSanitizer.sanitize_widget\n")

        assert_includes method_names(YamlScanner.new(@dir)), "sanitize_widget"
      end

      def test_erb_scanner_reads_multibyte_and_invalid_bytes
        write("app/views/show.erb", "<p>#{MULTIBYTE}</p>", INVALID, "\n<h1><%= widget.display_name %></h1>\n")

        assert_includes method_names(ErbScanner.new(@dir)), "display_name"
      end

      def test_graphql_scanner_reads_multibyte_and_invalid_bytes
        write("schema/user.graphql", "# #{MULTIBYTE}\n", "# ", INVALID, "\n", "type User {\n  fullName: String!\n}\n")

        assert_includes method_names(GraphqlScanner.new(@dir)), "full_name"
      end

      def test_rabl_scanner_reads_multibyte_and_invalid_bytes
        write("app/views/show.json.rabl", "# #{MULTIBYTE}\n", "# ", INVALID, "\n",
              "object @widget\nattributes :display_name\n")

        assert_includes method_names(RablScanner.new(@dir)), "display_name"
      end

      def test_route_scanner_reads_multibyte_and_invalid_bytes
        write("config/routes.rb", "# #{MULTIBYTE}\n", "# ", INVALID, "\n",
              "Rails.application.routes.draw do\n  get '/widgets', to: 'widgets#index'\nend\n")

        assert_includes method_names(RouteScanner.new(@dir)), "index"
      end

      def test_scanners_skip_a_file_whose_read_raises_unexpectedly
        write("app/views/show.erb", "<%= widget.display_name %>\n")
        write("schema/user.graphql", "type User {\n  fullName: String!\n}\n")
        write("app/views/show.json.rabl", "object @widget\nattributes :display_name\n")
        write("config/routes.rb", "Rails.application.routes.draw do\n  get '/w', to: 'widgets#index'\nend\n")

        TextFile.stub(:read, ->(_path) { raise StandardError, "boom" }) do
          [ErbScanner, GraphqlScanner, RablScanner, RouteScanner].each do |scanner|
            assert_empty method_names(scanner.new(@dir)), scanner.name
          end
        end
      end

      private

      def silence_warnings
        verbose = $VERBOSE
        $VERBOSE = nil
        yield
      ensure
        $VERBOSE = verbose
      end
    end
  end
end

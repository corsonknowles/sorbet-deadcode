# frozen_string_literal: true

require_relative "../spec_helper"

module SorbetDeadcode
  class ClassifierSpec < Minitest::Test
    def setup
      @dir = Dir.mktmpdir
    end

    def teardown
      FileUtils.remove_entry(@dir)
    end

    def write(rel, contents)
      path = File.join(@dir, rel)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    def defn(name, kind: :method, location:, owner_name: "Foo", co_located_names: [])
      Definition.new(name: name, full_name: "#{owner_name}##{name}", kind: kind,
                     location: location, owner_name: owner_name, co_located_names: co_located_names)
    end

    def classify_one(candidate)
      Classifier.new(project_root: @dir).classify([candidate]).first
    end

    def git_commit_now(rel)
      env = { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL,
              "GIT_AUTHOR_NAME" => "T", "GIT_AUTHOR_EMAIL" => "t@e.com",
              "GIT_COMMITTER_NAME" => "T", "GIT_COMMITTER_EMAIL" => "t@e.com" }
      system(env, "git", "-C", @dir, "init", "-q", "--initial-branch=main", out: File::NULL, err: File::NULL)
      system(env, "git", "-C", @dir, "add", rel, out: File::NULL, err: File::NULL)
      system(env, "git", "-C", @dir, "commit", "-q", "-m", "x", out: File::NULL, err: File::NULL)
    end

    def test_recently_added_definition_is_flagged_and_routed_to_review
      path = write("app/foo.rb", "class Foo\n  def fresh; end\nend\n")
      git_commit_now("app/foo.rb")

      result = Classifier.new(project_root: @dir, recent_within: 30 * 86_400)
                         .classify([defn("fresh", location: "#{path}:2")]).first

      assert_includes result.flags, :recently_added
      assert_equal :review, result.suggested_action
      assert_equal Analyzer::Confidence::LOW, result.confidence
    end

    def test_recency_disabled_when_recent_within_nil
      path = write("app/foo.rb", "class Foo\n  def fresh; end\nend\n")
      git_commit_now("app/foo.rb")

      result = Classifier.new(project_root: @dir, recent_within: nil)
                         .classify([defn("fresh", location: "#{path}:2")]).first

      refute_includes result.flags, :recently_added
    end

    def test_ripgrep_line_without_colon_is_skipped
      path = write("app/foo.rb", "class Foo\n  def m; end\nend\n")
      candidate = defn("m", location: "#{path}:2")

      # A malformed rg line with no ":" yields [nil, nil] from split_match_line and is skipped.
      SorbetDeadcode::Ripgrep.stub(:available?, true) do
        SorbetDeadcode::Ripgrep.stub(:search, ->(_names, **_opts, &blk) { blk.call("malformed_no_colon\n") }) do
          result = Classifier.new(project_root: @dir).classify([candidate]).first
          assert_equal 0, result.external_reference_count
        end
      end
    end

    def test_kept_by_marks_low_confidence_review_with_source_flag
      path = write("app/foo.rb", "class Foo\n  def kept_method\n  end\nend\n")
      candidate = defn("kept_method", location: "#{path}:2")
      candidate.kept_by = :graphql_sdl

      result = classify_one(candidate)

      assert_equal Analyzer::Confidence::LOW, result.confidence
      assert_equal :review, result.suggested_action
      assert_includes result.flags, :"kept_by:graphql_sdl"
    end

    # A class macro the analyzer doesn't know (`rate_limit! :limit_check`) may call the method by
    # name, so a same-file symbol must keep it out of safe_delete.
    def test_same_file_symbol_from_unknown_macro_routes_to_review
      path = write("app/widgets_controller.rb", <<~RUBY)
        class WidgetsController
          rate_limit! :limit_check, only: [:update]

          def limit_check
          end
        end
      RUBY
      result = classify_one(defn("limit_check", location: "#{path}:4", owner_name: "WidgetsController"))

      assert_equal :review, result.suggested_action
      assert_equal Analyzer::Confidence::LOW, result.confidence
      assert_includes result.flags, :same_file_symbol
    end

    def test_visibility_modifier_symbol_is_not_a_same_file_reference
      path = write("app/foo.rb", "class Foo\n  def helper\n  end\n  private :helper\nend\n")
      result = classify_one(defn("helper", location: "#{path}:2"))

      assert_equal :safe_delete, result.suggested_action
      refute_includes result.flags, :same_file_symbol
    end

    def test_hash_label_is_not_a_same_file_reference
      path = write("app/foo.rb", "class Foo\n  def status\n  end\n\n  def payload = { status: 1 }\nend\n")
      result = classify_one(defn("status", location: "#{path}:2"))

      assert_equal :safe_delete, result.suggested_action
    end

    def test_symbol_inside_the_method_itself_is_not_a_same_file_reference
      path = write("app/foo.rb", "class Foo\n  def retry_once\n    send(:retry_once)\n  end\nend\n")
      candidate = Definition.new(name: "retry_once", full_name: "Foo#retry_once", kind: :method,
                                 location: "#{path}:2", owner_name: "Foo", end_line: 4)

      assert_equal :safe_delete, classify_one(candidate).suggested_action
    end

    def test_symbol_under_bare_private_or_inside_a_private_def_is_a_same_file_reference
      path = write("app/foo.rb", <<~RUBY)
        class Foo
          def helper
          end

          private

          private def runner
            send(:helper)
          end
        end
      RUBY

      assert_includes classify_one(defn("helper", location: "#{path}:2")).flags, :same_file_symbol
    end

    def test_same_file_symbol_without_a_known_line_still_counts
      path = write("app/foo.rb", "class Foo\n  rate_limit! :limit_check\n  def limit_check\n  end\nend\n")

      assert_includes classify_one(defn("limit_check", location: path)).flags, :same_file_symbol
    end

    def test_same_file_symbol_only_applies_to_methods
      path = write("app/foo.rb", "class Foo\n  LIMIT = 1\n  private_constant :LIMIT\nend\n")
      candidate = Definition.new(name: "LIMIT", full_name: "Foo::LIMIT", kind: :constant, location: "#{path}:2")

      refute_includes classify_one(candidate).flags, :same_file_symbol
    end

    def test_unreadable_file_has_no_same_file_symbols
      assert_empty Classifier.new(project_root: @dir).send(:symbols_in, File.join(@dir, "missing.rb"))
    end

    def test_no_external_references_is_safe_delete_high
      path = write("app/foo.rb", "class Foo\n  def truly_dead\n  end\nend\n")
      result = classify_one(defn("truly_dead", location: "#{path}:2"))

      assert_equal :safe_delete, result.suggested_action
      assert_equal Analyzer::Confidence::HIGH, result.confidence
      assert_equal 0, result.external_reference_count
    end

    # A setter with zero visible references must NOT be auto-deleted: it may be written via
    # mass-assignment (`update!(foo:)`, `assign_attributes`, strong-params) from a caller outside
    # the analyzed scope. Route to review at low confidence with a :writer flag.
    def test_unreferenced_setter_method_is_review_not_safe_delete
      path = write("app/foo.rb", "class Foo\n  def session_endpoint=(v)\n  end\nend\n")
      result = classify_one(defn("session_endpoint=", location: "#{path}:2"))

      assert_includes result.flags, :writer
      assert_equal :review, result.suggested_action
      assert_equal Analyzer::Confidence::LOW, result.confidence
    end

    def test_unreferenced_attr_writer_is_review_not_safe_delete
      path = write("app/foo.rb", "class Foo\n  attr_writer :endpoint\nend\n")
      result = classify_one(defn("endpoint", kind: :attr_writer, location: "#{path}:2"))

      assert_includes result.flags, :writer
      assert_equal :review, result.suggested_action
    end

    # Operator methods end in `=` but are not setters — they must keep normal safe_delete behavior.
    def test_equality_operator_is_not_treated_as_writer
      path = write("app/foo.rb", "class Foo\n  def ==(other)\n  end\nend\n")
      result = classify_one(defn("==", location: "#{path}:2"))

      refute_includes result.flags, :writer
      assert_equal :safe_delete, result.suggested_action
    end

    # A setter with a literal `name=` reference (e.g. an explicit `send(:name=, ...)`) is still
    # kept — the writer downgrade only intercepts the would-be-safe_delete, zero-reference case.
    # (Note: a plain `obj.name = x` writes the spaced token `name =`, which the name-based
    # reference search does not match — another reason setters are never auto-deleted.)
    def test_setter_with_literal_reference_is_kept
      path = write("app/foo.rb", "class Foo\n  def name=(v)\n  end\nend\n")
      write("app/caller.rb", "Foo.new.send(:name=, 'x')\n")
      result = classify_one(defn("name=", location: "#{path}:2"))

      assert_equal :keep, result.suggested_action
    end

    def test_production_reference_is_keep
      path = write("app/foo.rb", "class Foo\n  def used_method\n  end\nend\n")
      write("app/caller.rb", "Foo.new.used_method\n")
      result = classify_one(defn("used_method", location: "#{path}:2"))

      assert_equal :keep, result.suggested_action
      assert_equal Analyzer::Confidence::LOW, result.confidence
      assert_includes result.flags, :live_reference
    end

    def test_spec_only_reference_is_delete_with_spec
      path = write("app/foo.rb", "class Foo\n  def tested_only\n  end\nend\n")
      write("spec/foo_spec.rb", "Foo.new.tested_only\n")
      result = classify_one(defn("tested_only", location: "#{path}:2"))

      assert_equal :delete_with_spec, result.suggested_action
      assert_equal Analyzer::Confidence::MEDIUM, result.confidence
      assert_includes result.flags, :spec_only
    end

    # RSpec's dynamic matchers call predicates the spec never spells out. These used to be
    # safe_delete whenever the Prism pass hadn't seen the spec (--lsp, or specs outside --paths).
    def test_predicate_used_only_through_an_rspec_matcher_is_delete_with_spec
      path = write("app/widget.rb", "class Widget\n  def ok?\n  end\n\n  def exists?\n  end\n\n  def has_part?\n  end\nend\n")
      write("spec/widget_spec.rb", <<~RUBY)
        it { expect(widget).to be_ok }
        it { expect(widget).to be_exist }
        it { expect(widget).to have_part }
      RUBY
      results = Classifier.new(project_root: @dir).classify(
        [defn("ok?", location: "#{path}:2"), defn("exists?", location: "#{path}:5"),
         defn("has_part?", location: "#{path}:8")],
      )

      assert_equal %i[delete_with_spec delete_with_spec delete_with_spec], results.map(&:suggested_action)
      assert_equal [1, 1, 1], results.map(&:external_reference_count)
    end

    def test_matcher_spelling_counts_toward_every_predicate_it_may_call
      path = write("app/widget.rb", "class Widget\n  def exist?\n  end\n\n  def exists?\n  end\nend\n")
      write("spec/widget_spec.rb", "it { expect(widget).to be_exist }\n")
      results = Classifier.new(project_root: @dir).classify(
        [defn("exist?", location: "#{path}:2"), defn("exists?", location: "#{path}:5")],
      )

      assert_equal %i[delete_with_spec delete_with_spec], results.map(&:suggested_action)
    end

    def test_non_ruby_reference_is_review
      path = write("app/foo.rb", "class Foo\n  def yaml_referenced\n  end\nend\n")
      write("config/thing.yml", "method: yaml_referenced\n")
      result = classify_one(defn("yaml_referenced", location: "#{path}:2"))

      assert_equal :review, result.suggested_action
      assert_equal Analyzer::Confidence::LOW, result.confidence
      assert_includes result.flags, :non_ruby_reference
    end

    def test_inline_constant_is_review
      path = write("app/config.rb", "class Config\n  PARENT = [CHILD = 1].freeze\nend\n")
      result = classify_one(
        defn("PARENT", kind: :constant, location: "#{path}:2", owner_name: "Config", co_located_names: ["CHILD"]),
      )

      assert_includes result.flags, :inline_constant
      assert_equal :review, result.suggested_action
    end

    def test_inline_member_child_is_review_not_safe_delete
      path = write("app/config.rb", "class Config\n  PARENT = [CHILD = 1].freeze\nend\n")
      candidate = Definition.new(
        name: "CHILD", full_name: "Config::CHILD", kind: :constant,
        location: "#{path}:2", owner_name: "Config", inline_member: true
      )

      result = classify_one(candidate)

      # An unreferenced inline child (removable only by editing the literal) → review, not safe_delete.
      assert_includes result.flags, :inline_constant
      assert_equal :review, result.suggested_action
    end

    def test_predicate_method_reference_counts
      path = write("app/foo.rb", "class Foo\n  def ready?\n  end\nend\n")
      write("app/caller.rb", "Foo.new.ready?\n")
      result = classify_one(defn("ready?", location: "#{path}:2"))

      # ready? matched literally despite the trailing ? (special-name path)
      assert_equal :keep, result.suggested_action
    end

    def test_empty_candidates_returns_empty
      assert_equal [], Classifier.new(project_root: @dir).classify([])
    end

    def test_degrades_gracefully_when_ripgrep_missing
      path = write("app/foo.rb", "class Foo\n  def thing\n  end\nend\n")
      candidate = defn("thing", location: "#{path}:2")

      out = capture_stderr do
        SorbetDeadcode::Ripgrep.stub(:available?, false) do
          @result = Classifier.new(project_root: @dir).classify([candidate])
        end
      end

      assert_match(/ripgrep .* not found/, out)
      assert_equal 1, @result.size
      assert_equal :review, @result.first.suggested_action
      assert_includes @result.first.flags, :ripgrep_unavailable
    end

    def capture_stderr
      original = $stderr
      $stderr = StringIO.new
      yield
      $stderr.string
    ensure
      $stderr = original
    end

    def test_exclude_paths_drops_spec_reference
      path = write("app/foo.rb", "class Foo\n  def excluded_check\n  end\nend\n")
      write("spec/foo_spec.rb", "Foo.new.excluded_check\n")

      # With spec/ excluded from the rg search, the only spec reference disappears
      # → the method looks fully dead (safe_delete).
      classifier = Classifier.new(project_root: @dir, exclude_paths: ["spec/"])
      result = classifier.classify([defn("excluded_check", location: "#{path}:2")]).first

      assert_equal :safe_delete, result.suggested_action
      assert_equal 0, result.external_reference_count
    end

    def test_split_match_line_returns_nils_without_colon
      classifier = Classifier.new(project_root: @dir)
      assert_equal [nil, nil], classifier.send(:split_match_line, "no-colon-here\n")
    end

    def test_split_match_line_keeps_namespaced_token_intact
      classifier = Classifier.new(project_root: @dir)
      path, token = classifier.send(:split_match_line, "app/a/b/c.rb:A::B::C\n")
      assert_equal "app/a/b/c.rb", path
      assert_equal "A::B::C", token
    end

    # A compactly-defined class's name is the fully-qualified constant ("A::B::C"),
    # which contains "::". A cross-file reference to it must be counted; splitting the
    # rg `path:A::B::C` line on the last colon shears the token and hides the reference,
    # falsely marking the live class safe_delete.
    def test_namespaced_class_reference_is_kept
      path = write("app/a/b/c.rb", "class A::B::C\n  def self.run; end\nend\n")
      write("app/caller.rb", "A::B::C.run\n")
      candidate = Definition.new(name: "A::B::C", full_name: "A::B::C", kind: :class, location: "#{path}:1")

      result = Classifier.new(project_root: @dir).classify([candidate]).first

      assert_equal :keep, result.suggested_action
      assert_includes result.flags, :live_reference
      assert_operator result.external_reference_count, :>=, 1
    end

    def test_classifies_multiple_candidates
      path = write("app/foo.rb", <<~RUBY)
        class Foo
          def dead_one
          end

          def alive_one
          end
        end
      RUBY
      write("app/caller.rb", "Foo.new.alive_one\n")

      results = Classifier.new(project_root: @dir).classify([
        defn("dead_one", location: "#{path}:2"),
        defn("alive_one", location: "#{path}:5"),
      ])

      by_name = results.to_h { |r| [r.definition.name, r.suggested_action] }
      assert_equal :safe_delete, by_name["dead_one"]
      assert_equal :keep, by_name["alive_one"]
    end

    def test_reference_count_includes_definition
      path = write("app/foo.rb", "class Foo\n  def counted\n  end\nend\n")
      write("app/caller.rb", "Foo.new.counted\n")
      result = classify_one(defn("counted", location: "#{path}:2"))

      assert_equal 2, result.reference_count        # definition + 1 caller
      assert_equal 1, result.external_reference_count
    end

    # #138: a zero-reference definition on a public API surface is a review prompt, not a
    # safe delete (external/runtime consumers are invisible to in-repo analysis).
    def test_public_api_definition_routed_to_review
      path = write("packs/x/app/public/widget.rb", "class Widget\n  def export\n  end\nend\n")
      result = classify_one(defn("export", location: "#{path}:2"))

      assert_includes result.flags, :public_api
      assert_equal :review, result.suggested_action
      assert_equal Analyzer::Confidence::LOW, result.confidence
    end

    def test_non_public_definition_still_safe_delete
      path = write("packs/x/app/services/widget.rb", "class Widget\n  def export\n  end\nend\n")
      result = classify_one(defn("export", location: "#{path}:2"))

      refute_includes result.flags, :public_api
      assert_equal :safe_delete, result.suggested_action
    end

    def test_public_api_definition_with_production_reference_is_kept
      path = write("packs/x/app/public/widget.rb", "class Widget\n  def export\n  end\nend\n")
      write("packs/y/app/services/caller.rb", "Widget.new.export\n")
      result = classify_one(defn("export", location: "#{path}:2"))

      assert_equal :keep, result.suggested_action
    end

    def test_public_paths_can_be_disabled
      path = write("packs/x/app/public/widget.rb", "class Widget\n  def export\n  end\nend\n")
      result = Classifier.new(project_root: @dir, public_paths: [])
                         .classify([defn("export", location: "#{path}:2")]).first

      refute_includes result.flags, :public_api
      assert_equal :safe_delete, result.suggested_action
    end

    # #135: with history enabled, each result is annotated with its introducing commit.
    def test_history_annotates_added_commit_when_enabled
      path = write("app/foo.rb", "class Foo\n  def fresh; end\nend\n")
      git_commit_now("app/foo.rb")

      result = Classifier.new(project_root: @dir, history: true)
                         .classify([defn("fresh", location: "#{path}:2")]).first

      assert result.added
      assert_match(/\A\h+ \d{4}-\d\d-\d\d /, result.added)
    end

    def test_history_not_annotated_by_default
      path = write("app/foo.rb", "class Foo\n  def fresh; end\nend\n")
      git_commit_now("app/foo.rb")

      assert_nil classify_one(defn("fresh", location: "#{path}:2")).added
    end

    # #135: --dead-since annotates when a candidate became dead (here: dead on arrival).
    def test_dead_since_annotates_when_enabled
      path = write("app/foo.rb", "class Foo\n  def lonely_method; end\nend\n")
      git_commit_now("app/foo.rb")

      result = nil
      capture_stderr do
        result = Classifier.new(project_root: @dir, dead_since: true)
                           .classify([defn("lonely_method", location: "#{path}:2")]).first
      end

      assert_includes result.dead_since, "dead-on-arrival"
    end

    def test_dead_since_nil_by_default
      path = write("app/foo.rb", "class Foo\n  def fresh; end\nend\n")
      git_commit_now("app/foo.rb")

      assert_nil classify_one(defn("fresh", location: "#{path}:2")).dead_since
    end

    # #137: a definition the analyzer marked partial_accessor surfaces the flag.
    def test_partial_accessor_flag_is_surfaced
      path = write("app/foo.rb", "class Foo\n  attr_accessor :name\nend\n")
      definition = defn("name", kind: :attr_reader, location: "#{path}:2")
      definition.partial_accessor = true

      assert_includes classify_one(definition).flags, :partial_accessor
    end

    # #137: a definition the analyzer marked ivar_hazard surfaces the flag and routes to :review
    # (never safe_delete) so a human keeps a typed declaration when narrowing.
    def test_ivar_hazard_flag_routes_to_review
      path = write("app/foo.rb", "class Foo\n  attr_accessor :name\nend\n")
      definition = defn("name=", kind: :attr_writer, location: "#{path}:2")
      definition.partial_accessor = true
      definition.ivar_hazard = true

      result = classify_one(definition)
      assert_includes result.flags, :ivar_hazard
      assert_equal :review, result.suggested_action
    end

    # #136: a definition the analyzer marked cascaded surfaces the flag.
    def test_cascaded_flag_is_surfaced
      path = write("app/foo.rb", "class Foo\n  def helper; end\nend\n")
      definition = defn("helper", location: "#{path}:2")
      definition.cascaded = true

      assert_includes classify_one(definition).flags, :cascaded
    end
  end
end

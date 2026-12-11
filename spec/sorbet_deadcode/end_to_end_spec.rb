# frozen_string_literal: true

require_relative "../spec_helper"
require "open3"
require "tempfile"
require "shellwords"

module SorbetDeadcode
  class EndToEndSpec < Minitest::Test
    EXE = File.expand_path("../../exe/sorbet-deadcode", __dir__)
    LIB = File.expand_path("../../lib", __dir__)

    # --report must flow into the confidence/classify pipeline (#37): a cached index
    # should be annotatable without re-analyzing. --confidence needs no ripgrep, so it
    # is a stable proxy for "the report path no longer returns before rendering."
    def test_report_index_supports_confidence_annotation
      results = SorbetDeadcode.analyze(File.join(FIXTURES_PATH, "app"))
      refute_empty results, "fixture analysis should surface dead code"

      Tempfile.create(["deadcode", ".json"]) do |f|
        Index.new(dead_definitions: results, paths: [FIXTURES_PATH]).write(f.path)

        output = `#{Shellwords.escape(RbConfig.ruby)} -I #{Shellwords.escape(LIB)} #{Shellwords.escape(EXE)} --report #{Shellwords.escape(f.path)} --confidence 2>&1`

        assert_includes output, "Loaded #{results.size} dead code candidates"
        # Confidence tier tag ([high]/[medium]/[low]) only appears via the shared
        # render path that --report previously short-circuited.
        assert_match(/\[(high|medium|low)\]/, output, "expected a confidence tier in report output")
      end
    end


    # #31: the --report-dynamic-dispatch flag must thread :report through to
    # SorbetDeadcode.analyze so namespace-dispatched methods surface as candidates.
    def test_report_dynamic_dispatch_flag_surfaces_namespace_dispatched_methods
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "s.rb"), <<~RUBY)
          class MemberSerializer
            def dump_company_member
            end

            def dump(member)
              method_name = some_lookup(member)
              __send__(method_name, member)
            end
          end
        RUBY

        base = "#{Shellwords.escape(RbConfig.ruby)} -I #{Shellwords.escape(LIB)} " \
               "#{Shellwords.escape(EXE)} #{Shellwords.escape(dir)} --no-verify " \
               "--project-root #{Shellwords.escape(dir)}"

        without_flag = `#{base} 2>&1`
        refute_match(/dump_company_member/, without_flag,
          "namespace-dispatched method should be conservatively kept alive by default")

        with_flag = `#{base} --report-dynamic-dispatch 2>&1`
        assert_match(/dump_company_member/, with_flag,
          "--report-dynamic-dispatch should surface the namespace-dispatched method")
      end
    end

    # Auto-root: run with no --project-root from inside a subdirectory of a git repo. The
    # project root should default to the git toplevel so ripgrep verification sees a caller
    # living in a sibling directory (outside the analyzed path) and does not report the
    # method dead. --isolated scopes back to the cwd and reveals it as a false positive.
    def test_project_root_defaults_to_git_toplevel_for_repo_wide_verification
      Dir.mktmpdir do |repo|
        FileUtils.mkdir_p(File.join(repo, "packs/a"))
        FileUtils.mkdir_p(File.join(repo, "packs/b"))
        File.write(File.join(repo, "packs/a/foo.rb"), <<~RUBY)
          class Foo
            def cross_pack_method; end
          end
        RUBY
        File.write(File.join(repo, "packs/b/bar.rb"), <<~RUBY)
          class Bar
            def run = Foo.new.cross_pack_method
          end
        RUBY
        # Hermetic git env: ignore any ambient global/system config (e.g. safe.directory or
        # a HOME left by another test) so git toplevel detection is deterministic.
        git_env = { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_SYSTEM" => File::NULL, "HOME" => repo }
        assert system(git_env, "git", "init", "-q", repo, out: File::NULL, err: File::NULL),
          "git init should succeed"

        pack_a = File.join(repo, "packs/a")
        env_prefix = "GIT_CONFIG_GLOBAL=#{File::NULL} GIT_CONFIG_SYSTEM=#{File::NULL} HOME=#{Shellwords.escape(repo)}"
        base = "#{env_prefix} #{Shellwords.escape(RbConfig.ruby)} -I #{Shellwords.escape(LIB)} #{Shellwords.escape(EXE)} ."

        auto = `cd #{Shellwords.escape(pack_a)} && #{base} 2>&1`
        refute_match(/cross_pack_method/, auto,
          "auto git-root project root should verify repo-wide and keep the cross-pack method alive")

        isolated = `cd #{Shellwords.escape(pack_a)} && #{base} --isolated 2>&1`
        assert_match(/cross_pack_method/, isolated,
          "--isolated should scope verification to the cwd and surface the method")
      end
    end

    # Methods invoked only through a symbol in their own file (Forwardable's def_delegators, or a
    # class macro the analyzer doesn't know) were reported safe_delete with refs=0.
    def test_same_file_symbol_targets_are_not_safe_delete
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "widgets_controller.rb"), <<~RUBY)
          class WidgetsController
            rate_limit! :limit_check, only: [:update]

            def update; end

            def limit_check; end
          end
        RUBY
        File.write(File.join(dir, "proxy_holder.rb"), <<~RUBY)
          class ProxyHolder
            extend Forwardable
            def_delegators :proxy_or_default, :title

            def proxy_or_default; end
          end
        RUBY
        out = run_cli(dir)

        refute_match(/safe_delete.*limit_check/, out)
        assert_match(/\[review\].*WidgetsController#limit_check.*same_file_symbol/, out)
        refute_match(/proxy_or_default/, out, "a def_delegators accessor is a live reference")
      end
    end

    # With LANG/LC_ALL unset Ruby defaults to US-ASCII. Non-ASCII text in a YAML/ERB/GraphQL file
    # used to abort the run ("invalid byte sequence in US-ASCII") or silently drop that file's
    # references, so a method used only from a template was reported dead.
    def test_runs_under_c_locale_with_non_ascii_files
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "m.rb"), <<~RUBY)
          class M
            def dead_one; end
            def shown_in_view; end
          end
        RUBY
        FileUtils.mkdir_p(File.join(dir, "app/views"))
        File.write(File.join(dir, "app/views/show.erb"), "<p>caf\u00e9 \u2014</p>\n<%= m.shown_in_view %>\n")
        FileUtils.mkdir_p(File.join(dir, "config"))
        File.binwrite(File.join(dir, "config/labels.yml"), "title: \"na\u00efve\"\nraw: \"\xFF\"\n".b)

        env = { "LANG" => "C", "LC_ALL" => "C", "RUBYOPT" => nil }
        out, = Open3.capture2e(env, RbConfig.ruby, "-I", LIB, EXE, dir, "--project-root", dir)

        refute_match(/invalid byte sequence|Encoding::/, out, "CLI must not hit an encoding error under LANG=C")
        assert_match(/method M#dead_one/, out)
        refute_match(/shown_in_view/, out, "a method referenced from a non-ASCII ERB file must stay alive")
      end
    end

    def run_cli(dir, *flags)
      cmd = "#{Shellwords.escape(RbConfig.ruby)} -I #{Shellwords.escape(LIB)} " \
            "#{Shellwords.escape(EXE)} #{Shellwords.escape(dir)} " \
            "--project-root #{Shellwords.escape(dir)} #{flags.join(' ')} 2>&1"
      `#{cmd}`
    end

    # Default view is now the classified, confidence/action-tiered output (#62).
    def test_default_output_is_classified_and_tiered
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "m.rb"), <<~RUBY)
          class M
            def used; end
            def dead_one; end
            def entry = used
          end
        RUBY
        out = run_cli(dir)
        assert_match(/\[safe_delete\]\s+\[high\]\s+method M#dead_one/, out,
          "default output should show suggested action + confidence tier")
      end
    end

    def test_plain_flag_produces_flat_list
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "m.rb"), "class M\n  def dead_one; end\nend\n")
        out = run_cli(dir, "--plain")
        assert_match(/method M#dead_one/, out)
        refute_match(/\[safe_delete\]/, out, "--plain should not emit the classified tier tags")
      end
    end

    def test_app_only_analysis
      # Analyze only app code (no specs)
      results = SorbetDeadcode.analyze(
        File.join(FIXTURES_PATH, "app"),
      )

      dead_names = results.map(&:full_name)

      # Cross-file calls keep methods alive
      refute_includes dead_names, "User#full_name"   # called from UserService
      refute_includes dead_names, "User#company"      # called from UserService
      refute_includes dead_names, "Company#employee_count" # called from UserService

      # These have no callers in app code
      assert_includes dead_names, "User#obsolete_export_format"
      assert_includes dead_names, "Company#old_billing_plan"
      assert_includes dead_names, "UserService#unused_helper"
      assert_includes dead_names, "Report#archive"

      # send_deprecated_alert is NOT dead: NotificationService#dispatch calls
      # public_send(:"send_#{type}"), so any send_* method may be reached. The
      # interpolated-dispatch detector keeps the whole send_* family alive.
      refute_includes dead_names, "NotificationService#send_deprecated_alert"
    end

    def test_including_specs_keeps_tested_methods_alive
      # Analyze everything including specs
      results = SorbetDeadcode.analyze(FIXTURES_PATH)

      dead_names = results.map(&:full_name)

      # obsolete_export_format is called in user_spec.rb, so alive when specs included
      refute_includes dead_names, "User#obsolete_export_format"

      # old_billing_plan has no spec coverage, still dead
      assert_includes dead_names, "Company#old_billing_plan"
    end

    def test_excluding_specs_reveals_test_only_code
      # Analyze full fixture tree but exclude the spec subdirectory within it
      results = SorbetDeadcode.analyze(
        FIXTURES_PATH,
        exclude_paths: ["fixtures/spec/"],
      )

      dead_names = results.map(&:full_name)

      # Dead in production (only called from specs)
      assert_includes dead_names, "User#obsolete_export_format"
      assert_includes dead_names, "Company#old_billing_plan"
      assert_includes dead_names, "Report#archive"
    end

    def test_type_aware_display_name_disambiguation
      results = SorbetDeadcode.analyze(
        File.join(FIXTURES_PATH, "app"),
      )

      dead = results.select { |d| d.name == "display_name" }
      dead_owners = dead.map(&:owner_name)

      # Report#display_name has no callers in app code
      assert_includes dead_owners, "Report"
    end
  end
end

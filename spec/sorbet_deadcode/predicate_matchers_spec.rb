# frozen_string_literal: true

require_relative "../spec_helper"

module SorbetDeadcode
  class PredicateMatchersSpec < Minitest::Test
    def test_be_matcher_calls_the_predicate_or_its_present_tense
      assert_equal %w[valid? valids?], PredicateMatchers.predicates_for("be_valid")
      assert_equal %w[exist? exists?], PredicateMatchers.predicates_for("be_exist")
    end

    def test_be_a_and_be_an_strip_the_article
      assert_equal %w[user? users?], PredicateMatchers.predicates_for("be_a_user")
      assert_equal %w[admin? admins?], PredicateMatchers.predicates_for("be_an_admin")
    end

    def test_have_matcher_calls_has_predicate
      assert_equal %w[has_key? have_key?], PredicateMatchers.predicates_for("have_key")
    end

    def test_non_matcher_names_map_to_nothing
      assert_empty PredicateMatchers.predicates_for("bar")
      assert_empty PredicateMatchers.predicates_for("be_")
      assert_empty PredicateMatchers.predicates_for("have_")
    end

    def test_matchers_for_a_predicate
      assert_equal %w[be_ok be_a_ok be_an_ok], PredicateMatchers.matchers_for("ok?")
    end

    def test_matchers_for_a_present_tense_predicate_include_its_stem
      assert_equal %w[be_exists be_a_exists be_an_exists be_exist be_a_exist be_an_exist],
                   PredicateMatchers.matchers_for("exists?")
    end

    def test_matchers_for_a_has_predicate_include_have
      assert_includes PredicateMatchers.matchers_for("has_key?"), "have_key"
      assert_includes PredicateMatchers.matchers_for("have_key?"), "have_key"
    end

    def test_matchers_for_a_non_predicate_is_empty
      assert_empty PredicateMatchers.matchers_for("save!")
      assert_empty PredicateMatchers.matchers_for("ok")
    end

    def test_matchers_for_inverts_predicates_for
      %w[be_ok be_a_user be_an_admin be_exist have_key have_attribute].each do |matcher|
        PredicateMatchers.predicates_for(matcher).each do |predicate|
          assert_includes PredicateMatchers.matchers_for(predicate), matcher, "#{matcher} => #{predicate}"
        end
      end
    end
  end
end

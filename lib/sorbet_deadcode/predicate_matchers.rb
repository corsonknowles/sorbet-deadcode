# frozen_string_literal: true

module SorbetDeadcode
  # RSpec's dynamic predicate matchers call a predicate that the spec never spells out:
  #
  #   be_foo, be_a_foo, be_an_foo  => foo?, or foos? when foo? isn't defined (be_exist => exists?)
  #   have_foo                     => has_foo?
  #
  # The Prism pass turns a matcher call into references to the predicates it may invoke
  # (predicates_for). The ripgrep passes only see text, so they also search for each predicate's
  # matcher spellings (matchers_for). Both directions over-approximate, which is safe: an extra
  # match can only keep a method alive.
  module PredicateMatchers
    BE_MATCHER = /\Abe_(?:an?_)?(?<root>\w+)\z/
    HAVE_MATCHER = /\Ahave_(?<root>\w+)\z/

    module_function

    # Predicates a matcher call may invoke, or [] for a name that isn't a dynamic matcher.
    def predicates_for(matcher)
      if (root = matcher[BE_MATCHER, "root"])
        ["#{root}?", "#{root}s?"]
      elsif (root = matcher[HAVE_MATCHER, "root"])
        # RSpec never calls have_foo?; it's kept as a harmless extra shape.
        ["has_#{root}?", "have_#{root}?"]
      else
        []
      end
    end

    # Matcher names whose call may invoke `predicate`: the inverse of predicates_for.
    def matchers_for(predicate)
      root = predicate[/\A(\w+)\?\z/, 1]
      return [] unless root

      be_roots = [root, root[/\A(\w+)s\z/, 1]].compact
      have_roots = [root[/\Ahas_(\w+)\z/, 1], root[/\Ahave_(\w+)\z/, 1]].compact
      be_roots.flat_map { |r| ["be_#{r}", "be_a_#{r}", "be_an_#{r}"] } + have_roots.map { |r| "have_#{r}" }
    end
  end
end

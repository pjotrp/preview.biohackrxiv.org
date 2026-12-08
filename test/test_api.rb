#
# The JSON API's pure parts: the envelope, the version record, the reading of a repository
# URL, and the words for each way that URL can be wrong.
#
#   . ~/.local/share/preview/profile/etc/profile
#   ruby test/test_api.rb
#
# The reason these deserve a test rather than a curl: the caller of this API is often a
# program that has to decide what to change and try again, so the *words* are the interface.
# "not_github" with a hint beats a 500 with a stack trace, and a hint that stops being true
# (say, once a scheme is accepted) is worse than none.
require 'minitest'
require 'minitest/autorun'

require_relative '../lib/api'
require_relative '../lib/problems'

class RepositoryReadingTest < Minitest::Test
  def read(value)
    PreviewAPI.read_repository(value)
  end

  def test_the_three_spellings_people_use_reach_the_same_repository
    ['https://github.com/biohackrxiv/publication-template',
     'https://github.com/biohackrxiv/publication-template.git',
     'http://www.github.com/biohackrxiv/publication-template/',
     'github.com/biohackrxiv/publication-template'].each do |sent|
      got = read(sent)
      assert_nil got[:error], sent
      assert_equal 'biohackrxiv', got[:owner], sent
      assert_equal 'publication-template', got[:repository], sent
      assert_equal 'https://github.com/biohackrxiv/publication-template', got[:url], sent
    end
  end

  def test_nothing_sent_is_a_problem_with_its_own_code
    assert_equal 'missing_repository', read(nil)[:error]
    assert_equal 'missing_repository', read('   ')[:error]
  end

  def test_another_host_is_refused_by_name
    assert_equal 'not_github', read('https://gitlab.com/owner/repository')[:error]
    assert_equal 'not_github', read('https://github.com.evil.example/o/r')[:error]
  end

  def test_a_path_into_a_repository_is_not_a_repository
    # A browser URL is what a person copies when they are looking at the file they mean.
    assert_equal 'not_github', read('https://github.com/a/b/blob/main/paper.md')[:error]
    assert_equal 'not_github', read('https://github.com/a/b/tree/main')[:error]
  end

  def test_an_owner_alone_is_not_a_repository
    assert_equal 'not_github', read('https://github.com/biohackrxiv')[:error]
  end
end

class ProblemTest < Minitest::Test
  def test_every_code_carries_a_message_and_a_hint
    Preview::Problems::REPOSITORY.each do |code, entry|
      refute_empty entry['message'], code
      refute_empty entry['hint'], "#{code} has no hint: a caller cannot act on it"
    end
  end

  def test_a_problem_says_which_repository_it_is_about
    problem = Preview::Problems.problem('not_github', repository: 'https://gitlab.com/o/r')
    assert_equal 'not_github', problem[:code]
    assert_equal 'https://gitlab.com/o/r', problem[:repository]
    refute_empty problem[:hint]
  end

  def test_an_unknown_code_still_answers_something_readable
    problem = Preview::Problems.problem('something_new')
    assert_equal 'something_new', problem[:code]
    assert_equal 'something new', problem[:message]
  end
end

class EnvelopeTest < Minitest::Test
  def test_a_success_carries_data_meta_notes_and_next
    # Through JSON, because that is what a client receives: the in-memory hash may carry
    # symbol keys, and a test that read them would pass on something no client ever sees.
    body = JSON.parse(JSON.generate(
      PreviewAPI.envelope({'a' => 1}, meta: {took_ms: 7, request_id: 'r1'},
                          notes: ['n'],
                          next_calls: [{method: 'GET', href: '/api/version'}])))
    assert_equal({'a' => 1}, body['data'])
    assert_equal 'complete', body['meta']['state']
    assert_equal 7, body['meta']['took_ms']
    assert_equal 'r1', body['meta']['request_id']
    assert_equal ['n'], body['notes']
    assert_equal '/api/version', body['next'][0]['href']
  end

  def test_a_partial_answer_says_so
    body = JSON.parse(JSON.generate(
      PreviewAPI.envelope({}, meta: {took_ms: 1, request_id: 'r'}, state: 'partial')))
    assert_equal 'partial', body['meta']['state']
  end

  def test_the_version_record_is_what_a_client_expects
    body = PreviewAPI.version(git: 'abc1234', date: '20261205')
    assert_equal PreviewAPI::NAME, body['name']
    assert_equal PreviewAPI::SHORT_NAME, body['short_name']
    assert_equal PreviewAPI::VERSION, body['version']
    assert_equal PreviewAPI::RELEASE, body['release']
    assert_equal 'abc1234', body['git']
    assert_equal '20261205', body['date']
  end

  def test_an_unbuilt_checkout_says_unknown_rather_than_lying
    body = PreviewAPI.version
    assert_equal 'unknown', body['git']
    assert_equal 'unknown', body['date']
  end
end

# The two limits that are ours because no network layer can see them: a global render budget
# (the only defence that survives a thousand addresses) and a per-address deposit budget (the
# board's mailbox is the scarce thing on that path, not our CPU).
class BudgetTest < Minitest::Test
  def window(limit, seconds)
    Struct.new(:limit, :seconds, :events) do
      def allow?(key, now = Time.now.to_f)
        events[key] = (events[key] || []).select { |at| now - at < seconds }
        return false if events[key].length >= limit
        events[key] << now
        true
      end
    end.new(limit, seconds, {})
  end

  def test_a_window_allows_up_to_its_limit_and_then_refuses
    w = window(2, 3600)
    assert w.allow?('a')
    assert w.allow?('a')
    refute w.allow?('a'), 'the third must be refused'
    assert w.allow?('b'), 'another key has its own budget'
  end

  def test_the_window_forgets
    w = window(1, 0.2)
    assert w.allow?('a')
    refute w.allow?('a')
    sleep 0.25
    assert w.allow?('a'), 'the window should have slid'
  end

  def test_the_budget_codes_explain_themselves
    %w[render_budget deposit_budget].each do |code|
      entry = Preview::Problems.fetch(code)
      refute_equal code.tr('_', ' '), entry['message']
      refute_empty entry['hint']
    end
  end
end

# "A character LaTeX cannot typeset" is not something an author can act on; the code point
# and the character itself is.  It is also the line we add to the template's mapping table,
# so a service that names it turns each new paper into a five-minute fix.
class NamedCharacterTest < Minitest::Test
  OUTPUT = "! LaTeX Error: Unicode character \u0301 (U+0301) not set up for use with LaTeX."

  def test_the_message_names_the_character_that_failed
    words = Preview::Problems.classify(OUTPUT)
    assert_equal 'latex_unicode', words['code']
    assert_equal 'U+0301', words['codepoint']
    assert_equal "\u0301", words['character']
    assert_includes words['message'], 'U+0301'
  end

  def test_a_character_that_is_not_text_is_still_named
    # Some papers carry bytes with no glyph at all; the message must not break on them.
    words = Preview::Problems.classify(
      "Unicode character \xFF (U+00FF) not set up for use with LaTeX")
    assert_equal 'U+00FF', words['codepoint']
    assert words['message'].valid_encoding?
  end

  def test_the_hint_says_what_to_write_instead_of_a_combining_mark
    hint = Preview::Problems.fetch('latex_unicode')['hint']
    assert_includes hint, 'U+0300-U+036F'
    assert_includes hint, 'precomposed'
  end
end

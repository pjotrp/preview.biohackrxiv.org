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

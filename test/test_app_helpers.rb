#
# Run inside the service's own profile, which is where the gems are:
#
#   . ~/.local/share/preview/profile/etc/profile
#   ruby test/test_app_helpers.rb
#
# The service has no other test that loads app.rb, and the failure this guards
# against was invisible to `ruby -c`: a helper used by a route was deleted while
# the file stayed syntactically valid.  It surfaced as a NoMethodError *after* a
# deposit had been published, which is the worst moment to discover it -- the
# record existed, the page said 500, and no review request could be sent.
#
# So: every helper the routes call is named here, and the test fails if one goes
# missing.  It is a list that has to be maintained, admittedly; the alternative is
# a real request test, which needs a modelling of the staged workdir and a Zenodo
# token, and this catches the mistake that actually happened.
require 'minitest'
require 'minitest/autorun'

# app.rb renders an example paper at load time through the renderer path that
# guix.scm substitutes in; that is the installed tree's business, not this test's.
ENV['PREVIEW_SKIP_SELFTEST'] = '1'

require File.expand_path('../app', __dir__)

class AppHelpersTest < Minitest::Test
  # Called from a route in app.rb; keep in step with it.
  ROUTE_HELPERS = %w[
    cleanup create_workdir create_outdir stage_gitrepo staged staged_path
    remember_staged gen_pdf preview submit_to_zenodo
    staged_or_empty paper_summary editorial_authors editorial_title
    editorial_subject editorial_body editorial_abstract_section submission_status
    fields_from_params
    review_call review_token_for review_for review_by_token decision_subject
    decision_body fetch_deposited_pdf
  ].freeze

  def test_every_route_helper_exists
    missing = ROUTE_HELPERS.reject { |name| BHXIV.instance_methods.include?(name.to_sym) }
    assert_empty missing, "helpers used by routes are not defined: #{missing.join(', ')}"
  end

  # The three that a paper's fate depends on, exercised rather than merely found.
  def test_authors_show_first_three_and_last_two
    helper = BHXIV.allocate
    names = (1..12).map { |i| "Author #{i}" }
    assert_equal 'Author 1, Author 2, Author 3, … , Author 11, Author 12',
                 helper.editorial_authors(names)
    assert_equal 'A, B, C, D, E', helper.editorial_authors(%w[A B C D E]),
                 'five or fewer are listed in full: an ellipsis would invent an omission'
  end

  def test_subject_says_resubmission_when_the_store_knows_the_paper
    helper = BHXIV.allocate
    fields = { 'title' => 'A paper', 'action' => 'version', 'version_count' => '2',
               'first_submitted_at' => '2026-03-02T10:00:00Z',
               'previous_doi' => '10.5281/zenodo.2' }
    assert_match(/Resubmission for review/, helper.editorial_subject(fields))
    assert_match(/RESUBMISSION — version 3/, helper.editorial_body(fields))

    first = fields.merge('action' => 'create', 'version_count' => '0',
                         'first_submitted_at' => '', 'previous_doi' => '')
    assert_match(/Review requested/, helper.editorial_subject(first))
    refute_match(/RESUBMISSION/, helper.editorial_body(first))
  end

  def test_abstract_closes_the_message
    helper = BHXIV.allocate
    # Braces matter: editorial_body takes a keyword too, so a bare hash would be
    # read as keywords and arrive as no arguments.
    body = helper.editorial_body({
      'title' => 'A paper', 'action' => 'create', 'repository' => 'https://example.org/x',
      'sha256' => 'abc', 'record' => 'https://zenodo.org/records/1', 'id' => 'uuid',
      'abstract' => "First line of the abstract.\nSecond line.", 'abstract_lines' => '12',
      'abstract_truncated' => 'yes'
    })
    assert body.rstrip.end_with?('[excerpt ends here; the abstract is 12 lines, see the record]'),
           'the abstract excerpt must be the last thing in the message'
  end
end

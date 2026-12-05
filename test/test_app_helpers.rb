#
# Run inside the service's own profile, which is where the gems are:
#
#   . ~/.local/share/preview/profile/etc/profile
#   ruby test/test_app_helpers.rb
#
# The service has no other test that loads app.rb, and the failure this guards
# against was invisible to `ruby -c`: a helper used by a route was deleted while the
# file stayed syntactically valid.  It surfaced as a NoMethodError *after* a deposit
# had been published -- the record existed, the page said 500, and no review request
# could be sent.
#
# Since the mail moved into xiv-publish, the wording is tested there
# (xiv-publish/test/test_notices.py) and this file only checks that the service
# still has every helper its routes call.
require 'minitest'
require 'minitest/autorun'

# app.rb renders an example paper at load time through the renderer path that
# guix.scm substitutes in; that is the installed tree's business, not this test's.
ENV['PREVIEW_SKIP_SELFTEST'] = '1'

require File.expand_path('../app', __dir__)

class AppHelpersTest < Minitest::Test
  # Called from a route in app.rb; keep in step with it.  The rendering helpers left this
  # list with the renderer: staging, cleaning and running gen-pdf now live in lib/renderer.rb
  # and are tested there (test/test_renderer.rb), which is the point of the extraction -- one
  # path, tested once.
  ROUTE_HELPERS = %w[
    cleanup staged staged_path remember_staged preview submit_to_zenodo
    staged_or_empty base_url renderer record_render_result
    review_call review_for review_by_token
    review_request_mail review_decision_mail fetch_deposited_pdf
    api_send api_ok api_meta api_problem api_body api_git api_date
  ].freeze

  def test_every_route_helper_exists
    missing = ROUTE_HELPERS.reject { |name| BHXIV.instance_methods.include?(name.to_sym) }
    assert_empty missing, "helpers used by routes are not defined: #{missing.join(', ')}"
  end

  # The service must not know how mail is sent: that lives in xiv-publish, and a
  # transport creeping back in here is the thing this architecture avoids.
  def test_the_service_does_not_send_mail_itself
    source = File.read(File.expand_path('../app.rb', __dir__))
    refute_match(%r{require ['"]net/smtp}, source, 'the service must not carry an SMTP client')
    refute_match(/smtplib|SMTP_PASSWORD|SMTP_CA/, source, 'mail configuration belongs in the tool')
  end
end

# lib/api.rb --- the JSON API's pure parts
#
# The preview service has two audiences: a person in a browser, who is served HTML, and a
# program -- an assistant drafting a paper, a script -- which needs JSON and needs to be told
# what is wrong in words it can act on.  This file holds the parts of that which can be
# tested without a server: the envelope every response arrives in, the version record, the
# reading of a repository URL, and the words for each way it can be wrong.
#
# The shape follows genenetwork4 (biohackrxiv's own REST service), so a client written
# against one of them recognises the other:
#
#   success   { "data": {...}, "meta": {"state": "complete"|"partial", "took_ms": N,
#                                       "request_id": "..."},
#               "notes": [...], "next": [...] }
#   failure   { "code": "invalid_repository", "message": "...", "hint": "...",
#               "request_id": "...", "took_ms": N }
#
# `meta.took_ms` is server time only, `notes` are the server's own remarks about its answer
# (never anything a caller sent), and `next` are the calls worth making after this one.  The
# request id is also the `x-request-id` response header, so a client can quote a request it
# cannot otherwise identify.

require 'json'
require 'securerandom'

module PreviewAPI
  # What the service is, for a client that has just discovered it.  The name, the numbers
  # and the provenance are stamped when the image is built, so a report from a running
  # service can be traced to a commit.
  NAME       = 'BioHackrXiv preview'
  SHORT_NAME = 'BHXIV-preview'
  VERSION    = '0.1.0'
  RELEASE    = 1

  # Every way a repository URL can be wrong, in the words the caller needs.  Each entry is
  # {code, message, hint}: the code for a program, the message for a person, the hint for
  # whoever has to fix it -- which is the whole point of this API, since the caller is often
  # an assistant that must decide what to change before trying again.
  REPOSITORY_PROBLEMS = {
    'missing_repository' => {
      'message' => 'No repository was given.',
      'hint'    => 'Send {"repository": "https://github.com/owner/repository"} as JSON, ' \
                   'or repository=<url> as a form field.'
    },
    'not_github' => {
      'message' => 'Only GitHub repositories are accepted.',
      'hint'    => 'The URL must be https://github.com/owner/repository (a .git suffix and ' \
                   '"github.com/owner/repository" without the scheme are accepted too).'
    },
    'unreachable_repository' => {
      'message' => 'The repository could not be read.',
      'hint'    => 'Check that it exists and is public: git ls-remote on it must work ' \
                   'without a token. A private repository cannot be previewed, because ' \
                   'the rendered PDF would be public.'
    },
    'no_paper' => {
      'message' => 'The repository has no paper.md.',
      'hint'    => 'A BioHackrXiv paper is a directory with paper.md (with the YAML header ' \
                   'fields biohackathon_name, biohackathon_url, biohackathon_location and ' \
                   'git_url), its paper.bib and its figures.'
    },
    'invalid_json' => {
      'message' => 'The request body is not valid JSON.',
      'hint'    => 'Send a JSON object, e.g. {"repository": "https://github.com/owner/repo"}.'
    }
  }.freeze

  # read_repository turns what a caller sent into {owner, repository, url} or into the first
  # problem it cannot get past.  Accepts the three spellings people actually use.
  GITHUB_URL = %r{
    \A(?:https?://)?(?:www\.)?github\.com/
    (?<owner>[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)
    /
    (?<repository>[A-Za-z0-9._-]+?)
    (?:\.git)?
    /?\z
  }x.freeze

  def self.read_repository(value)
    text = value.to_s.strip
    if text.empty?
      return {error: 'missing_repository'}
    end
    match = GITHUB_URL.match(text)
    return {error: 'not_github'} unless match
    owner = match[:owner]
    repository = match[:repository]
    {owner: owner, repository: repository,
     url: "https://github.com/#{owner}/#{repository}"}
  end

  # problem builds the failure body.  `code` selects the words; anything extra the caller
  # needs (the repository it sent, say) travels beside them.
  def self.problem(code, extra = {})
    entry = REPOSITORY_PROBLEMS.fetch(code) do
      {'message' => code.to_s.tr('_', ' '), 'hint' => ''}
    end
    {code: code, message: entry['message'], hint: entry['hint']}.merge(extra)
  end

  # envelope wraps a payload with the facts about the response and the calls worth making
  # next.  `state` is "partial" when the answer is usable but something was left out or
  # could not be done -- in this service that is a render that failed, whose diagnostics are
  # still worth reading.
  def self.envelope(data, meta:, notes: [], next_calls: [], state: 'complete')
    {
      'data' => data,
      'meta' => {
        'state'    => state,
        'took_ms'  => meta[:took_ms],
        'request_id' => meta[:request_id]
      },
      'notes' => notes,
      'next'  => next_calls
    }
  end

  # version is the /api/version record: what this service is, and which build of it.
  def self.version(git: 'unknown', date: 'unknown')
    {
      'name'       => NAME,
      'short_name' => SHORT_NAME,
      'version'    => VERSION,
      'release'    => RELEASE,
      'date'       => date,
      'git'        => git
    }
  end

  # problem_body is the failure envelope: the code and words from the shared dictionary, next
  # to the same meta a success carries -- so a client reads one shape either way, and a
  # `partial` state can still carry notes and a suggested next call.
  def self.problem_body(problem, meta:, state: 'partial', notes: [], next_calls: [])
    {
      'data' => {'problem' => problem},
      'meta' => {'state' => state, 'took_ms' => meta[:took_ms], 'request_id' => meta[:request_id]},
      'notes' => notes,
      'next'  => next_calls
    }.merge(problem)
  end

  # request_id is short, url-safe and unguessable enough to quote in a bug report.
  def self.request_id
    SecureRandom.hex(8)
  end
end

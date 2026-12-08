$LOAD_PATH << __dir__

require 'sinatra'
# require 'sinatra/json'
require 'slim'
require 'securerandom'
# require 'lib/list'  # Commented out while remote SPARQL server is unavailable
require 'logger'
require 'digest'
require 'json'
require 'net/http'
require 'open3'
require 'tmpdir'
require 'time'    ;# Time#iso8601
require 'shellwords'
require 'uri'
require 'lib/api'      ;# the JSON API's envelope, version record and URL reading
require 'lib/problems' ;# every way this service says no, in one dictionary
require 'lib/renderer' ;# the one path from a repository to a PDF

$logger = Logger.new(STDOUT)
$logger.level = Logger::DEBUG

configure {
  set :server, :puma
  # :after_handler runs the `error` handlers below and only falls back to
  # Sinatra's stack-trace page when none matches -- with `true`, a readable
  # CommandError was shown as a Ruby backtrace.
  set :show_exceptions, :after_handler
  set :environment, :development
  set :logging, :true
}

class CommandError < StandardError
end

# A paper that has no staged working copy is not an error: the directory is
# temporary by design and survives only until the deposit succeeds or the
# operator cleans it up.  Saying so with a 404 is the honest answer, and it keeps
# `/papers/<id>` from looking like a fault in the service.
class NotStaged < CommandError
end

def system_log(cmd)
  $logger.debug("Invoking: #{cmd}\n")
  result = `#{cmd} 2>&1`
  status = $?.exitstatus
  result2 = result.force_encoding('utf-8')
  $logger.debug(result2)
  if status!=0
    raise CommandError, "Failed to run command: "+result2
  end
end

# Render an example once at start-up, to prove that pandoc and LaTeX are wired
# up in this installation.  PREVIEW_SKIP_SELFTEST is for the test runner, which
# loads this file from the source tree -- there the renderer path is still the
# guix.scm placeholder, so the render would fail for a reason that says nothing
# about the code under test.
unless ENV['PREVIEW_SKIP_SELFTEST'] == '1'
  system_log("cp -vau /bhxiv-gen-pdf/example /tmp/")
  system_log("cd /bhxiv-gen-pdf && ruby ./bin/gen-pdf --debug /tmp/example/logic")
end

class BHXIV < Sinatra::Base
  helpers do


    # Where the staged paper is, so that the publish route can find it later
    # without guessing at the uuid directory layout.
    def staged_path(id)
      "/tmp/#{id}/staged.json"
    end

    def remember_staged(id, paper_dir, pdf_path, git_url = nil)
      File.write(staged_path(id), JSON.pretty_generate({
        'id' => id,
        'paper_dir' => paper_dir,
        'pdf' => pdf_path,
        'repository' => git_url,
        'staged' => Time.now.utc.to_s
      }))
    end

    def staged(id)
      path = staged_path(id)
      raise NotStaged, "nothing is staged under #{id}" unless File.exist?(path)
      JSON.parse(File.read(path))
    end

    # xiv-publish is a tool, like gen-pdf: the transport that deposits a paper.
    # It prints its result as JSON on stdout and its progress on stderr, so the
    # service never has to know anything about Python or the Zenodo API.
    # The deposit runs with the caller's token in its environment and nothing
    # else: it is not written to a file, not kept in a cookie or the database, and
    # not logged -- only the command is, and the token is not in it.
    def submit_to_zenodo(staged_paper, token)
      command = ['xiv-publish', 'submit', staged_paper['paper_dir'], '--json']
      # The repository URL is the authoritative address of the paper: it is what
      # the submitter handed over, where the git_url in the paper's own header is
      # a claim the author can leave stale.
      # A repository URL is the authoritative address; anything else (a local
      # path, an ssh remote) is provenance rather than an address a reader can
      # follow, so it is recorded as where it came from instead.
      repository = staged_paper['repository'].to_s
      if repository.match?(%r{\A(https?://|git@)})
        command += ['--repo-url', repository]
      elsif !repository.empty?
        command += ['--source', "repo:#{repository}"]
      end
      $logger.debug("Invoking: #{command.join(' ')}")
      stdout, stderr, status = Open3.capture3({'ZENODO_TOKEN' => token}, *command)
      # stderr can carry an API error message; it never carries the token.
      $logger.debug(stderr)
      raise CommandError, "xiv-publish failed: #{stderr}#{stdout}" unless status.success?
      JSON.parse(stdout)
    rescue JSON::ParserError => e
      raise CommandError, "xiv-publish did not return JSON: #{e.message}"
    end

    def preview(id)
      @id = id
      @staged = staged(id)
    rescue NotStaged
      # Sinatra matches `error` handlers on the exact exception class, and a
      # handler here would depend on that dispatch; halting is the same answer
      # without the guessing, and it carries the 404 with it.
      status 404
      halt slim(:notstaged)
      @paper_dir = @staged['paper_dir']
      @repository = @staged['repository'] || @staged['source'] || @paper_dir
    end

    # The staged copy is removed as soon as a deposit succeeds, so a page that is
    # rendered after that has no staged.json to read.  That is why the review
    # request travels in the form's hidden fields: asking the board to review a
    # paper must not depend on a temporary directory that the deposit is entitled
    # to delete.
    def staged_or_empty(id)
      staged(id)
    rescue CommandError
      {}
    end

    # What the mailed links should point at.  PREVIEW_BASE_URL wins over the
    # request's own address: a mail sent while someone browses the machine by a
    # different name than the world uses should still carry the world's name.
    def base_url
      value = ENV['PREVIEW_BASE_URL'].to_s.strip
      return value unless value.empty?
      request.base_url
    end

    # The service shows pages; the tool sends mail.  Everything a notice says --
    # title, authors, the excerpt of the abstract, whether this is a resubmission --
    # is derived by xiv-publish from the store, so that the text and the data it
    # describes live in one place.  These two calls are the whole of the
    # correspondence from here.
    # The meetings a new submission may name, from the cache the tool refreshes weekly.
    # A failure is not fatal: the form renders without the dropdown rather than not at
    # all, and says so.
    def meetings_for_form
      stdout, stderr, status = Open3.capture3('xiv-publish', 'meetings')
      $logger.debug(stderr)
      return [] unless status.success?
      JSON.parse(stdout)['meetings'] || []
    rescue StandardError => e
      $logger.debug("meeting list unavailable: #{e.message}")
      []
    end

    def review_request_mail(recid, base_url, deposit_action: nil, submitter: nil, meeting: nil)
      command = ['xiv-publish', 'review-request', recid.to_s, '--base-url', base_url]
      command += ['--deposit-action', deposit_action.to_s] if deposit_action
      # Who submitted it, and for which BioHackathon: stored with the review, put in the
      # board's mail, and the submitter gets a receipt.
      command += ['--submitter', submitter.to_s.strip] unless submitter.to_s.strip.empty?
      command += ['--meeting', meeting.to_s.strip] unless meeting.to_s.strip.empty?
      stdout, stderr, status = Open3.capture3(*command)
      $logger.debug(stderr)
      raise CommandError, "the review request could not be prepared: #{stderr}#{stdout}" unless status.success?
      JSON.parse(stdout)
    rescue JSON::ParserError => e
      raise CommandError, "xiv-publish did not return JSON: #{e.message}"
    end

    def review_decision_mail(token, decision, comment, base_url, replace: false, reviewer: nil)
      command = ['xiv-publish', 'review-decide',
                 '--comment', comment.to_s, '--base-url', base_url.to_s]
      command += ['--reviewer', reviewer.to_s] if reviewer && !reviewer.to_s.strip.empty?
      command << '--replace' if replace
      # An acceptance is also a public fact: when a ledger repository is configured
      # the tool records it there in the same call, so the page cannot report an
      # acceptance that the ledger never heard about.
      # An acceptance that stays in a local clone is not published, and a local
      # commit is one `git reset` away from being lost -- which is exactly how one
      # was lost.  ?push=0 turns it off for a test instance.
      ledger = ENV['LEDGER_PATH'].to_s.strip
      if !ledger.empty?
        command += ['--ledger', ledger]
        command << '--push' unless ENV['LEDGER_PUSH'].to_s == '0'
      end
      # The token and the decision go last, after `--`: a token may start with a dash, and
      # `--` ends the options, so every option has to be in front of it.
      command += ['--', token.to_s, decision.to_s]
      stdout, stderr, status = Open3.capture3(*command)
      $logger.debug(stderr)
      # 3 is "already decided", which is a refusal rather than a failure of the
      # command, and the page has to tell the two apart.
      code = status.exitstatus
      return [nil, code] unless code.zero?
      [JSON.parse(stdout), 0]
    rescue JSON::ParserError => e
      raise CommandError, "xiv-publish did not return JSON: #{e.message}"
    end

    # -- looking up a review, and the deposited PDF ------------------------
    # Reading is all the service does with the token table; the tool owns every
    # write to it, including the decision.

    # Where in the journey a page is.  One list, because the five steps are the same five
    # everywhere and a step that exists on one screen and not another is a map that lies.
    STEPS = ['Repository', 'Render the PDF', 'Deposit it', 'Ask the board', 'Confirm e-mail'].freeze

    def steps(current:, done: [], optional: true)
      @steps = {current: current, done: done, optional: optional, labels: STEPS}
    end

    # `token_arg` is how a token is handed to xiv-publish: after `--`, because a token can
    # begin with a dash and then every parser reads it as an option.  Tokens are minted with a
    # leading letter now, but the ones already in mailboxes are what they are.
    def token_arg(token)
      ['--', token.to_s]
    end

    def review_call(*args)
      stdout, stderr, status = Open3.capture3('xiv-publish', *args)
      $logger.debug(stderr)
      code = status.exitstatus
      return [nil, code] unless code.zero?
      [JSON.parse(stdout), 0]
    rescue JSON::ParserError => e
      raise CommandError, "xiv-publish did not return JSON: #{e.message}"
    end

    # The PDF route needs no DOI: the token already names the review, and the bytes
    # come from the record that review points at, never from the request.
    def review_by_token(token)
      review, code = review_call('review-show', *token_arg(token))
      [code.zero? ? review : nil, code]
    end

    # A token and a DOI must agree: the link carries both, and a token pasted
    # against another paper's DOI must not open that paper.
    def review_for(token, doi)
      review, code = review_call('review-show', *token_arg(token))
      return nil unless code.zero?
      return nil unless review['doi'].to_s == doi.to_s
      review
    end

    # Zenodo serves records with "X-Frame-Options: sameorigin" and
    # "Content-Disposition: attachment", so a frame pointed at it shows nothing.
    # The deposited bytes are fetched here instead and served from our own origin,
    # which also means the editor reviews exactly the file in the record.
    #
    # 410 is what a deleted record answers, and that is not a transient failure: an
    # editor looking at it has to know the paper is not there any more, and must not
    # be able to accept it.
    def fetch_deposited_pdf(url, redirects: 3, status: nil)
      uri = URI.parse(url)
      (redirects + 1).times do
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                   open_timeout: 15, read_timeout: 60) do |http|
          http.request(Net::HTTP::Get.new(uri.request_uri))
        end
        case response
        when Net::HTTPSuccess then return response.body
        when Net::HTTPRedirection
          # `uri + location` resolves a relative Location (/records/123) against the
          # current one; URI.parse would give a hostless URI and the next request
          # would raise instead of following it.
          uri = uri + response['location']
        else
          $logger.debug("fetching #{url} gave #{response.code}")
          status.call(response.code.to_i) if status
          return nil
        end
      end
      nil
    rescue StandardError => e
      $logger.debug("fetching #{url} failed: #{e.message}")
      status.call(nil) if status
      nil
    end

    # Does the record still serve its file?  A HEAD, or a one-byte range if the
    # server refuses HEAD: the editor page asks this on every load and downloading
    # 300 KB to answer it would be absurd.
    def probe_record(url, redirects: 3)
      uri = URI.parse(url)
      (redirects + 1).times do
        request = Net::HTTP::Head.new(uri.request_uri)
        request['Range'] = 'bytes=0-0'
        begin
          response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                     open_timeout: 10, read_timeout: 20) { |http| http.request(request) }
        rescue StandardError => e
          $logger.debug("probing #{url} failed: #{e.message}")
          return nil
        end
        case response
        when Net::HTTPSuccess
          return response.code.to_i
        when Net::HTTPRedirection
          uri = uri + response['location']
        else
          return response.code.to_i
        end
      end
      nil
    end

    # After a deposit the staged copy and the served one are done with.  Dropping
    # this helper is how the first real deposit ended in a NoMethodError *after*
    # the record had been published, so it keeps its own comment: nothing else
    # ever removes a preview, and a failure here must not fail a good deposit.
    def cleanup(id, pdf_path)
      FileUtils.rm_rf("/tmp/#{id}")
      # staged.json holds the absolute path the renderer wrote to
      # (<workdir>/public/papers/<uuid>/paper.pdf), not the URL, so the directory
      # to remove is its dirname -- as long as it really is inside public/.
      served = File.dirname(pdf_path.to_s)
      root = File.join(settings.public_folder, 'papers')
      FileUtils.rm_rf(served) if served.start_with?(root)
    rescue StandardError => e
      # A leftover directory is not worth failing a successful deposit over.
      $logger.debug("cleanup of #{id} failed: #{e.message}")
    end

    # A render is recorded in xiv-publish's store, which survives this container: the timing,
    # whether it rendered, and the refusal when it did not.  One caller for both interfaces --
    # the renderer hands its Result here -- because a render that one of them records and the
    # other forgets is a timing table nobody can trust.
    def record_render(repository, started_at, _started, outcome, paper_id: nil,
                      pdf_bytes: nil, error: nil, seconds: nil)
      command = ['xiv-publish', 'render', '--record',
                 '--repository', repository.to_s, '--seconds', seconds.to_s,
                 '--outcome', outcome, '--started-at', started_at.utc.iso8601]
      command += ['--paper-id', paper_id] if paper_id
      command += ['--pdf-bytes', pdf_bytes.to_s] if pdf_bytes
      command += ['--error', error] if error
      _stdout, stderr, status = Open3.capture3(*command)
      $logger.debug("render recorded: #{seconds}s #{outcome}") if status.success?
      # A recording that fails must never fail a preview: the PDF is the point.
      $logger.debug("xiv-publish render failed: #{stderr}") unless status.success?
    rescue StandardError => e
      $logger.debug("could not record the render: #{e.class}: #{e.message}")
    end

    # what we know about a confirmation token, without claiming it
    def certify_state(token)
      result = certify_call('--peek', token)
      return 'invalid' if result.nil? || !result['peek']['valid']
      result['peek']['certified'] ? 'already' : 'ask'
    rescue StandardError
      'ask'
    end

    # Every call to xiv-publish that concerns an address goes through here: one place that
    # knows the tool's output shape, and that a failure is answered rather than raised.
    def certify_call(*args)
      stdout, stderr, status = Open3.capture3('xiv-publish', 'certify', *args)
      unless status.success?
        $logger.debug("xiv-publish certify #{args.first}: #{stderr}")
        return nil
      end
      JSON.parse(stdout)
    rescue JSON::ParserError
      nil
    end

    # The renderer is the one path to a PDF; both interfaces call it and differ only in how
    # they present the Result.  The callbacks are what keeps the interfaces out of it: where a
    # preview is remembered (so /papers/<id> and the deposit can find it) and what is recorded
    # (the timing, and for a browser the cookie that remembers what was typed).
    def renderer
      Preview::Renderer.new(
        command: 'gen-pdf',
        logger: $logger,
        budget: global_budget,
        on_staged: ->(id, paper_dir, pdf_path, repository) {
          remember_staged(id, paper_dir, pdf_path, repository)
        },
        record: ->(result) { record_render_result(result) })
    end

    # record_render_result is the only place a render is recorded, whichever interface asked
    # for it.  The cookie is for the browser's front page: set only for a page request, so an
    # API client is not handed a cookie it never asked for.
    def record_render_result(result)
      record_render(result.repository, result.started_at || Time.now.utc, nil,
                    result.ok ? 'ok' : 'failed',
                    seconds: result.seconds, paper_id: result.ok ? result.id : nil,
                    pdf_bytes: result.bytes,
                    error: result.ok ? nil : "#{result.code}: #{result.message}")
      return if request.path_info.to_s.start_with?('/api/')
      cookie = {value: result.repository.to_s, path: '/', max_age: 60 * 60 * 24 * 30,
                same_site: :lax}
      response.set_cookie('last_repo', cookie)
      if result.ok
        response.set_cookie('last_render', value: result.seconds.to_s, path: '/',
                            max_age: 60 * 60 * 24 * 30, same_site: :lax)
      else
        response.delete_cookie('last_render', path: '/')
      end
    end

    # Copy and paste from Word or from a PDF brings characters that carry no meaning
    # and cannot be typeset: LRM/RLM, the bidi overrides, zero-width spaces, the word
    # joiner, a BOM.  pdflatex refuses the whole paper for one of them --
    # "Unicode character ‎ (U+200E) not set up for use with LaTeX" from a line the
    # author cannot see anything wrong with -- so they are removed before pandoc
    # ever sees them.  Visible symbols are a different matter and are mapped in the
    # LaTeX template (see guix.scm): those the author meant to write.
    INVISIBLE = /[\u00AD\u200B-\u200F\u202A-\u202E\u2060-\u2064\uFEFF]/.freeze


  end

  configure do
    set :root, File.dirname(__FILE__)
    set :protection, :except => [:json_csrf]

    # Commented out while remote SPARQL server is unavailable
    # set :events, BHXIVUtils::PaperList.biohackathon_events()
    # set :all_papers, BHXIVUtils::PaperList.all_papers(settings.events)
    # set :all_papers_expanded, BHXIVUtils::PaperList.expand_authors(settings.all_papers)

    # set :count_events, settings.events.length
    # set :count_papers, settings.all_papers.map { |k,v| v }.flatten.length
    # set :count_authors, BHXIVUtils::PaperList.count_authors()

    # Temporary fallback values
    set :events, {}
    set :all_papers, {}
    set :all_papers_expanded, {}
    set :count_events, 0
    set :count_papers, 0
    set :count_authors, 0
  end

  error NotStaged do
    # Nothing to show, and nobody at fault: this page belongs to one generation
    # of one paper, and that generation is gone.  The repository is the durable
    # thing, so the way back is to render it again.
    status 404
    @id = env['sinatra.error'].message[/under (.+)\z/, 1]
    slim :notstaged
  end

  error CommandError do
    # 'Sorry there was a nasty error - ' + env['sinatra.error'].message
    @error_msg = env['sinatra.error'].message
    slim :error
  end

  error do
    'Server error: ' + env['sinatra.error'].message
  end

  # ---------------------------------------------------------------------------
  # The JSON API, for programs: an assistant drafting a paper, or a script.
  # ---------------------------------------------------------------------------
  # Every route under /api answers in the envelope lib/api.rb documents, carries an
  # x-request-id header and reports the server time it spent.  The HTML pages are a
  # person's interface and are unaffected by any of this.
  # An access log in the data directory, not the container's own /var/log: "which request
  # started and never finished" is a question about a browser that shows a tab as busy while
  # no tab process is doing anything, and it is answered outside the container.
  #
  # A line at the start and a line at the end, so that a request without its end is visible as
  # exactly that.  Nothing about a caller is recorded beyond what a server normally logs.
  ACCESS_LOG = ENV['PREVIEW_ACCESS_LOG'] || '/var/lib/preview/access.log'

  before do
    @request_started = Time.now.utc
    @request_monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    begin
      File.open(ACCESS_LOG, 'a') do |log|
        log.puts format('%s %-15s %-4s %-46s started range=%s',
                        @request_started.iso8601(3), client_address, request.request_method,
                        request.path_info, request.env['HTTP_RANGE'] || '-')
      end
    rescue StandardError
    end
  end

  after do
    begin
      took = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @request_monotonic) * 1000).round
      File.open(ACCESS_LOG, 'a') do |log|
        log.puts format('%s %-15s %-4s %-46s %s %dms%s',
                        Time.now.utc.iso8601(3), client_address, request.request_method,
                        request.path_info, response.status, took,
                        request.env['HTTP_RANGE'] ? ' range=' + request.env['HTTP_RANGE'].to_s : '')
      end
    rescue StandardError
    end
  end

  helpers do
    # Behind nginx every request arrives from 127.0.0.1, and this service shares the host's
    # network namespace, so the caller's address is only in the header nginx sets.  The
    # first X-Forwarded-For hop is used, and a request with neither is a local caller.
    def client_address
      forwarded = request.env['HTTP_X_FORWARDED_FOR'].to_s.split(',').first.to_s.strip
      return forwarded unless forwarded.empty?
      real = request.env['HTTP_X_REAL_IP'].to_s.strip
      real.empty? ? request.ip : real
    end

    # A sliding window of what an address, or the service as a whole, has been allowed to do.
    # In memory and per process: this is a brake, not an accountancy, and the thing it protects
    # is one process's CPU.
    WINDOW = Struct.new(:limit, :seconds, :events) do
      def allow?(key, now = Time.now.to_f)
        events[key] = (events[key] || []).select { |at| now - at < seconds }
        return false if events[key].length >= limit
        events[key] << now
        true
      end
    end

    # Which refusals are worth retrying: the ones where waiting changes the answer.
    def retryable?(code)
      %w[render_busy render_budget render_timeout disk_full].include?(code.to_s)
    end

    # The global render budget: the only limit that survives a thousand addresses.  A cached
    # preview does not touch it, because a cache hit costs nothing and a conference audience
    # asking for the same paper is exactly what the cache is for.
    def global_budget
      @@global_budget ||= WINDOW.new((ENV['PREVIEW_RENDER_BUDGET'] || '120').to_i,
                                     (ENV['PREVIEW_RENDER_BUDGET_SECONDS'] || '3600').to_i, {})
    end

    # Deposits are the scarce resource on the *human* side: every one mails the board.  An
    # address may submit a few papers an hour; beyond that something is wrong with it.
    def deposit_budget
      @@deposit_budget ||= WINDOW.new((ENV['PREVIEW_DEPOSIT_BUDGET'] || '3').to_i,
                                      (ENV['PREVIEW_DEPOSIT_BUDGET_SECONDS'] || '3600').to_i, {})
    end
  end

  before '/api/*' do
    content_type :json
    @api_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @api_request_id = PreviewAPI.request_id
    headers 'x-request-id' => @api_request_id
  end

  helpers do
    # api_send is the only way an API route answers: it builds the envelope, times it and
    # writes it out.
    def api_send(status, body)
      took = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @api_started) * 1000).round
      body = body.merge('request_id' => @api_request_id, 'took_ms' => took) unless body.key?('meta')
      halt status, JSON.generate(body)
    end

    def api_ok(data, notes: [], next_calls: [], state: 'complete')
      api_send 200, PreviewAPI.envelope(data, meta: api_meta,
                                        notes: notes, next_calls: next_calls, state: state)
    end

    def api_meta
      {took_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @api_started) * 1000).round,
       request_id: @api_request_id}
    end

    def api_problem(status, code, extra = {})
      api_send status, PreviewAPI.problem(code, extra)
    end

    # api_body accepts JSON and form encoding, because a caller that is a person with curl
    # and a caller that is a program should both be able to try this.
    def api_body
      raw = request.body.read
      request.body.rewind
      return {} if raw.to_s.strip.empty?
      if request.media_type == 'application/json'
        begin
          parsed = JSON.parse(raw)
          return parsed.is_a?(Hash) ? parsed : {}
        rescue JSON::ParserError
          api_problem 400, 'invalid_json'
        end
      end
      params
    end

    def api_git
      ENV['PREVIEW_GIT'] || 'unknown'
    end

    def api_date
      ENV['PREVIEW_DATE'] || 'unknown'
    end
  end

  # What this is, and which build of it.  Needs no token, no database and no network, so a
  # client can ask "are you there, and which you are?" first.
  get '/api/version' do
    api_ok(PreviewAPI.version(git: api_git, date: api_date),
           notes: ['This service renders a BioHackrXiv paper from a repository, and can '                    'deposit it. Rendering over the API is described by /api/gen-pdf.'],
           next_calls: [{method: 'POST', href: '/api/gen-pdf',
                         description: 'render the paper in a repository'}])
  end

  # Does this repository look like something we could render?  Today this reads the
  # repository and reports what it finds; rendering itself is the next step, and `notes`
  # says so rather than pretending the job is done.
  post '/api/gen-pdf' do
    body = api_body
    reading = PreviewAPI.read_repository(body['repository'] || body[:repository])
    api_problem 400, reading[:error] if reading[:error]

    result = renderer.call(reading[:url])
    if result.ok
      served = File.join(settings.public_folder, 'papers', result.id, 'paper.pdf')
      api_ok({'repository' => result.repository,
              'paper_md' => result.paper_md,
              'id' => result.id,
              'pdf' => "/papers/#{result.id}/paper.pdf",
              'bytes' => result.bytes,
              'seconds' => result.seconds,
              'cached' => !!result.cached,
              'commit' => result.commit},
             notes: ['The PDF is at data.pdf. To deposit it, open /papers/<id> in a browser: '                      'a deposit needs your own Zenodo token, and nothing here holds one.'],
             next_calls: [{method: 'GET', href: "/papers/#{result.id}/paper.pdf",
                           description: 'the rendered PDF'},
                          {method: 'POST', href: '/api/gen-pdf',
                           description: 'render again after changing the paper'}])
    else
      # A refusal is the answer, not a failure of the service: 422 with the code, the sentence
      # and the hint, and the renderer's own output as `detail` for whoever can read it.
      headers 'Retry-After' => '600' if retryable?(result.code)
      api_send(retryable?(result.code) ? 429 : 422,
               PreviewAPI.problem_body(result.as_problem, meta: api_meta,
                                       state: 'partial',
                                       notes: [result.message.to_s],
                                       next_calls: [{method: 'POST', href: '/api/gen-pdf',
                                                     description: 'render again after fixing the paper'}]))
    end
  end

  get '/' do
    # Commented out while remote SPARQL server is unavailable
    # @biohackathons = settings.events
    # @papers = settings.all_papers
    # @count_events = settings.count_events
    # @count_papers = settings.count_papers
    # @count_authors = settings.count_authors

    # Temporary fallback values
    @biohackathons = {}
    @papers = {}
    @count_events = 0
    @count_papers = 0
    @count_authors = 0
    # The last repository this browser submitted, so coming back to the front page does
    # not lose what was just typed.  A cookie and not the database: whose repository
    # someone previews is theirs, and a shared "last repo" would show one submitter's
    # work to the next visitor.
    @last_repo = request.cookies['last_repo'].to_s
    @last_render = request.cookies['last_render'].to_s
    steps(current: 1)
    slim :index
  end

  post '/gen-pdf' do
    # The same renderer the API calls; only the presentation differs.  A repository URL is the
    # only input, because a paper is deposited from its repository and the record has to be
    # able to name it again later.
    $logger.debug(params)
    git_url = params[:repository].to_s.strip
    if git_url.empty?
      status 400
      @error_msg = Preview::Problems.fetch('missing_repository')['message'] + ' ' +
                   Preview::Problems.fetch('missing_repository')['hint']
      halt slim(:error)
    end

    result = renderer.call(git_url)
    if result.ok
      # Show the PDF in a frame with a Submit button rather than sending the PDF itself:
      # publishing is a decision, and it belongs on the preview.
      redirect "/papers/#{result.id}"
    else
      # 422, not 502: this is the submission's fault (a repository without biohackathon_name,
      # a character LaTeX cannot typeset), and a 5xx answer is replaced by Cloudflare's own
      # error page -- so the one piece of text that tells the submitter what to fix never
      # reaches them.  The words are the API's words, from the same dictionary.
      # A refusal that will pass is a 429 with Retry-After; one that will not is a 422.
      # The page says which in words, from the same dictionary the API uses.
      if retryable?(result.code)
        headers 'Retry-After' => '600'
        status 429
        # A busy service is not a bad paper: the heading says which.
        @error_heading = 'The service cannot take this right now'
      else
        status 422
      end
      @error_msg = result.message.to_s
      @error_hint = result.hint.to_s
      @error_detail = result.detail.to_s
      halt slim(:error)
    end
  end

  # ---------------------------------------------------------------------------
  # Confirming a submitter's address
  # ---------------------------------------------------------------------------
  # The link in the receipt opens *this page*, and only the button on it certifies: mail
  # filters pre-fetch links, and a bare GET would confirm an address nobody read.  Nothing
  # waits for this -- it is parallel to the submission, and a certified address is never
  # asked again.
  get '/certify/:token' do
    @token = params[:token].to_s
    @state = certify_state(@token)
    @certified = @state == 'already'
    slim :certify
  end

  post '/certify/:token' do
    @token = params[:token].to_s
    result = certify_call('--confirm', @token)
    @state = if result.nil? then 'invalid'
             elsif result['certification'] && result['certification']['first_time'] then 'confirmed'
             else 'already'
             end
    slim :certify
  end

  get '/papers/:id' do
    @id = params[:id]
    preview(@id)
    slim :paper
  end

  # The deposit asks for the caller's Zenodo token first: the record belongs in
  # their account, and this service has no business holding a token of its own.
  # The PDF is served from the path the renderer recorded, not from a directory convention:
  # a render belongs to one temporary directory, and the URL has to outlive the choice of
  # where that directory is.
  get '/papers/:id/paper.pdf' do
    @id = params[:id]
    pdf = staged_or_empty(@id)['pdf'].to_s
    halt 404, 'No PDF is staged under that id.' if pdf.empty? || !File.exist?(pdf)
    # A viewer asks for this file many times (byte ranges while scrolling, again after a
    # reload), and an answer with no validator makes every one a fresh transfer and a fresh
    # parse.  An ETag lets the browser keep it; Accept-Ranges says the ranges it already gets
    # are deliberate rather than luck.
    headers 'Accept-Ranges' => 'bytes',
            'Cache-Control' => 'private, max-age=3600',
            'ETag' => format('"%s"', Digest::SHA256.file(pdf).hexdigest[0, 16])
    last_modified File.mtime(pdf)
    send_file pdf, type: 'application/pdf', disposition: 'inline'
  end

  get '/papers/:id/submit' do
    @id = params[:id]
    preview(@id)
    slim :token
  end

  # Publishing runs the transport and renders the outcome on the same page.
  # Deliberately not a redirect through a session: the answer belongs to the
  # request that asked for it, and a half-remembered flash message is how a
  # publish looks like it did nothing.
  post '/publish/:id' do
    @id = params[:id]
    preview(@id)

    # Every deposit mails the editorial board, and that mailbox -- not our CPU -- is the
    # scarce thing on this path.  An address may submit a few papers an hour.
    unless deposit_budget.allow?(client_address)
      headers 'Retry-After' => '1800'
      status 429
      @error_msg = Preview::Problems.fetch('deposit_budget')['message']
      @error_hint = Preview::Problems.fetch('deposit_budget')['hint']
      halt slim(:error)
    end

    token = params[:token].to_s.strip
    if token.empty?
      @error = 'A Zenodo personal access token is needed to deposit this paper.'
      halt slim(:token)
    end
    begin
      @result = submit_to_zenodo(@staged, token)
      # The record holds the PDF now, so the staged copy and the served one are
      # done with: that is the only thing that ever cleans them up.
      cleanup(@id, @staged['pdf'])
      @cleaned = true
    rescue CommandError => e
      @error = e.message
    end
    @meetings = meetings_for_form if @result
    slim :paper
  end

  # The second decision, and a separate one: publishing puts the PDF in a record,
  # asking the board to review it is what turns a deposit into a submission.  It
  # stays available when the deposit answered "unchanged", because a re-submission
  # of an unchanged PDF still needs a reviewer -- that is the whole point of the
  # hash: it says "this exact paper again", not "nothing happened".
  #
  # The only thing this route knows about the mail is that it happened: the tool
  # composes it, mints the link, and sends it.
  post '/papers/:id/notify' do
    @id = params[:id]
    @staged = staged_or_empty(@id)
    @repository = params[:repository].to_s
    @paper_dir = @staged['paper_dir']
    @result = {
      'action' => params[:action].to_s,
      'record' => params[:record].to_s,
      'recid' => params[:recid].to_s,
      'concept_doi' => params[:concept_doi].to_s,
      'concept_doi_url' => "https://doi.org/#{params[:concept_doi]}",
      'doi' => params[:doi].to_s,
      'doi_url' => "https://doi.org/#{params[:doi]}",
      'sha256' => params[:sha256].to_s,
      'submitted_at' => params[:submitted_at].to_s
    }
    begin
      # NOT @request: Sinatra keeps the Rack request there, and a Hash in its
      # place makes every later request.path_info explode.
      @review_request = review_request_mail(@result['recid'], base_url,
                                           deposit_action: @result['action'],
                                           submitter: params[:submitter],
                                           meeting: params[:meeting])
      mail = @review_request['mail'] || {}
      if mail['error']
        @notify_error = "the request was recorded but not sent: #{mail['error']}"
      else
        @notified = { 'to' => Array(mail['to']).join(', '), 'at' => mail['sent_at'],
                      'subject' => @review_request['subject'] }
        receipt = @review_request['receipt'] || {}
        @receipt = { 'to' => Array(receipt['to']).join(', ') } if receipt['sent_at']
      end
    rescue CommandError => e
      @notify_error = e.message
    end
    slim :paper
  end

  # -- the editor's landing page ----------------------------------------
  # The link in the mail is /editor/<token>/<doi>.  Both parts are checked: the
  # token names the review, the DOI says which paper the editor believes they are
  # reading, and a token that does not belong to that DOI opens nothing.
  # A DOI carries a slash, so the path after the token is a splat and not a
  # segment: /editor/<token>/10.5281/zenodo.12345.  This is why the PDF route is
  # declared first -- otherwise "pdf" would be read as a DOI.
  get '/editor/:hash/pdf' do
    review, = review_by_token(params[:hash])
    halt 404, 'No such review.' if review.nil?
    code = nil
    pdf = fetch_deposited_pdf(review['record_pdf'], status: ->(status) { code = status })
    if pdf.nil?
      gone = [410, 404].include?(code)
      halt(gone ? 410 : 502, gone ?
        "This record no longer exists on Zenodo (HTTP #{code}), so there is no PDF to " \
        "review: #{review['record']}. It has to be deposited again." :
        "The record does not serve the PDF right now (HTTP #{code || 'no answer'}): " \
        "#{review['record']}")
    end
    content_type 'application/pdf'
    headers 'Content-Disposition' => 'inline; filename="paper.pdf"',
            'Cache-Control' => 'private, max-age=60'
    pdf
  end

  # A one-click rejection for mail that is not a paper.  It is a GET that changes
  # something, which is normally wrong -- but the whole point is a single click from a
  # mail client, and two things make it safe enough: it only works on a *pending* review,
  # and a decision can be changed for seven days, so a misclick or a link-prefetching
  # mail scanner can be undone by accepting afterwards.  Nobody is told anything.
  get '/editor/:hash/spam' do
    review, code = review_call('review-show', *token_arg(params[:hash]))
    halt 404, 'No such review.' unless code.zero? && review
    decided, code = review_call('review-mark-spam', *token_arg(params[:hash]))
    @review = review
    if code.zero?
      @review = decided
      @spam = { 'at' => decided['decided_at'], 'changed' => true }
    elsif code == 3
      @spam = { 'at' => review['decided_at'], 'changed' => false }
    else
      @error = 'The submission could not be marked as spam.'
    end
    slim :editor
  end

  get '/editor/:hash/*' do
    @review = review_for(params[:hash], params['splat'].join('/'))
    halt 404, 'No such review. The link may be mistyped, or the paper may not be deposited.' if @review.nil?
    # Is the thing this review is about still there?  Accepting a paper whose record
    # is gone would put a DOI that answers 410 into the ledger.
    @record_status = probe_record(@review['record_pdf'])
    @record_gone = [410, 404].include?(@record_status)
    slim :editor
  end

  # One decision, recorded once, then mailed.  The mail is sent after the record is
  # written: an editor who sees "recorded" must not learn later that the database
  # never heard about it.
  post '/editor/:hash/*' do
    doi = params['splat'].join('/')
    @review = review_for(params[:hash], doi)
    halt 404, 'No such review.' if @review.nil?
    decision = params[:decision].to_s
    comment = params[:comment].to_s.strip
    reviewer = params[:reviewer].to_s.strip
    if reviewer.empty?
      # A decision is somebody's: without a name there is a verdict and nobody who gave it,
      # and the board's own record would be poorer than the mail that announced it.
      @error = 'A decision needs your name: it is recorded with it, and the board is told.'
      halt slim(:editor)
    end
    unless %w[accept reject].include?(decision)
      @error = 'A decision has to be one of accept or reject.'
      halt slim(:editor)
    end
    decided, code = review_decision_mail(@review['token'], decision, comment, base_url,
                                         replace: params[:replace].to_s == '1',
                                         reviewer: reviewer)
    case code
    when 0
      # The decided row replaces the stale one, so the page shows the status it just
      # recorded rather than the "pending" it was rendered from -- but it has to be a
      # whole review: the token and the DOI are what the page's own links are built
      # from, and a summary without them renders /editor//pdf.
      @review = decided['review'] || @review.merge(decided)
      @decided = { 'status' => decided['status'], 'decided_at' => decided['decided_at'] }
      mail = decided['mail'] || {}
      if mail['error']
        @mail_error = "the decision was recorded, but the mail was not sent: #{mail['error']}"
      else
        # Deliberately not the address: a page shows what happened, the mail knows who
        # it happened to.
        @mailed = { 'at' => mail['sent_at'] }
      end
    when 3
      @error = 'This paper was already decided; a decision is taken once.'
      @review = review_for(params[:hash], doi) || @review
    else
      @error = 'The decision could not be recorded: ' \
               'it is either already decided or past the window for changing it.'
      @review = review_for(params[:hash], doi) || @review
    end
    slim :editor
  end

  # Commented out while remote SPARQL server is unavailable
  # get '/list.json' do
  #   content_type :json
  #   h = BHXIVUtils::PaperList.to_h(settings.events, settings.all_papers_expanded)
  #   JSON(h)
  # end

  # get '/list' do
  #   @biohackathons = settings.events
  #   @papers = settings.all_papers
  #   # expand authors (we could have done this more lazily)
  #   @papers = settings.all_papers_expanded
  #   @count_events = settings.count_events
  #   @count_papers = settings.count_papers
  #   @count_authors = settings.count_authors
  #   slim :list
  # end
end

$LOAD_PATH << __dir__

require 'sinatra'
# require 'sinatra/json'
require 'slim'
require 'securerandom'
# require 'lib/list'  # Commented out while remote SPARQL server is unavailable
require 'lib/editorial_mail'
require 'logger'
require 'json'
require 'net/http'
require 'open3'
require 'uri'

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
    def create_workdir(id)
      workdir = "/tmp/#{id}"
      FileUtils.mkdir(workdir)
      workdir
    end

    def stage_gitrepo(id, git_url)
      workdir = create_workdir(id)
      system_log("git clone --depth 1 -c core.askPass=echo #{git_url} #{workdir}/#{File.basename(git_url)}")
    end

    def create_outdir(id)
      outdir_path = File.dirname(__FILE__) + "/public/papers/#{id}"
      FileUtils.mkdir_p(outdir_path)
      outdir_path
    end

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
      raise CommandError, "Nothing staged under #{id}" unless File.exist?(path)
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

    # Title, authors, an abstract excerpt and the submission history, all parsed
    # by the same tool that builds the deposit, with --dry-run so that nothing is
    # created and no token is needed.  Failure is not fatal: a review request
    # without a title is still a review request, and the form falls back to the
    # repository URL.
    def paper_summary(paper_dir, repository = nil)
      command = ['xiv-publish', 'submit', paper_dir.to_s, '--dry-run']
      repository = repository.to_s
      command += ['--repo-url', repository] if repository.match?(%r{\A(https?://|git@)})
      stdout, stderr, status = Open3.capture3(*command)
      $logger.debug(stderr)
      return {} unless status.success?
      JSON.parse(stdout)
    rescue StandardError => e
      $logger.debug("summary for #{paper_dir} unavailable: #{e.message}")
      {}
    end

    # First three and last two of a long author list: enough to recognise the
    # paper and who leads it, without a twenty-line header in a mail message.
    # Five or fewer are all listed, because "A, B, C … D, E" would invent an
    # omission that is not there.
    def editorial_authors(names)
      names = Array(names).map { |n| n.to_s.strip }.reject(&:empty?)
      return '' if names.empty?
      return names.join(', ') if names.size <= 5

      "#{names.first(3).join(', ')}, … , #{names.last(2).join(', ')}"
    end

    def editorial_abstract_section(fields)
      excerpt = fields['abstract'].to_s.sub(/\s+\z/, '')
      return '' if excerpt.empty?

      total = fields['abstract_lines'].to_i
      footer = if fields['abstract_truncated'].to_s == 'yes' && total > 0
                 "[excerpt ends here; the abstract is #{total} lines, see the record]"
               end
      section = ["", 'Abstract (opening of the paper)', '-' * 60, excerpt]
      section << footer if footer
      section.join("\n")
    end

    # A resubmission is a fact about the store, so it is said in the subject as
    # well as the body: a reviewer watching a mailbox decides from the subject line
    # whether this is news or the same paper again.
    def submission_status(fields)
      action = fields['action'].to_s
      prior = fields['version_count'].to_i
      first = fields['first_submitted_at'].to_s
      previous = fields['previous_doi'].to_s
      case action
      when 'version'
        detail = ["RESUBMISSION — version #{prior + 1} of this record"]
        detail << "first deposited #{first}" unless first.empty?
        detail << "previous version #{previous}" unless previous.empty?
        { 'resubmission' => true, 'line' => detail.join('; ') }
      when 'unchanged'
        detail = ["RESUBMISSION — unchanged PDF, already deposited as version #{prior}"]
        detail << "on #{fields['submitted_at']}" unless fields['submitted_at'].to_s.empty?
        detail << "as #{previous}" unless previous.empty?
        { 'resubmission' => true, 'line' => detail.join(' ') }
      else
        { 'resubmission' => false, 'line' => nil }
      end
    end

    def editorial_title(fields)
      title = fields['title'].to_s.strip
      title.empty? ? "paper from #{fields['repository']}" : title
    end

    def editorial_subject(fields)
      prefix = submission_status(fields)['resubmission'] ? 'Resubmission for review' : 'Review requested'
      "[BioHackrXiv] #{prefix}: #{editorial_title(fields)}"
    end

    # What the board needs to act: which record to read, which repository it was
    # built from, which exact PDF was reviewed, and whether this is the first time
    # it sees the paper.  The abstract closes the message, after everything a
    # reviewer acts on.
    def editorial_body(fields, requested_at: Time.now.utc)
      authors = editorial_authors(fields['authors'].to_s.split(/,/))
      status = submission_status(fields)
      lines = [
        'A paper has been deposited and asks the editorial board for review.',
        '',
        "  Title:       #{editorial_title(fields)}",
        (authors.empty? ? nil : "  Authors:     #{authors}"),
        (status['line'] ? "  Status:      #{status['line']}" : nil),
        "  Repository:  #{fields['repository']}",
        "  PDF sha256:  #{fields['sha256']}",
        "  Zenodo:      #{fields['record']}",
        (fields['action'].to_s.empty? ? nil : "  Deposit:     #{fields['action']}"),
        (fields['concept_doi'].to_s.empty? ? nil : "  Concept DOI: #{fields['concept_doi']}"),
        (fields['doi'].to_s.empty? ? nil : "  This PDF:    #{fields['doi']}"),
        "  Preview id:  #{fields['id']}",
        "  Requested:   #{requested_at.iso8601}",
        '',
        'The PDF is held by the record above, so what is reviewed is that record.',
        'The repository is where the source lives and where the paper would be',
        'corrected; the sha256 above identifies the exact file that was deposited,',
        'so an unchanged re-submission is recognisable as one.',
        (fields['editor_url'].to_s.empty? ? nil : [
          '',
          'The editorial board decides here, and only here:',
          "  #{fields['editor_url']}",
          (fields['review_status'].to_s == 'pending' ? nil :
            "  (this review was already #{fields['review_status']} - the link opens the decision as recorded)")
        ].compact.join("\n")),
        (fields['preview_url'].to_s.empty? ? nil : "  Preview page: #{fields['preview_url']}"),
        editorial_abstract_section(fields)
      ]
      lines.compact.join("\n") + "\n"
    end

    # The page has to survive being rendered after the deposit cleaned up its
    # temporary directory, so everything it shows comes from parameters or from
    # the deposit's own result.
    def fields_from_params(params)
      {
        'id' => params[:id].to_s,
        'title' => params[:title].to_s,
        'authors' => params[:authors].to_s,
        'abstract' => params[:abstract].to_s,
        'abstract_lines' => params[:abstract_lines].to_s,
        'abstract_truncated' => params[:abstract_truncated].to_s,
        'repository' => params[:repository].to_s,
        'sha256' => params[:sha256].to_s,
        'record' => params[:record].to_s,
        'recid' => params[:recid].to_s,
        'action' => params[:action].to_s,
        'submitted_at' => params[:submitted_at].to_s,
        'concept_doi' => params[:concept_doi].to_s,
        'doi' => params[:doi].to_s,
        'version_count' => params[:version_count].to_s,
        'first_submitted_at' => params[:first_submitted_at].to_s,
        'previous_doi' => params[:previous_doi].to_s,
        'preview_url' => params[:preview_url].to_s
      }
    end

    # -- reviews ---------------------------------------------------------
    # The token table lives in the submissions database, next to the versions it
    # points at, and is reached through the tool like everything else: the service
    # has no business speaking SQLite or deciding what a review is.

    def review_call(*args)
      stdout, stderr, status = Open3.capture3('xiv-publish', *args)
      $logger.debug(stderr)
      code = status.exitstatus
      return [nil, code] unless code.zero?
      [JSON.parse(stdout), 0]
    rescue JSON::ParserError => e
      raise CommandError, "xiv-publish did not return JSON: #{e.message}"
    end

    # Minting is idempotent: asking twice hands back the pending token, so the
    # board's mail stays the only copy of the link.
    def review_token_for(recid)
      review, code = review_call('review-token', recid.to_s)
      raise CommandError, "could not mint a review token for record #{recid}" unless code.zero?
      review
    end

    # The PDF route needs no DOI: the token already names the review, and the
    # bytes come from the record that review points at, never from the request.
    def review_by_token(token)
      review, code = review_call('review-show', token.to_s)
      [code.zero? ? review : nil, code]
    end

    # A token and a DOI must agree: the link carries both, and a token pasted
    # against another paper's DOI must not open that paper.
    def review_for(token, doi)
      review, code = review_call('review-show', token.to_s)
      return nil unless code.zero?
      return nil unless review['doi'].to_s == doi.to_s
      review
    end

    # Zenodo serves records with "X-Frame-Options: sameorigin" and
    # "Content-Disposition: attachment", so a frame pointed at it shows nothing.
    # The deposited bytes are fetched here instead and served from our own origin,
    # which also means the editor reviews exactly the file in the record.
    def fetch_deposited_pdf(url, redirects: 3)
      uri = URI.parse(url)
      (redirects + 1).times do
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                   open_timeout: 15, read_timeout: 60) do |http|
          http.request(Net::HTTP::Get.new(uri.request_uri))
        end
        case response
        when Net::HTTPSuccess then return response.body
        when Net::HTTPRedirection
          uri = URI.parse(response['location'])
        else
          $logger.debug("fetching #{url} gave #{response.code}")
          return nil
        end
      end
      nil
    rescue StandardError => e
      $logger.debug("fetching #{url} failed: #{e.message}")
      nil
    end

    def decision_subject(review)
      verb = review['status'] == 'accepted' ? 'ACCEPTED' : 'REJECTED'
      "[BioHackrXiv] #{verb}: #{review['title'] || review['doi']} (#{review['doi']})"
    end

    # The decision mail: what was decided, by whom the link was opened, on which
    # exact version, and what the editor wants the authors to do.
    def decision_body(review, comment: nil, requested_at: Time.now.utc)
      lines = [
        "The editorial decision on a deposited paper is in.",
        '',
        "  Decision:    #{review['status'].upcase}",
        "  Title:       #{review['title']}",
        "  DOI:         #{review['doi']}",
        (review['concept_doi'].to_s.empty? ? nil : "  Concept DOI: #{review['concept_doi']}"),
        "  Record:      #{review['record']}",
        ((review['submitted_url'] || review['git_url']).to_s.empty? ? nil :
          "  Repository:  #{review['submitted_url'] || review['git_url']}"),
        (review['pdf_sha256'].to_s.empty? ? nil : "  PDF sha256:  #{review['pdf_sha256']}"),
        (review['submitted_at'].to_s.empty? ? nil : "  Submitted:   #{review['submitted_at']}"),
        "  Decided:     #{review['decided_at'] || requested_at.iso8601}",
        '',
        'Editor comment:',
        (comment.to_s.strip.empty? ? '  (none)' : comment.to_s.strip.split(/\r?\n/).map { |l| "  #{l}" }.join("\n")),
        '',
        '-- ',
        'BioHackrXiv preview service'
      ]
      lines.compact.join("\n") + "\n"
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

    def gen_pdf(id, git_url = nil)
      # Find paper.md
      glob = "/tmp/#{id}/**/paper.md"
      $logger.debug(glob)
      files = Dir.glob(glob)
      if files.size < 1
        raise CommandError, "Can not find a paper.md in directory structure!"
      end
      paper_dir = File.dirname(files.first)
      # Prepare output dir
      outdir = create_outdir(id)
      pdf_path = "#{outdir}/paper.pdf"
      # Generate
      system_log("gen-pdf #{paper_dir} #{pdf_path}")
      remember_staged(id, paper_dir, pdf_path, git_url)
      # Return pdf_path      "/papers/#{id}/paper.pdf"
      "/papers/#{id}/paper.pdf"
    end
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

  error CommandError do
    # 'Sorry there was a nasty error - ' + env['sinatra.error'].message
    @error_msg = env['sinatra.error'].message
    slim :error
  end

  error do
    'Server error: ' + env['sinatra.error'].message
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
    slim :index
  end

  post '/gen-pdf' do
    # Only a repository URL is accepted: a paper is deposited from a repository,
    # so that the record can name it and a later submission can find it again.
    $logger.debug(params)
    git_url = params[:repository].to_s.strip
    if git_url.empty?
      status 400
      @error_msg = 'Please provide the URL of the repository that holds your paper.md. ' \
                   'A paper is deposited from its repository, so that the record can ' \
                   'name it and a later submission can find it again.'
      halt slim(:error)
    end

    id = SecureRandom.uuid
    begin
      stage_gitrepo(id, git_url)
      pdf_path = gen_pdf(id, git_url)
    rescue CommandError => e
      status 502
      @error_msg = e.message
      halt slim(:error)
    end

    if pdf_path
      # Show the PDF in a frame with a Submit button rather than sending the PDF
      # itself: publishing is a decision, and it belongs on the preview.
      redirect "/papers/#{File.basename(File.dirname(pdf_path))}"
    else
      status 500
    end
  end

  get '/papers/:id' do
    @id = params[:id]
    preview(@id)
    slim :paper
  end

  # The deposit asks for the caller's Zenodo token first: the record belongs in
  # their account, and this service has no business holding a token of its own.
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
    token = params[:token].to_s.strip
    if token.empty?
      @error = 'A Zenodo personal access token is needed to deposit this paper.'
      halt slim(:token)
    end
    # Read the metadata and the submission history while the staged copy still
    # exists: after a deposit the directory is removed, and the review request
    # needs the title, the authors, the opening of the abstract and whether this
    # paper is already in the store.
    @summary = paper_summary(@staged['paper_dir'], @staged['repository'])
    @metadata = @summary['metadata'] || {}
    @abstract = @summary['abstract'] || {}
    @history = @summary['history'] || {}
    begin
      @result = submit_to_zenodo(@staged, token)
      # The record holds the PDF now, so the staged copy and the served one are
      # done with: that is the only thing that ever cleans them up.
      cleanup(@id, @staged['pdf'])
      @cleaned = true
    rescue CommandError => e
      @error = e.message
    end
    slim :paper
  end

  # The second decision, and a separate one: publishing puts the PDF in a record,
  # asking the board to review it is what turns a deposit into a submission.  It
  # stays available when the deposit answered "unchanged", because a re-submission
  # of an unchanged PDF still needs a reviewer -- that is the whole point of the
  # hash: it says "this exact paper again", not "nothing happened".
  post '/papers/:id/notify' do
    @id = params[:id]
    @staged = staged_or_empty(@id)
    @repository = params[:repository].to_s
    @paper_dir = @staged['paper_dir']
    @result = {
      'action' => params[:action].to_s,
      'recid' => params[:recid].to_s,
      'record' => params[:record].to_s,
      'concept_doi' => params[:concept_doi].to_s,
      'concept_doi_url' => "https://doi.org/#{params[:concept_doi]}",
      'doi' => params[:doi].to_s,
      'doi_url' => "https://doi.org/#{params[:doi]}"
    }
    fields = fields_from_params(params)
    fields['preview_url'] = request.base_url + "/papers/#{@id}"
    # So that a failed send can be retried without the submitter re-typing what
    # the deposit already knew.
    @metadata = {
      'title' => fields['title'],
      'creators' => fields['authors'].split(/,\s*/).reject(&:empty?).map { |name| { 'name' => name } }
    }
    @abstract = {
      'excerpt' => fields['abstract'],
      'lines' => fields['abstract_lines'],
      'truncated' => fields['abstract_truncated'] == 'yes'
    }
    @history = {
      'version_count' => fields['version_count'],
      'first_submitted_at' => fields['first_submitted_at'],
      'latest' => fields['previous_doi'].empty? ? nil : { 'doi' => fields['previous_doi'] }
    }
    # The link the editor will use, minted before the mail so that the mail is the
    # only place the token is ever handed out.  If it cannot be minted the mail is
    # NOT sent: a review request without its link asks the board to review a paper
    # nobody can then decide.
    if @result['recid'].to_s =~ /\A\d+\z/
      begin
        @review = review_token_for(@result['recid'])
        fields['editor_url'] = request.base_url + @review['url_path']
        fields['review_status'] = @review['status']
      rescue CommandError => e
        @review_error = e.message
      end
    else
      @review_error = "no record id for this deposit (#{@result['record']})"
    end
    if @review_error
      @notify_error = "no review link could be created (#{@review_error}), so no mail was sent"
    else
      begin
        @notified = EditorialMail.deliver(
          subject: editorial_subject(fields),
          body: editorial_body(fields)
        )
      rescue EditorialMail::NotConfigured, EditorialMail::DeliveryFailed => e
        @notify_error = e.message
      end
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
    pdf = fetch_deposited_pdf(review['record_pdf'])
    if pdf.nil?
      halt 502, "The record does not serve the PDF right now: #{review['record']}"
    end
    content_type 'application/pdf'
    headers 'Content-Disposition' => 'inline; filename="paper.pdf"',
            'Cache-Control' => 'private, max-age=60'
    pdf
  end

  get '/editor/:hash/*' do
    @review = review_for(params[:hash], params['splat'].join('/'))
    halt 404, 'No such review. The link may be mistyped, or the paper may not be deposited.' if @review.nil?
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
    unless %w[accept reject].include?(decision)
      @error = 'A decision has to be one of accept or reject.'
      halt slim(:editor)
    end
    decided, code = review_call('review-decide', @review['token'], decision,
                                '--comment', comment)
    case code
    when 0
      # The decided row replaces the stale one, so the page shows the status it
      # just recorded rather than the "pending" it was rendered from.
      @decided = decided
      @review = decided
      begin
        @mailed = EditorialMail.deliver(subject: decision_subject(decided),
                                        body: decision_body(decided, comment: comment))
      rescue EditorialMail::NotConfigured, EditorialMail::DeliveryFailed => e
        @mail_error = e.message
      end
    when 3
      @error = 'This paper was already decided; a decision is taken once.'
      @review = review_for(params[:hash], doi) || @review
    else
      @error = 'The decision could not be recorded.'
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

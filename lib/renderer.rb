# lib/renderer.rb --- the one path from a repository to a PDF
#
# The service renders a paper in two places: a person's form, and the JSON API.  Doing the
# work twice is how the next character LaTeX cannot typeset gets fixed in one of them only,
# so the *sequence* lives here and both callers are left with nothing but presentation:
#
#   clone → find paper.md → clean it → run gen-pdf → record what it took
#
# Everything that is specific to an interface is handed in:
#
#   on_staged  (id, paper_dir, pdf_path, repository) -- where the app remembers a preview so
#              that /papers/<id> and the deposit can find it again
#   record     (result)                             -- the app writes the timing and the
#              cookie; this file only says what happened
#   command    the renderer, "gen-pdf" in the image, a fake in the tests
#
# Result is what both interfaces render: the HTML page shows `message` and `hint`, the JSON
# answers with `code`, `message`, `hint` and `detail`.  One failure, two presentations, the
# same words.
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'
require 'shellwords'
require 'time'
require 'timeout'

require_relative 'api'        # the one place a repository URL is read
require_relative 'problems'

module Preview
  Result = Struct.new(:ok, :id, :repository, :paper_md, :paper_dir, :pdf_path, :seconds,
                      :started_at, :commit, :cached, :code, :message, :hint, :detail,
                      :bytes, :problem, keyword_init: true) do
    def failure?
      !ok
    end

    # as_problem is the shape lib/problems.rb defines and the API answers with.  It carries the
    # words this Result was *classified* with, not a fresh lookup by code: the classifier can
    # add what a table cannot know -- which character LaTeX refused, for instance -- and the
    # page and the JSON must not disagree about it.
    def as_problem(extra = {})
      words = problem || Problems.problem(code || 'render_failed')
      words.merge(repository: repository, detail: detail).merge(extra)
    end
  end

  class Renderer
    # One clone into its own temporary directory per render: two people rendering the same
    # repository must not share a working copy, and `id` is what /papers/<id> addresses.
    # What the renderer must not see.  The service's environment holds the SMTP password and
    # the ledger token, and `Open3` hands a child all of it -- to a program that parses text
    # written by strangers.
    #
    # A deny-list rather than an allow-list, because the other direction costs the renderer
    # its tools: `gen-pdf` needs GEM_PATH for its Ruby, GUIX_TEXMF for LaTeX, and the CA
    # bundles for `git clone` -- an allow-list that missed one built a renderer that could
    # not render, which is how this was learned.
    SECRET_ENV = /\A(SMTP_|GH_TOKEN|GITHUB_TOKEN|LEDGER_|EDITOR_EMAIL|SUBMITTER_EMAIL|
                     BHXIV_|PREVIEW_ACCESS_LOG|AWS_|ZENODO_TOKEN)/x.freeze

    # TeX's own safety settings, stated rather than inherited.  Measured on the image used
    # here: \openin of a file outside the working directory is already refused, and
    # \write18 is already restricted -- but that is a property of how the image was built,
    # and a paper is not the place to find out that it changed.
    #   openin_any  = p   read only inside the current directory
    #   openout_any = p   write only inside the current directory
    #   shell_escape = f  never run a program
    TEX_SAFETY = {'openin_any' => 'p', 'openout_any' => 'p', 'shell_escape' => 'f'}.freeze

    # One or two renders at a time, the same for every caller.  A render is CPU and a paper
    # can be pathological; letting sixteen Puma threads each start one is how a busy day
    # becomes an outage.  A caller that finds the slots taken waits, and is told to come back
    # rather than left hanging.
    # A counting semaphore: Ruby has no Semaphore, and a SizedQueue full of tokens is exactly
    # one.  popper waits at most `seconds`, and a timeout leaves the queue untouched.
    class Slots
      def initialize(count)
        @tokens = SizedQueue.new(count)
        count.times { @tokens << true }
      end

      def try_wait(seconds)
        Timeout.timeout(seconds) do
          @tokens.pop
          true
        end
      rescue Timeout::Error
        false
      end

      def signal
        @tokens << true
      end
    end

    MAX_RENDERS = (ENV['PREVIEW_MAX_RENDERS'] || '2').to_i.clamp(1, 8)
    SLOTS = Slots.new(MAX_RENDERS)
    RENDER_WAIT = (ENV['PREVIEW_RENDER_WAIT'] || '120').to_f

    # What one caller may spend: the repository it clones, the PDF it produces, and the room
    # left on the partition the renderer writes to.  Defaults are generous for a paper and
    # small for an accident.
    MAX_REPOSITORY_BYTES = (ENV['PREVIEW_MAX_REPO_BYTES'] || (200 * 1024 * 1024).to_s).to_i
    MAX_PDF_BYTES        = (ENV['PREVIEW_MAX_PDF_BYTES']  || (50 * 1024 * 1024).to_s).to_i
    MAX_PAGES            = (ENV['PREVIEW_MAX_PAGES']      || '500').to_i
    MIN_FREE_BYTES       = (ENV['PREVIEW_MIN_FREE_BYTES'] || (2 * 1024 * 1024 * 1024).to_s).to_i

    # A render is a function of the repository *and the commit*: the same sources give the
    # same bytes.  So the answer is kept, and a spammer who submits one repository a thousand
    # times pays for one render -- while an author re-previewing unchanged sources gets it
    # immediately.  The cache lives in the data directory, which survives containers.
    CACHE_DIR = ENV['PREVIEW_CACHE_DIR'] || '/var/lib/preview/cache'

    def initialize(tmpdir: '/tmp', command: 'gen-pdf', logger: nil,
                   on_staged: nil, record: nil, clone_timeout: 180, render_timeout: 300,
                   resolver: nil, slots: nil, render_wait: nil,
                   max_repository_bytes: nil, max_pdf_bytes: nil, max_pages: nil,
                   min_free_bytes: nil, cache_dir: nil, budget: nil)
      @tmpdir = tmpdir
      @command = command
      @logger = logger
      @on_staged = on_staged
      @record = record
      @clone_timeout = clone_timeout
      @render_timeout = render_timeout
      # How a repository URL is read.  Production uses the one reader the API uses; the tests
      # pass local directories through it, because a test of the render *sequence* should not
      # have to reach GitHub -- and the URL policy has its own test.
      @resolve = resolver || ->(url) { PreviewAPI.read_repository(url) }
      @slots = slots || SLOTS
      @render_wait = render_wait || RENDER_WAIT
      @max_repository_bytes = max_repository_bytes || MAX_REPOSITORY_BYTES
      @max_pdf_bytes = max_pdf_bytes || MAX_PDF_BYTES
      @max_pages = max_pages || MAX_PAGES
      @min_free_bytes = min_free_bytes || MIN_FREE_BYTES
      @cache_dir = cache_dir || CACHE_DIR
      # The global budget: however many addresses ask, no more than this many renders an hour.
      # Injected by the service so that one process's limit is the service's, not a class's.
      @budget = budget
    end

    def call(repository)
      # The same reading the API does, here as well: the web form used to pass whatever was
      # typed straight to `git clone`, which accepts file:// and http://127.0.0.1 and the
      # metadata address of the machine.  One path means one gate.
      reading = @resolve.call(repository)
      if reading[:error]
        result = Result.new(ok: false, repository: repository.to_s,
                            code: reading[:error],
                            message: Problems.fetch(reading[:error])['message'],
                            hint: Problems.fetch(reading[:error])['hint'])
        @record&.call(result)
        return result
      end
      repository = reading[:url]

      # The cost controls, before anything is cloned: room on the disk, then a slot.
      if free_bytes < @min_free_bytes
        log("refusing #{repository}: #{free_bytes} bytes free")
        result = refusal(repository, 'disk_full')
        @record&.call(result)
        return result
      end

      started_at = Time.now.utc
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      id = SecureRandom.uuid

      # Which sources are these?  One round trip, no clone: the answer is a commit.
      commit = head_commit(repository)
      key = cache_key(repository, commit)
      log("#{repository}@{commit.to_s[0, 7]}")

      # Already rendered: no clone, no slot, no queue.
      if (cached = cached_render(repository, commit, id))
        return finish(cached, started_at, started)
      end

      # Somebody else is rendering exactly these sources right now.  Waiting for them is
      # cheaper than rendering again, and a burst is precisely when the cache cannot help:
      # nothing is cached yet.
      if key && await_inflight(key) &&
         (cached = cached_render(repository, head_commit(repository) || commit, id))
        return finish(cached, started_at, started)
      end

      # The budget comes before the slot: a refusal that never waits is kinder than one that
      # queues and then refuses.  Cache hits above have already returned, so a free preview
      # never touches this.
      if @budget && !@budget.allow?('all')
        log("render budget exhausted; refusing #{repository}")
        return refusal(repository, 'render_budget')
      end

      unless @slots.try_wait(@render_wait)
        log("no slot for #{repository} after #{@render_wait}s")
        # Not recorded as a render: it is a refusal to start one.
        return refusal(repository, 'render_busy')
      end

      begin
        claim_inflight(key) if key
        result = render(id, repository, commit: commit)
      ensure
        release_inflight(key) if key
        @slots.signal
      end
      finish(result, started_at, started)
    end

    private

    def render(id, repository, commit: nil)
      workdir = File.join(@tmpdir, id)
      FileUtils.mkdir_p(workdir)
      checkout = File.join(workdir, File.basename(repository.to_s.sub(/\.git\z/, '')))

      clone_output, cloned = run('git', 'clone', '--depth', '1',
                                 '-c', 'core.askPass=echo', repository, checkout,
                                 timeout: @clone_timeout)
      return failure(id, repository, 'unreachable_repository', clone_output) unless cloned

      # What the clone cost us on disk, before anything else looks at it.
      if (size = tree_bytes(checkout)) > @max_repository_bytes
        FileUtils.rm_rf(workdir)
        return failure(id, repository, 'repository_too_large',
                       "#{size} bytes cloned, and the limit is #{@max_repository_bytes}")
      end

      paper_md = Dir.glob(File.join(workdir, '**', 'paper.md')).min
      return failure(id, repository, 'no_paper', clone_output) unless paper_md

      strip_invisible_characters(paper_md)
      paper_dir = File.dirname(paper_md)
      pdf_path = File.join(workdir, 'paper.pdf')

      output, rendered = run(@command, paper_dir, pdf_path, timeout: @render_timeout)
      unless rendered && File.exist?(pdf_path)
        return failure(id, repository, nil, output, paper_md: File.basename(paper_md))
      end

      # What the render cost us in bytes and pages: a runaway figure is a paper nobody can
      # download on a phone, and on our side a preview that fills the partition.
      bytes = File.size(pdf_path)
      if bytes > @max_pdf_bytes
        FileUtils.rm_rf(workdir)
        return failure(id, repository, 'pdf_too_large',
                       "#{bytes} bytes rendered, and the limit is #{@max_pdf_bytes}")
      end
      if (pages = page_count(pdf_path)) && pages > @max_pages
        FileUtils.rm_rf(workdir)
        return failure(id, repository, 'pdf_too_large',
                       "#{pages} pages rendered, and the limit is #{@max_pages}")
      end

      remember(repository, commit, paper_md, pdf_path)
      @on_staged&.call(id, paper_dir, pdf_path, repository)
      # Repository-relative, e.g. "paper/paper.md": that is the thing a caller can act on,
      # while the absolute path names a temporary directory that will not exist tomorrow.
      Result.new(ok: true, id: id, repository: repository, commit: commit,
                 paper_md: paper_md.sub("#{checkout}/", ''), paper_dir: paper_dir,
                 pdf_path: pdf_path, bytes: File.size(pdf_path))
    end

    # failure builds the Result from the words lib/problems.rb owns; `code` is given when the
    # renderer knows the reason without reading the output (a clone that failed, a repository
    # with no paper.md), and left nil when the output has to be classified.
    def failure(id, repository, code, output, paper_md: nil)
      words = code ? Problems.fetch(code).merge('code' => code.to_s, 'detail' => output.to_s.strip)
                   : Problems.classify(output)
      Result.new(ok: false, id: id, repository: repository, paper_md: paper_md,
                 code: words['code'], message: words['message'],
                 hint: words['hint'], detail: words['detail'], problem: words)
    end

    # run captures the command's combined output and answers [output, success].  It is the
    # only place a subcommand is started, so the environment and the timeout are stated once.
    #
    # The child runs in its own process group and is killed as a group: a TeX that loops, or
    # a `git clone` of a repository that never answers, would otherwise hold a Puma thread
    # for ever -- and sixteen of those end the service.
    def run(*command, timeout:)
      env = renderer_environment
      output = +''
      started = Time.now
      # `unsetenv_others: true` is the whole point: an env hash *adds* to the child's
      # environment, it does not replace it, so without this the allow-list would be a
      # garnish on top of every secret the service holds.
      Open3.popen2e(env, *command, pgroup: true, unsetenv_others: true) do |stdin, out, thread|
        stdin.close
        begin
          reader = Thread.new { out.read.to_s }
          reader.join(timeout)
          if reader.alive?
            kill_group(thread.pid)
            reader.join(5)
            return [output << reader.value.to_s << "\n[stopped after #{timeout}s]", false]
          end
          output << utf8(reader.value)
          status = thread.value
          [output, status.success?]
        rescue StandardError => error
          kill_group(thread.pid)
          ["#{output}\ncould not run #{command.first}: #{error.class}: #{error.message}", false]
        end
      end
    rescue SystemCallError => error
      ["could not run #{command.first}: #{error.class}: #{error.message}", false]
    ensure
      @last_render_seconds = (Time.now - started).round(1) if started
    end

    # A child's output is bytes: a paper may contain Latin-1, or a byte that is not text at
    # all.  Everything downstream -- the classifier, the log, the mail, the JSON -- is text,
    # so the bytes are made valid UTF-8 once, here, where they arrive.
    def utf8(output)
      output.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # kill_group asks politely, then insists: a process that ignores TERM must not outlive
    # the request that started it.
    def kill_group(pid)
      Process.kill('-TERM', pid)
      sleep 1
      Process.kill('-KILL', pid)
    rescue Errno::ESRCH, Errno::EPERM
      # already gone, which is the outcome we wanted
    end

    # renderer_environment is the service's environment without the secrets, plus TeX's
    # safety settings -- and it *replaces* the child's environment rather than extending it,
    # which is the difference between a filter and a garnish.
    def renderer_environment
      ENV.reject { |name, _value| name.match?(SECRET_ENV) }.merge(TEX_SAFETY)
    end

    # Copy and paste from Word or from a PDF brings characters that carry no meaning and
    # cannot be typeset: LRM/RLM, the bidi overrides, zero-width spaces, the word joiner, a
    # BOM, soft hyphens.  pdflatex refuses the whole paper for one of them, and the author
    # cannot see anything wrong with the line it names.
    INVISIBLE = /[\u00AD\u200B-\u200F\u202A-\u202E\u2060-\u2064\uFEFF]/.freeze

    # A combining mark is not a character that can be typed: `e' + U+0301 is one letter to a
    # text engine and two code points to LaTeX, which typesets neither.  NFC composes the
    # pairs that have a single code point (e+acute becomes e-acute, and pdfTeX knows that
    # one); what has no precomposed form -- a dotless i with an acute, say -- is a mark over
    # a letter LaTeX has no glyph for, and is dropped rather than failing the whole paper.
    COMBINING = /[\u0300-\u036F]/.freeze

    def strip_invisible_characters(path)
      text = File.read(path, encoding: 'UTF-8')
      composed = text.unicode_normalize(:nfc)
      cleaned = composed.gsub(INVISIBLE, '').gsub(COMBINING, '')
      return if cleaned == text
      File.write(path, cleaned)
      if composed != text
        log("composed accents in #{text.length - composed.length} place(s) in #{path}")
      end
      if cleaned.length < composed.length
        log("dropped #{composed.length - cleaned.length} invisible or combining " \
            "character(s) from #{path}")
      end
    end

    # Single flight: a key being rendered right now is worth waiting for.
    INFLIGHT = {}
    INFLIGHT_LOCK = Mutex.new
    INFLIGHT_COND = ConditionVariable.new

    def await_inflight(key)
      INFLIGHT_LOCK.synchronize do
        return false unless INFLIGHT[key]
        INFLIGHT_COND.wait(INFLIGHT_LOCK, @render_wait) while INFLIGHT[key]
        true
      end
    end

    def claim_inflight(key)
      INFLIGHT_LOCK.synchronize { INFLIGHT[key] = true }
    end

    def release_inflight(key)
      INFLIGHT_LOCK.synchronize do
        INFLIGHT.delete(key)
        INFLIGHT_COND.broadcast
      end
    end

    # head_commit asks the repository which commit HEAD is: one round trip, no clone.  A
    # repository that does not answer is a render that will not clone either, and the clone
    # will say so better.
    def head_commit(repository)
      output, ok = run('git', 'ls-remote', repository.to_s, 'HEAD', timeout: @clone_timeout)
      ok ? output.to_s.split("\t").first.to_s.strip : nil
    rescue StandardError
      nil
    end

    # cache_key is of the sources, not of the caller: the same repository at the same commit
    # renders to the same bytes, which is why the ledger can name a PDF by its digest.
    def cache_key(repository, commit)
      return nil unless commit && !commit.empty?
      Digest::SHA256.hexdigest("#{repository}@#{commit}")[0, 32]
    end

    # The cache holds the *sources* as well as the PDF: a deposit runs the paper's directory
    # through xiv-publish, so a preview that cannot offer its sources is a preview nobody can
    # deposit -- and "the sources have not changed" is exactly when an author resubmits.
    def cache_paths(key, sources: nil, pdf: nil)
      dir = File.join(@cache_dir, key)
      {dir: dir,
       sources: sources || File.join(dir, 'sources'),
       pdf: pdf || File.join(dir, 'paper.pdf'),
       meta: File.join(dir, 'meta.json')}
    end

    # cached_render answers a Result for a render we already have, or nil.
    def cached_render(repository, commit, id)
      key = cache_key(repository, commit)
      return nil unless key
      paths = cache_paths(key)
      return nil unless File.exist?(paths[:pdf]) && File.exist?(paths[:meta])
      meta = JSON.parse(File.read(paths[:meta]))
      paper_dir = File.join(paths[:sources], meta['paper_root'].to_s)
      return nil unless File.directory?(paper_dir)
      result = Result.new(ok: true, id: id, repository: repository, commit: commit,
                          paper_md: meta['paper_md'], paper_dir: paper_dir,
                          pdf_path: paths[:pdf], bytes: File.size(paths[:pdf]), cached: true)
      # A cache hit is still a preview: /papers/<id> and the deposit must find it -- and the
      # staging callback writes into the id's own directory, which a cache hit never created
      # because nothing was cloned.  (Found the hard way: the ENOENT was swallowed by the
      # rescue below and every cache hit was reported as a miss.)
      FileUtils.mkdir_p(File.join(@tmpdir, id))
      @on_staged&.call(id, paper_dir, paths[:pdf], repository)
      result
    rescue StandardError => error
      log("cache lookup failed: #{error.class}: #{error.message}")
      nil
    end

    # remember files the bytes under the key of the sources they came from, atomically: a
    # half-written cache entry is worse than a miss.
    def remember(repository, commit, paper_md, pdf_path)
      key = cache_key(repository, commit)
      return unless key
      paths = cache_paths(key)
      FileUtils.mkdir_p(paths[:dir])
      # The directory holding paper.md, copied without .git: what a deposit needs is the
      # sources, and the repository itself is named in the paper's header.
      paper_dir = File.dirname(paper_md)
      paper_root = File.basename(paper_dir)
      staging = "#{paths[:sources]}.tmp.#{Process.pid}"
      FileUtils.rm_rf(staging)
      FileUtils.mkdir_p(staging)
      target = File.join(staging, paper_root)
      FileUtils.mkdir_p(target)
      FileUtils.cp_r(Dir.glob(File.join(paper_dir, '*'), File::FNM_DOTMATCH)
                        .reject { |p| ['.', '..', '.git'].include?(File.basename(p)) },
                     target)
      FileUtils.rm_rf(paths[:sources])
      File.rename(staging, paths[:sources])

      temporary = "#{paths[:pdf]}.tmp.#{Process.pid}"
      FileUtils.cp(pdf_path, temporary)
      File.rename(temporary, paths[:pdf])
      File.write("#{paths[:meta]}.tmp.#{Process.pid}",
                 JSON.generate('repository' => repository, 'commit' => commit,
                               'paper_root' => paper_root,
                               'paper_md' => "#{paper_root}/paper.md",
                               'rendered_at' => Time.now.utc.iso8601))
      File.rename("#{paths[:meta]}.tmp.#{Process.pid}", paths[:meta])
      log("cached #{key} for #{repository}@{commit.to_s[0, 7]}")
    rescue StandardError => error
      # A cache that fails is a cache miss, never a failed render.
      log("could not cache #{repository}: #{error.class}: #{error.message}")
    end

    # finish stamps a Result with when it started and how long it took, and records it: every
    # way out of `call` that produced a render goes through here.
    def finish(result, started_at, started)
      result.started_at ||= started_at
      result.seconds ||= (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1)
      log("#{result.repository} → #{result.cached ? 'cached' : (result.ok ? 'rendered' : result.code)} " \
          "in #{result.seconds}s")
      @record&.call(result)
      result
    end

    # refusal is a Result for something that never became a render: no id, no timing, and the
    # words from the shared dictionary.
    def refusal(repository, code)
      words = Problems.fetch(code)
      Result.new(ok: false, repository: repository.to_s, code: code,
                 message: words['message'], hint: words['hint'], started_at: Time.now.utc)
    end

    # tree_bytes is what the clone is holding, symlinks counted as links rather than followed:
    # the question is disk, and a symlink to / does not occupy it.
    def tree_bytes(root)
      Dir.glob(File.join(root, '**', '*'), File::FNM_DOTMATCH).sum do |path|
        File.lstat(path).size rescue 0
      end
    end

    # page_count asks poppler when it is there, and says nothing when it is not: the byte cap
    # above is the guarantee, this is the better message.
    def page_count(pdf)
      output, ok = run('pdfinfo', pdf, timeout: 30)
      return nil unless ok
      output[/^Pages:\s+(\d+)/, 1]&.to_i
    rescue StandardError
      nil
    end

    # free_bytes asks the system once a minute rather than once a render: a `df` per request
    # is a fork for a number that changes slowly.
    def free_bytes
      now = Time.now
      if @free_bytes_at && (now - @free_bytes_at) < 60
        return @free_bytes
      end
      output, ok = run('df', '-k', '--output=avail', @tmpdir, timeout: 10)
      @free_bytes_at = now
      @free_bytes = ok ? output.to_s.lines.last.to_s.strip.to_i * 1024 : Float::INFINITY
    rescue StandardError
      # Do not refuse renders over a check that failed: the timeout and the size caps still
      # bound what a render can do.
      Float::INFINITY
    end

    def log(message)
      @logger&.debug(message)
    end
  end
end

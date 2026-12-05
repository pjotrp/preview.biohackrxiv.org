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
require 'fileutils'
require 'open3'
require 'securerandom'
require 'shellwords'
require 'time'

require_relative 'problems'

module Preview
  Result = Struct.new(:ok, :id, :repository, :paper_md, :paper_dir, :pdf_path, :seconds,
                      :started_at, :code, :message, :hint, :detail, :bytes,
                      keyword_init: true) do
    def failure?
      !ok
    end

    # as_problem is the shape lib/problems.rb defines and the API answers with.
    def as_problem(extra = {})
      Problems.problem(code || 'render_failed',
                       {repository: repository, detail: detail}.merge(extra))
    end
  end

  class Renderer
    # One clone into its own temporary directory per render: two people rendering the same
    # repository must not share a working copy, and `id` is what /papers/<id> addresses.
    def initialize(tmpdir: '/tmp', command: 'gen-pdf', logger: nil,
                   on_staged: nil, record: nil, clone_timeout: 180, render_timeout: 300)
      @tmpdir = tmpdir
      @command = command
      @logger = logger
      @on_staged = on_staged
      @record = record
      @clone_timeout = clone_timeout
      @render_timeout = render_timeout
    end

    def call(repository)
      id = SecureRandom.uuid
      started_at = Time.now.utc
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = render(id, repository)
      result.started_at = started_at
      result.seconds = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(1)
      log("#{repository} → #{result.ok ? 'rendered' : result.code} in #{result.seconds}s")
      @record&.call(result)
      result
    end

    private

    def render(id, repository)
      workdir = File.join(@tmpdir, id)
      FileUtils.mkdir_p(workdir)
      checkout = File.join(workdir, File.basename(repository.to_s.sub(/\.git\z/, '')))

      clone_output, cloned = run('git', 'clone', '--depth', '1',
                                 '-c', 'core.askPass=echo', repository, checkout)
      return failure(id, repository, 'unreachable_repository', clone_output) unless cloned

      paper_md = Dir.glob(File.join(workdir, '**', 'paper.md')).min
      return failure(id, repository, 'no_paper', clone_output) unless paper_md

      strip_invisible_characters(paper_md)
      paper_dir = File.dirname(paper_md)
      pdf_path = File.join(workdir, 'paper.pdf')

      output, rendered = run(@command, paper_dir, pdf_path)
      unless rendered && File.exist?(pdf_path)
        return failure(id, repository, nil, output, paper_md: File.basename(paper_md))
      end

      @on_staged&.call(id, paper_dir, pdf_path, repository)
      # Repository-relative, e.g. "paper/paper.md": that is the thing a caller can act on,
      # while the absolute path names a temporary directory that will not exist tomorrow.
      Result.new(ok: true, id: id, repository: repository,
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
                 hint: words['hint'], detail: words['detail'])
    end

    # run captures the command's combined output and answers [output, success].  It is the
    # only place a subcommand is started, so the timeouts are stated once.
    def run(*command)
      output, status = Open3.capture2e(*command)
      [output, status.success?]
    rescue SystemCallError, IOError => error
      ["could not run #{command.first}: #{error.class}: #{error.message}", false]
    end

    # Copy and paste from Word or from a PDF brings characters that carry no meaning and
    # cannot be typeset: LRM/RLM, the bidi overrides, zero-width spaces, the word joiner, a
    # BOM, soft hyphens.  pdflatex refuses the whole paper for one of them, and the author
    # cannot see anything wrong with the line it names.
    INVISIBLE = /[\u00AD\u200B-\u200F\u202A-\u202E\u2060-\u2064\uFEFF]/.freeze

    def strip_invisible_characters(path)
      text = File.read(path, encoding: 'UTF-8')
      cleaned = text.gsub(INVISIBLE, '')
      return if cleaned == text
      File.write(path, cleaned)
      log("removed #{text.length - cleaned.length} invisible character(s) from #{path}")
    end

    def log(message)
      @logger&.debug(message)
    end
  end
end

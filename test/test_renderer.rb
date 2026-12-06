#
# The one path from a repository to a PDF, and the invariant the whole extraction exists for:
# the web form and the JSON API must never disagree about what is wrong with a paper.
#
#   . ~/.local/share/preview/profile/etc/profile
#   ruby test/test_renderer.rb
#
# The renderer is tested with a fake `gen-pdf`: a shell script that prints the failure we have
# actually met, in the words LaTeX actually used.  That keeps the test fast, offline, and
# honest -- the point is the classification, not TeX.  The clone is real, against a repository
# made in a temporary directory, because "unreachable" and "no paper.md" are the two answers
# that depend on git.
require 'minitest'
require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'tmpdir'

require_relative '../lib/renderer'
require_relative '../lib/problems'
require_relative '../lib/api'

class RendererTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir('bhxiv-renderer-test')
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.exist?(@dir)
  end

  # a repository with (or without) a paper.md, committed, so git can clone it
  def repository(name: 'paper-repo', paper: true, paper_md: "---\ntitle: A paper\n---\n\nBody.\n")
    repo = File.join(@dir, name)
    FileUtils.mkdir_p(repo)
    run!('git', 'init', '-q', repo)
    if paper
      FileUtils.mkdir_p(File.join(repo, 'paper'))
      File.write(File.join(repo, 'paper', 'paper.md'), paper_md)
    end
    File.write(File.join(repo, 'README'), "x\n")
    run!('git', '-C', repo, 'add', '-A')
    run!('git', '-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@example.org',
         'commit', '-qm', 'add')
    repo
  end

  # a renderer that fails (or succeeds) with a given output
  def fake_renderer(name, output, success: false, writes_pdf: false)
    path = File.join(@dir, "gen-pdf-#{name}")
    text = Array(output).join("\n")
    body = +"#!/bin/sh\n"
    body << "cat <<'BHXIV_FAKE_OUTPUT'\n#{text}\nBHXIV_FAKE_OUTPUT\n"
    body << %(echo pdf > "$2"\n) if writes_pdf
    body << "exit #{success ? 0 : 1}\n"
    File.write(path, body)
    File.chmod(0o755, path)
    path
  end

  # local repositories go through the resolver: a test of the render sequence should not need
  # GitHub, and the URL policy has a test of its own (AttackTest).
  LOCAL = ->(url) { {url: url} }

  def render(repo, command:, &hook)
    Preview::Renderer.new(tmpdir: @dir, command: command, on_staged: hook, resolver: LOCAL)
                     .call(repo)
  end

  def run!(*command)
    _out, status = Open3.capture2e(*command)
    raise "failed: #{command.inspect}" unless status.success?
  end
end

class ClassificationTest < RendererTest
  # Each of these was met on the live service, in this wording.  The classifier recognises
  # symptoms; it does not attempt to understand LaTeX.
  def test_a_character_latex_cannot_typeset
    repo = repository
    result = render(repo, command: fake_renderer('unicode',
      "! LaTeX Error: Unicode character ≥ (U+2265) not set up for use with LaTeX."))
    refute result.ok
    assert_equal 'latex_unicode', result.code
    assert_includes result.hint, '\geq'
    assert_includes result.detail, 'U+2265'
  end

  def test_a_missing_yaml_field
    repo = repository
    result = render(repo, command: fake_renderer('metadata',
      '/gnu/store/x-gen-pdf/lib/bhxiv/markdown.rb:22:in `meta_expand\': ' \
       'biohackathon_name field is missing (MarkdownError)'))
    assert_equal 'missing_metadata', result.code
    assert_includes result.hint, 'biohackathon_name'
  end

  def test_an_undefined_command
    repo = repository
    result = render(repo, command: fake_renderer('undefined', '! Undefined control sequence.'))
    assert_equal 'latex_undefined', result.code
  end

  def test_something_nobody_has_seen_is_still_a_sentence
    repo = repository
    result = render(repo, command: fake_renderer('other', 'segfault, probably'))
    assert_equal 'render_failed', result.code
    assert_includes result.message, 'could not be produced'
    assert_includes result.detail, 'segfault'
    refute_empty result.hint
  end
end

class AttackTest < RendererTest
  # The web form used to hand whatever was typed to `git clone`, which accepts file:// and
  # http://127.0.0.1 and the metadata address of the machine it runs on.  The renderer now
  # reads the URL the same way the API does, so both interfaces have one gate.
  def test_a_url_that_is_not_a_github_repository_is_refused_without_cloning
    ['file:///etc', 'http://127.0.0.1:9292/', 'https://169.254.169.254/latest/meta-data',
     'ssh://git@github.com/o/r', 'https://gitlab.com/o/r'].each do |url|
      result = Preview::Renderer.new(tmpdir: @dir,
                                     command: fake_renderer('never', 'should not run', success: true))
                                .call(url)
      refute result.ok, url
      assert_equal 'not_github', result.code, url
      refute_includes result.detail.to_s, 'should not run', url
    end
  end

  # The renderer parses text written by strangers; the service holds the SMTP password and
  # the ledger token.  Open3 hands a child the whole environment unless told otherwise.
  def test_the_renderer_cannot_see_the_service_secrets
    repo = repository
    secrets = File.join(@dir, 'env-seen')
    command = File.join(@dir, 'gen-pdf-env')
    File.write(command, "#!/bin/sh\nenv > #{secrets}\necho pdf > \"$2\"\nexit 0\n")
    File.chmod(0o755, command)
    begin
      ENV['SMTP_PASSWORD'] = 'a-real-password'
      ENV['GH_TOKEN'] = 'a-real-token'
      result = render(repo, command: command)
      assert result.ok, result.code
      seen = File.read(secrets)
      refute_includes seen, 'SMTP_PASSWORD'
      refute_includes seen, 'GH_TOKEN'
      assert_includes seen, 'PATH='            # but it does get what it needs
      # and the toolchain that makes it a renderer rather than a filter: this is what an
      # allow-list broke, silently, on the first attempt
      assert(seen.include?('GEM_PATH=') || seen.include?('GUIX_TEXMF='),
             'the renderer lost the environment its own tools need')
      assert_includes seen, 'openin_any=p'     # and TeX's limits are stated, not inherited
      assert_includes seen, 'shell_escape=f'
    ensure
      ENV.delete('SMTP_PASSWORD')
      ENV.delete('GH_TOKEN')
    end
  end

  # A render that never ends holds a Puma thread for ever, and sixteen end the service.
  def test_a_render_that_never_ends_is_killed
    repo = repository
    slow = File.join(@dir, 'gen-pdf-slow')
    File.write(slow, "#!/bin/sh\nsleep 30\n")
    File.chmod(0o755, slow)
    started = Time.now
    result = Preview::Renderer.new(tmpdir: @dir, command: slow, render_timeout: 2,
                                   resolver: LOCAL).call(repo)
    elapsed = Time.now - started
    refute result.ok
    assert_equal 'render_timeout', result.code
    assert_includes result.detail, 'stopped after 2s'
    assert_operator elapsed, :<, 15, 'the timeout should not wait for the whole sleep'
  end
end

class CostTest < RendererTest
  # One or two renders at a time.  A render is CPU, and a busy day must be a queue rather than
  # an outage: the caller that finds the slots taken is told to come back, not left hanging.
  def test_a_second_render_waits_rather_than_starting
    repo = repository
    slow = File.join(@dir, 'gen-pdf-slowish')
    File.write(slow, "#!/bin/sh\nsleep 2\necho pdf > \"$2\"\nexit 0\n")
    File.chmod(0o755, slow)
    slots = Preview::Renderer::Slots.new(1)

    first = Thread.new do
      Preview::Renderer.new(tmpdir: @dir, command: slow, resolver: LOCAL, slots: slots,
                            render_wait: 10).call(repo)
    end
    sleep 0.3   # let it take the slot
    second = Preview::Renderer.new(tmpdir: @dir, command: slow, resolver: LOCAL, slots: slots,
                                   render_wait: 0.2).call(repo)
    first_result = first.value

    assert first_result.ok, first_result.code
    refute second.ok
    assert_equal 'render_busy', second.code
    assert_includes second.hint, 'seconds'
  end

  def test_a_repository_that_is_too_large_is_refused_after_cloning
    repo = repository
    File.write(File.join(repo, 'big.bin'), 'x' * 2_000_000)
    run!('git', '-C', repo, 'add', '-A')
    run!('git', '-C', repo, '-c', 'user.name=t', '-c', 'user.email=t@example.org',
         'commit', '-qm', 'big')
    result = Preview::Renderer.new(tmpdir: @dir, command: fake_renderer('unused', 'x', success: true),
                                   resolver: LOCAL, max_repository_bytes: 500_000).call(repo)
    refute result.ok
    assert_equal 'repository_too_large', result.code
    assert_includes result.detail, 'limit is 500000'
  end

  def test_a_pdf_that_is_too_large_is_refused
    repo = repository
    big = File.join(@dir, 'gen-pdf-big')
    File.write(big, "#!/bin/sh\nhead -c 300000 /dev/zero > \"$2\"\nexit 0\n")
    File.chmod(0o755, big)
    result = Preview::Renderer.new(tmpdir: @dir, command: big, resolver: LOCAL,
                                   max_pdf_bytes: 100_000).call(repo)
    refute result.ok
    assert_equal 'pdf_too_large', result.code
  end

  def test_a_full_disk_stops_renders_before_anything_is_cloned
    repo = repository
    result = Preview::Renderer.new(tmpdir: @dir,
                                   command: fake_renderer('never', 'should not run', success: true),
                                   resolver: LOCAL, min_free_bytes: 10**18).call(repo)
    refute result.ok
    assert_equal 'disk_full', result.code
    refute_includes result.detail.to_s, 'should not run'
  end
end

class RepositoryTest < RendererTest
  def test_a_repository_without_paper_md_is_refused_before_rendering
    repo = repository(name: 'no-paper', paper: false)
    result = render(repo, command: fake_renderer('never', 'should not run', success: true))
    assert_equal 'no_paper', result.code
    refute_includes result.detail.to_s, 'should not run'
  end

  def test_a_repository_that_cannot_be_cloned
    result = render(File.join(@dir, 'does-not-exist'),
                    command: fake_renderer('never', 'x', success: true))
    assert_equal 'unreachable_repository', result.code
    refute_empty result.detail
  end

  def test_invisible_characters_are_removed_before_rendering
    # The renderer gets the character count, so a paper that arrived with a bidi mark is
    # cleaned rather than refused -- and the author never learns about it, which is the point.
    repo = repository(paper_md: "---\ntitle: A paper\n---\n\nGroup\u200E 2\n")
    seen = File.join(@dir, 'paper-md-as-rendered')
    command = File.join(@dir, 'gen-pdf-inspect')
    File.write(command, "#!/bin/sh\ncp \"$1/paper.md\" #{seen}\necho pdf > \"$2\"\nexit 0\n")
    File.chmod(0o755, command)
    result = render(repo, command: command)
    assert result.ok, "the render should have run, got #{result.code}"
    text = File.read(seen, encoding: 'UTF-8')
    refute_includes text, "\u200E", 'the bidi mark reached the renderer'
    assert_includes text, 'Group 2' 
  end
end

class SuccessTest < RendererTest
  def test_a_render_is_staged_and_counted
    repo = repository
    staged = []
    result = render(repo, command: fake_renderer('ok', '', success: true, writes_pdf: true)) do |id, paper_dir, pdf, url|
      staged << [id, paper_dir, pdf, url]
    end
    assert result.ok
    assert_equal 'paper/paper.md', result.paper_md
    assert_equal 4, result.bytes    # "pdf\n"
    assert_equal result.id, staged.first[0]
    assert_equal paper_dir = staged.first[1], File.join(@dir, result.id, 'paper-repo', 'paper')
    assert_equal repo, staged.first[3]
    assert_operator result.seconds, :>=, 0
  end
end

# The invariant: one failure, two presentations, the same words.  This is what the extraction
# is for -- an author reading the page and an assistant reading the JSON must be told the same
# thing, and a new code must appear in both without anybody remembering to add it twice.
class SameWordsTest < RendererTest
  def test_both_interfaces_say_the_same_thing_about_the_same_failure
    repo = repository
    result = render(repo, command: fake_renderer('unicode',
      '! LaTeX Error: Unicode character ≥ (U+2265) not set up for use with LaTeX.'))

    # what the HTML error page shows
    page = {message: result.message, hint: result.hint, detail: result.detail}
    # what /api/gen-pdf answers
    body = JSON.parse(JSON.generate(
      PreviewAPI.problem_body(result.as_problem, meta: {took_ms: 1, request_id: 'r'},
                             next_calls: [{method: 'POST', href: '/api/gen-pdf'}])))
    api = {message: body['message'], hint: body['hint'], detail: body['data']['problem']['detail']}

    assert_equal page, api
    assert_equal 'partial', body['meta']['state']
    refute_empty body['next']
  end

  def test_every_code_the_renderer_can_emit_has_words
    codes = Preview::Problems::CLASSIFIERS.map(&:first) +
            %w[no_paper unreachable_repository missing_repository not_github invalid_json]
    codes.each do |code|
      entry = Preview::Problems.fetch(code)
      refute_equal code.tr('_', ' '), entry['message'], "#{code} has no message of its own"
      refute_empty entry['hint'], "#{code} has no hint: nobody can act on it"
    end
  end
end

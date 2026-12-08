# lib/problems.rb --- every way this service can say "no", in one dictionary
#
# There are two interfaces here: a person's page and a program's JSON, and they must never
# disagree about what went wrong.  So the words live in one place, and each caller renders
# them its own way:
#
#   HTML   the message, and the hint under it
#   JSON   {code, message, hint} in the envelope
#
# `hint` is the part that matters: the caller of the API is often an assistant that has to
# decide what to change before trying again, and "LaTeX exited 1" is not a thing it can act
# on.  `detail` (where a caller supplies one) is the renderer's own output, verbatim -- useful
# to reason over, never a substitute for a sentence.

module Preview
  module Problems
    # Reading the request, and reading the repository.
    REPOSITORY = {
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
      'invalid_json' => {
        'message' => 'The request body is not valid JSON.',
        'hint'    => 'Send a JSON object, e.g. {"repository": "https://github.com/owner/repo"}.'
      },

      # Rendering.  Each of these has been met at least once, which is why it is named: a
      # generic "the PDF could not be produced" sends the author to the LaTeX log.
      'no_paper' => {
        'message' => 'The repository has no paper.md.',
        'hint'    => 'A BioHackrXiv paper is a directory with paper.md, its paper.bib and its ' \
                     'figures. The YAML header of paper.md needs biohackathon_name, ' \
                     'biohackathon_url, biohackathon_location and git_url.'
      },
      'missing_metadata' => {
        'message' => 'The paper.md header is missing a field the renderer requires.',
        'hint'    => 'The YAML header needs biohackathon_name, biohackathon_url, ' \
                     'biohackathon_location and git_url. See ' \
                     'https://github.com/biohackrxiv/publication-template for a working one.'
      },
        'latex_unicode' => {
          'message' => 'The paper contains a character LaTeX cannot typeset.',
          'hint'    => 'Write the mathematics with LaTeX commands (\\geq for ≥, \\leq for ≤, ' \
                       '\\mu for μ) or as plain ASCII (>=). An accent written as a combining ' \
                       'mark (a letter followed by U+0300-U+036F) cannot be composed by pdfTeX: ' \
                       'write the precomposed character (í, é, ü) or the plain letter. ' \
                       'Invisible characters pasted from Word or from a PDF are removed for ' \
                       'you; visible symbols are not.'
        },
      'latex_undefined' => {
        'message' => 'The paper uses a LaTeX command that is not defined.',
        'hint'    => 'A command from a package the template does not load. Use the commands ' \
                     'pandoc and the BioHackrXiv template support, or ask the board to add ' \
                     'the package.'
      },
      # Cost control.  Each of these exists so that one caller cannot spend what belongs to
      # everybody: the CPU of the machine, the disk of the data partition.
      'render_busy' => {
        'message' => 'The service is rendering other papers and cannot start another now.',
        'hint'    => 'A preview takes seconds; try again in a minute. Papers are rendered one ' \
                     'or two at a time on purpose, so that a busy day is a queue rather than ' \
                     'an outage.'
      },
      'render_budget' => {
        'message' => 'The service has rendered as many papers as it will this hour.',
        'hint'    => 'This is a ceiling that exists so the service survives a flood: it is not ' \
                     'about one caller. Existing previews and deposits keep working; try again ' \
                     'later.'
      },
      'deposit_budget' => {
        'message' => 'This address has submitted as many papers as it may this hour.',
        'hint'    => 'Each submission mails the editorial board, so a limit is a kindness to ' \
                     'them. If you are submitting several papers, write to the board and they ' \
                     'will raise it.'
      },
      'repository_too_large' => {
        'message' => 'The repository is too large to preview.',
        'hint'    => 'Only the sources are needed: paper.md, paper.bib and the figures. ' \
                     'Large data files belong in Zenodo or another archive and can be named ' \
                     'in the paper.'
      },
      'pdf_too_large' => {
        'message' => 'The rendered PDF is too large to serve.',
        'hint'    => 'Usually a figure: a diagram exported as a huge PNG or a photo that ' \
                     'should be downsampled. A paper is a few megabytes at most.'
      },
      'disk_full' => {
        'message' => 'There is not enough room to render a paper right now.',
        'hint'    => 'This one is ours, not the submitter\'s: the service is low on disk and ' \
                     'will render again once space is freed.'
      },
      'render_timeout' => {
        'message' => 'The paper took too long to render and was stopped.',
        'hint'    => 'A render is stopped after a few minutes. A paper that needs longer is '                      'usually looping in TeX (a \\loop, a runaway \\foreach) or including a '                      'figure that is enormous. Render it locally to see where it stops.'
      },
      'render_failed' => {
        'message' => 'The PDF could not be produced.',
        'hint'    => 'The renderer failed without a diagnosis this service recognises. The ' \
                     'detail is the renderer\'s own output; a paper that renders locally but ' \
                     'not here is worth reporting.'
      }
    }.freeze

    NOT_FOUND = {
      'no_such_render' => {
        'message' => 'Nothing is staged under that id.',
        'hint'    => 'A preview lives in a temporary directory: it is removed once the paper ' \
                     'is deposited, and it does not survive a restart of the service. Render ' \
                     'the repository again.'
      }
    }.freeze

    ALL = REPOSITORY.merge(NOT_FOUND).freeze

    # CLASSIFIERS turns renderer output into one of the codes above.  Order matters: the
    # first pattern that matches wins, so the specific ones come before the general.
    # Matching loosely is deliberate -- this is a recognition of symptoms we have seen, not a
    # parse of LaTeX's diagnostics.
    CLASSIFIERS = [
      ['latex_unicode',    /Unicode character .{1,4} \((U\+[0-9A-Fa-f]{4,6})\) not set up for use with LaTeX/],
      ['latex_undefined',  /Undefined control sequence/],
      ['missing_metadata', /(biohackathon_[a-z_]+ field is missing|MarkdownError)/],
      ['render_timeout',   /\[stopped after \d+s\]/],
      ['render_failed',    /(! LaTeX Error|Error producing PDF|Failed to generate)/]
    ].freeze

    # The character LaTeX refused, named in the message.  "A character LaTeX cannot typeset"
    # leaves an author hunting through thirty-nine pages; the code point and the character
    # itself is all they need -- and it is what tells us which line belongs in the template's
    # mapping table next.
    UNICODE_IN_OUTPUT = /Unicode character (.{1,6}?) \((U\+[0-9A-Fa-f]{4,6})\) not set up/

    def self.named_character(text)
      match = UNICODE_IN_OUTPUT.match(text)
      return {} unless match
      character = match[1].to_s.strip
      codepoint = match[2].to_s.upcase
      {
        'character' => character,
        'codepoint' => codepoint,
        'message' => "The paper contains a character LaTeX cannot typeset: #{codepoint}" \
                     "#{character.empty? ? '' : " (#{character})"}."
      }
    end

    # classify answers {code, detail} for a renderer's failure output.  The detail keeps the
    # whole output: an assistant can read it, and a person can paste it into a bug report.
    def self.classify(output)
      # What a renderer writes is bytes, and a paper may carry Latin-1 or a byte that is not
      # text at all.  A String tagged US-ASCII (which is what `Open3` hands back when the
      # process has no locale) raises "invalid byte sequence in US-ASCII" the moment a regexp
      # touches it -- so the text is made valid UTF-8 here, once, before anything looks at it.
      text = output.to_s.dup.force_encoding(Encoding::UTF_8).scrub
      code = CLASSIFIERS.find { |_code, pattern| text =~ pattern }&.first || 'render_failed'
      # The same keys `fetch` answers with, so a caller never has to know which of the two
      # produced the words it is printing.
      words = fetch(code).merge('code' => code.to_s, 'detail' => text.strip)
      words.merge!(named_character(text)) if code == 'latex_unicode'
      words
    end

    # fetch returns the entry for a code, and never nil: an unknown code is still answered
    # with something a caller can print.
    def self.fetch(code)
      ALL[code.to_s] || {'message' => code.to_s.tr('_', ' '), 'hint' => ''}
    end

    # problem builds the body both interfaces use: the code, the words, and whatever the
    # caller needs to identify its own request (the repository it sent, the detail).
    def self.problem(code, extra = {})
      entry = fetch(code)
      {code: code.to_s, message: entry['message'], hint: entry['hint']}.merge(extra)
    end
  end
end

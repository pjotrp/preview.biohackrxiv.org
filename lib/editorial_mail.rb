# Mail to the editorial board.
#
# The service does not send mail itself.  It submits to the mail server on port
# 587 with its own credentials, and that server relays the message: it is the
# address SPF authorises for thebird.nl and it is the host that holds the DKIM key.
# A message sent straight from here would arrive unsigned and unaligned, and with
# DMARC at p=quarantine it would be filed as junk -- so the relay is not a
# convenience, it is what makes the mail arrive at all.
#
# Everything is configuration from the environment.  Nothing is defaulted to a
# host or an address that would silently send unsigned mail: the defaults only
# name the mail server, and the password and the CA have no defaults.
require 'net/smtp'
require 'openssl'
require 'securerandom'
require 'time'

module EditorialMail
  class NotConfigured < StandardError; end
  class DeliveryFailed < StandardError; end

  # Only connection details are defaulted.  The secret and the certificate are
  # not: a missing one is a configuration error, not a reason to fall back to
  # something that works by accident.
  DEFAULTS = {
    host: 'mailx.thebird.nl',
    port: 587,
    user: 'xivpub',
    from: 'bhxiv@thebird.nl',
    to: 'pat@thebird.nl',
    helo: 'preview.biohackrxiv.org'
  }.freeze

  module_function

  def config
    {
      host: ENV['SMTP_HOST'] || DEFAULTS[:host],
      port: (ENV['SMTP_PORT'] || DEFAULTS[:port]).to_i,
      user: ENV['SMTP_USER'] || DEFAULTS[:user],
      password: ENV['SMTP_PASSWORD'].to_s,
      ca: ENV['SMTP_CA'].to_s,
      from: ENV['SMTP_FROM'] || DEFAULTS[:from],
      to: ENV['EDITOR_EMAIL'] || DEFAULTS[:to],
      helo: ENV['SMTP_HELO'] || DEFAULTS[:helo]
    }
  end

  # What is missing, in the operator's terms.  Returned rather than raised so the
  # page can say it instead of showing a stack trace to a submitter.
  def problems
    c = config
    found = []
    found << 'SMTP_PASSWORD is not set' if c[:password].empty?
    if c[:ca].empty?
      found << 'SMTP_CA is not set (the mail server certificate to verify against)'
    elsif !File.exist?(c[:ca])
      found << "SMTP_CA=#{c[:ca]} does not exist"
    end
    found
  end

  # RFC 2047 for the subject: paper titles carry accents, dashes and Greek letters,
  # and a raw one would be mangled by the first mail client that reads it.
  def encode_header(text)
    value = text.to_s.gsub(/[\r\n]+/, ' ').strip
    return value if value.ascii_only?

    "=?UTF-8?B?#{[value].pack('m0')}?="
  end

  # The body is base64 rather than 8bit so that the message is 7-bit clean end to
  # end: no SMTP server in the path has to advertise 8BITMIME for a UTF-8 title to
  # survive.
  def encode_body(text)
    [text.to_s.gsub(/\r?\n/, "\r\n")].pack('m').scan(/.{1,76}/).join("\r\n")
  end

  def message(subject:, body:, to: nil)
    c = config
    to ||= c[:to]
      [
        "From: BioHackrXiv <#{c[:from]}>",
        "Reply-To: #{c[:from]}",
        "To: #{to}",
        "Subject: #{encode_header(subject)}",
        "Date: #{Time.now.utc.strftime('%a, %d %b %Y %H:%M:%S +0000')}",
        "Message-ID: <#{SecureRandom.hex(12)}.editorial@thebird.nl>",
        'MIME-Version: 1.0',
        'Content-Type: text/plain; charset=utf-8',
        'Content-Transfer-Encoding: base64',
        'Auto-Submitted: auto-generated',
        '',
        encode_body(body)
      ].join("\r\n") + "\r\n"
  end

  # STARTTLS verified against the certificate named in SMTP_CA, then AUTH PLAIN,
  # then one message.  Net::SMTP checks the hostname on the certificate whenever
  # verification is on, so the pin also has to match mailx.thebird.nl.
  def deliver(subject:, body:, to: nil)
    pending = problems
    raise NotConfigured, "mail is not configured: #{pending.join('; ')}" if pending.any?

    c = config
    to ||= c[:to]
    payload = message(subject: subject, body: body, to: to)

    store = OpenSSL::X509::Store.new
    store.add_file(c[:ca])
    context = OpenSSL::SSL::SSLContext.new
    context.verify_mode = OpenSSL::SSL::VERIFY_PEER
    context.cert_store = store

    smtp = Net::SMTP.new(c[:host], c[:port])
    smtp.open_timeout = 20
    smtp.read_timeout = 60
    smtp.enable_starttls(context)
    smtp.start(c[:helo], c[:user], c[:password], :plain) do |session|
      session.send_message(payload, c[:from], to)
    end
    { 'to' => to, 'subject' => subject, 'at' => Time.now.utc.iso8601 }
  rescue NotConfigured
    raise
  rescue Net::SMTPAuthenticationError, Net::SMTPServerBusy, Net::SMTPFatalError,
         Net::SMTPSyntaxError, Net::SMTPUnknownError, Net::OpenTimeout, Net::ReadTimeout,
         OpenSSL::SSL::SSLError, SystemCallError, SocketError, IOError => e
    # The token, the password and the address are not in this message; the server's
    # own words are, because they are what tells "wrong password" (535) apart from
    # "deferred" (451 Try again later).
    raise DeliveryFailed, "#{e.class}: #{e.message}"
  end
end

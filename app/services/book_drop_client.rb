# frozen_string_literal: true

require "net/http"
require "openssl"
require "securerandom"
require "socket"
require "stringio"
require "timeout"
require "uri"

class BookDropClient
  class Error < StandardError; end
  class ConnectionError < Error; end
  class NotConfiguredError < Error; end
  class InvalidCodeError < Error; end
  class UnsupportedFileError < Error; end
  class ResponseError < Error; end

  CODE_PATTERN = /\A[23456789ACDEFGHJKLMNPRSTUVWXYZ]{4}\z/
  SUPPORTED_EXTENSIONS = %w[.epub .mobi .azw3 .pdf .txt .html .cbz .cbr .png .jpg .jpeg].freeze
  UPLOAD_TIMEOUT_SECONDS = 300

  NETWORK_ERRORS = [
    SocketError, EOFError, IOError, Net::OpenTimeout, Net::ReadTimeout,
    Net::WriteTimeout, Net::ProtocolError, OpenSSL::SSL::SSLError, SystemCallError
  ].freeze

  class MultipartBody
    attr_reader :length, :boundary

    def initialize(file:, filename:, code:, content_type:)
      @boundary = "Shelfarr#{SecureRandom.hex(24)}"
      safe_filename = filename.to_s
        .encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "_")
        .gsub(/[[:cntrl:]\\"]/, "_")
      safe_filename = "ebook" if safe_filename.blank?

      @parts = [
        StringIO.new("--#{boundary}\r\nContent-Disposition: form-data; name=\"key\"\r\n\r\n#{code}\r\n".b),
        StringIO.new(
          "--#{boundary}\r\n" \
          "Content-Disposition: form-data; name=\"file\"; filename=\"#{safe_filename}\"\r\n" \
          "Content-Type: #{content_type}\r\n\r\n".b
        ),
        file,
        StringIO.new("\r\n--#{boundary}--\r\n".b)
      ]
      @length = @parts.sum { |part| part.equal?(file) ? file.size : part.size }
    end

    def read(length = nil, output = nil)
      length ||= 16 * 1024
      return output ? output.replace("".b) : "".b if length.zero?

      result = +"".b
      while result.bytesize < length && (part = @parts.first)
        chunk = part.read(length - result.bytesize)
        if chunk.nil? || chunk.empty?
          @parts.shift
        else
          result << chunk.b
        end
      end

      return nil if result.bytesize.zero?

      output ? output.replace(result) : result
    end
  end

  def self.configured?
    SettingsService.configured?(:bookdrop_url)
  end

  def self.supported_file?(filename)
    SUPPORTED_EXTENSIONS.include?(File.extname(filename.to_s).downcase)
  end

  def upload(code:, file:, filename:)
    normalized_code = code.to_s.strip.upcase
    unless CODE_PATTERN.match?(normalized_code)
      raise InvalidCodeError, "Enter the four-character code shown on the receiving device."
    end
    unless self.class.supported_file?(filename)
      raise UnsupportedFileError, "BookDrop can only receive a single ebook file in a supported format."
    end

    endpoint = upload_endpoint
    body = MultipartBody.new(
      file: file,
      filename: filename,
      code: normalized_code,
      content_type: Marcel::MimeType.for(name: filename) || "application/octet-stream"
    )
    request = Net::HTTP::Post.new(endpoint.uri)
    request["Accept"] = "application/json"
    request["User-Agent"] = "Shelfarr/1.0"
    request["X-Requested-With"] = "XMLHttpRequest"
    request["Content-Type"] = "multipart/form-data; boundary=#{body.boundary}"
    request["Content-Length"] = body.length.to_s
    request.body_stream = body

    response = Net::HTTP.start(
      endpoint.host,
      endpoint.port,
      use_ssl: endpoint.use_ssl?,
      ipaddr: endpoint.ipaddr,
      open_timeout: 10,
      read_timeout: UPLOAD_TIMEOUT_SECONDS,
      write_timeout: UPLOAD_TIMEOUT_SECONDS
    ) { |http| http.request(request) }

    raise ResponseError, response_error_message(response) unless response.is_a?(Net::HTTPSuccess)

    true
  rescue OutboundUrlGuard::BlockedUrlError => error
    raise ConnectionError, "Refused to contact BookDrop: #{error.message}"
  rescue *NETWORK_ERRORS => error
    raise ConnectionError, "Could not reach BookDrop (#{error.class}). Check the service URL and that BookDrop is running."
  end

  private

  def upload_endpoint
    base_url = SettingsService.get(:bookdrop_url).to_s.strip
    raise NotConfiguredError, "BookDrop is not configured in Shelfarr settings." if base_url.blank?

    base_uri = URI.parse(base_url)
    if base_uri.userinfo.present? || base_uri.query.present? || base_uri.fragment.present?
      raise ConnectionError, "BookDrop URL must not contain credentials, a query, or a fragment."
    end

    base_uri.path = "#{base_uri.path.to_s.chomp("/")}/upload"
    OutboundUrlGuard.validate!(base_uri.to_s, allow_private: true)
  rescue URI::InvalidURIError => error
    raise ConnectionError, "BookDrop URL is invalid: #{error.message}"
  end

  def response_error_message(response)
    case response.code.to_i
    when 400, 404
      "BookDrop rejected the code. Check that it is current and displayed on the receiving device."
    when 413
      "BookDrop rejected the ebook because it exceeds the upload size limit."
    when 429
      "BookDrop is rate limiting uploads. Try again shortly."
    when 503
      "BookDrop is busy. Try again shortly."
    when 507
      "BookDrop has reached its temporary upload storage limit."
    else
      "BookDrop upload failed (HTTP #{response.code})."
    end
  end
end

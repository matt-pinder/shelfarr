# frozen_string_literal: true

require "test_helper"

class BookDropClientTest < ActiveSupport::TestCase
  setup do
    SettingsService.set(:bookdrop_url, "http://book-drop:3001")
  end

  test "uploads supported ebooks as multipart with the normalized device code" do
    upload_request = nil
    multipart = +"".b
    http = Object.new
    http.define_singleton_method(:request) do |request|
      upload_request = request
      while (chunk = request.body_stream.read(8192))
        multipart << chunk
      end
      Net::HTTPCreated.new("1.1", "201", "Created")
    end
    endpoint = OutboundUrlGuard::ValidatedUrl.new(URI("http://book-drop:3001/upload"), "127.0.0.1")
    validate_endpoint = lambda do |url, allow_private:|
      assert_equal "http://book-drop:3001/upload", url
      assert allow_private
      endpoint
    end
    start_http = ->(_host, _port, **_options, &block) { block.call(http) }

    Tempfile.create([ "bookdrop", ".epub" ]) do |file|
      file.write("ebook bytes")
      file.flush
      file.rewind

      OutboundUrlGuard.stub(:validate!, validate_endpoint) do
        Net::HTTP.stub(:start, start_http) do
          assert BookDropClient.new.upload(code: " a2cd ", file:, filename: "Sample.epub")
        end
      end
    end

    assert_equal "XMLHttpRequest", upload_request["X-Requested-With"]
    assert_match %r{\Amultipart/form-data; boundary=Shelfarr}, upload_request["Content-Type"]
    assert_equal multipart.bytesize.to_s, upload_request["Content-Length"]
    assert_includes multipart, "name=\"key\"\r\n\r\nA2CD"
    assert_includes multipart, "filename=\"Sample.epub\""
    assert_includes multipart, "ebook bytes"
  end

  test "rejects invalid codes before contacting BookDrop" do
    Tempfile.create([ "bookdrop", ".epub" ]) do |file|
      error = assert_raises(BookDropClient::InvalidCodeError) do
        BookDropClient.new.upload(code: "0000", file:, filename: "Sample.epub")
      end

      assert_match "four-character code", error.message
    end
  end

  test "rejects unsupported file extensions" do
    Tempfile.create([ "bookdrop", ".zip" ]) do |file|
      error = assert_raises(BookDropClient::UnsupportedFileError) do
        BookDropClient.new.upload(code: "A2CD", file:, filename: "archive.zip")
      end

      assert_match "single ebook file", error.message
    end
  end
end

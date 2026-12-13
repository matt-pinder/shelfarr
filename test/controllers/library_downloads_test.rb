# frozen_string_literal: true

require "test_helper"
require "zip"

class LibraryDownloadsTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_as(users(:one))
    @root = Dir.mktmpdir("library-downloads")
    SettingsService.set(:ebook_output_path, @root)
    @path = File.join(@root, "Uploaded.epub")
    File.binwrite(@path, "uploaded ebook bytes")
    @book = Book.create!(title: "Uploaded", author: "Author", book_type: :ebook, file_path: @path)
  end

  teardown do
    FileUtils.remove_entry(@root)
  end

  test "upload-only book has a download link without creating a request" do
    assert_no_difference "Request.count" do
      get library_path(@book)
    end
    assert_response :success
    assert_select "a[href='/library/#{@book.id}/download']", text: /Download/
    assert_select "body", text: /no associated download request/, count: 0
  end

  test "signed-in user downloads upload-only bytes without request provenance" do
    assert_no_difference "Request.count" do
      get "/library/#{@book.id}/download"
    end
    assert_response :success
    assert_equal "uploaded ebook bytes", response.body
    assert_includes response.headers["Content-Disposition"], "attachment"
  end

  test "download requires authentication" do
    sign_out
    get "/library/#{@book.id}/download"
    assert_response :redirect
  end

  test "unacquired books are unavailable" do
    @book.update!(file_path: nil)
    get "/library/#{@book.id}/download"
    assert_response :not_found
  end

  test "missing file redirects back to library details" do
    File.unlink(@path)
    get "/library/#{@book.id}/download"
    assert_redirected_to library_path(@book)
    assert_equal "File not found on server", flash[:alert]
  end

  test "configured roots do not authorize a sibling path" do
    sibling = Dir.mktmpdir("library-downloads-outside")
    outside = File.join(sibling, "private.epub")
    File.binwrite(outside, "private bytes")
    @book.update!(file_path: outside)
    get "/library/#{@book.id}/download"
    assert_redirected_to library_path(@book)
    assert_equal "Invalid file path", flash[:alert]
    assert_not_includes response.body, "private bytes"
  ensure
    FileUtils.remove_entry(sibling) if sibling
  end

  test "upload-only ebook directories download original EPUB bytes with UTF-8 filenames" do
    directory = File.join(@root, "book")
    FileUtils.mkdir_p(directory)
    File.binwrite(File.join(directory, "Überblick.epub"), "German bytes")
    @book.update!(file_path: directory)

    get "/library/#{@book.id}/download"

    assert_response :success
    assert_equal "application/epub+zip", response.media_type
    assert_equal "German bytes", response.body
    disposition = response.headers.fetch("Content-Disposition")
    assert_includes disposition, "attachment"
    assert_includes disposition, "berblick.epub"
    assert_match(/(?:%C3%9C|Überblick)/i, disposition)
  end

  test "folder-backed ebooks download EPUB rather than ZIP or cover art" do
    directory = File.join(@root, "book")
    FileUtils.mkdir_p(File.join(directory, "editions"))
    File.binwrite(File.join(directory, "editions", "book.mobi"), "mobi bytes")
    File.binwrite(File.join(directory, "editions", "book.epub"), "epub bytes")
    File.binwrite(File.join(directory, "cover.jpg"), "cover bytes")
    @book.update!(file_path: directory)

    get download_library_path(@book)

    assert_response :success
    assert_equal "epub bytes", response.body
    assert_includes response.headers["Content-Disposition"], "book.epub"
    assert_not_equal "application/zip", response.media_type
  end

  test "folder-backed ebooks with only a MOBI download that MOBI" do
    directory = File.join(@root, "mobi-book")
    FileUtils.mkdir_p(directory)
    File.binwrite(File.join(directory, "book.mobi"), "mobi bytes")
    @book.update!(file_path: directory)

    get download_library_path(@book)

    assert_response :success
    assert_equal "mobi bytes", response.body
    assert_includes response.headers["Content-Disposition"], "book.mobi"
  end

  test "ebook selection never follows a file outside the authorized download roots" do
    directory = File.join(@root, "escaped-ebook")
    FileUtils.mkdir_p(directory)
    outside = Dir.mktmpdir("private-ebook")
    File.binwrite(File.join(outside, "secret.epub"), "secret contents")
    File.symlink(File.join(outside, "secret.epub"), File.join(directory, "book.epub"))
    @book.update!(file_path: directory)

    get download_library_path(@book)

    assert_redirected_to library_path(@book)
    refute_includes response.body, "secret contents"
  ensure
    FileUtils.rm_rf(outside) if outside
  end

  test "ebook folders without supported book files still download as ZIP" do
    directory = File.join(@root, "metadata-only")
    FileUtils.mkdir_p(directory)
    File.binwrite(File.join(directory, "cover.jpg"), "cover bytes")
    @book.update!(file_path: directory)

    get download_library_path(@book)

    assert_response :success
    assert_equal "application/zip", response.media_type
  end

  test "audiobook ZIP includes a naturally ordered playlist without changing the source" do
    directory = File.join(@root, "audio")
    FileUtils.mkdir_p(File.join(directory, "Disc 2"))
    File.binwrite(File.join(directory, "chapter 10.mp3"), "tenth")
    File.binwrite(File.join(directory, "chapter 2.mp3"), "second")
    File.binwrite(File.join(directory, "Disc 2", "chapter 1.m4b"), "disc")
    File.binwrite(File.join(directory, "book.epub"), "companion ebook")
    SettingsService.set(:audiobook_output_path, @root)
    @book.update!(file_path: directory, book_type: :audiobook)

    get download_library_path(@book)

    assert_response :success
    assert_equal "application/zip", response.media_type
    Zip::File.open_buffer(StringIO.new(response.body)) do |archive|
      names = archive.entries.map(&:name)
      assert_includes names, "playlist.m3u"
      refute_includes names, "book.epub"
      assert_equal "#EXTM3U\n./chapter 2.mp3\n./chapter 10.mp3\n./Disc 2/chapter 1.m4b\n",
        archive.get_input_stream("playlist.m3u").read
    end
    refute File.exist?(File.join(directory, "playlist.m3u"))
  end

  test "audiobook ZIP retains an existing playlist without adding a second one" do
    directory = File.join(@root, "has-playlist")
    FileUtils.mkdir_p(directory)
    File.binwrite(File.join(directory, "chapter 1.mp3"), "audio")
    File.binwrite(File.join(directory, "my-list.M3U"), "#EXTM3U\nchapter 1.mp3\n")
    SettingsService.set(:audiobook_output_path, @root)
    @book.update!(file_path: directory, book_type: :audiobook)

    get download_library_path(@book)

    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body)) do |archive|
      assert_includes archive.entries.map(&:name), "my-list.M3U"
      refute_includes archive.entries.map(&:name), "playlist.m3u"
    end
  end

  test "the entire library root cannot be bundled" do
    @book.update!(file_path: @root)
    get "/library/#{@book.id}/download"
    assert_redirected_to library_path(@book)
    assert_includes flash[:alert], "cannot be downloaded as a bundle"
  end
end

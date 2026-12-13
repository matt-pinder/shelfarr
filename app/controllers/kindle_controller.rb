# frozen_string_literal: true

# A small, script-free catalog for older Kindle browsers. Keep normal session
# authentication and the existing pinned-file download checks.
class KindleController < ActionController::Base
  include Authentication
  include LibraryFileDownload

  FORMATS = %w[azw azw3 prc mobi txt].freeze
  CONVERTIBLE_FORMATS = KindleConversionService::INPUT_FORMATS
  AVAILABLE_FORMATS = (FORMATS + CONVERTIBLE_FORMATS).freeze
  # Older Kindle models can read MOBI, so prefer an existing copy before
  # converting. Rich source formats come before plain text and PDF.
  FORMAT_PRIORITY = %w[mobi azw prc azw3 epub fb2 docx odt html rtf txt pdf djvu].freeze
  PAGE_SIZE = 25
  MAX_DIRECTORY_ENTRIES = 500
  MAX_DIRECTORY_DEPTH = 5

  def index
    response.headers["Cache-Control"] = "private, no-store"
    @query = params[:q].to_s.strip.first(200)
    @page = params[:page].to_i.clamp(1, 1_000_000)
    books = Book.acquired.ebooks
    if @query.present?
      term = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
      books = books.where("title LIKE :term OR author LIKE :term", term: term)
    end
    ranked = books.select("books.*, ROW_NUMBER() OVER (" \
      "PARTITION BY LOWER(TRIM(books.title)), LOWER(TRIM(COALESCE(books.author, ''))) " \
      "ORDER BY #{format_priority_sql}, books.id) AS kindle_rank")
    @books = Book.from("(#{ranked.to_sql}) books").where("kindle_rank = 1")
      .order(Arel.sql("created_at DESC, id DESC"))
      .offset((@page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
    @next_page = @books.length > PAGE_SIZE
    @books = @books.first(PAGE_SIZE)
    @downloads = @books.to_h { |book| [ book.id, kindle_file_for(book) ] }
  end

  def download
    @book = Book.acquired.ebooks.find(params[:id])
    selected = kindle_file_for(@book)
    raise ActiveRecord::RecordNotFound if selected.nil? || RemoteResult.failed?(selected)

    boundary, input_format = selected

    if CONVERTIBLE_FORMATS.include?(input_format)
      file = KindleConversionService.call(boundary: boundary,
        input_format: input_format, book: @book)
      send_pinned_file(file, filename: "book-#{@book.id}.mobi", type: "application/x-mobipocket-ebook")
    else
      send_single_file(boundary, @book)
    end
  rescue KindleConversionService::Error => error
    Rails.logger.warn "[Kindle] Conversion failed for book ##{@book&.id}: #{error.message}"
    redirect_to kindle_path, alert: "This book could not be converted. Please try another file."
  rescue LibraryFileDownload::UnsafeDownloadPathError, Errno::ENOENT, SystemCallError, ArgumentError
    head :not_found
  end

  private

  def format_priority_sql
    "CASE #{FORMAT_PRIORITY.each_with_index.map { |format, rank|
      "WHEN LOWER(books.file_path) LIKE '%.#{format}' THEN #{rank}"
    }.join(" ")} ELSE #{FORMAT_PRIORITY.length} END"
  end

  def kindle_file_for(book)
    boundary = canonical_download_boundary(book.file_path)
    return authorized_kindle_file(book.file_path, boundary) if boundary.kind == :file
    return if boundary.target == boundary.root

    best = nil
    stack = [ [ boundary.target, 0 ] ]
    scanned = 0
    until stack.empty?
      directory, depth = stack.pop
      Dir.each_child(directory) do |name|
        scanned += 1
        return best if scanned > MAX_DIRECTORY_ENTRIES

        path = File.join(directory, name)
        stat = File.lstat(path)
        if stat.directory?
          stack << [ path, depth + 1 ] if depth < MAX_DIRECTORY_DEPTH
          next
        end
        next unless stat.file? || stat.symlink?

        candidate = authorized_kindle_file(path)
        next if candidate.nil? || RemoteResult.failed?(candidate)

        best = candidate if best.nil? || format_rank(candidate.last) < format_rank(best.last)
        return best if format_rank(best.last).zero?
      end
    end
    best
  rescue UnsafeDownloadPathError, FileCopyService::UnsafePathError,
    SystemCallError, ArgumentError => error
    RemoteResult::Failed.new(error)
  end

  def authorized_kindle_file(path, boundary = nil)
    format = File.extname(path).delete_prefix(".").downcase
    return unless AVAILABLE_FORMATS.include?(format)

    boundary ||= canonical_download_boundary(path)
    return unless boundary.kind == :file

    [ boundary, format ]
  rescue UnsafeDownloadPathError, FileCopyService::UnsafePathError,
    SystemCallError, ArgumentError => error
    RemoteResult::Failed.new(error)
  end

  def format_rank(format)
    FORMAT_PRIORITY.index(format) || FORMAT_PRIORITY.length
  end

  def download_book
    @book
  end

  def download_failure_location
    kindle_path
  end
end

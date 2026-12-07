# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'asciidoctor'
require 'asciidoctor-pdf'
require_relative '../lib/asciidoctor-pdf-mathjax'
require_relative 'pdf_comparison'

Minitest::Test = MiniTest::Unit::TestCase unless defined? Minitest::Test

class TestAsciidoctorPdfMathjax < Minitest::Test
  # package.json is gitignored. The suite installs the MathJax 4 packages the renderer requires.
  # Neo-Euler is a font extension in MathJax 4; the other entries are the fonts the examples select.
  MATHJAX_PACKAGES = %w[
    @mathjax/src@4.1.3
    @mathjax/mathjax-tex-font@4.1.3
    @mathjax/mathjax-stix2-font@4.1.3
    @mathjax/mathjax-asana-font@4.1.3
    @mathjax/mathjax-modern-font@4.1.3
    @mathjax/mathjax-pagella-font@4.1.3
    @mathjax/mathjax-termes-font@4.1.3
    @mathjax/mathjax-euler-font-extension@4.1.3
  ].join(' ')

  def self.ensure_mathjax
    return if @mathjax_ready

    unless system("npm install --silent --no-fund --no-audit --no-save #{MATHJAX_PACKAGES}")
      raise 'Failed to install MathJax 4 packages'
    end
    @mathjax_ready = true
  end

  def setup
    self.class.ensure_mathjax

    Asciidoctor::LoggerManager.logger = Logger.new(STDOUT)
    Asciidoctor::LoggerManager.logger.level = Logger::DEBUG
  end

  PDF_COMPARISON_DIFFERENT_MESSAGE = 'PDF files are different'
  # Log messages of the converter that tell whether a formula was embedded or fell back to its source
  EMBEDDED_INLINE_STEM = 'Successfully embedded stem inline'
  FAILED_INLINE_STEM = 'Error processing stem'
  STEM_SOURCES = %w[asciimath stem_asciimath latex stem_latex latex-mini]

  STEM_SOURCES.each do |testcase|
    define_method("test_that_conversion_of_#{testcase}_works") do
      verify_conversion_of(testcase)
    end
  end

  def test_that_conversion_with_custom_font_theme_works
    verify_conversion_of('stem_latex', {'pdf-theme' => 'custom-font'})
  end


  MATHJAX_FONTS = %w[TeX STIX-Web Asana-Math Neo-Euler Gyre-Pagella Gyre-Termes Latin-Modern]

  MATHJAX_FONTS.each do |testcase|
    define_method("test_that_conversion_of_latex_to_math_font_#{testcase}_works") do
      verify_conversion_of('latex-mini', {'math-font' => testcase})
    end
  end

  def test_that_quotes_in_inline_asciimath_do_not_break_the_paragraph
    logger = Asciidoctor::MemoryLogger.new
    Asciidoctor::LoggerManager.logger = logger
    input = <<~'--EOF--'
      :stem: asciimath

      A unit stem:[10 " N"] and an index stem:[x_"ref"] in one sentence.
      --EOF--

    Dir.mktmpdir do |dir|
      Asciidoctor.convert input, base_dir: dir, to_file: File.join(dir, 'quotes.pdf'), safe: :safe, backend: 'pdf'
    end

    parse_errors = logger.messages.select { |entry| entry[:message].to_s.include? 'failed to parse formatted text' }
    assert_empty parse_errors, 'A quote inside an inline formula broke the paragraph'
  end

  def test_that_a_font_path_relative_to_the_theme_directory_is_found
    logger = Asciidoctor::MemoryLogger.new
    logger.level = Logger::DEBUG
    Asciidoctor::LoggerManager.logger = logger
    input = <<~'--EOF--'
      :stem: asciimath

      A formula stem:[x^2] in a sentence.
      --EOF--

    # asciidoctor-pdf resolves ../fonts/roboto-light.ttf against the theme directory, not
    # against the working directory, which is the repository root here
    Dir.mktmpdir do |dir|
      Asciidoctor.convert input, base_dir: dir, to_file: File.join(dir, 'relative-font.pdf'), safe: :safe, backend: 'pdf',
                          attributes: { 'pdf-theme' => 'relative-font', 'pdf-themesdir' => File.join(__dir__, 'theme') }
    end

    embedded = logger.messages.select { |entry| entry[:message].to_s.include? 'Successfully embedded stem inline' }
    refute_empty embedded, 'The inline formula was not embedded as SVG'
  end

  def test_that_an_undefined_tex_command_falls_back_with_a_warning
    command = '\foo'
    formula = "#{command}{x}"

    messages = convert_inline_formulas(formula)

    refute embedded?(messages, formula), 'Embedded despite the error'
    assert failed?(messages, command), 'No warning logged'
  end

  def test_that_a_newcommand_does_not_carry_over_to_later_formulas
    command = '\myx'
    definition = "\\newcommand{#{command}}{X}#{command}"

    messages = convert_inline_formulas(definition, command)

    assert embedded?(messages, definition), 'Macro unusable in its formula'
    refute embedded?(messages, command), 'Macro leaked into a later formula'
    assert failed?(messages, command), 'No warning logged'
  end

  private

  def convert_inline_formulas(*formulas)
    logger = Asciidoctor::MemoryLogger.new
    logger.level = Logger::DEBUG
    Asciidoctor::LoggerManager.logger = logger
    input = formulas.map { |formula| "latexmath:[#{formula}]" }.join("\n\n")
    Dir.mktmpdir do |dir|
      Asciidoctor.convert input, base_dir: dir, to_file: File.join(dir, 'formulas.pdf'), safe: :safe, backend: 'pdf'
    end
    logger.messages.map { |entry| entry[:message].to_s }
  end

  def embedded?(messages, formula)
    messages.any? { |message| message.start_with?("#{EMBEDDED_INLINE_STEM} #{formula} ") }
  end

  def failed?(messages, fragment)
    messages.any? { |message| message.start_with?(FAILED_INLINE_STEM) && message.include?(fragment) }
  end

  def verify_conversion_of(case_name, extra_attributes = {})
    approved = false
    attributes_extension = extra_attributes.sort.map { |k, v| "#{k}--#{v.to_s.tr(' ', '_')}" }.join('---') if extra_attributes.any?
    test_case = attributes_extension.nil? ? case_name : "#{case_name}---#{attributes_extension}"
    received_pdf_file = "./test/verification/#{test_case}.received.pdf"
    verified_pdf_file = "./test/verification/#{test_case}.verified.pdf"
    adoc_file_path = "./test/verification/#{case_name}.adoc"
    adoc_file = open(adoc_file_path)
    attributes = {
      'root' => "#{Dir.pwd}/test/"
    }
    attributes.merge!(extra_attributes)
    Asciidoctor.convert adoc_file, to_file: received_pdf_file, safe: :safe, backend: 'pdf', require: 'asciidoctor-pdf-mathjax', attributes: attributes

    assert File.exist?(received_pdf_file), 'PDF file was not created'
    difference = PdfComparison.difference(verified_pdf_file, received_pdf_file)
    if difference
      flunk "#{PDF_COMPARISON_DIFFERENT_MESSAGE}: #{difference} (see #{File.expand_path(received_pdf_file)})"
    else
      approved = true
    end
  ensure
    adoc_file&.close
    File.delete(received_pdf_file) if approved && File.exist?(received_pdf_file)
  end
end

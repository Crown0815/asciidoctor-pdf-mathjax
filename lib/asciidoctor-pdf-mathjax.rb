require 'asciidoctor-pdf' unless Asciidoctor::Converter.for 'pdf'
require 'open3'
require 'json'
require 'tempfile'
require 'rexml/document'
require 'ttfunk'
require 'asciimath'

POINTS_PER_EX = 6
MATHJAX_DEFAULT_COLOR_STRING = "currentColor"
MATHJAX_DEFAULT_FONT_FAMILY = "TeX"

FALLBACK_FONT_SIZE = 12
FALLBACK_FONT_STYLE = 'normal'
FALLBACK_FONT_FAMILY = 'Arial'
FALLBACK_FONT_COLOR = '#000000'

class AsciidoctorPDFExtensions < (Asciidoctor::Converter.for 'pdf')
  register_for 'pdf'
  FontAttributes = Struct.new(:font_size, :font_color, :font_full_height, :font_baseline)

  # Log message prefixes. The tests look for them to tell an embedded formula from a fallback.
  EMBEDDED_BLOCK_STEM = 'Successfully embedded stem block (as latex)'
  FAILED_BLOCK_STEM = 'Failed to convert STEM to SVG'
  EMBEDDED_INLINE_STEM = 'Successfully embedded stem inline'
  FAILED_INLINE_STEM = 'Error processing stem'

  @tempfiles = []
  class << self
    attr_reader :tempfiles
  end

  def convert_stem(node)
    arrange_block node do |_|
      add_dest_for_block node if node.id

      latex_content = extract_latex_content(node.content, node.style.to_sym)
      math_font = node.document.attributes['math-font'] || MATHJAX_DEFAULT_FONT_FAMILY

      svg_output, error = stem_to_svg(latex_content, false, math_font)

      # noinspection RubyResolve
      code_padding = @theme.code_padding
      if svg_output.nil? || svg_output.empty?
        logger.warn "#{FAILED_BLOCK_STEM}: #{error} (Fallback to code block)"
        pad_box code_padding, node do
          theme_font :code do
            typeset_formatted_text [{ text: (guard_indentation latex_content), color: @font_color }],
                                   (calc_line_metrics @base_line_height),
                                   bottom_gutter: @bottom_gutters[-1][node]
          end
        end
      else
        svg_output = adjust_svg_color(svg_output, @font_color)
        svg_default_font_size = FALLBACK_FONT_SIZE

        svg_doc = REXML::Document.new(svg_output)
        svg_width = svg_doc.root.attributes['width'].to_f * POINTS_PER_EX || raise("No width found in SVG")

        scaling_factor = @font_size.to_f / svg_default_font_size
        svg_width = svg_width * scaling_factor

        svg_file = Tempfile.new(%w[stem .svg])
        begin
          svg_file.write(svg_output)
          svg_file.close

          pad_box code_padding, node do
            begin
              image_obj = image svg_file.path, position: :center, width: svg_width, height: nil
              logger.debug "#{EMBEDDED_BLOCK_STEM} #{latex_content} as SVG image" if image_obj
            rescue Prawn::Errors::UnsupportedImageType => e
              logger.warn "Unsupported image type error: #{e.message}"
            rescue StandardError => e
              logger.warn "Failed embedding SVG: #{e.message}"
            end
          end
        ensure
          svg_file.unlink
        end
      end
    end
    theme_margin :block, :bottom, (next_enclosed_block node)
  end

  def convert_inline_quoted(node)
    latex_content = extract_latex_content(node.text, node.type)
    return super if latex_content.nil?

    theme = (load_theme node.document)
    math_font = node.document.attributes['math-font'] || MATHJAX_DEFAULT_FONT_FAMILY
    font = analyze_embedding_font(node, theme)

    svg_output, error = stem_to_svg(latex_content, true, math_font)
    if svg_output.nil? || svg_output.empty?
      logger.warn "#{FAILED_INLINE_STEM}: #{error || 'No SVG output'}"
      return super
    end
    adjusted_svg, svg_width = adjust_svg_to_match_text(svg_output, font)
    tmp_svg = Tempfile.new(%w[stem- .svg])
    self.class.tempfiles << tmp_svg
    begin
      tmp_svg.write(adjusted_svg)
      tmp_svg.close

      logger.debug "#{EMBEDDED_INLINE_STEM} #{node.text} with font #{math_font} as SVG image"
      quoted_text = "<img src=\"#{tmp_svg.path}\" format=\"svg\" width=\"#{svg_width}\" alt=\"#{node.text.gsub('"', '&quot;')}\">"
      node.id ? %(<a id="#{node.id}">#{DummyText}</a>#{quoted_text}) : quoted_text
    rescue => e
      logger.warn "Failed to process SVG: #{e.message}"
      super
    end
  end

  private

  def extract_latex_content(content, type)
    content = content.strip.gsub("&amp;", "&").gsub("&lt;", "<").gsub("&gt;", ">")
    case type
    when :latexmath
      return content
    when :asciimath
      return AsciiMath.parse(content).to_latex
    else
      return nil
    end
  end

  def adjust_svg_color(svg_output, font_color)
    svg_output.gsub(MATHJAX_DEFAULT_COLOR_STRING, "##{font_color}")
  end

  def stem_to_svg(latex_content, is_inline, math_font)
    format = is_inline ? 'inline-TeX' : 'TeX'
    MathJaxServer.for(math_font).render(latex_content, format)
  end

  # One long-running render.js process per math font. Starting node and MathJax takes
  # seconds, rendering a formula takes milliseconds, so a document pays the start once.
  class MathJaxServer
    JS_SCRIPT = File.join(File.dirname(__FILE__), '../bin/render.js')

    @servers = {}

    def self.for(math_font)
      @servers[math_font] ||= new(math_font)
    end

    def initialize(math_font)
      @math_font = math_font
    end

    def render(latex_content, format)
      start unless @stdin
      @stdin.puts JSON.generate('math' => latex_content, 'format' => format, 'ex' => POINTS_PER_EX)
      @stdin.flush
      answer = read_answer
      [answer['svg'], answer['error']]
    rescue Errno::ENOENT => e
      [nil, "Node.js executable 'node' was not found. Please install Node.js and ensure 'node' is available on your PATH. Original error: #{e.message}"]
    rescue IOError, SystemCallError => e
      stop
      [nil, "MathJax process for font #{@math_font} failed: #{e.message}"]
    end

    private

    def start
      @stdin, @stdout, @wait_thr = Open3.popen2('node', JS_SCRIPT, '--server', @math_font)
      at_exit { stop }
    end

    # Skips anything else a dependency may print to stdout.
    def read_answer
      while (line = @stdout.gets)
        answer = JSON.parse(line) rescue nil
        return answer if answer.is_a?(Hash) && (answer.key?('svg') || answer.key?('error'))
      end
      raise IOError, 'render.js ended without an answer'
    end

    def stop
      return unless @stdin
      @stdin.close unless @stdin.closed?
      Process.kill('KILL', @wait_thr.pid) unless @wait_thr.join(5)
      @stdin = @stdout = @wait_thr = nil
    rescue SystemCallError
      @stdin = @stdout = @wait_thr = nil
    end
  end

  def adjust_svg_to_match_text(svg_content, font)

    svg_doc = REXML::Document.new(svg_content)
    svg_width = svg_doc.root.attributes['width'].to_f * POINTS_PER_EX || raise("No width found in SVG")
    svg_height = svg_doc.root.attributes['height'].to_f * POINTS_PER_EX || raise("No height found in SVG")
    view_box = svg_doc.root.attributes['viewBox']&.split(/\s+/)&.map(&:to_f) || raise("No viewBox found in SVG")
    svg_inner_offset = view_box[1]
    svg_inner_height = view_box[3]

    svg_default_font_size = FALLBACK_FONT_SIZE

    # Adjust SVG height and width so that math font matches embedding text
    scaling_factor = font.font_size.to_f / svg_default_font_size
    svg_width = svg_width * scaling_factor
    svg_height = svg_height * scaling_factor

    # Points per viewBox unit. Held constant so the glyphs keep the size MathJax produced.
    pt_per_unit = svg_height / svg_inner_height
    orig_top = svg_inner_offset
    orig_bottom = svg_inner_offset + svg_inner_height

    # Line-sized window with the math baseline (y = 0) on the text baseline.
    # Asciidoctor centers an inline image in the line when it is at most 1.5 line
    # heights tall, and bottom-aligns it otherwise. A window exactly the line height
    # crops any ink past the font ascender or descender (subscripts, denominators).
    line_units = font.font_full_height / pt_per_unit
    line_bottom = font.font_baseline / pt_per_unit
    line_top = line_bottom - line_units
    overflow_above = [line_top - orig_top, 0].max
    overflow_below = [orig_bottom - line_bottom, 0].max
    # Pad both sides equally so centering still leaves the baseline on the text baseline.
    extra = [overflow_above, overflow_below].max

    logger.debug "Original SVG height: #{svg_height.round(2)}, width: #{svg_width.round(2)}, inner height: #{svg_inner_height.round(2)}, inner offset: #{svg_inner_offset.round(2)}"
    fitted_height = (line_units + 2 * extra) * pt_per_unit
    if fitted_height <= font.font_full_height * 1.5
      svg_inner_offset = line_top - extra
      svg_inner_height = line_units + 2 * extra
      svg_height = fitted_height
    else
      svg_inner_offset = orig_top
      svg_inner_height = orig_bottom - orig_top
      svg_height = svg_inner_height * pt_per_unit
    end

    view_box[1] = svg_inner_offset
    view_box[3] = svg_inner_height
    svg_doc.root.attributes['viewBox'] = view_box.join(' ')
    svg_doc.root.attributes['height'] = "#{svg_height / POINTS_PER_EX}ex"
    svg_doc.root.attributes['width'] = "#{svg_width / POINTS_PER_EX}ex"
    svg_doc.root.attributes.delete('style')

    logger.debug "Adjusted SVG height: #{svg_height.round(2)}, width: #{svg_width.round(2)}, inner height: #{svg_inner_height.round(2)}, inner offset: #{svg_inner_offset.round(2)}"
    svg_output = adjust_svg_color(svg_doc.to_s, font.font_color)

    [svg_output, svg_width]
  rescue => e
    logger.warn "Failed to adjust SVG baseline: #{e.full_message}"
    nil # Fallback to the original if adjustment fails
  end

  def analyze_embedding_font(node, theme)
    node_context = find_font_context(node)
    logger.debug "Found font context #{node_context} for node #{node}"

    if node_context.is_a?(Asciidoctor::Section)
      level = node_context.level.next
      theme_key = "heading_h#{level}"
      if node_context.sectname == 'abstract'
        theme_key = 'abstract_title'
      end

      font_family = theme["#{theme_key}_font_family"] || theme['heading_font_family'] || theme['base_font_family'] || FALLBACK_FONT_FAMILY
      font_style = theme["#{theme_key}_font_style"] || theme['heading_font_style'] || theme['base_font_style'] || FALLBACK_FONT_STYLE
      font_size = theme["#{theme_key}_font_size"] || theme['heading_font_size'] || theme['base_font_size'] || FALLBACK_FONT_SIZE
      font_color = theme["#{theme_key}_font_color"] || theme['heading_font_color'] || theme['base_font_color'] || FALLBACK_FONT_COLOR
    elsif node_context
      if node_context.parent.is_a?(Asciidoctor::Section) && node_context.parent.sectname == 'abstract'
        theme_key = :abstract
      else
        theme_key = :base
      end

      font_family = nil
      font_style = nil
      font_size = nil
      font_color = nil
      converter = node_context.converter
      converter&.theme_font theme_key do
        font_family = converter.font_family || FALLBACK_FONT_FAMILY
        font_style = converter.font_style || FALLBACK_FONT_STYLE
        font_size = converter.font_size || FALLBACK_FONT_SIZE
        font_color = converter.font_color || FALLBACK_FONT_COLOR
      end
    else
      raise "No font context found for node #{node}"
    end

    # asciidoctor-pdf has already resolved the font catalog - against pdf-fontsdir, the theme
    # directory and its bundled fonts - and registered the files with Prawn. Use that file, so a
    # path relative to the theme directory is not looked up in the working directory.
    font_file = node.document.converter.font_families.dig(font_family, font_style.to_sym) if node.document.converter.respond_to?(:font_families)

    unless font_file && File.file?(font_file)
      # noinspection RubyResolve
      font_catalog = theme.font_catalog
      font_file = font_catalog[font_family][font_style.to_s]

      if font_file && !font_file.include?(File::SEPARATOR)
        font_file = File.join(node.document.attributes['pdf-fontsdir'], font_file)
      end
    end

    font = TTFunk::File.open(font_file)
    raise "Failed opening font file: #{font_file}" unless font

    if font.os2 && font.os2.ascent != 0
      ascender_height = font.os2.ascent.abs
      descender_height = font.os2.descent.abs
      line_gap = font.os2.line_gap
    else
      ascender_height = font.horizontal_header.ascent.abs
      descender_height = font.horizontal_header.descent.abs
      line_gap = font.horizontal_header.line_gap
    end

    ex_height = font.os2&.x_height

    unless ex_height
      logger.debug "'OS/2' table not found, falling back to estimating font x-height (ex) from glyph"

      cmap_table = font.cmap.tables.find { |table| table.format == 4 && table.platform_id == 3 && table.encoding_id == 1 || table.encoding_id == 10 }
      raise 'No suitable Unicode cmap table found' unless cmap_table

      glyph_id = cmap_table.code_map['x'.ord]
      raise "Glyph for 'x' not found" if glyph_id.nil? || glyph_id == 0

      glyph = font.glyph_outlines.for(glyph_id)
      raise 'Glyph data not available' unless glyph

      ex_height = glyph.y_max - glyph.y_min
    end
    logger.debug "Embedding Font: #{font_family} #{font_style}, x-height: #{ex_height}, ascender: #{ascender_height}, descender: #{descender_height}, line gap: #{line_gap}"

    units_per_em = font.header.units_per_em.to_f
    total_height = (descender_height.to_f + ascender_height.to_f + line_gap.to_f)

    embedding_text_height = total_height / units_per_em * font_size
    embedding_text_baseline_height = (descender_height.to_f + line_gap.to_f) / units_per_em * font_size

    FontAttributes.new(font_size, font_color, embedding_text_height, embedding_text_baseline_height)
  end

  def find_font_context(node)
    while node
      return node unless node.is_a?(Asciidoctor::Inline)
      node = node.parent
    end
    node
  end
end

# frozen_string_literal: true

require "zlib"

require_relative "tessel/version"
require_relative "tessel/named_colors"

module Tessel
  SIGNATURE = "\x89PNG\r\n\x1a\n".b.freeze

  class Error < StandardError
    # These errors are kinds of ArgumentError, and `rescue Error` catches them too.
    def self.===(error) = super || (equal?(Error) && [DecodeError, UnsupportedError, LimitError].any? { |kind| kind === error })
  end
  class DecodeError < ArgumentError
    attr_reader :offset, :chunk

    def initialize(message, offset: nil, chunk: nil)
      @offset = offset
      @chunk = chunk
      super(message)
    end
  end
  class UnsupportedError < ArgumentError; end
  class LimitError < ArgumentError; end

  module Color
    module_function

    def pack(value)
      bytes = case value
      when String
        binary = value.encoding == Encoding::BINARY
        return value if binary && value.bytesize == 4 && value.frozen?

        if !binary && !value.start_with?("#") && (named = NAMED[value.downcase])
          return named
        end

        # "#abc" and "blue" are text, but the bytes of a packed color may look like them.
        if value.bytesize == 4 && (binary || !value.match?(/\A(?:#|[a-z]{4}\z)/i))
          value.bytes
        else
        hex = value.delete_prefix("#")
        hex = hex.gsub(/./) { |digit| digit * 2 } if value.start_with?("#") && hex.length.between?(3, 4)
        raise ArgumentError, "color must be #rgb, #rgba, #rrggbb, #rrggbbaa, or a CSS name such as tomato, got #{value.inspect}" unless [6, 8].include?(hex.length) && hex.match?(/\A[0-9a-fA-F]+\z/)

        hex.scan(/../).map { |part| part.to_i(16) }
        end
      when Array
        raise TypeError, "color must contain 3 or 4 channels" unless [3, 4].include?(value.length)

        red, green, blue, alpha = value
        alpha = 255 if value.length == 3
        if Integer === red && Integer === green && Integer === blue && Integer === alpha &&
            red >= 0 && red < 256 && green >= 0 && green < 256 && blue >= 0 && blue < 256 && alpha >= 0 && alpha < 256
          return [red, green, blue, alpha].pack("C4").freeze
        end
        raise TypeError, "color channels must be integers" unless value.all? { |channel| channel.is_a?(Integer) }

        raise ArgumentError, "color channels must be between 0 and 255"
      else
        return pack(value.name) if value.is_a?(Symbol)

        if value.respond_to?(:to_bytes)
          Array(value.to_bytes)
        else
          raise TypeError, "color must be a string such as \"tomato\" or \"#ff6347\", or an array such as [255, 99, 71], got #{value.inspect}"
        end
      end
      bytes = bytes.dup
      bytes << 255 if bytes.length == 3
      raise TypeError, "color must contain 3 or 4 channels" unless bytes.length == 4
      raise ArgumentError, "color channels must be between 0 and 255" unless bytes.all? { |channel| channel.is_a?(Integer) && (0..255).cover?(channel) }

      bytes.pack("C*").b.freeze
    end
  end

  module Exif
    module_function

    def orientation(exif)
      short, long = { "II*\0" => %w[v V], "MM\0*" => %w[n N] }[exif&.byteslice(0, 4)]
      start = exif.byteslice(4, 4).unpack1(long) if short
      count = exif.byteslice(start, 2)&.unpack1(short) if start
      entry = (exif.byteslice(start + 2, count * 12) || "").unpack("a12" * count).find { |field| field.unpack1(short) == 0x112 } if count
      value = entry&.byteslice(8, 2)&.unpack1(short)
      value if value&.between?(1, 8)
    end
  end
  private_constant :Exif

  module Pixels
    module_function

    def rgba_from_rgb(bytes)
      return "".b if bytes.empty?

      bytes.unpack("a3" * (bytes.bytesize / 3)).join("\xFF".b) << 255
    end

    def rgba_from_gray(bytes)
      bytes.unpack("C*").map! { |value| (value * 0x01010100) | 0xFF }.pack("N*")
    end

    def samples(row, width, bit_depth)
      return row.unpack("n*") if bit_depth == 16
      return row.bytes if bit_depth == 8

      mask = (1 << bit_depth) - 1
      shifts = (0..8 - bit_depth).step(bit_depth).to_a.reverse
      row.each_byte.flat_map { |byte| shifts.map { |shift| (byte >> shift) & mask } }.first(width)
    end
  end
  private_constant :Pixels

  class Image
    attr_reader :width, :height, :metadata
    attr_accessor :icc_profile

    # The bytes of a piece that is checked for a single color.
    FLAT_RUN = 32 * 4
    # The bytes that blend at once, and the fewest for which that is faster than pixel by pixel.
    BLOCK = 65_536
    BLOCK_MINIMUM = 512
    private_constant :FLAT_RUN, :BLOCK, :BLOCK_MINIMUM

    def initialize(width, height, fill: [0, 0, 0, 0], metadata: {})
      @width = Integer(width)
      @height = Integer(height)
      raise ArgumentError, "width and height must be non-negative" if @width.negative? || @height.negative?

      @data = Color.pack(fill) * (@width * @height)
      @metadata = metadata.transform_keys(&:to_s).transform_values(&:to_s)
    end

    def self.from_rgba(width, height, bytes, metadata: {}, icc_profile: nil)
      width = Integer(width)
      height = Integer(height)
      raise ArgumentError, "width and height must be non-negative" if width.negative? || height.negative?
      bytes = String(bytes).b
      expected = width * height * 4
      raise ArgumentError, "RGBA byte length must be #{expected}" unless bytes.bytesize == expected

      image = allocate
      image.instance_variable_set(:@width, width)
      image.instance_variable_set(:@height, height)
      image.instance_variable_set(:@data, bytes.dup)
      image.instance_variable_set(:@metadata, metadata.transform_keys(&:to_s).transform_values(&:to_s))
      image.icc_profile = icc_profile
      image
    end

    def bytes
      @data.dup.freeze
    end

    alias to_rgba_bytes bytes

    # The default output would hold every pixel.
    def inspect
      "#<#{self.class} #{@width}x#{@height}>"
    end

    # Images are equal when they have the same size and pixels. Metadata does not count.
    # eql? and hash keep comparing identity, so an image stays a usable hash key while it is drawn on.
    def ==(other)
      equal?(other) || (other.is_a?(Image) && @width == other.width && @height == other.height &&
        @data == other.instance_variable_get(:@data))
    end

    def [](x, y)
      x = Integer(x)
      y = Integer(y)
      return nil unless x.between?(0, @width - 1) && y.between?(0, @height - 1)

      @data.byteslice((y * @width + x) * 4, 4).unpack("C4")
    end

    def []=(x, y, color)
      raise FrozenError, "can't modify frozen image" if frozen?

      x = Integer(x)
      y = Integer(y)
      return color unless x.between?(0, @width - 1) && y.between?(0, @height - 1)

      @data[((y * @width + x) * 4), 4] = Color.pack(color)
      color
    end

    def clear(color)
      raise FrozenError, "can't modify frozen image" if frozen?

      @data = Color.pack(color) * (@width * @height)
      self
    end

    def hspan(x0, x1, y, color, blend: :copy)
      fill_rect(x0, y, Integer(x1) - Integer(x0) + 1, 1, color, blend: blend)
    end

    def fill_rect(x, y, width, height, color, blend: :copy)
      raise FrozenError, "can't modify frozen image" if frozen?
      raise ArgumentError, "unknown blend: #{blend}; use :copy or :alpha" unless blend == :copy || blend == :alpha

      x, y, width, height = Integer(x), Integer(y), Integer(width), Integer(height)
      x0 = [x, 0].max
      y0 = [y, 0].max
      x1 = [x + width, @width].min
      y1 = [y + height, @height].min
      return self if x0 >= x1 || y0 >= y1

      packed = Color.pack(color)
      width = x1 - x0
      if blend == :copy || packed.getbyte(3) == 255
        row = width == 1 ? packed : packed * width
        while y0 < y1
          @data[((y0 * @width + x0) * 4), row.bytesize] = row
          y0 += 1
        end
      elsif width == 1 && y1 - y0 == 1
        # Smooth shapes draw most of their edge like this.
        blend_span((y0 * @width + x0) * 4, packed)
      elsif packed.getbyte(3).positive?
        if width < 4 || width * (y1 - y0) * 4 < BLOCK_MINIMUM
          row = packed * width
          (y0...y1).each do |row_y|
            target = (row_y * @width + x0) * 4
            blend_span(target, row) unless width >= 4 && blend_even(target, width * 4, packed)
          end
        else
          blend_rows((y0...y1).map { |row_y| (row_y * @width + x0) * 4 }, packed, width)
        end
      end
      self
    end

    def blit(source, dx, dy, sx: 0, sy: 0, w: nil, h: nil, blend: :alpha)
      raise FrozenError, "can't modify frozen image" if frozen?
      raise TypeError, "source must be a Tessel::Image" unless source.is_a?(Image)
      raise ArgumentError, "unknown blend: #{blend}; use :copy or :alpha" unless %i[copy alpha].include?(blend)

      source = source.dup if source.equal?(self)

      sx, sy, dx, dy = Integer(sx), Integer(sy), Integer(dx), Integer(dy)
      w = source.width - sx if w.nil?
      h = source.height - sy if h.nil?
      w, h = Integer(w), Integer(h)
      left = [-dx, -sx, 0].max
      count = [w, @width - dx, source.width - sx].min - left
      return self if count <= 0

      bytes = source.instance_variable_get(:@data)
      ([-dy, -sy, 0].max...[h, @height - dy, source.height - sy].min).each do |row|
        span = bytes.byteslice(((sy + row) * source.width + sx + left) * 4, count * 4)
        target = ((dy + row) * @width + dx + left) * 4
        blend == :copy ? @data[target, span.bytesize] = span : blend_span(target, span)
      end
      self
    end

    def blit_mask(mask, dx, dy, color)
      raise FrozenError, "can't modify frozen image" if frozen?
      raise TypeError, "mask must respond to width, height and bytes" unless mask.respond_to?(:width) && mask.respond_to?(:height) && mask.respond_to?(:bytes)

      red, green, blue, alpha = Color.pack(color).bytes
      dx, dy = Integer(dx), Integer(dy)
      width = mask.width
      left = [-dx, 0].max
      count = [width, @width - dx].min - left
      return self if count <= 0

      coverages = mask.bytes
      pixels = []
      blends = []
      ([-dy, 0].max...[coverages.bytesize / width, @height - dy].min).each do |row|
        index = row * width + left
        last = index + count
        offset = (dy + row) * @width + dx - row * width
        while index < last
          coverage = coverages.getbyte(index)
          start = index
          index += 1
          next if coverage.zero?

          index += 1 while index < last && coverages.getbyte(index) == coverage
          target = (offset + start) * 4
          if index - start == 1 && @data.getbyte(target + 3) == 255
            # Most pixels of a smooth edge. This is blend_span for one opaque pixel, without the call.
            blend = blends[coverage] ||= (alpha * coverage / 255).then { |weight| [red * weight, green * weight, blue * weight, 255 - weight] }
            rest = blend[3]
            @data.setbyte(target, (blend[0] + @data.getbyte(target) * rest) / 255)
            @data.setbyte(target + 1, (blend[1] + @data.getbyte(target + 1) * rest) / 255)
            @data.setbyte(target + 2, (blend[2] + @data.getbyte(target + 2) * rest) / 255)
            next
          end
          pixel = pixels[coverage] ||= [red, green, blue, alpha * coverage / 255].pack("C4")
          blend_span(target, index - start == 1 ? pixel : pixel * (index - start))
        end
      end
      self
    end

    def crop(x, y, width, height)
      result = Image.new(width, height)
      result.blit(self, 0, 0, sx: x, sy: y, w: width, h: height, blend: :copy)
      result.icc_profile = @icc_profile
      result
    end

    def flip_vertical
      result = Image.new(@width, @height, metadata: @metadata)
      (0...@height).each do |y|
        result.instance_variable_get(:@data)[y * @width * 4, @width * 4] = @data.byteslice((@height - y - 1) * @width * 4, @width * 4)
      end
      result.icc_profile = @icc_profile
      result
    end

    def flip_horizontal
      Image.from_rgba(@width, @height, pixel_rows.map { |row| row.reverse.pack("L*") }.join, metadata: @metadata, icc_profile: @icc_profile)
    end

    # Turns the image clockwise.
    def rotate(degrees)
      raise ArgumentError, "degrees must be a multiple of 90" unless degrees.is_a?(Numeric) && (degrees % 90).zero?

      case degrees % 360
      when 0 then dup
      when 90 then Image.from_rgba(@height, @width, pixel_rows.reverse.transpose.map { |row| row.pack("L*") }.join, metadata: @metadata, icc_profile: @icc_profile)
      when 180 then Image.from_rgba(@width, @height, @data.unpack("L*").reverse.pack("L*"), metadata: @metadata, icc_profile: @icc_profile)
      else Image.from_rgba(@height, @width, pixel_rows.transpose.reverse.map { |row| row.pack("L*") }.join, metadata: @metadata, icc_profile: @icc_profile)
      end
    end

    # The Exif orientation of the file, from 1 to 8. The pixels stay as stored, and 1 means upright.
    def orientation
      @orientation || 1
    end

    # Turns and flips the image as its orientation says, which is how viewers and browsers show it.
    def upright
      case orientation
      when 2 then flip_horizontal
      when 3 then rotate(180)
      when 4 then flip_vertical
      when 5 then flip_horizontal.rotate(270)
      when 6 then rotate(90)
      when 7 then flip_horizontal.rotate(90)
      when 8 then rotate(270)
      else dup
      end
    end

    def scale_nearest(width, height)
      width, height = Integer(width), Integer(height)
      raise ArgumentError, "dimensions must be non-negative" if width.negative? || height.negative?

      return Image.new(width, height, metadata: @metadata) if width.zero? || height.zero? || @width.zero? || @height.zero?

      columns = Array.new(width) { |x| x * @width / width }
      rows = (0...height).group_by { |y| y * @height / height }.map do |source_y, repeats|
        pixels = @data.byteslice(source_y * @width * 4, @width * 4).unpack("L*")
        columns.map { |source_x| pixels[source_x] }.pack("L*") * repeats.length
      end
      Image.from_rgba(width, height, rows.join, metadata: @metadata, icc_profile: @icc_profile)
    end

    def to_rgb_bytes
      template = "a3x" * @width
      Array.new(@height) { |y| @data.byteslice(y * @width * 4, @width * 4).unpack(template).join }.join.b
    end

    def write(path, **options)
      filename = path.respond_to?(:to_path) ? path.to_path : String(path)
      case File.extname(filename).downcase
      when ".png" then File.binwrite(filename, PNG.encode(self, **options))
      when ".ppm", ".pnm" then File.binwrite(filename, PPM.encode(self, **options))
      when ".bmp" then File.binwrite(filename, BMP.encode(self, **options))
      when ".jpg", ".jpeg" then File.binwrite(filename, JPEG.encode(self, **options))
      else raise UnsupportedError, "unknown image format: #{filename}; use .png, .jpg, .bmp, or .ppm"
      end
      filename
    end

    def initialize_copy(other)
      super
      @data = other.instance_variable_get(:@data).dup
      @metadata = other.metadata.dup
    end

    private

    def pixel_rows
      Array.new(@height) { |y| @data.byteslice(y * @width * 4, @width * 4).unpack("L*") }
    end

    # Blends a color over rows, first where they or their pieces have one color.
    def blend_rows(targets, color, width)
      size = width * 4
      rows = targets.reject { |target| blend_even(target, size, color) }
      return if rows.empty?

      pieces = if size > FLAT_RUN
        rows.flat_map { |target| (0...size).step(FLAT_RUN).map { |start| [target + start, [FLAT_RUN, size - start].min] } }
          .reject { |target, length| blend_even(target, length, color) }
      else
        rows.map { |target| [target, size] }
      end
      pixels = pieces.map { |target, length| @data.byteslice(target, length) }.join
      blended = pixels.bytesize >= BLOCK_MINIMUM && blend_opaque(pixels, color)
      return pieces.each { |target, length| blend_span(target, color * (length / 4)) } unless blended

      start = 0
      pieces.each do |target, length|
        @data[target, length] = blended.byteslice(start, length)
        start += length
      end
    end

    # Blends a color over pixels that all have the same color, or returns false.
    def blend_even(target, size, color)
      return false if @data.byteslice(target, size - 4) != @data.byteslice(target + 4, size - 4)

      blend_span(target, color)
      @data[target, size] = @data.byteslice(target, 4) * (size / 4)
      true
    end

    # Blends a color over opaque pixels, or returns nil if one is not opaque. As one Integer, thousands of
    # channels multiply at once. Each has 16 bits there, and (sum + (sum >> 8)) >> 8 is (sum - 1) / 255.
    def blend_opaque(pixels, color)
      red, green, blue, alpha = color.bytes
      output = []
      (0...pixels.bytesize).step(BLOCK) do |start|
        block = pixels.byteslice(start, BLOCK)
        size = block.bytesize
        value = block_integer(block)
        opaque = block_integer("\0\0\0\xFF".b * (size / 4))
        return if value & opaque != opaque

        low = block_integer("\xFF\0".b * (size / 2))
        even, odd = [[value, red, blue], [value >> 8, green, 255]].map do |channels, first, second|
          sums = ((channels & low) * (255 - alpha)) + block_integer([first * alpha + 1, second * alpha + 1].pack("v2") * (size / 4))
          ((sums + ((sums >> 8) & low)) >> 8) & low
        end
        output << Marshal.dump(even | (odd << 8)).byteslice(-size, size)
      end
      output.join
    end

    # Marshal stores an Integer as its bytes, from the lowest one, so this takes no time per digit.
    def block_integer(bytes)
      Marshal.load("\x04\bl+\x02".b << [bytes.bytesize / 2].pack("v") << bytes)
    end

    def blend_span(target, source)
      size = source.bytesize
      index = 0
      while index < size
        source_alpha = source.getbyte(index + 3)
        if source_alpha == 255
          start = index
          index += 4
          index += 4 while index < size && source.getbyte(index + 3) == 255
          @data[target + start, index - start] = source.byteslice(start, index - start)
          next
        end
        if source_alpha.positive?
          offset = target + index
          # Both weights are scaled by 255, so the division truncates only once.
          source_weight = source_alpha * 255
          destination_weight = @data.getbyte(offset + 3) * (255 - source_alpha)
          total = source_weight + destination_weight
          @data.setbyte(offset, (source.getbyte(index) * source_weight + @data.getbyte(offset) * destination_weight) / total)
          @data.setbyte(offset + 1, (source.getbyte(index + 1) * source_weight + @data.getbyte(offset + 1) * destination_weight) / total)
          @data.setbyte(offset + 2, (source.getbyte(index + 2) * source_weight + @data.getbyte(offset + 2) * destination_weight) / total)
          @data.setbyte(offset + 3, total / 255)
        end
        index += 4
      end
    end
  end

  module_function

  # Only JPEG files can come out smaller, so min_size changes nothing for the other formats.
  def decode(bytes, min_size: nil, **options)
    bytes = String(bytes).b
    return PNG.decode(bytes, **options) if bytes.start_with?(SIGNATURE)
    return PPM.decode(bytes, **options) if bytes.match?(PPM::MAGIC)
    return BMP.decode(bytes, **options) if bytes.start_with?("BM")
    return JPEG.decode(bytes, min_size: min_size, **options) if bytes.start_with?("\xFF\xD8\xFF".b)

    raise UnsupportedError, "unknown image format"
  end

  def read(path, **options)
    decode(File.binread(path), **options)
  end

  # Returns the width and the height that #read would, from the first bytes of the file.
  def size(path)
    File.open(path, "rb") { |file| Header.size(file) } or raise DecodeError, "invalid image header"
  end

  module Header
    PPM_FIELD = /(?:\s|#[^\n]*\n)+(\d+)/n
    private_constant :PPM_FIELD

    module_function

    # Returns nil when the header is broken.
    def size(file)
      start = file.read(26).to_s
      sides = if start.start_with?(SIGNATURE)
        start.byteslice(16..).unpack("N2") if start.byteslice(12, 4) == "IHDR"
      elsif start.start_with?("BM")
        short = start.byteslice(14, 4) == "\x0C\0\0\0".b
        start.byteslice(18..)&.unpack(short ? "S<2" : "l<2")&.map { |side| side&.abs }
      elsif start.match?(PPM::MAGIC)
        (start + file.read(65_536).to_s).match(/\AP[1-6]#{PPM_FIELD}#{PPM_FIELD}\s/n)&.captures&.map(&:to_i)
      elsif start.start_with?("\xFF\xD8\xFF".b)
        jpeg_size(file) or raise DecodeError, "invalid JPEG header"
      else
        raise UnsupportedError, "unknown image format"
      end
      sides if sides&.all? { |side| side&.positive? }
    end

    def jpeg_size(file)
      file.seek(2)
      loop do
        nil until file.readbyte == 0xFF
        marker = file.readbyte
        marker = file.readbyte while marker == 0xFF
        next if marker < 2 || marker.between?(0xD0, 0xD8)
        return if [0xD9, 0xDA].include?(marker)

        length = file.read(2)&.unpack1("n") or return
        # These hold tables, and the other markers of this range start a frame.
        return file.read(5)&.unpack("@1nn")&.reverse if marker.between?(0xC0, 0xCF) && ![0xC4, 0xC8, 0xCC].include?(marker)

        file.seek(length - 2, IO::SEEK_CUR)
      end
    rescue EOFError
      nil
    end
    private_class_method :jpeg_size
  end
  private_constant :Header
end

require_relative "tessel/quantize"
require_relative "tessel/jpeg"

module Tessel
  module PNG
    module Chunk
      module_function

      def write(io, type, data)
        type = String(type).b
        data = String(data).b
        raise ArgumentError, "PNG chunk type must be four bytes" unless type.bytesize == 4

        io << [data.bytesize].pack("N") << type << data << [Zlib.crc32(type + data)].pack("N")
      end
    end

    module Filters
      module_function

      # Sub, up, and the encoder's average and Paeth treat a whole row as one integer with
      # eight bits per byte, so a few operations replace a loop over the bytes.
      def unfilter(type, row, previous, bpp)
        raise DecodeError, "unknown PNG filter: #{type}" unless type.between?(0, 4)
        return row.b if type.zero? || row.empty?

        case type
        when 1
          low, high = bit_masks(row.bytesize)
          value = to_integer(row)
          # Doubling the shift turns the additions into a running sum.
          shift = bpp * 8
          while shift < row.bytesize * 8
            value = add_bytes(value, value >> shift, low, high)
            shift *= 2
          end
          to_row(value, row.bytesize)
        when 2 then to_row(add_bytes(to_integer(row), to_integer(previous), *bit_masks(row.bytesize)), row.bytesize)
        when 3 then unfilter_average(row.bytes, previous, bpp)
        when 4 then unfilter_paeth(row.bytes, previous, bpp)
        end
      end

      def filter(type, row, previous, bpp)
        raise ArgumentError, "unknown PNG filter: #{type}" unless type.between?(0, 4)
        return row.b if type.zero? || row.empty?

        low, high = bit_masks(row.bytesize)
        value = to_integer(row)
        left = value >> (bpp * 8)
        up = to_integer(previous)
        predictor = case type
        when 1 then left
        when 2 then up
        when 3 then (left & up) + (((left ^ up) >> 1) & low)
        when 4 then predict_paeth(left, up, up >> (bpp * 8), row.bytesize)
        end
        to_row(subtract_bytes(value, predictor, low, high), row.bytesize)
      end

      def unfilter_average(bytes, previous, bpp)
        prior = previous ? previous.bytes : Array.new(bytes.length, 0)
        size = bytes.length
        bpp.times do |index|
          left = 0
          while index < size
            bytes[index] = left = (bytes[index] + (left + prior[index]) / 2) & 255
            index += bpp
          end
        end
        bytes.pack("C*")
      end
      private_class_method :unfilter_average

      def unfilter_paeth(bytes, previous, bpp)
        prior = previous ? previous.bytes : Array.new(bytes.length, 0)
        size = bytes.length
        bpp.times do |index|
          left = 0
          upper_left = 0
          while index < size
            up = prior[index]
            if up != upper_left
              left_distance = up - upper_left
              up_distance = left - upper_left
              upper_left_distance = (left_distance + up_distance).abs
              left_distance = left_distance.abs
              up_distance = up_distance.abs
              if left_distance > up_distance || left_distance > upper_left_distance
                left = up_distance <= upper_left_distance ? up : upper_left
              end
              upper_left = up
            end
            bytes[index] = left = (bytes[index] + left) & 255
            index += bpp
          end
        end
        bytes.pack("C*")
      end
      private_class_method :unfilter_paeth

      # Predicts a whole row at once. Every byte gets a 16-bit lane, so that sums and comparisons fit.
      def predict_paeth(left, up, upper_left, size)
        half = (size + 1) / 2 * 16
        lanes = ((1 << (half * 2)) - 1) / 0xffff
        flags = lanes << 15
        bytes = ((1 << half) - 1) / 0xffff * 255
        left, up, upper_left = [left, up, upper_left].map { |row| (row & bytes) | ((row >> 8 & bytes) << half) }

        # The flag of a lane stays set where first >= second.
        at_least = ->(first, second) { ((first | flags) - second) & flags }
        # Replaces the lanes of first that have a flag.
        choose = ->(flagged, first, second) { first ^ ((first ^ second) & (flagged - (flagged >> 15))) }
        distance = lambda do |first, second|
          ordered = at_least.call(first, second)
          choose.call(ordered, second, first) - choose.call(ordered, first, second)
        end
        left_distance = distance.call(up, upper_left)
        up_distance = distance.call(left, upper_left)
        upper_left_distance = distance.call(left + up, upper_left << 1)

        nearest = choose.call(at_least.call(upper_left_distance, up_distance), upper_left, up)
        nearest = choose.call(at_least.call(up_distance, left_distance) & at_least.call(upper_left_distance, left_distance), nearest, left)
        (nearest & bytes) | ((nearest >> half) << 8)
      end
      private_class_method :predict_paeth

      # Marshal stores an Integer as 16-bit parts from the lowest one, which is faster than hexadecimal digits.
      # The type "l" and the count of parts before the bytes let it load nothing but an Integer.
      def to_integer(row)
        return 0 unless row

        parts = (row.bytesize + 1) / 2
        Marshal.load("\x04\bl+\x04".b << [parts].pack("V") << row.reverse << "\0")
      end
      private_class_method :to_integer

      # The added bit keeps leading zeros. Marshal stores numbers of less than four bytes in another way.
      def to_row(value, size)
        kept = [(size + 1) / 2 * 2, 4].max
        Marshal.dump(value | (1 << (kept * 8))).byteslice(-kept - 2, size).reverse
      end
      private_class_method :to_row

      def bit_masks(size)
        all = (1 << (size * 8)) - 1
        low = all / 255 * 127
        [low, all ^ low]
      end
      private_class_method :bit_masks

      # The top bit of each byte is handled apart so that no carry reaches the next byte.
      def add_bytes(first, second, low, high)
        ((first & low) + (second & low)) ^ ((first ^ second) & high)
      end
      private_class_method :add_bytes

      def subtract_bytes(first, second, low, high)
        ((first | high) - (second & low)) ^ ((first ^ second) & high) ^ high
      end
      private_class_method :subtract_bytes
    end

    module Encoder
      FILTERS = { none: [0], sub: [1], up: [2], average: [3], paeth: [4], adaptive: [0, 1, 2, 3, 4] }.each_value(&:freeze).freeze
      NEGATIVE_BYTES = (128..255).map(&:chr).join.freeze
      BYTE_COSTS = NEGATIVE_BYTES.bytes.map { |byte| 256 - byte }.pack("C*").gsub(/[\\^-]/n) { |char| "\\#{char}" }.freeze
      private_constant :FILTERS, :NEGATIVE_BYTES, :BYTE_COSTS

      module_function

      def encode(image, color_type: :rgba, filter: :none, level: Zlib::DEFAULT_COMPRESSION, metadata: image.metadata, icc_profile: image.icc_profile)
        raise TypeError, "image must be a Tessel::Image" unless image.is_a?(Image)
        raise ArgumentError, "PNG dimensions must be positive" unless image.width.positive? && image.height.positive?
        color_type = lossless_color_type(image, icc_profile) if color_type.to_sym == :auto
        type = { grayscale: 0, gray: 0, rgb: 2, palette: 3, gray_alpha: 4, rgba: 6 }.fetch(color_type.to_sym) { raise UnsupportedError, "unsupported PNG color type" }
        kinds = FILTERS.fetch(filter.to_sym) { raise ArgumentError, "unknown PNG filter: #{filter}; use #{FILTERS.keys.join(", ")}" }
        raw = "".b
        previous = nil
        data = image.instance_variable_get(:@data)
        channels = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }.fetch(type)
        colors, bit_depth, indexed_rows = index_colors(image) if type == 3
        (0...image.height).each do |y|
          rgba = data.byteslice(y * image.width * 4, image.width * 4)
          row = case type
          when 0 then rgba.bytes.each_slice(4).map { |r, g, b, _a| (0.299 * r + 0.587 * g + 0.114 * b).round }.pack("C*")
          when 2 then rgba.unpack("a3x" * image.width).join
          when 3 then indexed_rows[y]
          when 4 then rgba.bytes.each_slice(4).flat_map { |r, g, b, a| [(0.299 * r + 0.587 * g + 0.114 * b).round, a] }.pack("C*")
          else rgba
          end
          selected, filtered = choose_filter(kinds, row, previous, channels)
          raw << selected.chr << filtered
          previous = row
        end

        output = SIGNATURE.dup
        Chunk.write(output, "IHDR", [image.width, image.height, bit_depth || 8, type, 0, 0, 0].pack("N2C5"))
        Chunk.write(output, "iCCP", "ICC Profile\0\0".b + Zlib::Deflate.deflate(icc_profile)) if icc_profile && ![0, 4].include?(type)
        write_metadata(output, metadata)
        write_palette(output, colors) if colors
        Chunk.write(output, "IDAT", Zlib::Deflate.deflate(raw, level))
        Chunk.write(output, "IEND", "")
        output
      end

      # Gray images with more than 16 shades need no palette, because each shade already fits in a byte.
      # An RGB color profile does not fit a gray PNG file.
      def lossless_color_type(image, icc_profile)
        colors = image.bytes.unpack("N*").uniq
        opaque = colors.all? { |color| color & 255 == 255 }
        gray = !icc_profile && colors.all? { |color| color >> 8 == (color >> 24) * 0x10101 }
        return :palette if colors.length <= (gray && opaque ? 16 : 256)

        gray ? (opaque ? :gray : :gray_alpha) : (opaque ? :rgb : :rgba)
      end
      private_class_method :lossless_color_type

      def choose_filter(kinds, row, previous, channels)
        # Up and Paeth turn a repeated row into zeros, and adaptive output cannot beat that.
        if row == previous && (kinds.length > 1 || [2, 4].include?(kinds.first))
          zeros = "\0".b * row.bytesize
          return [kinds.length == 1 ? kinds.first : (row == zeros ? 0 : 2), zeros]
        end

        candidates = kinds.map { |kind| [kind, Filters.filter(kind, row, previous, channels)] }
        candidates.length == 1 ? candidates.first : candidates.min_by { |_, bytes| bytes.tr(NEGATIVE_BYTES, BYTE_COSTS).sum(0) }
      end
      private_class_method :choose_filter

      def index_colors(image)
        pixels = image.bytes.unpack("N*")
        # tRNS holds alpha for the first entries only, so translucent colors lead.
        colors = pixels.uniq.partition { |pixel| pixel & 255 < 255 }.flatten
        if colors.length > 256
          raise UnsupportedError, "palette PNG output supports at most 256 colors, but the image has #{colors.length} pairs of color and alpha; " \
            "use Tessel::Quantize.remap, and blit a translucent image onto an opaque one first"
        end

        bit_depth = [1, 2, 4, 8].find { |bits| colors.length <= 1 << bits }
        # As text, the digits of a row join into bytes, and pack fills up the last byte with zeros.
        digits = colors.each_with_index.to_h { |color, index| [color, index.to_s(2).rjust(bit_depth, "0")] }
        rows = pixels.each_slice(image.width).map { |row| [row.map { |pixel| digits[pixel] }.join].pack("B*") }
        [colors, bit_depth, rows]
      end
      private_class_method :index_colors

      def write_palette(output, colors)
        Chunk.write(output, "PLTE", colors.flat_map { |color| [color >> 24, (color >> 16) & 255, (color >> 8) & 255] }.pack("C*"))
        alphas = colors.map { |color| color & 255 }.take_while { |alpha| alpha < 255 }
        Chunk.write(output, "tRNS", alphas.pack("C*")) unless alphas.empty?
      end
      private_class_method :write_palette

      def write_metadata(output, metadata)
        metadata.each do |key, value|
          key = metadata_text(key)
          value = metadata_text(value)
          raise ArgumentError, "PNG metadata keys must not be empty or contain NUL" if key.empty? || key.include?("\0")

          if key.bytesize.between?(1, 79) && key.ascii_only? && value.encode("ISO-8859-1")
            Chunk.write(output, "tEXt", key.b + "\0".b + value.encode("ISO-8859-1").b)
          else
            Chunk.write(output, "iTXt", key.encode("UTF-8").b + "\0\0\0\0\0".b + value.encode("UTF-8").b)
          end
        rescue EncodingError
          Chunk.write(output, "iTXt", key.encode("UTF-8").b + "\0\0\0\0\0".b + value.encode("UTF-8").b)
        end
      end
      private_class_method :write_metadata

      def metadata_text(value)
        text = String(value).encode("UTF-8")
        raise ArgumentError, "PNG metadata must be valid text" unless text.valid_encoding?

        text
      rescue EncodingError
        raise ArgumentError, "PNG metadata must be valid text"
      end
      private_class_method :metadata_text
    end

    module Decoder
      module_function

      ADAM7 = [[0, 0, 8, 8], [4, 0, 8, 8], [0, 4, 4, 8], [2, 0, 4, 4], [0, 2, 2, 4], [1, 0, 2, 2], [0, 1, 1, 2]].each(&:freeze).freeze
      MAX_METADATA_BYTES = 1_048_576
      METADATA_LIMIT_MESSAGE = "PNG metadata exceeds limit; pass a larger max_metadata_bytes to read it"
      private_constant :METADATA_LIMIT_MESSAGE

      def decode(bytes, max_pixels: 16384 * 16384, max_metadata_bytes: MAX_METADATA_BYTES, verify_crc: true)
        bytes = String(bytes).b
        raise DecodeError, "invalid PNG signature" unless bytes.start_with?(SIGNATURE)
        raise ArgumentError, "max_metadata_bytes must be non-negative" unless max_metadata_bytes.is_a?(Integer) && !max_metadata_bytes.negative?

        chunks = []
        offset = SIGNATURE.bytesize
        while offset < bytes.bytesize
          raise DecodeError.new("truncated PNG chunk", offset: offset) if offset + 12 > bytes.bytesize
          length = bytes.byteslice(offset, 4).unpack1("N")
          type = bytes.byteslice(offset + 4, 4)
          raise DecodeError.new("invalid PNG chunk length", offset: offset, chunk: type) if length > 0x7fff_ffff
          raise DecodeError.new("invalid PNG chunk type", offset: offset, chunk: type) unless type.match?(/\A[A-Za-z]{4}\z/)
          data_start = offset + 8
          data_end = data_start + length
          raise DecodeError.new("truncated PNG chunk", offset: offset, chunk: type) if data_end + 4 > bytes.bytesize
          data = bytes.byteslice(data_start, length)
          actual_crc = bytes.byteslice(data_end, 4).unpack1("N")
          if verify_crc && Zlib.crc32(type + data) != actual_crc
            raise DecodeError.new("PNG CRC mismatch", offset: offset, chunk: type)
          end
          chunks << [type, data]
          offset = data_end + 4
          break if type == "IEND"
        end
        raise DecodeError.new("trailing data after IEND", offset: offset) unless offset == bytes.bytesize
        raise DecodeError, "PNG is missing IEND" unless chunks.last&.first == "IEND"
        raise DecodeError, "IEND must be empty" unless chunks.last[1].empty?
        raise DecodeError, "PNG is missing IDAT" unless chunks.any? { |type, _| type == "IDAT" }
        raise DecodeError, "PNG must have one IHDR" unless chunks.count { |type, _| type == "IHDR" } == 1
        idat_index = chunks.index { |type, _| type == "IDAT" }
        %w[PLTE tRNS].each do |type|
          positions = chunks.each_index.select { |index| chunks[index][0] == type }
          raise DecodeError, "duplicate PNG #{type} chunk" if positions.length > 1
          raise DecodeError, "invalid PNG chunk order" if positions.first && positions.first > idat_index
        end
        plte_index = chunks.index { |type, _| type == "PLTE" }
        trns_index = chunks.index { |type, _| type == "tRNS" }
        raise DecodeError, "invalid PNG chunk order" if plte_index && trns_index && trns_index < plte_index
        raise UnsupportedError, "unknown critical PNG chunk" if chunks.any? { |type, _| type.getbyte(0) < 97 && !%w[IHDR PLTE IDAT IEND].include?(type) }
        idat_started = false
        idat_ended = false
        chunks.each do |type, _|
          if type == "IDAT"
            raise DecodeError, "PNG IDAT chunks must be consecutive" if idat_ended
            idat_started = true
          elsif idat_started && type != "IEND"
            idat_ended = true
          end
        end
        parse(chunks, max_pixels: max_pixels, max_metadata_bytes: max_metadata_bytes)
      rescue Zlib::Error => e
        raise DecodeError, "invalid PNG data: #{e.message}"
      end

      def parse(chunks, max_pixels:, max_metadata_bytes:)
        raise DecodeError, "PNG is missing IHDR" unless chunks.first&.first == "IHDR"
        raise DecodeError, "invalid IHDR length" unless chunks.first[1].bytesize == 13
        width, height, bit_depth, color_type, compression, filter_method, interlace = chunks.first[1].unpack("N2C5")
        raise DecodeError, "invalid PNG dimensions" if width.zero? || height.zero?
        raise LimitError, "PNG dimensions exceed limit" if width > 16_384 || height > 16_384
        raise LimitError, "image exceeds pixel limit" if width * height > max_pixels
        raise DecodeError, "unsupported PNG compression or filter method" unless compression.zero? && filter_method.zero?
        valid_depths = { 0 => [1, 2, 4, 8, 16], 2 => [8, 16], 3 => [1, 2, 4, 8], 4 => [8, 16], 6 => [8, 16] }
        raise UnsupportedError, "unsupported PNG color type #{color_type}" unless valid_depths.key?(color_type)
        raise UnsupportedError, "unsupported PNG bit depth" unless valid_depths[color_type].include?(bit_depth)
        raise UnsupportedError, "unsupported PNG interlace method" unless [0, 1].include?(interlace)

        palette = chunks.find { |type, _| type == "PLTE" }&.last
        transparency = chunks.find { |type, _| type == "tRNS" }&.last
        raise DecodeError, "PNG palette is missing" if color_type == 3 && !palette
        raise DecodeError, "invalid PNG palette" if palette && (palette.empty? || palette.bytesize % 3 != 0 || palette.bytesize > 768)
        raise DecodeError, "PNG palette is not allowed" if palette && [0, 4].include?(color_type)
        raise DecodeError, "PNG palette exceeds bit depth" if palette && color_type == 3 && palette.bytesize / 3 > (1 << bit_depth)
        raise DecodeError, "invalid PNG transparency" if transparency && ((color_type == 3 && (!palette || transparency.bytesize > palette.bytesize / 3)) || (color_type == 0 && transparency.bytesize != 2) || (color_type == 2 && transparency.bytesize != 6) || [4, 6].include?(color_type))
        idat = chunks.select { |type, _| type == "IDAT" }.map(&:last).join
        raise DecodeError, "PNG is missing IDAT" if idat.empty?
        channels = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }.fetch(color_type)
        bits_per_pixel = channels * bit_depth
        row_bytes = (width * bits_per_pixel + 7) / 8
        expected = if interlace.zero?
          (row_bytes + 1) * height
        else
          ADAM7.sum do |x_start, y_start, x_step, y_step|
            pass_width = pass_size(width, x_start, x_step)
            pass_height = pass_size(height, y_start, y_step)
            pass_row_bytes = (pass_width * bits_per_pixel + 7) / 8
            pass_width.zero? || pass_height.zero? ? 0 : (pass_row_bytes + 1) * pass_height
          end
        end
        inflated = "".b
        inflater = Zlib::Inflate.new
        begin
          idat_offset = 0
          while idat_offset < idat.bytesize
            inflater.inflate(idat.byteslice(idat_offset, 16_384)) do |part|
              inflated << part
              raise LimitError, "PNG decompressed data exceeds expected size" if inflated.bytesize > expected
            end
            idat_offset += 16_384
          end
          inflater.finish do |part|
            inflated << part
            raise LimitError, "PNG decompressed data exceeds expected size" if inflated.bytesize > expected
          end
        ensure
          inflater.close
        end
        raise DecodeError, "PNG decompressed size mismatch" unless inflated.bytesize == expected

        pixels = pixel_table(bit_depth, color_type, palette, transparency)
        bpp = [1, bits_per_pixel / 8].max
        cursor = 0
        if interlace.zero?
          rgba = String.new(capacity: width * height * 4, encoding: Encoding::BINARY)
          previous = converted = nil
          zeros = "\0".b * row_bytes
          height.times do
            filter = inflated.getbyte(cursor)
            row = inflated.byteslice(cursor + 1, row_bytes)
            cursor += row_bytes + 1
            # Screenshots repeat many rows, and up and Paeth store a repeated row as zeros.
            decoded = previous && row == zeros && [2, 4].include?(filter) ? previous : Filters.unfilter(filter, row, previous, bpp)
            converted = rgba_row(decoded, width, bit_depth, color_type, pixels, transparency) unless decoded == previous
            rgba << converted
            previous = decoded
          end
        else
          rgba = "\0".b * (width * height * 4)
          ADAM7.each do |x_start, y_start, x_step, y_step|
            pass_width = pass_size(width, x_start, x_step)
            pass_height = pass_size(height, y_start, y_step)
            next if pass_width.zero? || pass_height.zero?
            pass_row_bytes = (pass_width * bits_per_pixel + 7) / 8
            previous = nil
            (0...pass_height).each do |pass_y|
              filter = inflated.getbyte(cursor)
              row = inflated.byteslice(cursor + 1, pass_row_bytes)
              cursor += pass_row_bytes + 1
              decoded = Filters.unfilter(filter, row, previous, bpp)
              row_start = ((y_start + pass_y * y_step) * width + x_start) * 4
              rgba_row(decoded, pass_width, bit_depth, color_type, pixels, transparency).unpack("a4" * pass_width).each_with_index do |pixel, x|
                rgba[row_start + x * x_step * 4, 4] = pixel
              end
              previous = decoded
            end
          end
        end
        image = Image.from_rgba(width, height, rgba, metadata: parse_metadata(chunks, max_metadata_bytes), icc_profile: parse_icc_profile(chunks, max_metadata_bytes))
        image.instance_variable_set(:@orientation, Exif.orientation(chunks.find { |type, _| type == "eXIf" }&.last))
        image
      end
      private_class_method :parse

      def pass_size(size, start, step)
        return 0 if start >= size

        (size - start + step - 1) / step
      end
      private_class_method :pass_size

      # Maps each grayscale or palette sample of up to 8 bits to its packed RGBA pixel.
      def pixel_table(bit_depth, color_type, palette, transparency)
        if color_type == 3
          alphas = transparency ? transparency.bytes : []
          palette.bytes.each_slice(3).with_index.map { |rgb, index| [*rgb, alphas[index] || 255].pack("C4").unpack1("L") }
        elsif color_type.zero? && bit_depth <= 8
          maximum = (1 << bit_depth) - 1
          transparent = transparency.unpack1("n") & maximum if transparency
          Array.new(maximum + 1) do |sample|
            value = (sample * 255 + maximum / 2) / maximum
            [value, value, value, sample == transparent ? 0 : 255].pack("C4").unpack1("L")
          end
        end
      end
      private_class_method :pixel_table

      def rgba_row(row, width, bit_depth, color_type, pixels, transparency)
        return row if color_type == 6 && bit_depth == 8
        return Pixels.rgba_from_rgb(row) if color_type == 2 && bit_depth == 8 && !transparency
        return Pixels.samples(row, width, bit_depth).map! { |sample| pixels[sample] || raise(DecodeError, "PNG palette index out of range") }.pack("L*") if pixels

        samples = Pixels.samples(row, width, bit_depth)
        values = bit_depth == 16 ? samples.map { |sample| (sample * 255 + 32_767) / 65_535 } : samples
        case color_type
        when 0, 2
          rgb = color_type.zero? ? values.flat_map { |value| [value, value, value] } : values
          rgba = Pixels.rgba_from_rgb(rgb.pack("C*"))
          if transparency
            transparent = transparency.unpack("n*")
            samples.each_slice(transparent.length).with_index { |color, x| rgba.setbyte(x * 4 + 3, 0) if color == transparent }
          end
          rgba
        when 4 then values.each_slice(2).flat_map { |gray, alpha| [gray, gray, gray, alpha] }.pack("C*")
        else values.pack("C*")
        end
      end
      private_class_method :rgba_row

      def parse_metadata(chunks, remaining)
        chunks.each_with_object({}) do |(type, data), metadata|
          case type
          when "tEXt", "zTXt"
            key, value = data.split("\0", 2)
            raise DecodeError, "invalid PNG #{type} chunk" unless key && !key.empty? && value
            raise LimitError, METADATA_LIMIT_MESSAGE if key.bytesize > remaining
            if type == "zTXt"
              raise DecodeError, "invalid PNG zTXt compression" unless value.getbyte(0) == 0
              value = inflate_metadata(value.byteslice(1..), remaining - key.bytesize)
            end
            raise LimitError, METADATA_LIMIT_MESSAGE if key.bytesize + value.bytesize > remaining
            remaining -= key.bytesize + value.bytesize
            metadata[key.force_encoding("ISO-8859-1").encode("UTF-8")] = value.force_encoding("ISO-8859-1").encode("UTF-8")
          when "iTXt"
            key, rest = data.split("\0", 2)
            raise DecodeError, "invalid PNG iTXt chunk" unless key && !key.empty? && rest && rest.bytesize >= 4
            compressed = rest.getbyte(0)
            raise DecodeError, "invalid PNG iTXt compression" unless [0, 1].include?(compressed) && rest.getbyte(1).zero?
            text = rest.byteslice(2..)
            language_end = text.index("\0")
            translated_end = text.index("\0", language_end + 1) if language_end
            raise DecodeError, "invalid PNG iTXt chunk" unless translated_end
            value = text.byteslice(translated_end + 1..)
            raise LimitError, METADATA_LIMIT_MESSAGE if key.bytesize > remaining
            value = inflate_metadata(value, remaining - key.bytesize) if compressed == 1
            raise LimitError, METADATA_LIMIT_MESSAGE if value.bytesize > remaining - key.bytesize
            remaining -= key.bytesize + value.bytesize
            value.force_encoding("UTF-8")
            raise DecodeError, "invalid PNG iTXt text" unless value.valid_encoding?
            key.force_encoding("UTF-8")
            raise DecodeError, "invalid PNG iTXt keyword" unless key.valid_encoding?
            metadata[key] = value
          end
        end
      end
      private_class_method :parse_metadata

      # A broken, large, or gray profile is ignored, because the pixels are readable without it.
      def parse_icc_profile(chunks, limit)
        data = chunks.find { |type, _| type == "iCCP" }&.last
        compressed = data&.split("\0", 2)&.last
        return unless compressed&.start_with?("\0")

        profile = inflate_metadata(compressed.byteslice(1..), limit)
        profile if profile.byteslice(16, 4) == "RGB "
      rescue LimitError, Zlib::Error
        nil
      end
      private_class_method :parse_icc_profile

      def inflate_metadata(data, limit)
        output = "".b
        inflater = Zlib::Inflate.new
        append = lambda do |part|
          raise LimitError, METADATA_LIMIT_MESSAGE if part.bytesize > limit - output.bytesize
          output << part
        end
        begin
          (0...data.bytesize).step(1024) { |offset| inflater.inflate(data.byteslice(offset, 1024), &append) }
          inflater.finish(&append)
        ensure
          # Closing a stream that has not ended prints a warning with -w.
          inflater.reset
          inflater.close
        end
        output
      end
      private_class_method :inflate_metadata
    end

    module_function

    def encode(image, **options)
      Encoder.encode(image, **options)
    end

    def decode(bytes, **options)
      Decoder.decode(bytes, **options)
    end
  end

  module PPM
    MAGIC = /\AP[1-6][\s#]/n

    module_function

    def encode(image, binary: true)
      rgb = image.to_rgb_bytes
      if binary
        "P6\n#{image.width} #{image.height}\n255\n".b + rgb
      else
        "P3\n#{image.width} #{image.height}\n255\n" + rgb.unpack("C*").each_slice(3).map { |pixel| pixel.join(" ") }.join("\n") + "\n"
      end
    end

    # Also reads the formats for gray (PGM) and for black and white images (PBM).
    def decode(bytes, max_pixels: 16384 * 16384)
      bytes = String(bytes).b
      raise DecodeError, "invalid PPM" unless bytes.match?(MAGIC)
      kind = bytes[1].to_i
      channels = (kind % 3).zero? ? 3 : 1
      bitmap = kind % 3 == 1
      cursor = 2
      token = lambda do
        loop do
          cursor += 1 while cursor < bytes.bytesize && bytes.getbyte(cursor).chr.match?(/\s/)
          if bytes.getbyte(cursor) == 35
            cursor += 1
            cursor += 1 while cursor < bytes.bytesize && bytes.getbyte(cursor) != 10
          else
            break
          end
        end
        start = cursor
        cursor += 1 while cursor < bytes.bytesize && !bytes.getbyte(cursor).chr.match?(/\s/)
        value = bytes.byteslice(start, cursor - start)
        raise DecodeError, "truncated PPM" if value.nil? || value.empty?
        raise DecodeError, "invalid PPM number" unless value.match?(/\A\d+\z/)
        value.to_i
      end
      width, height = token.call, token.call
      max = bitmap ? 1 : token.call
      raise DecodeError, "invalid PPM dimensions" unless width.positive? && height.positive? && max.between?(1, 65_535)
      raise LimitError, "image exceeds pixel limit" if width * height > max_pixels
      raise DecodeError, "truncated PPM header" if cursor >= bytes.bytesize
      cursor += bytes.byteslice(cursor, 2) == "\r\n" ? 2 : 1
      if bitmap
        return Image.from_rgba(width, height, Pixels.rgba_from_gray(gray_from_bits(bytes.byteslice(cursor..), width, height, packed: kind == 4)))
      end

      values = if kind > 3
        body = bytes.byteslice(cursor..)
        expected = width * height * channels * (max < 256 ? 1 : 2)
        raise DecodeError, "invalid PPM pixel data length" unless body.bytesize == expected
        return Image.from_rgba(width, height, rgba(body, channels)) if max == 255

        max < 256 ? body.bytes : body.unpack("n*")
      else
        cursor -= 1
        samples = Array.new(width * height * channels) { token.call }
        tail = bytes.byteslice(cursor..)
        raise DecodeError, "extra PPM samples" unless tail.match?(/\A(?:\s+|\#[^\n]*(?:\n|\z))*\z/)
        samples
      end
      raise DecodeError, "PPM sample exceeds maximum" if values.any? { |value| value > max }
      if max != 255
        values.map! { |value| (value * 255.0 / max).round }
      end
      Image.from_rgba(width, height, rgba(values.pack("C*"), channels))
    rescue StandardError => e
      raise e if e.is_a?(DecodeError) || e.is_a?(LimitError)
      raise DecodeError, "invalid PPM: #{e.message}"
    end

    def rgba(samples, channels) = channels == 3 ? Pixels.rgba_from_rgb(samples) : Pixels.rgba_from_gray(samples)

    # Returns a byte for each pixel. A bit that is set stands for black.
    def gray_from_bits(data, width, height, packed:)
      if packed
        row_size = (width + 7) / 8 * 8
        bits = data.unpack1("B*")
        raise DecodeError, "invalid PBM pixel data length" unless bits.size == row_size * height

        bits = Array.new(height) { |row| bits[row * row_size, width] }.join
      else
        bits = data.gsub(/#[^\n]*/n, "").gsub(/\s/n, "")
        raise DecodeError, "invalid PBM pixel data" unless bits.size == width * height && bits.match?(/\A[01]*\z/)
      end
      bits.b.tr("01", "\xFF\x00".b)
    end
    private_class_method :rgba, :gray_from_bits
  end

  module BMP
    # Compression 1 and 2 are run lengths, and 3 is color masks.
    COMPRESSIONS = { 1 => [0], 4 => [0, 2], 8 => [0, 1], 16 => [0, 3], 24 => [0], 32 => [0, 3] }.each_value(&:freeze).freeze
    RGB555 = [[10, 31], [5, 31], [0, 31], nil].each(&:freeze).freeze
    private_constant :COMPRESSIONS, :RGB555

    module_function

    def encode(image)
      row_size = (image.width * 4 + 3) & ~3
      pixel_size = row_size * image.height
      header = "BM".b + [54 + pixel_size, 0, 0, 54].pack("L<S<S<L<")
      info = [40, image.width, image.height, 1, 32, 0, pixel_size, 2835, 2835, 0, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
      pixels = (image.height - 1).downto(0).map do |y|
        image.instance_variable_get(:@data).byteslice(y * image.width * 4, image.width * 4).unpack("N*").map { |pixel| (pixel >> 8) | ((pixel & 255) << 24) }.pack("L<*")
      end.join
      header + info + pixels
    end

    def decode(bytes, max_pixels: 16384 * 16384)
      bytes = String(bytes).b
      bytes = widen_header(bytes) if bytes.start_with?("BM") && bytes.byteslice(14, 4) == "\x0C\0\0\0".b
      raise DecodeError, "invalid BMP" unless bytes.start_with?("BM") && bytes.bytesize >= 54
      offset = bytes.byteslice(10, 4).unpack1("L<")
      header_size = bytes.byteslice(14, 4).unpack1("L<")
      width, height, planes, depth, compression = bytes.byteslice(18, 16).unpack("l<l<S<S<L<")
      raise UnsupportedError, "unsupported BMP: #{depth} bits per pixel, compression #{compression}" unless header_size >= 40 && planes == 1 && COMPRESSIONS[depth]&.include?(compression)
      top_down = height.negative?
      height = height.abs
      raise DecodeError, "invalid BMP dimensions" unless width.positive? && height.positive?
      raise LimitError, "image exceeds pixel limit" if width * height > max_pixels
      raise DecodeError, "truncated BMP pixel data" if offset < 54 || offset > bytes.bytesize
      channels = compression == 3 ? mask_channels(bytes, header_size) : RGB555 if compression == 3 || depth == 16
      palette = palette(bytes, header_size, depth, offset) if depth <= 8
      if [1, 2].include?(compression)
        raise DecodeError, "compressed BMP must be stored bottom-up" if top_down
        bytes = decode_rle(bytes.byteslice(offset..), width, height, depth)
        depth = 8
        offset = 0
        row_size = width
      else
        row_size = ((width * depth + 31) / 32) * 4
        raise DecodeError, "truncated BMP pixel data" if offset + row_size * height > bytes.bytesize
      end
      output = "".b
      used_bits = 0
      height.times do |row|
        source_y = top_down ? row : height - row - 1
        data = bytes.byteslice(offset + source_y * row_size, (width * depth + 7) / 8)
        output << if palette
          Pixels.samples(data, width, depth).map { |index| palette[index] || raise(DecodeError, "BMP palette index out of range") }.pack("L*")
        elsif channels
          data.unpack(depth == 16 ? "S<*" : "L<*").flat_map do |pixel|
            channels.map { |shift, maximum| shift ? ((pixel >> shift & maximum) * 255 + maximum / 2) / maximum : 255 }
          end.pack("C*")
        elsif depth == 24
          data.reverse.unpack("a3" * width).reverse.join("\xFF".b) << 255
        else
          pixels = data.unpack("L<*")
          used_bits = pixels.reduce(used_bits, :|)
          pixels.map { |pixel| ((pixel << 8) & 0xffffff00) | (pixel >> 24) }.pack("N*")
        end
      end
      # Without color masks the fourth byte is often unused and left at zero.
      output = output.unpack("N*").map { |pixel| pixel | 255 }.pack("N*") if used_bits.between?(1, 0xffffff)
      Image.from_rgba(width, height, output)
    rescue StandardError => e
      raise e if e.is_a?(Tessel::Error) || e.is_a?(ArgumentError)
      raise DecodeError, "invalid BMP: #{e.message}"
    end

    # Rewrites the short OS/2 header, whose palette has three bytes per color, as the usual one.
    def widen_header(bytes)
      offset, _, width, height, planes, depth = bytes.unpack("@10L<L<S<4")
      raise DecodeError, "invalid BMP" unless depth && offset.between?(26, bytes.bytesize)

      colors = depth <= 8 ? bytes.byteslice(26, [3 << depth, offset - 26].min).scan(/.../mn) : []
      info = [40, width, height, planes, depth, 0, 0, 0, 0, colors.length, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
      "BM".b + [0, 0, 54 + colors.length * 4].pack("L<3") + info + colors.map { |color| color + "\0" }.join + bytes.byteslice(offset..)
    end
    private_class_method :widen_header

    def palette(bytes, header_size, depth, offset)
      count = bytes.byteslice(46, 4).unpack1("L<")
      count = 1 << depth if count.zero?
      start = 14 + header_size
      raise DecodeError, "invalid BMP palette" if count > 1 << depth || start + count * 4 > offset

      bytes.byteslice(start, count * 4).unpack("a4" * count).map { |color| (color.byteslice(0, 3).reverse << 255).unpack1("L") }
    end
    private_class_method :palette

    # Returns the bit offset and maximum of each RGBA channel, with nil for a missing alpha channel.
    def mask_channels(bytes, header_size)
      masks = bytes.byteslice(54, header_size >= 56 ? 16 : 12).unpack("L<*")
      raise DecodeError, "truncated BMP color masks" if masks.length < 3
      masks[3] = 0 if masks.length == 3
      masks.each_with_index.map do |mask, channel|
        next if channel == 3 && mask.zero?

        shift = (mask & -mask).bit_length - 1
        maximum = mask >> shift unless mask.zero?
        raise UnsupportedError, "unsupported BMP color masks" unless maximum && (maximum & (maximum + 1)).zero?

        [shift, maximum]
      end
    end
    private_class_method :mask_channels

    # Returns one palette index per byte. Pixels that the data skips keep index 0.
    def decode_rle(data, width, height, depth)
      rows = "\0".b * (width * height)
      x = y = cursor = 0
      while y < height
        count, value = data.byteslice(cursor, 2).to_s.bytes
        raise DecodeError, "truncated BMP pixel data" unless value
        cursor += 2
        if count.zero? && value < 3
          case value
          when 0
            x = 0
            y += 1
          when 1 then break
          when 2
            right, up = data.byteslice(cursor, 2).bytes
            raise DecodeError, "truncated BMP pixel data" unless up
            cursor += 2
            x += right
            y += up
          end
          next
        end

        if count.zero?
          count = value
          size = (count * depth + 7) / 8
          run = data.byteslice(cursor, size)
          raise DecodeError, "truncated BMP pixel data" unless run.bytesize == size
          run = Pixels.samples(run, count, 4).pack("C*") if depth == 4
          cursor += size + size % 2
        else
          run = depth == 4 ? ([value >> 4, value & 15] * ((count + 1) / 2)).first(count).pack("C*") : value.chr * count
        end
        # Some programs round the length of a run up, so it can end outside of the row.
        visible = [count, width - x].min
        rows[y * width + x, visible] = run.byteslice(0, visible) if visible.positive?
        x += count
      end
      rows
    end
    private_class_method :decode_rle
  end
end

# frozen_string_literal: true

module Tessel
  module JPEG
    # Writes baseline files with the arithmetic and the standard tables of libjpeg.
    class Encoder
      HEADER = "\xFF\xD8\xFF\xE0\0\x10JFIF\0\1\1\0\0\1\0\1\0\0".b.freeze
      # The tables for quality 50, for brightness and for color, in the order of the file.
      QUANTIZATION = %w[
        100b0c0e0c0a100e0d0e1211101318281a181616183123251d283a333d3c3933383740485c4e404457453738506d51575f626768673e4d71797064785c656763
        1112121815182f1a1a2f634238426363636363636363636363636363636363636363636363636363636363636363636363636363636363636363636363636363
      ].map { |hex| [hex].pack("H*").bytes.freeze }.freeze
      # The class and the number of each Huffman table, how many codes have each length, and the symbols.
      HUFFMAN = %w[
        0000010501010101010100000000000000000102030405060708090a0b
        100002010303020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9fa
        0100030101010101010101010000000000000102030405060708090a0b
        1100020102040403040705040400010277000102031104052131061241510761711322328108144291a1b1c109233352f0156272d10a162434e125f11718191a262728292a35363738393a434445464748494a535455565758595a636465666768696a737475767778797a82838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae2e3e4e5e6e7e8e9eaf2f3f4f5f6f7f8f9fa
      ].map { |hex| [hex].pack("H*").freeze }.freeze
      # The length of the code of each symbol, and the code.
      CODES = HUFFMAN.map do |table|
        code = 0
        symbols = table.bytes.drop(17)
        table.bytes[1, 16].each_with_index.with_object(Array.new(256)) do |(count, index), codes|
          symbols.shift(count).each do |symbol|
            codes[symbol] = [index + 1, code]
            code += 1
          end
          code <<= 1
        end.freeze
      end.freeze
      private_constant :HEADER, :QUANTIZATION, :HUFFMAN, :CODES

      def initialize(image, quality, background, icc_profile)
        raise ArgumentError, "JPEG quality must be an integer between 1 and 100" unless quality.is_a?(Integer) && quality.between?(1, 100)
        raise ArgumentError, "JPEG images must have between 1 and 65535 pixels in width and height" unless [image.width, image.height].all? { |size| size.between?(1, 65_535) }

        @width = image.width
        @height = image.height
        @bytes = image.bytes
        @background = Color.pack(background).unpack("C3")
        @icc_profile = icc_profile
        # Half of the color detail is hard to see in a photo, but blurs text and lines.
        @half = quality < 90
        scale = quality < 50 ? 5000 / quality : 200 - (quality * 2)
        @tables = QUANTIZATION.map { |table| table.map { |value| (((value * scale) + 50) / 100).clamp(1, 255) } }
        @words = []
        @buffer = @count = 0
      end

      def encode
        output = HEADER.dup
        chunks = (@icc_profile || "").b.scan(/.{1,65519}/mn)
        chunks.each_with_index { |chunk, index| segment(output, 0xE2, "ICC_PROFILE\0".b + [index + 1, chunks.length].pack("CC") + chunk) }
        @tables.each_with_index { |table, index| segment(output, 0xDB, [index, *table].pack("C*")) }
        segment(output, 0xC0, [8, @height, @width, 3, 1, @half ? 0x22 : 0x11, 0, 2, 0x11, 1, 3, 0x11, 1].pack("CnnC*"))
        HUFFMAN.each { |table| segment(output, 0xC4, table) }
        segment(output, 0xDA, [3, 1, 0, 2, 0x11, 3, 0x11, 0, 63, 0].pack("C*"))
        output << scan << "\xFF\xD9".b
      end

      private

      def segment(output, marker, content)
        output << [0xFF, marker, content.bytesize + 2].pack("CCn") << content
      end

      def scan
        # The transform scales its results by 8.
        divisors = @tables.map { |table| table.each_with_index.map { |value, index| [NATURAL[index], value * 8, value * 4] } }
        size = @half ? 16 : 8
        previous = [0, 0, 0]
        (0...@height).step(size) do |top|
          planes = channels(top, size)
          (0...@width).step(size) do |left|
            if @half
              luma, stride = planes[0], row_width
              # A block outside of the image takes the least space.
              wide = left + 8 < @width
              tall = top + 8 < @height
              previous[0] = block(luma, left, stride, divisors[0], CODES[0], CODES[1], previous[0])
              wide ? previous[0] = block(luma, left + 8, stride, divisors[0], CODES[0], CODES[1], previous[0]) : empty_block
              tall ? previous[0] = block(luma, left + (stride * 8), stride, divisors[0], CODES[0], CODES[1], previous[0]) : empty_block
              wide && tall ? previous[0] = block(luma, left + (stride * 8) + 8, stride, divisors[0], CODES[0], CODES[1], previous[0]) : empty_block
              left /= 2
              stride /= 2
            else
              stride = row_width
              previous[0] = block(planes[0], left, stride, divisors[0], CODES[0], CODES[1], previous[0])
            end
            previous[1] = block(planes[1], left, stride, divisors[1], CODES[2], CODES[3], previous[1])
            previous[2] = block(planes[2], left, stride, divisors[1], CODES[2], CODES[3], previous[2])
          end
        end
        # Ones fill the last byte.
        rest = -@count % 8
        bits = ((@buffer << rest) | ((1 << rest) - 1))
        tail = [bits].pack("Q>").byteslice(8 - ((@count + rest) / 8)..)
        (@words.pack("N*") << tail).gsub("\xFF".b, "\xFF\0".b)
      end

      # The width with the padding that fills the last blocks.
      def row_width
        @row_width ||= @half ? (@width + 15) / 16 * 16 : (@width + 7) / 8 * 8
      end

      # Returns the brightness and the two colors of the rows of one line of blocks, from -128 to 127.
      def channels(top, size)
        rows = Array.new(@half ? 2 * ((([@height - top, size].min) + 1) / 2) : [@height - top, size].min) { |row| convert([top + row, @height - 1].min) }
        lumas, blues, reds = rows.transpose
        if @half
          blues = blues.each_slice(2).map { |pair| halve(*pair) }
          reds = reds.each_slice(2).map { |pair| halve(*pair) }
        end
        [fill(lumas, size), fill(blues, 8), fill(reds, 8)]
      end

      def fill(rows, count)
        rows << rows.last while rows.length < count
        rows.flatten(1)
      end

      def convert(y)
        pixels = @bytes.byteslice(y * @width * 4, @width * 4).unpack("N*")
        pixels.map! { |pixel| pixel & 255 == 255 ? pixel : flatten(pixel) }
        pixels.fill(pixels.last, @width, row_width - @width)
        luma = []
        blue = []
        red = []
        pixels.each do |pixel|
          r = pixel >> 24
          g = (pixel >> 16) & 255
          b = (pixel >> 8) & 255
          luma << ((((r * 19_595) + (g * 38_470) + (b * 7471) + 32_768) >> 16) - 128)
          blue << (((r * -11_059) + (g * -21_709) + (b * 32_768) + 32_767) >> 16)
          red << (((r * 32_768) + (g * -27_439) + (b * -5329) + 32_767) >> 16)
        end
        [luma, blue, red]
      end

      def flatten(pixel)
        alpha = pixel & 255
        [24, 16, 8].each_with_index.sum { |shift, index| (((((pixel >> shift) & 255) * alpha) + (@background[index] * (255 - alpha)) + 127) / 255) << shift } | 255
      end

      def halve(upper, lower)
        output = []
        x = 0
        bias = 1
        while x < upper.length
          output << ((upper[x] + upper[x + 1] + lower[x] + lower[x + 1] + bias) >> 2)
          bias ^= 3
          x += 2
        end
        output
      end

      def empty_block
        # No difference in brightness, and the end of the block.
        put(6, 0b001010)
      end

      def put(size, bits)
        @buffer = (@buffer << size) | bits
        @count += size
        return if @count < 32

        @count -= 32
        @words << (@buffer >> @count)
        @buffer &= (1 << @count) - 1
      end

      # Writes the block whose first value is at the position, and returns its average.
      def block(plane, position, stride, divisors, dc_codes, ac_codes, previous)
        values = transform(plane, position, stride)
        _, divisor, half = divisors[0]
        value = values[0]
        average = value.negative? ? -((half - value) / divisor) : (value + half) / divisor
        difference = average - previous
        size = difference.abs.bit_length
        length, code = dc_codes[size]
        put(length + size, (code << size) | (difference.negative? ? difference + (1 << size) - 1 : difference))
        buffer = @buffer
        count = @count
        zeros = 0
        k = 1
        while k < 64
          place, divisor, half = divisors[k]
          value = values[place]
          if value < half && -value < half
            zeros += 1
          else
            while zeros > 15
              length, code = ac_codes[0xF0]
              buffer = (buffer << length) | code
              count += length
              zeros -= 16
              if count >= 32
                count -= 32
                @words << (buffer >> count)
                buffer &= (1 << count) - 1
              end
            end
            if value < 0
              value = (half - value) / divisor
              size = value.bit_length
              value = (1 << size) - 1 - value
            else
              value = (value + half) / divisor
              size = value.bit_length
            end
            length, code = ac_codes[(zeros << 4) | size]
            buffer = (((buffer << length) | code) << size) | value
            count += length + size
            if count >= 32
              count -= 32
              @words << (buffer >> count)
              buffer &= (1 << count) - 1
            end
            zeros = 0
          end
          k += 1
        end
        @buffer = buffer
        @count = count
        put(*ac_codes[0]) if zeros > 0
        average
      end

      # The accurate integer transform of libjpeg: first the rows of the block, then its columns.
      def transform(plane, position, stride)
        values = []
        8.times do
          a = plane[position]
          b = plane[position + 1]
          c = plane[position + 2]
          d = plane[position + 3]
          e = plane[position + 4]
          f = plane[position + 5]
          g = plane[position + 6]
          h = plane[position + 7]
          position += stride
          outer = a + h
          inner = d + e
          sum = outer + inner
          difference = outer - inner
          outer = b + g
          inner = c + f
          low = outer + inner
          high = outer - inner
          z = ((high + difference) * 4433) + 1024
          t4 = d - e
          t5 = c - f
          t6 = b - g
          t7 = a - h
          z5 = (t4 + t6 + t5 + t7) * 9633
          z3 = z5 - ((t4 + t6) * 16_069) + 1024
          z4 = z5 - ((t5 + t7) * 3196) + 1024
          z1 = (t4 + t7) * -7373
          z2 = (t5 + t6) * -20_995
          values.push(
            (sum + low) << 2, ((t7 * 12_299) + z1 + z4) >> 11, (z + (difference * 6270)) >> 11, ((t6 * 25_172) + z2 + z3) >> 11,
            (sum - low) << 2, ((t5 * 16_819) + z2 + z4) >> 11, (z - (high * 15_137)) >> 11, ((t4 * 2446) + z1 + z3) >> 11
          )
        end

        column = 0
        while column < 8
          a = values[column]
          b = values[column + 8]
          c = values[column + 16]
          d = values[column + 24]
          e = values[column + 32]
          f = values[column + 40]
          g = values[column + 48]
          h = values[column + 56]
          outer = a + h
          inner = d + e
          sum = outer + inner + 2
          difference = outer - inner
          outer = b + g
          inner = c + f
          low = outer + inner
          high = outer - inner
          z = ((high + difference) * 4433) + 16_384
          t4 = d - e
          t5 = c - f
          t6 = b - g
          t7 = a - h
          z5 = (t4 + t6 + t5 + t7) * 9633
          z3 = z5 - ((t4 + t6) * 16_069) + 16_384
          z4 = z5 - ((t5 + t7) * 3196) + 16_384
          z1 = (t4 + t7) * -7373
          z2 = (t5 + t6) * -20_995
          values[column] = (sum + low) >> 2
          values[column + 8] = ((t7 * 12_299) + z1 + z4) >> 15
          values[column + 16] = (z + (difference * 6270)) >> 15
          values[column + 24] = ((t6 * 25_172) + z2 + z3) >> 15
          values[column + 32] = (sum - low) >> 2
          values[column + 40] = ((t5 * 16_819) + z2 + z4) >> 15
          values[column + 48] = (z - (high * 15_137)) >> 15
          values[column + 56] = ((t4 * 2446) + z1 + z3) >> 15
          column += 1
        end
        values
      end
    end
    private_constant :Encoder
  end
end

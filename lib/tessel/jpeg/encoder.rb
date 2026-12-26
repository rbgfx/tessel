# frozen_string_literal: true

module Tessel
  module JPEG
    # Writes baseline files with the arithmetic of libjpeg and the shortest Huffman codes for the image.
    class Encoder
      HEADER = "\xFF\xD8\xFF\xE0\0\x10JFIF\0\1\1\0\0\1\0\1\0\0".b.freeze
      # The tables for quality 50, for brightness and for color, in the order of the file.
      QUANTIZATION = %w[
        100b0c0e0c0a100e0d0e1211101318281a181616183123251d283a333d3c3933383740485c4e404457453738506d51575f626768673e4d71797064785c656763
        1112121815182f1a1a2f634238426363636363636363636363636363636363636363636363636363636363636363636363636363636363636363636363636363
      ].map { |hex| [hex].pack("H*").bytes.freeze }.freeze
      # The class and the number of each Huffman table: averages and details of the brightness, then of the colors.
      # A token holds the position of its table, the symbol, and up to 11 bits that follow the code of the symbol.
      HUFFMAN = [0x00, 0x10, 0x01, 0x11].freeze
      LUMA_AVERAGE, LUMA_DETAIL, COLOR_AVERAGE, COLOR_DETAIL = 4.times.map { |index| index << 24 }
      private_constant :HEADER, :QUANTIZATION, :HUFFMAN, :LUMA_AVERAGE, :LUMA_DETAIL, :COLOR_AVERAGE, :COLOR_DETAIL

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
        @tokens = []
      end

      def encode
        output = HEADER.dup
        chunks = (@icc_profile || "").b.scan(/.{1,65519}/mn)
        chunks.each_with_index { |chunk, index| segment(output, 0xE2, "ICC_PROFILE\0".b + [index + 1, chunks.length].pack("CC") + chunk) }
        @tables.each_with_index { |table, index| segment(output, 0xDB, [index, *table].pack("C*")) }
        segment(output, 0xC0, [8, @height, @width, 3, 1, @half ? 0x22 : 0x11, 0, 2, 0x11, 1, 3, 0x11, 1].pack("CnnC*"))
        scan
        codes = code_tables
        HUFFMAN.zip(codes) { |number, (counts, symbols)| segment(output, 0xC4, [number, *counts, *symbols].pack("C*")) }
        segment(output, 0xDA, [3, 1, 0, 2, 0x11, 3, 0x11, 0, 63, 0].pack("C*"))
        output << pack_tokens(codes) << "\xFF\xD9".b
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
              previous[0] = block(luma, left, stride, divisors[0], LUMA_AVERAGE, LUMA_DETAIL, previous[0])
              wide ? previous[0] = block(luma, left + 8, stride, divisors[0], LUMA_AVERAGE, LUMA_DETAIL, previous[0]) : empty_block
              tall ? previous[0] = block(luma, left + (stride * 8), stride, divisors[0], LUMA_AVERAGE, LUMA_DETAIL, previous[0]) : empty_block
              wide && tall ? previous[0] = block(luma, left + (stride * 8) + 8, stride, divisors[0], LUMA_AVERAGE, LUMA_DETAIL, previous[0]) : empty_block
              left /= 2
              stride /= 2
            else
              stride = row_width
              previous[0] = block(planes[0], left, stride, divisors[0], LUMA_AVERAGE, LUMA_DETAIL, previous[0])
            end
            previous[1] = block(planes[1], left, stride, divisors[1], COLOR_AVERAGE, COLOR_DETAIL, previous[1])
            previous[2] = block(planes[2], left, stride, divisors[1], COLOR_AVERAGE, COLOR_DETAIL, previous[2])
          end
        end
      end

      # Returns the number of codes with each length from 1 to 16, and the symbols from the shortest code on.
      def code_tables
        used = @tokens.map { |token| token >> 16 }.tally.group_by { |key, _| key >> 8 }
        Array.new(4) { |table| huffman(used[table].to_h { |key, count| [key & 255, count] }) }
      end

      # The way of section K.2 of the standard, as in libjpeg. Symbol 256 takes the code of only ones, which is not allowed.
      def huffman(frequencies)
        groups = frequencies.sort.push([256, 1]).map { |symbol, count| [count, symbol, [symbol]] }
        lengths = Hash.new(0)
        while groups.length > 1
          first, second = groups.min_by(2) { |count, symbol, _| [count, -symbol] }
          groups.delete(second)
          first[2].concat(second[2]).each { |symbol| lengths[symbol] += 1 }
          first[0] += second[0]
        end
        counts = Array.new([lengths.values.max, 16].max + 1, 0)
        lengths.each_value { |length| counts[length] += 1 }
        # A pair of too long codes becomes one shorter code, and a code of another length splits into two.
        (counts.length - 1).downto(17) do |length|
          while counts[length].positive?
            other = length - 2
            other -= 1 while counts[other].zero?
            counts[length] -= 2
            counts[length - 1] += 1
            counts[other + 1] += 2
            counts[other] -= 1
          end
        end
        longest = 16
        longest -= 1 while counts[longest].zero?
        counts[longest] -= 1
        [counts[1, 16], (lengths.keys - [256]).sort_by { |symbol| [lengths[symbol], symbol] }]
      end

      def pack_tokens(tables)
        sizes = []
        codes = []
        tables.each_with_index do |(counts, symbols), table|
          code = index = 0
          counts.each.with_index(1) do |count, length|
            symbols[index, count].each do |symbol|
              bits = symbol & 15
              sizes[(table << 8) | symbol] = length + bits
              codes[(table << 8) | symbol] = code << bits
              code += 1
            end
            index += count
            code <<= 1
          end
        end
        words = []
        buffer = count = 0
        @tokens.each do |token|
          key = token >> 16
          size = sizes[key]
          buffer = (buffer << size) | codes[key] | (token & 0xFFFF)
          count += size
          next if count < 32

          count -= 32
          words << (buffer >> count)
          buffer &= (1 << count) - 1
        end
        # Ones fill the last byte.
        rest = -count % 8
        bits = ((buffer << rest) | ((1 << rest) - 1))
        tail = [bits].pack("Q>").byteslice(8 - ((count + rest) / 8)..)
        (words.pack("N*") << tail).gsub("\xFF".b, "\xFF\0".b)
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
        @tokens << LUMA_AVERAGE << LUMA_DETAIL
      end

      # Writes the block whose first value is at the position, and returns its average.
      def block(plane, position, stride, divisors, average_table, detail_table, previous)
        values = transform(plane, position, stride)
        _, divisor, half = divisors[0]
        value = values[0]
        average = value.negative? ? -((half - value) / divisor) : (value + half) / divisor
        difference = average - previous
        size = difference.abs.bit_length
        tokens = @tokens
        tokens << (average_table | (size << 16) | (difference.negative? ? difference + (1 << size) - 1 : difference))
        zeros = 0
        k = 1
        while k < 64
          place, divisor, half = divisors[k]
          value = values[place]
          if value < half && -value < half
            zeros += 1
          else
            while zeros > 15
              tokens << (detail_table | 0xF00000)
              zeros -= 16
            end
            if value < 0
              value = (half - value) / divisor
              size = value.bit_length
              value = (1 << size) - 1 - value
            else
              value = (value + half) / divisor
              size = value.bit_length
            end
            tokens << (detail_table | (zeros << 20) | (size << 16) | value)
            zeros = 0
          end
          k += 1
        end
        tokens << detail_table if zeros > 0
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

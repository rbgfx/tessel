# frozen_string_literal: true

module Tessel
  # Decodes baseline and progressive JPEG files, and encodes baseline ones. The arithmetic is that
  # of libjpeg, so the pixels are those that most programs show.
  module JPEG
    FRAMES = { 0xC3 => "lossless", 0xC5 => "differential", 0xC6 => "differential", 0xC7 => "differential", 0xC9 => "arithmetic coding", 0xCA => "arithmetic coding",
               0xCB => "arithmetic coding", 0xCD => "arithmetic coding", 0xCE => "arithmetic coding", 0xCF => "arithmetic coding" }.freeze
    # The place in a block of each coefficient in the order of the file. Broken files may count past the end.
    NATURAL = ([
      0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
      35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63
    ] + [64] * 16).freeze
    EMPTY = Array.new(63, 0).freeze
    # Channel values with limits. Negative indexes read from the end of an Array.
    CLAMP = [*0..255, *[255] * 256, *[0] * 256].freeze
    CENTERED = [*128..255, *[255] * 384, *[0] * 384, *0..127].freeze
    RED = Array.new(256) { |cr| (((cr - 128) * 91_881) + 32_768) >> 16 }.freeze
    BLUE = Array.new(256) { |cb| (((cb - 128) * 116_130) + 32_768) >> 16 }.freeze
    GREEN_CB = Array.new(256) { |cb| ((cb - 128) * -22_554) + 32_768 }.freeze
    GREEN_CR = Array.new(256) { |cr| (cr - 128) * -46_802 }.freeze
    private_constant :FRAMES, :NATURAL, :EMPTY, :CLAMP, :CENTERED, :RED, :BLUE, :GREEN_CB, :GREEN_CR

    # One color channel. Its size and its blocks do not count the padding, but the stride does.
    Component = Struct.new(:id, :across, :down, :table, :width, :height, :columns, :rows, :stride, :side, :quantization, :coefficients, :plane)

    # A Huffman table that finds a code by the next 16 bits. It keeps an entry for the bits that a file really has.
    class Huffman
      def initialize(counts, symbols)
        @limits = []
        code = first = 0
        counts.each_with_index do |count, index|
          raise DecodeError, "invalid JPEG Huffman table" if code + count > 1 << (index + 1)

          # Codes of this length end below the limit.
          @limits << [(code + count) << (15 - index), code, first]
          first += count
          code = (code + count) << 1
        end
        @symbols = symbols
        @entries = {}
      end

      # Returns the length of the code and its symbol.
      def symbol(peek)
        index = @limits.index { |limit, _, _| peek < limit } or raise DecodeError, "invalid JPEG Huffman code"
        _, code, first = @limits[index]
        [index + 1, @symbols[first + (peek >> (15 - index)) - code]]
      end

      # The kinds differ in what follows a code. See #entry.
      def entries(kind)
        @entries[kind] ||= Array.new(65_536)
      end

      # An entry holds the bits of the code and its value (5 bits), the zeros before the value (7 bits), and the value.
      # When the value ends after the 16 bits, the lowest 5 bits are 31, and the size and the length replace the value.
      def entry(kind, peek)
        length, symbol = symbol(peek)
        run, size = kind == :dc ? [0, symbol] : [symbol >> 4, symbol & 15]
        packed = if size.zero? && kind == :band && run < 15
          # A run of blocks without further values. The value is the number of bits that hold its length.
          (run << 12) | (127 << 5) | length
        elsif size.zero?
          # Without a value, 64 zeros end the block, except for a run of 16 zeros.
          run = 64 if kind == :ac && run < 15
          (run << 5) | length
        else
          raise DecodeError, "invalid JPEG coefficient" if size > 12

          if length + size <= 16
            value = (peek >> (16 - length - size)) & ((1 << size) - 1)
            value -= (1 << size) - 1 if value < 1 << (size - 1)
            (value << 12) | (run << 5) | (length + size)
          else
            (((size << 5) | length) << 12) | (run << 5) | 31
          end
        end
        entries(kind)[peek] = packed
      end
    end
    private_constant :Component, :Huffman

    # Reads single bits for the scans that refine earlier ones.
    class Bits
      def initialize(words)
        @words = words
        @place = @buffer = @count = 0
      end

      def peek
        if @count < 16
          word = @words[@place] or raise DecodeError, "truncated JPEG data"
          @buffer = ((@buffer & 0xffff) << 32) | word
          @place += 1
          @count += 32
        end
        (@buffer >> (@count - 16)) & 0xffff
      end

      def symbol(table)
        length, symbol = table.symbol(peek)
        @count -= length
        symbol
      end

      def take(size)
        value = peek >> (16 - size)
        @count -= size
        value
      end
    end
    private_constant :Bits

    # Reads the parts of a file and holds what later parts need.
    class Decoder
      def initialize(bytes, max_pixels, min_size)
        @bytes = bytes
        @max_pixels = max_pixels
        @min_size = min_size
        @quantization = {}
        @huffman = {}
        @interval = @scans = 0
        @profile = {}
      end

      def image
        position = 2
        while (marker, content, position = segment(position))
          case marker
          when 0xC0, 0xC1, 0xC2 then frame(content, marker == 0xC2)
          when *FRAMES.keys then raise UnsupportedError, "unsupported JPEG: #{FRAMES[marker]}"
          when 0xC4 then huffman_tables(content)
          when 0xDB then quantization_tables(content)
          when 0xDD then @interval = content.unpack1("n") || raise(DecodeError, "invalid JPEG restart interval")
          when 0xDA then position = scan(content, position)
          when 0xE0 then @jfif = true if content.start_with?("JFIF\0")
          when 0xE1 then @exif ||= content.byteslice(6..) if content.start_with?("Exif\0")
          when 0xE2 then @profile[content.getbyte(12)] ||= content.byteslice(14..) if content.start_with?("ICC_PROFILE\0") && content.bytesize > 14
          when 0xEE then @adobe = content.getbyte(11) if content.start_with?("Adobe")
          end
        end
        raise DecodeError, "JPEG has no image data" unless @components&.all? { |component| component.plane || component.coefficients }

        @components.each { |component| transform(component) if component.coefficients }
        profile = @profile.sort.map(&:last).join
        output = Image.from_rgba(@width, @height, pixels, icc_profile: (profile if @components.length < 4 && profile.byteslice(16, 4) == "RGB "))
        output.instance_variable_set(:@orientation, Exif.orientation(@exif))
        output
      end

      private

      # Returns the next marker, its content, and the position after it, or nil at the end.
      def segment(position)
        position = @bytes.index(/\xFF[^\x00\xFF]/n, position) or return
        marker = @bytes.getbyte(position + 1)
        return if marker == 0xD9
        return [marker, "".b, position + 2] if marker == 1 || marker.between?(0xD0, 0xD8)

        size = @bytes.byteslice(position + 2, 2).unpack1("n") or raise DecodeError, "truncated JPEG segment"
        content = @bytes.byteslice(position + 4, size - 2) if size >= 2
        raise DecodeError, "truncated JPEG segment" unless content && content.bytesize == size - 2

        [marker, content, position + 2 + size]
      end

      def frame(content, progressive)
        raise DecodeError, "JPEG has more than one frame" if @components

        precision, @height, @width, count = content.unpack("CnnC")
        raise DecodeError, "invalid JPEG frame" unless count && content.bytesize >= 6 + (count * 3)
        raise UnsupportedError, "unsupported JPEG: #{precision} bits per channel" unless precision == 8
        raise UnsupportedError, "unsupported JPEG: #{count} channels" unless [1, 3, 4].include?(count)
        raise UnsupportedError, "unsupported JPEG: height after the image data" if @height.zero?
        raise DecodeError, "invalid JPEG dimensions" if @width.zero?
        raise LimitError, "image exceeds pixel limit" if @width * @height > @max_pixels

        fields = content.byteslice(6, count * 3).unpack("C*").each_slice(3).map { |id, factors, table| [id, factors >> 4, factors & 15, table] }
        raise DecodeError, "invalid JPEG sampling factors" unless fields.all? { |_, across, down, _| across.between?(1, 4) && down.between?(1, 4) }

        @progressive = progressive
        # A single channel has no other one to be smaller than.
        fields = [[fields[0][0], 1, 1, fields[0][3]]] if count == 1
        @across, @down = fields.map { |field| field[1] }.max, fields.map { |field| field[2] }.max
        @unit_columns, @unit_rows = ceil(@width, 8 * @across), ceil(@height, 8 * @down)
        # Every block takes at least one bit. This rejects a small file that claims a huge size before it takes memory.
        raise DecodeError, "truncated JPEG data" if @unit_columns * @unit_rows > @bytes.bytesize * 8

        full_width, full_height = @width, @height
        # The side of a block in the output. Smaller blocks make a smaller image.
        @side = (@min_size && [1, 2, 4].find { |side| ceil(@width * side, 8) >= @min_size[0] && ceil(@height * side, 8) >= @min_size[1] }) || 8
        @width, @height = ceil(@width * @side, 8), ceil(@height * @side, 8)
        @components = fields.map do |id, across, down, table|
          # A channel with fewer samples keeps larger blocks where possible, which needs no stretching.
          side = @side
          side *= 2 while side < 8 && (@across * @side % (across * side * 2)).zero? && (@down * @side % (down * side * 2)).zero?
          columns, rows = ceil(full_width * across, @across * 8), ceil(full_height * down, @down * 8)
          width, height = ceil(full_width * across * side, @across * 8), ceil(full_height * down * side, @down * 8)
          component = Component.new(id, across, down, table, width, height, columns, rows, @unit_columns * across, side)
          component.coefficients = Array.new(component.stride * @unit_rows * down * 64, 0) if progressive
          component
        end
      end

      def ceil(size, unit) = (size + unit - 1) / unit

      def quantization_tables(content)
        until content.empty?
          wide, number = content.getbyte(0).divmod(16)
          values = content.byteslice(1, wide.zero? ? 64 : 128).unpack(wide.zero? ? "C64" : "n64")
          raise DecodeError, "invalid JPEG quantization table" unless wide < 2 && values.all?

          @quantization[number] = values + ([0] * 16)
          content = content.byteslice((wide.zero? ? 65 : 129)..)
        end
      end

      def huffman_tables(content)
        until content.empty?
          number, *counts = content.unpack("C17")
          raise DecodeError, "invalid JPEG Huffman table" unless counts.length == 16 && counts.all?

          symbols = content.byteslice(17, counts.sum).unpack("C*")
          raise DecodeError, "invalid JPEG Huffman table" unless symbols.length == counts.sum

          @huffman[number] = Huffman.new(counts, symbols)
          content = content.byteslice((17 + counts.sum)..)
        end
      end

      # Returns the position after the scan.
      def scan(content, position)
        raise DecodeError, "JPEG scan before its frame" unless @components
        # A scan of a few bytes can cover the whole image.
        raise LimitError, "JPEG has more than 500 scans" if (@scans += 1) > 500

        count = content.getbyte(0)
        raise DecodeError, "invalid JPEG scan" unless count&.between?(1, 4) && content.bytesize >= 4 + (count * 2)

        parts = Array.new(count) do |index|
          id, tables = content.byteslice(1 + (index * 2), 2).unpack("CC")
          component = @components.find { |candidate| candidate.id == id } or raise DecodeError, "invalid JPEG scan"
          component.quantization ||= @quantization[component.table]
          [component, tables >> 4, tables & 15]
        end
        first, last, bits = content.byteslice(1 + (count * 2), 3).unpack("CCC")
        finish = @bytes.index(/\xFF[^\x00\xFF\xD0-\xD7]/n, position) || @bytes.bytesize
        data = @bytes.byteslice(position, finish - position)
        intervals = (data.include?("\xFF".b) ? data.split(/\xFF+[\xD0-\xD7]/n, -1) : [data]).map { |part| part.gsub("\xFF\x00".b, "\xFF".b) }
        # Zeros after the end let the last code be read, and more than that means that data is missing.
        words = intervals.map { |part| (part << ("\0" * (12 - (part.bytesize % 4)))).unpack("N*") }

        if !@progressive then sequential(parts, words)
        elsif first.zero? then progressive_start(parts, words, bits >> 4, bits & 15)
        else
          raise DecodeError, "invalid JPEG scan" unless count == 1 && last.between?(first, 63)

          bits < 16 ? progressive_band(*parts.first, words, first, last, bits) : refine_band(*parts.first, words, first, last, bits & 15)
        end
        finish
      end

      def table(kind, number)
        @huffman[(kind == :dc ? 0 : 16) + number] or raise DecodeError, "missing JPEG Huffman table"
      end

      # Returns the number of units in a row, the number of rows, and the blocks of a unit. A scan of one channel
      # has no padding.
      def units(parts)
        return [parts[0][0].columns, parts[0][0].rows, [[0, 0, 0]]] if parts.length == 1

        blocks = parts.each_with_index.flat_map { |(component, *), index| component.down.times.flat_map { |y| Array.new(component.across) { |x| [index, x, y] } } }
        [@unit_columns, @unit_rows, blocks]
      end

      def sequential(parts, words)
        columns, rows, blocks = units(parts)
        single = parts.length == 1
        parts.each do |component, *|
          raise DecodeError, "missing JPEG quantization table" unless component.quantization

          component.plane = +"".b
        end
        tables = parts.map { |_, dc, ac| [table(:dc, dc), table(:ac, ac)] }
        steps = blocks.map do |index, x, y|
          component = parts[index][0]
          across, down = single ? [1, 0] : [component.across, y]
          side = component.side
          dc, ac = tables[index]
          [index, across * side, (down * component.stride * side * side) + (x * side), component.stride * side, side, component.quantization, dc, dc.entries(:dc), ac, ac.entries(:ac)]
        end
        lines = parts.map { |component, *| Array.new(component.stride * component.side * component.side * (single ? 1 : component.down), 0) }
        block = Array.new(65, 0)
        previous = [0] * parts.length
        stream = words.shift
        place = buffer = count = 0
        left = @interval
        rows.times do
          columns.times do |column|
            if @interval.positive?
              if left.zero?
                stream = words.shift or raise DecodeError, "truncated JPEG data"
                place = buffer = count = 0
                previous.fill(0)
                left = @interval
              end
              left -= 1
            end
            steps.each do |index, step, start, width, side, quantization, dc, dc_entries, ac, ac_entries|
              if count < 28
                word = stream[place] or raise DecodeError, "truncated JPEG data"
                buffer = ((buffer & ((1 << count) - 1)) << 32) | word
                place += 1
                count += 32
              end
              peek = (buffer >> (count - 16)) & 65_535
              entry = dc_entries[peek] || dc.entry(:dc, peek)
              if entry & 31 == 31
                size = entry >> 17
                count -= ((entry >> 12) & 31) + size
                value = (buffer >> count) & ((1 << size) - 1)
                value -= (1 << size) - 1 if value < 1 << (size - 1)
              else
                count -= entry & 31
                value = entry >> 12
              end
              block[0] = (previous[index] += value) * quantization[0]
              flat = true
              k = 1
              while k < 64
                if count < 28
                  word = stream[place] or raise DecodeError, "truncated JPEG data"
                  buffer = ((buffer & ((1 << count) - 1)) << 32) | word
                  place += 1
                  count += 32
                end
                peek = (buffer >> (count - 16)) & 65_535
                entry = ac_entries[peek] || ac.entry(:ac, peek)
                k += (entry >> 5) & 127
                if entry & 31 == 31
                  size = entry >> 17
                  count -= ((entry >> 12) & 31) + size
                  value = (buffer >> count) & ((1 << size) - 1)
                  value -= (1 << size) - 1 if value < 1 << (size - 1)
                else
                  count -= entry & 31
                  value = entry >> 12
                end
                if value != 0
                  block[NATURAL[k]] = value * quantization[k]
                  flat = false
                end
                k += 1
              end
              if flat
                fill(block[0], lines[index], start + (column * step), width, side)
              else
                side == 8 ? inverse(block, lines[index], start + (column * step), width) : inverse_small(block, lines[index], start + (column * step), width, side)
                block.fill(0)
              end
            end
          end
          parts.each_with_index { |(component, *), index| component.plane << lines[index].pack("C*") }
        end
      end

      def progressive_start(parts, words, high, low)
        columns, rows, blocks = units(parts)
        single = parts.length == 1
        tables = parts.map { |_, dc, _| table(:dc, dc) } if high.zero?
        reader = nil
        previous = nil
        each_unit(words, columns * rows) do |number, stream|
          if stream
            reader = Bits.new(stream)
            previous = [0] * parts.length
          end
          row, column = number.divmod(columns)
          blocks.each do |index, x, y|
            component = parts[index][0]
            place = single ? (row * component.stride) + column : (((row * component.down) + y) * component.stride) + (column * component.across) + x
            if tables
              size = reader.symbol(tables[index])
              raise DecodeError, "invalid JPEG coefficient" if size > 12

              if size.positive?
                value = reader.take(size)
                previous[index] += value < 1 << (size - 1) ? value - (1 << size) + 1 : value
              end
              component.coefficients[place * 64] = previous[index] << low
            elsif reader.take(1) == 1
              component.coefficients[place * 64] |= 1 << low
            end
          end
        end
      end

      # Yields the number of each unit, and the data of a restart interval with its first unit.
      def each_unit(words, count)
        count.times do |number|
          fresh = @interval.zero? ? number.zero? : (number % @interval).zero?
          stream = (words.shift or raise DecodeError, "truncated JPEG data") if fresh
          yield number, stream
        end
      end

      def progressive_band(component, _, number, words, first, last, low)
        huffman = table(:ac, number)
        entries = huffman.entries(:band)
        coefficients = component.coefficients
        stream = nil
        place = buffer = count = skipped = 0
        each_unit(words, component.columns * component.rows) do |unit, fresh|
          if fresh
            stream = fresh
            place = buffer = count = skipped = 0
          end
          next skipped -= 1 if skipped.positive?

          row, column = unit.divmod(component.columns)
          start = ((row * component.stride) + column) * 64
          k = first
          while k <= last
            if count < 30
              word = stream[place] or raise DecodeError, "truncated JPEG data"
              buffer = ((buffer & ((1 << count) - 1)) << 32) | word
              place += 1
              count += 32
            end
            peek = (buffer >> (count - 16)) & 65_535
            entry = entries[peek] || huffman.entry(:band, peek)
            run = (entry >> 5) & 127
            if entry & 31 == 31
              size = entry >> 17
              count -= ((entry >> 12) & 31) + size
              value = (buffer >> count) & ((1 << size) - 1)
              value -= (1 << size) - 1 if value < 1 << (size - 1)
            else
              count -= entry & 31
              value = entry >> 12
            end
            if run == 127
              count -= value
              skipped = (1 << value) - 1 + ((buffer >> count) & ((1 << value) - 1))
              break
            end
            k += run
            coefficients[start + NATURAL[k]] = value << low if value != 0 && k <= last
            k += 1
          end
        end
      end

      # Adds one bit to the values that earlier scans found, and finds new ones.
      def refine_band(component, _, number, words, first, last, low)
        huffman = table(:ac, number)
        coefficients = component.coefficients
        step = 1 << low
        reader = nil
        skipped = 0
        each_unit(words, component.columns * component.rows) do |unit, fresh|
          if fresh
            reader = Bits.new(fresh)
            skipped = 0
          end
          row, column = unit.divmod(component.columns)
          start = ((row * component.stride) + column) * 64
          k = first
          while k <= last
            value = 0
            run = 64
            if skipped.zero?
              run, size = reader.symbol(huffman).divmod(16)
              if size.positive?
                value = reader.take(1) == 1 ? step : -step
              elsif run < 15
                skipped = (1 << run) + (run.zero? ? 0 : reader.take(run))
                run = 64
              end
            end
            while k <= last
              place = start + NATURAL[k]
              known = coefficients[place]
              if known != 0
                coefficients[place] += known.positive? ? step : -step if reader.take(1) == 1 && (known.abs & step).zero?
              elsif run.zero?
                coefficients[place] = value
                k += 1
                break
              else
                run -= 1
              end
              k += 1
            end
          end
          skipped -= 1 if skipped.positive?
        end
      end

      def transform(component)
        quantization = component.quantization or raise DecodeError, "missing JPEG quantization table"
        places = NATURAL.first(64)
        order = places.each_with_index.sort.map(&:last)
        factors = quantization.values_at(*order)
        side = component.side
        width = component.stride * side
        component.plane = +"".b
        component.rows.times do |row|
          line = Array.new(width * side, 0)
          component.columns.times do |column|
            block = component.coefficients[((row * component.stride) + column) * 64, 64]
            if block[1, 63] == EMPTY
              fill(block[0] * factors[0], line, column * side, width, side)
            else
              index = 0
              while index < 64
                block[index] *= factors[index]
                index += 1
              end
              side == 8 ? inverse(block, line, column * 8, width) : inverse_small(block, line, column * side, width, side)
            end
          end
          component.plane << line.pack("C*")
        end
        component.coefficients = nil
      end

      def fill(value, line, start, width, side)
        value = CENTERED[((value + 4) >> 3) & 1023]
        side.times { |row| line.fill(value, start + (row * width), side) }
      end

      # The accurate integer transform of libjpeg: first the columns of the block, then its rows.
      def inverse(block, line, start, width)
        column = 0
        while column < 8
          a = block[column]
          b = block[column + 8]
          c = block[column + 16]
          d = block[column + 24]
          e = block[column + 32]
          f = block[column + 40]
          g = block[column + 48]
          h = block[column + 56]
          if b == 0 && c == 0 && d == 0 && e == 0 && f == 0 && g == 0 && h == 0
            block[column] = block[column + 8] = block[column + 16] = block[column + 24] = block[column + 32] = block[column + 40] = block[column + 48] = block[column + 56] = a << 2
          else
            z = (c + g) * 4433
            low = z - (g * 15_137)
            high = z + (c * 6270)
            sum = ((a + e) << 13) + 1024
            difference = ((a - e) << 13) + 1024
            even0 = sum + high
            even3 = sum - high
            even1 = difference + low
            even2 = difference - low
            z5 = (h + d + f + b) * 9633
            z3 = z5 - ((h + d) * 16_069)
            z4 = z5 - ((f + b) * 3196)
            z1 = (h + b) * -7373
            z2 = (f + d) * -20_995
            odd0 = (h * 2446) + z1 + z3
            odd1 = (f * 16_819) + z2 + z4
            odd2 = (d * 25_172) + z2 + z3
            odd3 = (b * 12_299) + z1 + z4
            block[column] = (even0 + odd3) >> 11
            block[column + 56] = (even0 - odd3) >> 11
            block[column + 8] = (even1 + odd2) >> 11
            block[column + 48] = (even1 - odd2) >> 11
            block[column + 16] = (even2 + odd1) >> 11
            block[column + 40] = (even2 - odd1) >> 11
            block[column + 24] = (even3 + odd0) >> 11
            block[column + 32] = (even3 - odd0) >> 11
          end
          column += 1
        end

        row = 0
        while row < 64
          a = block[row]
          b = block[row + 1]
          c = block[row + 2]
          d = block[row + 3]
          e = block[row + 4]
          f = block[row + 5]
          g = block[row + 6]
          h = block[row + 7]
          z = (c + g) * 4433
          low = z - (g * 15_137)
          high = z + (c * 6270)
          sum = ((a + e) << 13) + 131_072
          difference = ((a - e) << 13) + 131_072
          even0 = sum + high
          even3 = sum - high
          even1 = difference + low
          even2 = difference - low
          z5 = (h + d + f + b) * 9633
          z3 = z5 - ((h + d) * 16_069)
          z4 = z5 - ((f + b) * 3196)
          z1 = (h + b) * -7373
          z2 = (f + d) * -20_995
          odd0 = (h * 2446) + z1 + z3
          odd1 = (f * 16_819) + z2 + z4
          odd2 = (d * 25_172) + z2 + z3
          odd3 = (b * 12_299) + z1 + z4
          line[start] = CENTERED[((even0 + odd3) >> 18) & 1023]
          line[start + 1] = CENTERED[((even1 + odd2) >> 18) & 1023]
          line[start + 2] = CENTERED[((even2 + odd1) >> 18) & 1023]
          line[start + 3] = CENTERED[((even3 + odd0) >> 18) & 1023]
          line[start + 4] = CENTERED[((even3 - odd0) >> 18) & 1023]
          line[start + 5] = CENTERED[((even2 - odd1) >> 18) & 1023]
          line[start + 6] = CENTERED[((even1 - odd2) >> 18) & 1023]
          line[start + 7] = CENTERED[((even0 - odd3) >> 18) & 1023]
          start += width
          row += 8
        end
      end

      # The transforms of libjpeg for smaller blocks. Each value is the average of the values that it stands for.
      def inverse_small(block, line, start, width, side)
        return fill(block[0], line, start, width, 1) if side == 1

        side == 2 ? inverse_pairs(block, line, start, width) : inverse_quads(block, line, start, width)
      end

      def inverse_quads(block, line, start, width)
        column = 0
        while column < 8
          b = block[column + 8]
          c = block[column + 16]
          d = block[column + 24]
          f = block[column + 40]
          g = block[column + 48]
          h = block[column + 56]
          sum = (block[column] << 14) + 2048
          even = (c * 15_137) - (g * 6270)
          odd0 = (b * 20_995) + (d * 7373) - (f * 4926) - (h * 4176)
          odd1 = (b * 8697) - (d * 17_799) + (f * 11_893) - (h * 1730)
          block[column] = (sum + even + odd0) >> 12
          block[column + 8] = (sum - even + odd1) >> 12
          block[column + 16] = (sum - even - odd1) >> 12
          block[column + 24] = (sum + even - odd0) >> 12
          column += column == 3 ? 2 : 1
        end
        row = 0
        while row < 32
          b = block[row + 1]
          c = block[row + 2]
          d = block[row + 3]
          f = block[row + 5]
          g = block[row + 6]
          h = block[row + 7]
          sum = (block[row] << 14) + 262_144
          even = (c * 15_137) - (g * 6270)
          odd0 = (b * 20_995) + (d * 7373) - (f * 4926) - (h * 4176)
          odd1 = (b * 8697) - (d * 17_799) + (f * 11_893) - (h * 1730)
          line[start] = CENTERED[((sum + even + odd0) >> 19) & 1023]
          line[start + 1] = CENTERED[((sum - even + odd1) >> 19) & 1023]
          line[start + 2] = CENTERED[((sum - even - odd1) >> 19) & 1023]
          line[start + 3] = CENTERED[((sum + even - odd0) >> 19) & 1023]
          start += width
          row += 8
        end
      end

      def inverse_pairs(block, line, start, width)
        [0, 1, 3, 5, 7].each do |column|
          sum = (block[column] << 15) + 4096
          odd = (block[column + 8] * 29_692) - (block[column + 24] * 10_426) + (block[column + 40] * 6967) - (block[column + 56] * 5906)
          block[column] = (sum + odd) >> 13
          block[column + 8] = (sum - odd) >> 13
        end
        [0, 8].each do |row|
          sum = (block[row] << 15) + 524_288
          odd = (block[row + 1] * 29_692) - (block[row + 3] * 10_426) + (block[row + 5] * 6967) - (block[row + 7] * 5906)
          line[start] = CENTERED[((sum + odd) >> 20) & 1023]
          line[start + 1] = CENTERED[((sum - odd) >> 20) & 1023]
          start += width
        end
      end

      # Files with four channels hold inks. Adobe programs store them inverted.
      def pixels
        ids = @components.map(&:id)
        converted = case @components.length
        when 3 then @jfif || (@adobe ? @adobe != 0 : ids != "RGB".bytes)
        when 4 then @adobe && @adobe != 0
        end
        output = +"".b
        @height.times do |y|
          first, second, third, black = @components.map { |component| channel(component, y) }
          output << if second.nil?
            first.first(@width).map { |gray| (gray * 0x1010100) | 255 }.pack("N*")
          else
            colors = converted ? convert(first, second, third) : Array.new(@width) { |x| (first[x] << 24) | (second[x] << 16) | (third[x] << 8) | 255 }
            (black ? print_colors(colors, black, converted) : colors).pack("N*")
          end
        end
        output
      end

      def convert(luma, blue, red)
        Array.new(@width) do |x|
          y = luma[x]
          cb = blue[x]
          cr = red[x]
          (CLAMP[y + RED[cr]] << 24) | (CLAMP[y + ((GREEN_CB[cb] + GREEN_CR[cr]) >> 16)] << 16) | (CLAMP[y + BLUE[cb]] << 8) | 255
        end
      end

      def print_colors(colors, black, converted)
        colors.each_with_index.map do |color, x|
          color ^= 0xffffff00 if converted
          color ^= 0xffffff00 unless @adobe
          light = @adobe ? black[x] : 255 - black[x]
          [24, 16, 8].sum { |shift| ((((color >> shift) & 255) * light) + 127) / 255 << shift } | 255
        end
      end

      # Returns the values of one row of the image. Smaller channels are smoothed as in libjpeg.
      def channel(component, y)
        across, down = [@across * @side, component.across * component.side], [@down * @side, component.down * component.side]
        near = y * down[1] / down[0]
        return stretch(row(component, near), *across) if @side == 1 || (across[0] != across[1] && (across[0] != across[1] * 2 || component.width < 3)) || (down[0] != down[1] && down[0] != down[1] * 2)

        wide = across[0] != across[1]
        return wide ? widen(row(component, near)) : row(component, near) if down[0] == down[1]

        far = (y.even? ? near - 1 : near + 1).clamp(0, component.height - 1)
        near, far = row(component, near), row(component, far)
        return widen_sums(near, far) if wide

        bias = y.even? ? 1 : 2
        near.each_with_index.map { |value, x| ((value * 3) + far[x] + bias) >> 2 }
      end

      def row(component, y)
        component.plane.byteslice(y * component.stride * component.side, component.width).unpack("C*")
      end

      def stretch(values, full, across)
        across == full ? values : Array.new(@width) { |x| values[x * across / full] }
      end

      def widen(values)
        output = []
        before = value = values[0]
        x = 1
        while (after = values[x])
          output << (((value * 3) + before + 1) >> 2) << (((value * 3) + after + 2) >> 2)
          before = value
          value = after
          x += 1
        end
        output << (((value * 3) + before + 1) >> 2) << value
      end

      def widen_sums(near, far)
        output = []
        before = value = (near[0] * 3) + far[0]
        x = 1
        while (after = near[x])
          after = (after * 3) + far[x]
          output << (((value * 3) + before + 8) >> 4) << (((value * 3) + after + 7) >> 4)
          before = value
          value = after
          x += 1
        end
        output << (((value * 3) + before + 8) >> 4) << (((value * 4) + 7) >> 4)
      end
    end
    private_constant :Decoder

    module_function

    # JPEG files have no transparency, so translucent pixels are drawn over the background.
    def encode(image, quality: 90, background: "#ffffff", icc_profile: image.icc_profile)
      Encoder.new(image, quality, background, icc_profile).encode
    end

    # With min_size: [width, height], a large image comes out at a half, a quarter, or an eighth of its size, but not
    # smaller than that. This is faster than to decode all pixels and resize them.
    def decode(bytes, max_pixels: 16384 * 16384, min_size: nil)
      raise ArgumentError, "min_size must be a positive width and height" unless min_size.nil? || (min_size.is_a?(Array) && min_size.length == 2 && min_size.all? { |side| side.is_a?(Numeric) && side.positive? })

      Decoder.new(String(bytes).b, max_pixels, min_size).image
    end
  end
end

require_relative "jpeg/encoder"

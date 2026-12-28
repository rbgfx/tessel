# frozen_string_literal: true

module Tessel
  module Quantize
    MATRIX = [
      [0, 48, 12, 60, 3, 51, 15, 63], [32, 16, 44, 28, 35, 19, 47, 31],
      [8, 56, 4, 52, 11, 59, 7, 55], [40, 24, 36, 20, 43, 27, 39, 23],
      [2, 50, 14, 62, 1, 49, 13, 61], [34, 18, 46, 30, 33, 17, 45, 29],
      [10, 58, 6, 54, 9, 57, 5, 53], [42, 26, 38, 22, 41, 25, 37, 21]
    ].each(&:freeze).freeze
    CLAMPED = Array.new(1024) { |value| (value - 256).clamp(0, 255) }.freeze
    # For each place of the matrix, every channel value after its threshold is added.
    ORDERED = MATRIX.flatten.map { |level| Array.new(256) { |value| (value + ((level * 2 - 63) * 4).div(16)).clamp(0, 255) }.freeze }.freeze
    private_constant :MATRIX, :CLAMPED, :ORDERED

    module_function

    def palette_for(images, colors: 256, sample_limit: 100_000)
      images = [images] unless images.is_a?(Array)
      raise ArgumentError, "sample_limit must be positive" unless sample_limit.is_a?(Integer) && sample_limit.positive?
      validate_colors(colors)
      total = images.sum do |image|
        raise TypeError, "images must contain Tessel::Image values" unless image.is_a?(Image)

        image.width * image.height
      end
      raise ArgumentError, "images must not be empty" if total.zero?

      stride = [(total.to_f / sample_limit).ceil, 1].max
      histogram = Hash.new(0)
      position = 0
      images.each do |image|
        length = image.width * image.height
        # A few samples do not need all pixels as numbers.
        pixels = (image.bytes.unpack("N*") if stride < 4)
        (-position % stride).step(length - 1, stride) do |index|
          pixel = pixels ? pixels[index] : image.bytes.unpack1("N", offset: index * 4)
          histogram[pixel >> 8] += 1 if (pixel & 255).positive?
        end
        position += length
      end
      histogram[0] = 1 if histogram.empty?
      median_cut(histogram, colors)
    end

    def fixed_palette
      (0..5).flat_map do |r|
        (0..5).flat_map { |g| (0..5).map { |b| [r * 51, g * 51, b * 51] } }
      end.concat((0...40).map { |n| value = (n * 255.0 / 39).round; [value, value, value] })
    end

    def web_safe_palette
      [0, 51, 102, 153, 204, 255].repeated_permutation(3).to_a
    end

    def quantize(image, colors: 256, palette: nil, dither: :none, serpentine: true)
      raise TypeError, "image must be a Tessel::Image" unless image.is_a?(Image)
      raise TypeError, "palette must be an array" if palette && !palette.is_a?(Array)
      raise ArgumentError, "palette must not be empty" if palette && palette.empty?
      raise ArgumentError, "unknown dither: #{dither}; use none, ordered, or floyd_steinberg" unless %i[none floyd_steinberg ordered].include?(dither)

      palette ||= palette_for(image, colors: colors)
      palette = palette.map do |color|
        raise TypeError, "palette colors must be RGB triples" unless color.is_a?(Array) && color.length == 3 && color.all? { |v| v.is_a?(Integer) && v.between?(0, 255) }
        color
      end
      raise ArgumentError, "palette must contain at most 256 colors" if palette.length > 256

      pixels = image.bytes.unpack("N*")
      lists = candidates(palette)
      nearest = Hash.new { |cache, color| cache[color] = closest(lists, color >> 16, (color >> 8) & 255, color & 255)[4] }
      # Without an error to spread, error diffusion chooses the closest colors too.
      dither = :none if dither == :floyd_steinberg && pixels.uniq.all? { |pixel| (pixel & 255).zero? || exact?(palette[nearest[pixel >> 8]], pixel) }
      indices = case dither
      when :none then pixels.map { |pixel| nearest[pixel >> 8] }
      when :ordered then ordered_indices(pixels, image.width, nearest)
      else diffused_indices(pixels, image.width, lists, serpentine)
      end
      [indices.pack("C*"), palette]
    end

    def remap(image, **options)
      indices, palette = quantize(image, **options)
      colors = palette.map { |red, green, blue| (red << 24) | (green << 16) | (blue << 8) }
      pixels = image.bytes.unpack("N*").each_with_index.map do |pixel, index|
        alpha = pixel & 255
        alpha.zero? ? 0 : colors[indices.getbyte(index)] | alpha
      end
      Image.from_rgba(image.width, image.height, pixels.pack("N*"), metadata: image.metadata, icc_profile: image.icc_profile)
    end

    # Colors in the same small cube share a short list of palette entries that can be closest.
    # Each list is picked from the list of the larger cube around it. Ties go to the lowest palette index.
    # The lists of the last palette are kept, because the frames of an animation often share one.
    def candidates(palette)
      last_palette, lists = Thread.current[:tessel_candidates]
      return lists if last_palette == palette

      # The score 2pc - p*p grows as the distance between a color c and a palette entry p shrinks.
      everything = palette.each_with_index.map do |(red, green, blue), index|
        [2 * red, 2 * green, 2 * blue, red * red + green * green + blue * blue, index, (red << 32) | (green << 16) | blue]
      end
      lists = [32, 16, 8].reduce(Hash.new(everything)) do |wider, size|
        half = size / 2
        Hash.new do |cubes, cube|
          entries = wider[cube & (0x01010100 - 0x020202 * size)]
          next cubes[cube] = entries if entries.length == 1

          red = (cube >> 16) + half
          green = ((cube >> 8) & 255) + half
          blue = (cube & 255) + half
          scores = entries.map { |entry| red * entry[0] + green * entry[1] + blue * entry[2] - entry[3] }
          best_score = scores.max
          best_red, best_green, best_blue = entries[scores.index(best_score)]
          # Moving from the center to a corner of the cube raises an entry's score, compared with
          # the center's best entry, by at most half the cube size times their difference in each channel.
          cubes[cube] = entries.select.with_index do |(entry_red, entry_green, entry_blue), index|
            best_score - scores[index] <= half * ((entry_red - best_red).abs + (entry_green - best_green).abs + (entry_blue - best_blue).abs)
          end
        end
      end
      Thread.current[:tessel_candidates] = [palette.map(&:dup), lists]
      lists
    end
    private_class_method :candidates

    def closest(lists, red, green, blue)
      entries = lists[((red << 16) | (green << 8) | blue) & 0xf8f8f8]
      best = entries[0]
      return best if entries.length == 1

      best_score = -3 * 256 * 256
      entries.each do |entry|
        score = red * entry[0] + green * entry[1] + blue * entry[2] - entry[3]
        if score > best_score
          best_score = score
          best = entry
        end
      end
      best
    end
    private_class_method :closest

    def exact?(color, pixel)
      (color[0] << 16) | (color[1] << 8) | color[2] == pixel >> 8
    end
    private_class_method :exact?

    def ordered_indices(pixels, width, nearest)
      pixels.each_with_index.map do |pixel, index|
        values = ORDERED[(index / width % 8) * 8 + index % width % 8]
        nearest[(values[pixel >> 24] << 16) | (values[(pixel >> 16) & 255] << 8) | values[(pixel >> 8) & 255]]
      end
    end
    private_class_method :ordered_indices

    # The errors of the three channels travel in one integer with 16 bits for each channel, in sixteenths.
    def diffused_indices(pixels, width, lists, serpentine)
      indices = Array.new(pixels.length)
      # One spare pixel on each side absorbs the error that leaves the row.
      errors = Array.new(width + 2, 0)
      0.step(pixels.length - 1, width) do |start|
        following = Array.new(width + 2, 0)
        reverse = serpentine && (start / width).odd?
        ahead = reverse ? -1 : 1
        x = reverse ? width - 1 : 0
        previous = before_previous = 0
        width.times do
          pixel = pixels[start + x]
          if (pixel & 255).zero?
            indices[start + x] = closest(lists, pixel >> 24, (pixel >> 16) & 255, (pixel >> 8) & 255)[4]
            error = 0
          else
            # 256 added to each channel keeps the sum positive until the table clamps it.
            sum = ((pixel >> 24) << 36) + ((pixel & 0xff0000) << 4) + ((pixel & 0xff00) >> 4) + errors[x + 1] + previous * 7 + 0x1000_1000_1000
            red = CLAMPED[sum >> 36]
            green = CLAMPED[(sum >> 20) & 1023]
            blue = CLAMPED[(sum >> 4) & 1023]
            entry = closest(lists, red, green, blue)
            indices[start + x] = entry[4]
            error = ((red << 32) | (green << 16) | blue) - entry[5]
          end
          following[x + 1 - ahead] = error * 3 + previous * 5 + before_previous
          before_previous = previous
          previous = error
          x += ahead
        end
        following[x + 1 - ahead] = previous * 5 + before_previous
        errors = following
      end
      indices
    end
    private_class_method :diffused_indices

    def validate_colors(colors)
      raise ArgumentError, "colors must be between 2 and 256" unless colors.is_a?(Integer) && colors.between?(2, 256)
    end
    private_class_method :validate_colors

    # The box with the widest channel is split in the middle of its pixels. Of equal boxes the one with more pixels goes first.
    def median_cut(histogram, limit)
      boxes = [measure_box(histogram.keys, histogram.values.sum)]
      while boxes.length < limit
        index = boxes.each_index.max_by { |box_index| boxes[box_index][:priority] * limit - box_index }
        colors, count, shift, sorted_by = boxes[index].values_at(:colors, :count, :shift, :sorted_by)
        break unless colors.length > 1

        unless shift == sorted_by
          # Red is the highest byte of a color already.
          colors = shift == 16 ? colors.sort : colors.map { |color| (((color >> shift) & 255) << 24) | color }.sort.map { |key| key & 0xffffff }
        end
        midpoint = (count + 1) / 2
        seen = 0
        split = 1 + colors.index { |color| (seen += histogram[color]) >= midpoint }
        if split == colors.length
          split -= 1
          seen -= histogram[colors.last]
        end
        boxes[index, 1] = [measure_box(colors[0...split], seen, shift), measure_box(colors[split..], count - seen, shift)]
      end
      boxes.map do |box|
        [16, 8, 0].map { |shift| (box[:colors].sum { |color| ((color >> shift) & 255) * histogram[color] }.to_f / box[:count]).round }
      end.uniq
    end
    private_class_method :median_cut

    def measure_box(colors, count, sorted_by = nil)
      ranges = [16, 8, 0].map do |shift|
        next (colors.last >> shift & 255) - (colors.first >> shift & 255) if shift == sorted_by

        minimum, maximum = colors.map { |color| color >> shift & 255 }.minmax
        maximum - minimum
      end
      range = ranges.max
      { colors: colors, count: count, shift: 16 - ranges.index(range) * 8, sorted_by: sorted_by, priority: (range << 40) + count }
    end
    private_class_method :measure_box
  end
end

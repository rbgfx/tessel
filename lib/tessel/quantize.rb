# frozen_string_literal: true

module Tessel
  module Quantize
    MATRIX = [
      [0, 48, 12, 60, 3, 51, 15, 63], [32, 16, 44, 28, 35, 19, 47, 31],
      [8, 56, 4, 52, 11, 59, 7, 55], [40, 24, 36, 20, 43, 27, 39, 23],
      [2, 50, 14, 62, 1, 49, 13, 61], [34, 18, 46, 30, 33, 17, 45, 29],
      [10, 58, 6, 54, 9, 57, 5, 53], [42, 26, 38, 22, 41, 25, 37, 21]
    ].freeze
    private_constant :MATRIX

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
        pixels = image.bytes.unpack("N*")
        (-position % stride).step(pixels.length - 1, stride) do |index|
          pixel = pixels[index]
          histogram[pixel >> 8] += 1 if (pixel & 255).positive?
        end
        position += pixels.length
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
      raise ArgumentError, "unknown dither: #{dither}" unless %i[none floyd_steinberg ordered].include?(dither)

      palette ||= palette_for(image, colors: colors)
      palette = palette.map do |color|
        raise TypeError, "palette colors must be RGB triples" unless color.is_a?(Array) && color.length == 3 && color.all? { |v| v.is_a?(Integer) && v.between?(0, 255) }
        color
      end
      raise ArgumentError, "palette must contain at most 256 colors" if palette.length > 256

      pixels = image.bytes.unpack("N*")
      nearest = nearest_index(palette)
      indices = case dither
      when :none then pixels.map { |pixel| nearest[pixel >> 8] }
      when :ordered then ordered_indices(pixels, image.width, nearest)
      else diffused_indices(pixels, image.width, palette, nearest, serpentine)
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
      Image.from_rgba(image.width, image.height, pixels.pack("N*"), metadata: image.metadata)
    end

    # Walks the palette outward from the closest green level, so most entries are
    # never measured. Ties go to the lowest palette index.
    def nearest_index(palette)
      reds, greens, blues = palette.transpose
      order = palette.each_index.sort_by { |index| [greens[index], index] }
      levels = order.map { |index| greens[index] }
      Hash.new do |cache, color|
        red = color >> 16
        green = (color >> 8) & 255
        blue = color & 255
        above = levels.bsearch_index { |level| level >= green } || levels.length
        below = above - 1
        best = nil
        best_distance = 3 * 256 * 256
        while above < levels.length || below >= 0
          distance_above = above < levels.length ? levels[above] - green : 256
          distance_below = below >= 0 ? green - levels[below] : 256
          if distance_above < distance_below
            index = order[above]
            distance = distance_above * distance_above
            above += 1
          else
            index = order[below]
            distance = distance_below * distance_below
            below -= 1
          end
          break if distance > best_distance

          difference = red - reds[index]
          distance += difference * difference
          difference = blue - blues[index]
          distance += difference * difference
          if distance < best_distance || (distance == best_distance && index < best)
            best = index
            best_distance = distance
          end
        end
        cache[color] = best
      end
    end
    private_class_method :nearest_index

    def ordered_indices(pixels, width, nearest)
      pixels.each_with_index.map do |pixel, index|
        threshold = ((MATRIX[index / width % 8][index % width % 8] * 2 - 63) * 4).div(16)
        nearest[(clamp((pixel >> 24) + threshold) << 16) | (clamp(((pixel >> 16) & 255) + threshold) << 8) | clamp(((pixel >> 8) & 255) + threshold)]
      end
    end
    private_class_method :ordered_indices

    def diffused_indices(pixels, width, palette, nearest, serpentine)
      return [] if pixels.empty?

      indices = Array.new(pixels.length)
      # One spare pixel on each side absorbs the error that leaves the row.
      errors = Array.new((width + 2) * 3, 0)
      pixels.each_slice(width).with_index do |row, y|
        following = Array.new((width + 2) * 3, 0)
        reverse = serpentine && y.odd?
        ahead = reverse ? -3 : 3
        x = reverse ? row.length - 1 : 0
        row.length.times do
          pixel = row[x]
          if (pixel & 255).zero?
            indices[y * width + x] = nearest[pixel >> 8]
          else
            at = (x + 1) * 3
            red = clamp((pixel >> 24) + errors[at] / 16)
            green = clamp(((pixel >> 16) & 255) + errors[at + 1] / 16)
            blue = clamp(((pixel >> 8) & 255) + errors[at + 2] / 16)
            index = nearest[(red << 16) | (green << 8) | blue]
            indices[y * width + x] = index
            color = palette[index]
            diffuse(errors, following, at, ahead, red - color[0])
            diffuse(errors, following, at + 1, ahead, green - color[1])
            diffuse(errors, following, at + 2, ahead, blue - color[2])
          end
          x += reverse ? -1 : 1
        end
        errors = following
      end
      indices
    end
    private_class_method :diffused_indices

    def diffuse(current, following, at, ahead, error)
      current[at + ahead] += error * 7
      following[at - ahead] += error * 3
      following[at] += error * 5
      following[at + ahead] += error
    end
    private_class_method :diffuse

    def clamp(value)
      value.negative? ? 0 : (value > 255 ? 255 : value)
    end
    private_class_method :clamp

    def validate_colors(colors)
      raise ArgumentError, "colors must be between 2 and 256" unless colors.is_a?(Integer) && colors.between?(2, 256)
    end
    private_class_method :validate_colors

    def median_cut(histogram, limit)
      boxes = [measure_box(histogram.keys, histogram)]
      while boxes.length < limit
        index = boxes.each_index.max_by { |box_index| [boxes[box_index][:range], boxes[box_index][:count], -box_index] }
        colors, count, shift = boxes[index].values_at(:colors, :count, :shift)
        break unless colors.length > 1

        sorted = colors.sort_by { |color| (((color >> shift) & 255) << 24) | color }
        midpoint = (count + 1) / 2
        seen = 0
        split = sorted.index do |color|
          seen += histogram[color]
          seen >= midpoint
        end
        split = [[split + 1, 1].max, sorted.length - 1].min
        boxes[index, 1] = [measure_box(sorted[0...split], histogram), measure_box(sorted[split..], histogram)]
      end
      boxes.map do |box|
        [16, 8, 0].map { |shift| (box[:colors].sum { |color| ((color >> shift) & 255) * histogram[color] }.to_f / box[:count]).round }
      end.uniq
    end
    private_class_method :median_cut

    def measure_box(colors, histogram)
      ranges = [16, 8, 0].to_h do |shift|
        minimum, maximum = colors.map { |color| (color >> shift) & 255 }.minmax
        [shift, maximum - minimum]
      end
      shift, range = ranges.max_by { |_, value| value }
      { colors: colors, count: colors.sum { |color| histogram[color] }, shift: shift, range: range }
    end
    private_class_method :measure_box
  end
end

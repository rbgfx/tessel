# frozen_string_literal: true

RSpec.describe Tessel do
  it "catches all of its errors by their base class" do
    [Tessel::DecodeError, Tessel::UnsupportedError, Tessel::LimitError].each do |kind|
      caught = begin
        raise kind, "message"
      rescue Tessel::Error => error
        error
      end
      expect(caught).to be_a(kind).and be_a(ArgumentError)
    end
    expect(Tessel::Error === ArgumentError.new).to be(false)
  end

  it "has a version number" do
    expect(Tessel::VERSION).not_to be nil
  end

  it "works inside of a Ractor", if: defined?(Ractor) && Ractor.method_defined?(:value) do
    script = <<~RUBY
      Warning[:experimental] = false
      module Work
        def self.call(image)
          [Tessel::PNG.encode(image, filter: :adaptive), Tessel::JPEG.encode(image), Tessel::BMP.encode(image)].map do |bytes|
            Tessel::Quantize.quantize(Tessel.decode(bytes), colors: 4, dither: :ordered)
          end
        end
      end
      image = Tessel::Image.new(9, 7, fill: "tomato").tap { |canvas| canvas.fill_rect(1, 2, 5, 3, "#1020ff") }
      results = Array.new(2) { Ractor.new(image) { |copy| Work.call(copy) } }.map(&:value)
      print results.all?(Work.call(image))
    RUBY
    expect(IO.popen([RbConfig.ruby, "-I#{File.expand_path("../lib", __dir__)}", "-rtessel", "-e", script], err: %i[child out], &:read)).to eq("true")
  end

  it "round trips RGBA PNGs" do
    image = Tessel::Image.new(2, 2)
    image[0, 0] = [255, 0, 0, 255]
    image[1, 1] = [0, 255, 0, 128]

    decoded = Tessel.decode(Tessel::PNG.encode(image, filter: :adaptive))

    expect(decoded.bytes).to eq(image.bytes)
  end

  it "round trips repeated rows with every PNG filter" do
    rows = [[0, 0, 0], [0, 0, 0], [9, 200, 9], [9, 200, 9], [0, 0, 0], [7, 7, 7], [7, 7, 7]]
    pixels = rows.flat_map { |row| row.map { |channel| [channel, 255 - channel, channel / 2, 255] } }
    image = Tessel::Image.from_rgba(3, 7, pixels.flatten.pack("C*"))

    %i[none sub up average paeth adaptive].product(%i[rgba rgb palette]).each do |filter, color_type|
      expect(Tessel.decode(Tessel::PNG.encode(image, filter: filter, color_type: color_type))).to eq(image)
    end
  end

  it "picks the PNG color type that keeps every pixel" do
    image = ->(width, height, &pixel) { Tessel::Image.from_rgba(width, height, Array.new(width * height, &pixel).flatten.pack("C*")) }
    expected = {
      image.call(9, 3) { |index| [index % 2 * 255] * 3 + [255] } => [1, 3],
      image.call(16, 16) { |index| [index, 0, 0, 255 - index] } => [8, 3],
      image.call(16, 16) { |index| [index, index, index, 255] } => [8, 0],
      image.call(32, 16) { |index| [index / 2, index / 2, index / 2, 255 - index % 2] } => [8, 4],
      image.call(32, 16) { |index| [index / 2, index % 2, 0, 255] } => [8, 2],
      image.call(32, 16) { |index| [index / 2, 0, 0, index % 2] } => [8, 6]
    }

    expected.each do |source, header|
      encoded = Tessel::PNG.encode(source, color_type: :auto)
      expect(encoded.byteslice(24, 2).bytes).to eq(header)
      expect(Tessel.decode(encoded)).to eq(source)
    end
  end

  it "describes an image without its pixels" do
    expect(Tessel::Image.new(320, 180).inspect).to eq("#<Tessel::Image 320x180>")
  end

  it "compares images by size and pixels, not by metadata" do
    image = Tessel::Image.new(3, 2, fill: "#336699", metadata: { "Title" => "blue" })
    decoded = Tessel.decode(Tessel::PNG.encode(image, metadata: {}))
    changed = image.dup
    changed[2, 1] = [51, 102, 153, 254]

    expect(decoded).to eq(image)
    expect([changed, decoded].index(image)).to eq(1)
    expect(changed).not_to eq(image)
    expect(Tessel::Image.new(2, 3, fill: "#336699")).not_to eq(image)
    expect(image).not_to eq(image.bytes)
    expect(image).not_to eq(nil)
  end

  it "keeps an image usable as a hash key while it is drawn on" do
    image = Tessel::Image.new(2, 2)
    names = { image => "canvas" }
    image.clear("#ffffff")

    expect(names[image]).to eq("canvas")
    expect(names[image.dup]).to be_nil
  end

  it "blends a color over many pixels exactly" do
    source = [0, 90, 255]
    below = Array.new(512) { |index| [index & 255, 255 - (index & 255), index * 7 & 255, 255] }
    (1..254).each do |alpha|
      image = Tessel::Image.from_rgba(256, 2, below.flatten.pack("C*"))
      image.fill_rect(0, 0, 256, 2, [*source, alpha], blend: :alpha)
      expected = below.map { |*color, _| [*color.zip(source).map { |old, new| (new * alpha + old * (255 - alpha)) / 255 }, 255] }
      expect(image.bytes.unpack("C*").each_slice(4).to_a).to eq(expected)
    end
  end

  it "blends large areas like single pixels, with and without translucent pixels" do
    noise = Random.new(5).bytes(300 * 100 * 4)
    3.step(noise.bytesize - 1, 4) { |place| noise.setbyte(place, 255) }
    [nil, 7, 299 * 100].each do |translucent|
      noise.setbyte(translucent * 4 + 3, 60) if translucent
      whole, single = Array.new(2) { Tessel::Image.from_rgba(300, 100, noise) }
      whole.fill_rect(1, 1, 298, 98, [10, 200, 90, 77], blend: :alpha)
      (1..98).each { |y| (1..298).each { |x| single.fill_rect(x, y, 1, 1, [10, 200, 90, 77], blend: :alpha) } }
      expect(whole.bytes == single.bytes).to be(true)
    end
  end

  # Draws one pixel after the other on an array of colors.
  class PlainImage
    attr_reader :pixels

    def initialize(width, height, pixels)
      @width, @height, @pixels = width, height, pixels
    end

    def put(x, y, color, blend)
      return unless x.between?(0, @width - 1) && y.between?(0, @height - 1)

      below = @pixels[y * @width + x]
      alpha = color[3]
      total = alpha * 255 + below[3] * (255 - alpha)
      return @pixels[y * @width + x] = color if blend == :copy
      return if alpha.zero?

      @pixels[y * @width + x] = [*color.first(3).zip(below).map { |new, old| (new * alpha * 255 + old * below[3] * (255 - alpha)) / total }, total / 255]
    end
  end

  it "draws rectangles, images, and masks like one pixel after the other" do
    random = Random.new(21)
    noise = lambda do |width, height, alphas|
      Array.new(width * height) { [random.rand(256), random.rand(256), random.rand(256), alphas.sample(random: random)] }
    end
    [[9, 7, [255]], [40, 5, [255]], [23, 11, [0, 60, 255]], [1, 6, [255, 100]], [150, 9, [255]], [150, 9, [255] * 900 + [3]]].each do |width, height, alphas|
      # Areas of one color take a shorter way than others.
      start = noise.call(width, height, alphas).each_with_index.map { |color, index| index / 37 % 3 == 1 ? [9, 8, 7, alphas.last] : color }
      plain = PlainImage.new(width, height, start)
      image = Tessel::Image.from_rgba(width, height, start.flatten.pack("C*"))
      25.times do |step|
        x, y = random.rand(-4..width), random.rand(-4..height)
        columns, rows = [random.rand(-1..width + 6), random.rand(-1..height + 6)]
        color = [random.rand(256), random.rand(256), random.rand(256), [0, 1, 99, 254, 255].sample(random: random)]
        blend = %i[copy alpha].sample(random: random)
        case step % 4
        when 0, 1
          expect(image.fill_rect(x, y, columns, rows, color, blend: blend)).to equal(image)
          (y...y + rows).each { |b| (x...x + columns).each { |a| plain.put(a, b, color, blend) } }
        when 2
          left, top = random.rand(-3..5), random.rand(-3..5)
          pixels = noise.call(12, 8, [0, 40, 255, 255])
          options = random.rand(2).zero? ? { w: columns, h: rows } : {}
          expect(image.blit(Tessel::Image.from_rgba(12, 8, pixels.flatten.pack("C*")), x, y, sx: left, sy: top, blend: blend, **options)).to equal(image)
          (0...options.fetch(:h, 8 - top)).each do |b|
            (0...options.fetch(:w, 12 - left)).each { |a| plain.put(x + a, y + b, pixels[(top + b) * 12 + left + a], blend) if (left + a).between?(0, 11) && (top + b).between?(0, 7) }
          end
        else
          coverages = Array.new(70) { [0, 0, 255, 255, 80, random.rand(256)].sample(random: random) }
          mask = Struct.new(:width, :height, :bytes).new(10, 7, coverages.pack("C*"))
          expect(image.blit_mask(mask, x, y, color)).to equal(image)
          coverages.each_with_index { |coverage, index| plain.put(x + index % 10, y + index / 10, [*color.first(3), color[3] * coverage / 255], :alpha) }
        end
        expect(image.bytes.unpack("C4" * (width * height)).each_slice(4).to_a == plain.pixels).to be(true), "step #{step} at #{width}x#{height}"
      end
      image.clear("#01020304")
      expect(image.bytes).to eq("\1\2\3\4".b * (width * height))
    end
  end

  it "reads and writes pixels only inside of the image" do
    image = Tessel::Image.new("3", 2, fill: "#112233")
    [[-1, 0], [3, 0], [0, -1], [0, 2]].each do |x, y|
      expect(image[x, y]).to be_nil
      image[x, y] = "#ffffff"
    end
    expect(image.bytes).to eq("\x11\x22\x33\xFF".b * 6)
    [[0, 0], [2, 1]].each { |x, y| image[x, y] = [x, y, 9] }
    expect([image[0, 0], image[2, 1], image[1, 1]]).to eq([[0, 0, 9, 255], [2, 1, 9, 255], [17, 34, 51, 255]])
    expect(image.to_rgb_bytes).to eq([0, 0, 9, *[17, 34, 51] * 4, 2, 1, 9].pack("C*"))
    expect([image.to_rgba_bytes.frozen?, image.bytes.encoding]).to eq([true, Encoding::BINARY])
  end

  it "refuses to draw with wrong arguments or on a frozen image" do
    image = Tessel::Image.new(2, 2)
    { -> { image.fill_rect(0, 0, 1, 1, "#fff", blend: :add) } => "unknown blend: add; use :copy or :alpha", -> { image.blit(image, 0, 0, blend: :add) } => "unknown blend: add; use :copy or :alpha",
      -> { Tessel::Image.new(-1, 2) } => "width and height must be non-negative", -> { Tessel::Image.new(2, -1) } => "width and height must be non-negative",
      -> { Tessel::Image.from_rgba(-1, -1, "\0" * 4) } => "width and height must be non-negative", -> { Tessel::Image.from_rgba(1, 1, "\0" * 5) } => "RGBA byte length must be 4",
      -> { image.scale_nearest(-1, 2) } => "dimensions must be non-negative", -> { image.scale_nearest(2, -1) } => "dimensions must be non-negative", -> { image.rotate(45) } => "degrees must be a multiple of 90",
      -> { image.rotate("90") } => "degrees must be a multiple of 90" }.each { |step, message| expect(&step).to raise_error(ArgumentError, message) }
    expect { image.blit("image", 0, 0) }.to raise_error(TypeError, "source must be a Tessel::Image")
    expect { image.blit_mask(Struct.new(:width, :bytes).new(1, "\0"), 0, 0, "#fff") }.to raise_error(TypeError, "mask must respond to width, height and bytes")
    before = image.bytes
    mask = Struct.new(:width, :height, :bytes).new(1, 1, "\xFF".b)
    image.freeze
    [-> { image[0, 0] = "#fff" }, -> { image.clear("#fff") }, -> { image.fill_rect(0, 0, 1, 1, "#fff") }, -> { image.hspan(0, 1, 0, "#fff") }, -> { image.blit(Tessel::Image.new(1, 1), 0, 0) }, -> { image.blit_mask(mask, 0, 0, "#fff") }].each do |step|
      expect(&step).to raise_error(FrozenError, "can't modify frozen image")
    end
    expect(image.bytes).to eq(before)
  end

  it "keeps the color profile and copies the metadata of a transformed image" do
    image = Tessel::Image.from_rgba(3, 2, [*1..24].pack("C*"), metadata: { title: :cat }, icc_profile: "profile")
    transformed = { flip_horizontal: [], flip_vertical: [], rotate: [90], upright: [], dup: [], scale_nearest: [6, 4] }.map { |name, arguments| image.public_send(name, *arguments) } + [180, 270, -90, 0, 450].map { |degrees| image.rotate(degrees) }
    transformed.each do |copy|
      expect([copy.metadata, copy.icc_profile]).to eq([{ "title" => "cat" }, "profile"])
      copy.metadata["title"] = "dog"
    end
    expect(image.metadata).to eq("title" => "cat")
    expect(image.crop(1, 0, 2, 1)).to have_attributes(metadata: {}, icc_profile: "profile", bytes: [*5..12].pack("C*"))
    expect(image.rotate(-90)).to eq(image.rotate(270))
    expect([image.scale_nearest(0, 4), image.scale_nearest(4, 0), Tessel::Image.new(0, 3, metadata: { "a" => 1 }).scale_nearest(2, 2)].map { |copy| [copy.width, copy.height, copy.bytes.bytes.sum, copy.metadata.values] })
      .to eq([[0, 4, 0, ["cat"]], [4, 0, 0, ["cat"]], [2, 2, 0, ["1"]]])
  end

  it "clips spans and alpha blends" do
    image = Tessel::Image.new(3, 2, fill: "#000000")
    image.hspan(-1, 1, 0, [255, 0, 0, 255])
    image.fill_rect(1, 0, 1, 1, [255, 0, 0, 128], blend: :alpha)

    expect(image[0, 0]).to eq([255, 0, 0, 255])
    expect(image[1, 0]).to eq([255, 0, 0, 255])
    expect(image[2, 0]).to eq([0, 0, 0, 255])
  end

  it "accepts every packed color, including one that starts with the byte of a hash sign" do
    packed = Tessel::Color.pack([35, 1, 2, 255])
    image = Tessel::Image.new(1, 1, fill: packed)

    expect(image[0, 0]).to eq([35, 1, 2, 255])
    expect { Tessel::Color.pack("#xyz") }.to raise_error(ArgumentError)
  end

  it "takes color names as symbols, and shows the accepted forms for other values" do
    expect(Tessel::Color.pack(:tomato)).to eq(Tessel::Color.pack("tomato"))
    expect(Tessel::Image.new(1, 1, fill: :blue)[0, 0]).to eq([0, 0, 255, 255])
    expect { Tessel::Color.pack(:reddish) }.to raise_error(ArgumentError, /CSS name.*"reddish"/)
    expect { Tessel::Color.pack(0xff0000) }.to raise_error(TypeError, /"tomato".*\[255, 99, 71\], got 16711680/)
  end

  it "takes every form of a color and names what is wrong with others" do
    { "#0f8" => [0, 255, 136, 255], "#0f84" => [0, 255, 136, 68], "#010203" => [1, 2, 3, 255], "010203" => [1, 2, 3, 255], "#01020304" => [1, 2, 3, 4], "ABCDEF" => [171, 205, 239, 255], "Tomato" => [255, 99, 71, 255], :red => [255, 0, 0, 255],
      [1, 2, 3] => [1, 2, 3, 255], [0, 255, 0, 0] => [0, 255, 0, 0], "\1\2\3\4".b => [1, 2, 3, 4], "blue" => [0, 0, 255, 255], Struct.new(:to_bytes).new([5, 6, 7]) => [5, 6, 7, 255] }.each do |color, bytes|
      packed = Tessel::Color.pack(color)
      expect([packed.bytes, packed.encoding, packed.frozen?]).to eq([bytes, Encoding::BINARY, true]), color.inspect
    end
    expect(Tessel::Color.pack("blue".b)).to eq("blue".b)
    forms = "color must be #rgb, #rgba, #rrggbb, #rrggbbaa, or a CSS name such as tomato, got "
    ["#12345", "#12", "#1234567", "#12345g", "nocolor", "abc", "#", "12345678\n"].each { |text| expect { Tessel::Color.pack(text) }.to raise_error(ArgumentError, forms + text.inspect) }
    [[1, 2], [1, 2, 3, 4, 5]].each { |list| expect { Tessel::Color.pack(list) }.to raise_error(TypeError, "color must contain 3 or 4 channels") }
    4.times do |index|
      [-1, 256].each { |value| expect { Tessel::Color.pack([0, 0, 0, 0].tap { |list| list[index] = value }) }.to raise_error(ArgumentError, "color channels must be between 0 and 255") }
      expect { Tessel::Color.pack([0, 0, 0, 0].tap { |list| list[index] = 0.5 }) }.to raise_error(TypeError, "color channels must be integers")
    end
    expect { Tessel::Color.pack(Struct.new(:to_bytes).new([1, 2])) }.to raise_error(TypeError, "color must contain 3 or 4 channels")
    [[1, 2, 256], [1, 2, "3"]].each { |bytes| expect { Tessel::Color.pack(Struct.new(:to_bytes).new(bytes)) }.to raise_error(ArgumentError, "color channels must be between 0 and 255") }
    expect { Tessel::Color.pack(5) }.to raise_error(TypeError, 'color must be a string such as "tomato" or "#ff6347", or an array such as [255, 99, 71], got 5')
  end

  it "expands short hex colors" do
    expect(Tessel::Color.pack("#fa0").bytes).to eq([255, 170, 0, 255])
    expect(Tessel::Color.pack("#fa08").bytes).to eq([255, 170, 0, 136])
    expect(%w[tomato blue Transparent].map { |name| Tessel::Color.pack(name).bytes }).to eq([[255, 99, 71, 255], [0, 0, 255, 255], [0, 0, 0, 0]])
    expect(Tessel::Color.pack("blue".b).bytes).to eq([98, 108, 117, 101])
    %w[bleu tomatoe].each { |name| expect { Tessel::Color.pack(name) }.to raise_error(ArgumentError, /CSS name such as tomato, got "#{name}"/) }
    expect { Tessel::Color.pack("#fa") }.to raise_error(ArgumentError, /#rgb/)
  end

  it "writes and reads metadata" do
    image = Tessel::Image.new(1, 1, metadata: { "Software" => "tessel", "日本語" => "画像" })
    decoded = Tessel.decode(Tessel::PNG.encode(image))

    expect(decoded.metadata).to eq(image.metadata)
  end

  it "rejects metadata that PNG text chunks cannot hold" do
    [{ "" => "value" }, { "a\0b" => "value" }, { "note" => "\xFF" }, { "note" => "\xFF".b }].each do |metadata|
      expect { Tessel::PNG.encode(Tessel::Image.new(1, 1, metadata: metadata)) }.to raise_error(ArgumentError, /metadata/)
    end
  end

  it "round trips BMP pixels including alpha" do
    image = Tessel::Image.from_rgba(2, 1, [1, 2, 3, 4, 255, 128, 0, 200].pack("C*"))
    expect(Tessel.decode(Tessel::BMP.encode(image)).bytes).to eq(image.bytes)
  end

  it "reads 32-bit BMP files that place channels with bit masks" do
    bitfields = lambda do |header_size, masks, pixel|
      info = [header_size, 1, 1, 1, 32, 3, 4, 0, 0, 0, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
      body = info + masks.pack("L<*")
      body = body.ljust(header_size, "\0") if header_size > 40
      "BM".b + [18 + body.bytesize, 0, 0, 14 + body.bytesize].pack("L<S<S<L<") + body + pixel
    end

    argb = [0xff0000, 0xff00, 0xff, 0xff000000]
    expect(Tessel.decode(bitfields.call(124, argb, "\x1e\x14\x0a\x80".b))[0, 0]).to eq([10, 20, 30, 128])
    expect(Tessel.decode(bitfields.call(40, argb.first(3), "\x1e\x14\x0a\x00".b))[0, 0]).to eq([10, 20, 30, 255])
    expect(Tessel.decode(bitfields.call(40, [0xff, 0xff00, 0xff0000], "\x1e\x14\x0a\x00".b))[0, 0]).to eq([30, 20, 10, 255])
    ten_bits = [0x3ff00000, 0xffc00, 0x3ff]
    expect(Tessel.decode(bitfields.call(40, ten_bits, [(1023 << 20) | (512 << 10)].pack("L<")))[0, 0]).to eq([255, 128, 0, 255])
    expect { Tessel.decode(bitfields.call(40, [0xf0f, 0xf0, 0xf000], "\0\0\0\0".b)) }.to raise_error(Tessel::UnsupportedError)
  end

  it "reads 32-bit BMP files with an unused fourth byte as opaque" do
    unused = Tessel::Image.from_rgba(2, 1, [200, 100, 50, 0, 0, 0, 0, 0].pack("C*"))
    expect(Tessel.decode(Tessel::BMP.encode(unused)).bytes.bytes).to eq([200, 100, 50, 255, 0, 0, 0, 255])

    { [0, 0, 1, 0] => 255, [255, 255, 255, 0] => 255, [0, 0, 0, 1] => 1, [9, 9, 9, 255] => 255, [9, 9, 9, 254] => 254 }.each do |color, alpha|
      expect(Tessel.decode(Tessel::BMP.encode(Tessel::Image.new(1, 1, fill: color)))[0, 0]).to eq([*color.first(3), alpha])
    end

    clear = Tessel::Image.new(2, 1)
    expect(Tessel.decode(Tessel::BMP.encode(clear)).bytes).to eq(clear.bytes)
  end

  it "reads 24-bit BMP files with row padding" do
    header = "BM".b + [70, 0, 0, 54].pack("L<S<S<L<") + [40, 2, 2, 1, 24, 0, 16, 0, 0, 0, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
    rows = [7, 8, 9, 10, 11, 12, 0, 0, 1, 2, 3, 4, 5, 6, 0, 0].pack("C*")
    expect(Tessel.decode(header + rows).bytes.bytes).to eq([3, 2, 1, 255, 6, 5, 4, 255, 9, 8, 7, 255, 12, 11, 10, 255])
  end

  it "reads 1, 4, and 8-bit palette BMP files" do
    indexed = lambda do |depth, palette, rows, colors_used: palette.length, compression: 0|
      offset = 54 + palette.length * 4
      info = [40, 3, 2, 1, depth, compression, 0, 0, 0, colors_used, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
      "BM".b + [offset + 8, 0, 0, offset].pack("L<S<S<L<") + info + palette.flatten.pack("C*") + rows
    end
    # Entries are stored as blue, green, red, and an unused byte.
    palette = [[0, 0, 255, 0], [255, 0, 0, 0]]
    red = [255, 0, 0, 255]
    blue = [0, 0, 255, 255]
    expected = [red, blue, red, blue, blue, red].flatten

    { 1 => "\xC0\0\0\0\x40\0\0\0".b, 4 => "\x11\0\0\0\x01\0\0\0".b, 8 => "\1\1\0\0\0\1\0\0".b }.each do |depth, rows|
      expect(Tessel.decode(indexed.call(depth, palette, rows)).bytes.bytes).to eq(expected)
    end
    full = indexed.call(1, palette, "\xC0\0\0\0\x40\0\0\0".b, colors_used: 0)
    expect(Tessel.decode(full).bytes.bytes).to eq(expected)

    expect { Tessel.decode(indexed.call(8, palette, "\1\2\0\0\0\1\0\0".b)) }.to raise_error(Tessel::DecodeError, /palette/)
    expect { Tessel.decode(indexed.call(8, palette, "\0".b * 8, colors_used: 200)) }.to raise_error(Tessel::DecodeError, /palette/)
    expect { Tessel.decode(indexed.call(8, palette, "\0".b * 8, compression: 2)) }.to raise_error(Tessel::UnsupportedError, /compression 2/)
  end

  # Lays out a BMP file by hand: rows are arrays of pixel numbers from the top, and masks are used with compression 3.
  def bmp_file(width, rows, depth, palette: [], masks: [], top_down: false, header_size: 40)
    lines = rows.map do |row|
      bytes = depth < 8 ? [row.map { |pixel| pixel.to_s(2).rjust(depth, "0") }.join].pack("B*") : row.map { |pixel| [pixel].pack("L<").byteslice(0, depth / 8) }.join
      bytes.ljust((bytes.bytesize + 3) / 4 * 4, "\0")
    end
    data = (top_down ? lines : lines.reverse).join
    info = [header_size, width, rows.length * (top_down ? -1 : 1), 1, depth, masks.empty? ? 0 : 3, data.bytesize, 0, 0, palette.length, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
    info = (info + masks.pack("L<*")).ljust(masks.empty? ? header_size : [header_size, 40 + masks.length * 4].max, "\0")
    body = info + palette.map { |red, green, blue| [blue, green, red, 0].pack("C*") }.join
    "BM".b + [14 + body.bytesize + data.bytesize, 0, 0, 14 + body.bytesize].pack("L<S<S<L<") + body + data
  end

  it "reads BMP files of every depth in both row orders" do
    random = Random.new(41)
    [1, 4, 8, 16, 24, 32].product([[1, 1], [7, 3], [8, 2], [9, 5], [33, 2]], [false, true]).each do |depth, (width, height), top_down|
      palette = Array.new(depth <= 8 ? [1 << depth, 200].min : 0) { Array.new(3) { random.rand(256) } }
      rows = Array.new(height) { Array.new(width) { random.rand(palette.empty? ? 1 << depth : palette.length) } }
      expected = rows.flatten.flat_map do |pixel|
        case depth
        when 16 then [10, 5, 0].map { |shift| (((pixel >> shift) & 31) * 255 / 31r).round } << 255
        when 24, 32 then [16, 8, 0, 24].map { |shift| (pixel >> shift) & 255 }.tap { |color| color[3] = 255 if depth == 24 }
        else [*palette[pixel], 255]
        end
      end
      image = Tessel::BMP.decode(bmp_file(width, rows, depth, palette: palette, top_down: top_down))
      expect([image.width, image.height, image.bytes.bytes == expected]).to eq([width, height, true]), "#{depth} bits, #{width}x#{height}"
      larger = Tessel::BMP.decode(bmp_file(width, rows, depth, palette: palette, top_down: top_down, header_size: 108))
      expect(larger).to eq(image)
    end
    { [0xf800, 0x7e0, 0x1f] => [16, 40], [0xf00, 0xf0, 0xf, 0xf000] => [16, 56], [0xff, 0xff00, 0xff0000, 0xff000000] => [32, 56], [1 << 31, 0x7fe00000, 0x1ff] => [32, 40], [0xff0000, 0xff00, 0xff, 0] => [32, 108] }.each do |masks, (depth, header_size)|
      rows = Array.new(4) { Array.new(5) { random.rand(1 << depth) } }
      expected = rows.flatten.flat_map do |pixel|
        [*masks, 0].first(4).map do |mask|
          low = mask.to_s(2)[/0*\z/].length
          mask.zero? ? 255 : ((pixel & mask) >> low).then { |value| (value * 255r / (mask >> low)).round(half: :up) }
        end
      end
      expect(Tessel::BMP.decode(bmp_file(5, rows, depth, masks: masks, header_size: header_size)).bytes.bytes).to eq(expected), masks.inspect
    end
  end

  it "names what is wrong with a BMP file" do
    good = bmp_file(2, [[1, 2], [3, 4]], 32)
    patch = ->(bytes, place, format, value) { bytes.dup.tap { |copy| copy[place, [value].pack(format).bytesize] = [value].pack(format) } }
    indexed = bmp_file(2, [[0, 1]], 8, palette: [[1, 2, 3], [4, 5, 6]])
    masked = bmp_file(1, [[1]], 16, masks: [0xf800, 0x7e0, 0x1f])
    { good.byteslice(0, 53) => "invalid BMP", "BN".b + good.byteslice(2..) => "invalid BMP", patch.call(good, 18, "l<", 0) => "invalid BMP dimensions", patch.call(good, 18, "l<", -2) => "invalid BMP dimensions",
      patch.call(good, 22, "l<", 0) => "invalid BMP dimensions", good.byteslice(0...-1) => "truncated BMP pixel data", patch.call(good, 10, "L<", 53) => "truncated BMP pixel data", patch.call(good, 10, "L<", 71) => "truncated BMP pixel data",
      patch.call(indexed, 46, "L<", 257) => "invalid BMP palette", patch.call(indexed, 46, "L<", 3) => "invalid BMP palette", patch.call(indexed, 46, "L<", 0) => "invalid BMP palette",
      patch.call(indexed, 62, "C", 2) => "BMP palette index out of range", masked.byteslice(0, 65).tap { |bytes| bytes[10, 4] = [54].pack("L<") } => "truncated BMP color masks" }.each do |bytes, message|
      expect { Tessel::BMP.decode(bytes) }.to raise_error(Tessel::DecodeError, message)
    end
    { patch.call(good, 26, "S<", 2) => "unsupported BMP: 32 bits per pixel, compression 0", patch.call(good, 28, "S<", 2) => "unsupported BMP: 2 bits per pixel, compression 0", patch.call(good, 14, "L<", 39) => "unsupported BMP: 32 bits per pixel, compression 0",
      patch.call(good, 30, "L<", 1) => "unsupported BMP: 32 bits per pixel, compression 1", bmp_file(1, [[1]], 16, masks: [0, 0x7e0, 0x1f]) => "unsupported BMP color masks" }.each do |bytes, message|
      expect { Tessel::BMP.decode(bytes) }.to raise_error(Tessel::UnsupportedError, message)
    end
    # Two bits per color do not need more colors than four, and a palette ends before the pixels.
    two = bmp_file(2, [[0, 1]], 1, palette: [[1, 2, 3], [4, 5, 6]])
    far = two.byteslice(0, 62) + "\0" * 16 + two.byteslice(62..)
    far[10, 4] = [78].pack("L<")
    expect(Tessel::BMP.decode(far)[1, 0]).to eq([4, 5, 6, 255])
    [patch.call(far, 46, "L<", 3), patch.call(two, 14, "L<", 41)].each { |bytes| expect { Tessel::BMP.decode(bytes) }.to raise_error(Tessel::DecodeError, "invalid BMP palette") }
    short = "BM".b + [0, 0, 32].pack("L<3") + [12, 2, 1, 1, 1].pack("L<S<4") + [3, 2, 1, 6, 5, 4].pack("C*") + "\x40\0\0\0".b
    expect(Tessel::BMP.decode(short).bytes.bytes).to eq([1, 2, 3, 255, 4, 5, 6, 255])
    [short.byteslice(0, 24), patch.call(short, 10, "L<", 25), patch.call(short, 10, "L<", 37)].each { |bytes| expect { Tessel::BMP.decode(bytes) }.to raise_error(Tessel::DecodeError, "invalid BMP") }
    expect(Tessel::BMP.decode(patch.call(short, 10, "L<", 34) + "\x40\0\0\0".b).width).to eq(2)
    runs = lambda do |data|
      bytes = bmp_file(9, [[0] * 9], 8, palette: Array.new(10) { |index| [index] * 3 })
      bytes[30, 4] = [1].pack("L<")
      bytes.byteslice(0, 94) + data
    end
    expect(Tessel::BMP.decode(runs.call([0, 9, *1..9, 0, 0, 1].pack("C*"))).bytes.unpack("Cx3" * 9)).to eq([*1..9])
    expect { Tessel::BMP.decode(runs.call([0, 9, *1..8].pack("C*"))) }.to raise_error(Tessel::DecodeError, "truncated BMP pixel data")
    expect(Tessel::BMP.decode(good, max_pixels: 4).width).to eq(2)
    expect { Tessel::BMP.decode(good, max_pixels: 3) }.to raise_error(Tessel::LimitError, "image exceeds pixel limit")
  end

  it "writes BMP files with 32 bits per pixel from the bottom up" do
    image = Tessel::Image.from_rgba(2, 2, [*1..16].pack("C*"))
    header = "BM".b + [70, 0, 54].pack("L<3") + [40, 2, 2].pack("L<3") + [1, 32].pack("S<2") + [0, 16, 2835, 2835, 0, 0].pack("L<6")
    expect(Tessel::BMP.encode(image)).to eq(header + [11, 10, 9, 12, 15, 14, 13, 16, 3, 2, 1, 4, 7, 6, 5, 8].pack("C*"))
  end

  it "reads random run-length encoded BMP files like a simple decoder" do
    random = Random.new(43)
    40.times do |round|
      depth = [4, 8][round % 2]
      width, height = random.rand(1..12), random.rand(1..6)
      grid = Array.new(height) { Array.new(width, 0) }
      x = y = 0
      data = []
      draw = ->(pixels) { pixels.each { |pixel| grid[y][x] = pixel if x < width; x += 1 } }
      while y < height
        case random.rand(6)
        when 0
          data.push(0, 0)
          x = 0
          y += 1
        when 1
          right, up = random.rand(3), random.rand(2)
          data.push(0, 2, right, up)
          x += right
          y += up
        when 2
          break data.push(0, 1) if random.rand(4).zero?
        when 3
          pixels = Array.new(random.rand(3..9)) { random.rand(1 << depth) }
          bytes = depth == 8 ? pixels.dup : pixels.each_slice(2).map { |high, low| high * 16 + low.to_i }
          bytes << 0 if bytes.length.odd?
          data.push(0, pixels.length, *bytes)
          draw.call(pixels)
        else
          count, value = random.rand(1..9), random.rand(256)
          data.push(count, value)
          draw.call(Array.new(count) { |index| depth == 8 ? value : (index.even? ? value / 16 : value % 16) })
        end
      end
      palette = Array.new(1 << depth) { |index| [index, 255 - index, index / 2, 0] }.flatten.pack("C*")
      info = [40, width, height, 1, depth, depth == 8 ? 1 : 2, data.length, 0, 0, 0, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
      bytes = "BM".b + [0, 0, 54 + palette.bytesize].pack("L<3") + info + palette + data.pack("C*")
      blues = Tessel::BMP.decode(bytes).bytes.unpack("x2Cx" * (width * height))
      expect(blues.each_slice(width).to_a).to eq(grid.reverse), "round #{round}"
    end
  end

  it "reads 16-bit BMP files" do
    high_color = lambda do |compression, pixels, masks = []|
      offset = 54 + masks.length * 4
      info = [40, 3, 1, 1, 16, compression, 8, 0, 0, 0, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
      "BM".b + [offset + 8, 0, 0, offset].pack("L<S<S<L<") + info + masks.pack("L<*") + pixels.pack("S<*")
    end

    rgb555 = Tessel.decode(high_color.call(0, [0x7c00, 0x03e0, 0x4210, 0]))
    expect([rgb555[0, 0], rgb555[1, 0], rgb555[2, 0]]).to eq([[255, 0, 0, 255], [0, 255, 0, 255], [132, 132, 132, 255]])

    rgb565 = Tessel.decode(high_color.call(3, [0xf800, 0x07e0, 0x8410, 0], [0xf800, 0x07e0, 0x1f]))
    expect([rgb565[0, 0], rgb565[1, 0], rgb565[2, 0]]).to eq([[255, 0, 0, 255], [0, 255, 0, 255], [132, 130, 132, 255]])
    expect { Tessel.decode(high_color.call(3, [0] * 4, [0xf0f0, 0x0f00, 0xf])) }.to raise_error(Tessel::UnsupportedError, /masks/)
  end

  it "reads BMP files with the short OS/2 header" do
    short = lambda do |depth, colors, rows|
      ["BM", 0, 0, 26 + colors.length, 12, 3, 2, 1, depth].pack("a2L<4S<4") + colors.pack("C*") + rows.pack("C*")
    end
    # The colors and the rows of 24-bit files are stored as blue, green, and red.
    palette = Tessel.decode(short.call(8, [0, 0, 255, 0, 255, 0], [1, 1, 0, 0, 0, 1, 0, 0]))
    expect([palette[0, 0], palette[1, 0], palette[2, 1]]).to eq([[255, 0, 0, 255], [0, 255, 0, 255], [255, 0, 0, 255]])
    direct = Tessel.decode(short.call(24, [], [0, 0, 9] * 3 + [0] * 3 + [7, 8, 9] * 3 + [0] * 3))
    expect([direct[0, 0], direct[2, 1]]).to eq([[9, 8, 7, 255], [9, 0, 0, 255]])

    [short.call(8, [], [0] * 8), short.call(24, [], [0] * 20), short.call(24, [], []).byteslice(0, 20)].each do |broken|
      expect { Tessel.decode(broken) }.to raise_error(Tessel::DecodeError)
    end
  end

  it "reads run-length encoded BMP files" do
    compressed = lambda do |depth, bytes, height: 3|
      info = [40, 5, height, 1, depth, depth == 8 ? 1 : 2, bytes.length, 0, 0, 4, 0].pack("L<l<l<S<S<L<L<l<l<L<L<")
      palette = Array.new(4) { |index| [index, index, index, 0] }.flatten.pack("C*")
      "BM".b + [70 + bytes.length, 0, 0, 70].pack("L<S<S<L<") + info + palette + bytes.pack("C*")
    end
    indexes = ->(bmp) { Tessel.decode(bmp).bytes.unpack("Cx3" * 15).each_slice(5).to_a }

    # A run and a literal, a jump to the right and up, then the end of the bitmap.
    rle8 = [2, 1, 0, 3, 3, 2, 1, 0, 0, 0, 1, 3, 0, 2, 2, 1, 1, 2, 0, 1]
    expect(indexes.call(compressed.call(8, rle8))).to eq([[0, 0, 0, 2, 0], [3, 0, 0, 0, 0], [1, 1, 3, 2, 1]])
    # Runs of four-bit pixels alternate between two colors.
    rle4 = [5, 0x12, 0, 0, 0, 5, 0x32, 0x10, 0x30, 0, 0, 0, 3, 0x33, 0, 0]
    expect(indexes.call(compressed.call(4, rle4))).to eq([[3, 3, 3, 0, 0], [3, 2, 1, 0, 3], [1, 2, 1, 2, 1]])

    [[], [5], [5, 1], [0, 5, 1], [0, 2, 1]].each do |bytes|
      expect { Tessel.decode(compressed.call(8, bytes)) }.to raise_error(Tessel::DecodeError, /truncated/)
    end
    # Pixels after the end of a row are not drawn.
    expect(indexes.call(compressed.call(4, [6, 0x12, 0, 0, 0, 6, 0x32, 0x10, 0x33, 0, 0, 0, 5, 0x33, 2, 0x11, 0, 1]))).to eq([[3, 3, 3, 3, 3], [3, 2, 1, 0, 3], [1, 2, 1, 2, 1]])
    expect { Tessel.decode(compressed.call(8, rle8, height: -3)) }.to raise_error(Tessel::DecodeError, /bottom-up/)
  end

  it "rejects truncated PPM headers and invalid sample data" do
    expect { Tessel.decode("P6\n2 ") }.to raise_error(Tessel::DecodeError)
    expect { Tessel.decode("P6\n1 1\n255\n\x00".b) }.to raise_error(Tessel::DecodeError)
    expect { Tessel.decode("P3\n1 1\n255\n256 0 0") }.to raise_error(Tessel::DecodeError)
    expect { Tessel.decode("P3\n1 1\n255\n0 0 0 12") }.to raise_error(Tessel::DecodeError)
  end

  it "reads gray PGM and black and white PBM files" do
    grays = ->(bytes) { Tessel.decode(bytes.b).to_rgb_bytes.bytes.each_slice(3).map { |rgb| rgb.uniq.then { |values| values.one? ? values.first : rgb } } }
    expect(grays.call("P5\n# a comment\n3 1\n255\n\x00\x80\xFF")).to eq([0, 128, 255])
    expect(grays.call("P5 2 1 65535\n\x80\x80\xFF\xFF")).to eq([128, 255])
    expect(grays.call("P5 3 1 15\n\x00\x08\x0F")).to eq([0, 136, 255])
    expect(grays.call("P2\n3 1\n100\n0 50 # half\n100\n")).to eq([0, 128, 255])
    # Each row of a PBM file starts with a new byte.
    expect(grays.call("P4\n9 2\n\x80\x80\x7F\x00")).to eq([0, *[255] * 7, 0, 255, *[0] * 7, 255])
    expect(grays.call("P1\n3 2\n1 0 1 # black, white, black\n011\n")).to eq([0, 255, 0, 255, 0, 0])
    expect(grays.call("P5# a comment\n1 1 255\n\x07")).to eq([7])
    expect(Tessel.decode("P4 1 1 \x80".b).bytes).to eq("\0\0\0\xFF".b)

    ["P5 2 1 255\n1", "P5 1 1 255\n12", "P4 9 1\n1", "P1 2 1\n1", "P1 2 1\n12", "P1 1 1", "P2 1 1 9\n10", "P5 1 1 0\n1"].each do |broken|
      expect { Tessel.decode(broken.b) }.to raise_error(Tessel::DecodeError)
    end
    expect { Tessel.decode("P7\nWIDTH 1\n") }.to raise_error(Tessel::UnsupportedError)
    expect { Tessel.decode("P5 9 9 255\n", max_pixels: 80) }.to raise_error(Tessel::LimitError)

    Dir.mktmpdir do |directory|
      path = File.join(directory, "scan.pbm")
      File.binwrite(path, "P4\n# scan\n9 2\n\0\0\0\0")
      expect(Tessel.size(path)).to eq([9, 2])
    end
  end

  it "reads the six kinds of PPM, PGM, and PBM files with every maximum" do
    random = Random.new(47)
    [1, 2, 15, 100, 254, 255, 256, 1000, 65_535].each do |maximum|
      [1, 3].each do |channels|
        samples = Array.new(4 * 3 * channels) { random.rand(maximum + 1) }
        samples[0] = maximum
        expected = samples.map { |sample| (sample * 255r / maximum).round }.each_slice(channels).flat_map { |color| [*(channels == 1 ? color * 3 : color), 255] }
        plain = "P#{channels == 1 ? 2 : 3}\n4 3 #{maximum}\n#{samples.join(" ")}"
        raw = "P#{channels == 1 ? 5 : 6} 4\t3\r\n#{maximum}\n".b + samples.pack(maximum < 256 ? "C*" : "n*")
        [plain, plain + "\n# the end", raw, raw.sub("#{maximum}\n", "#{maximum}\r\n"), raw.sub(" ", " # width, then height\n")].each do |bytes|
          image = Tessel::PPM.decode(bytes)
          expect([image.width, image.height, image.bytes.bytes]).to eq([4, 3, expected])
        end
      end
    end
    [1, 7, 8, 9, 16].each do |width|
      bits = Array.new(width * 3) { random.rand(2) }
      expected = bits.flat_map { |bit| bit == 1 ? [0, 0, 0, 255] : [255] * 4 }
      packed = bits.each_slice(width).map { |row| [row.join].pack("B*") }.join
      expect(Tessel::PPM.decode("P4 #{width} 3\n".b + packed).bytes.bytes).to eq(expected)
      expect(Tessel::PPM.decode("P1\n#{width} 3\n#{bits.join} # the end").bytes.bytes).to eq(expected)
    end
  end

  it "names what is wrong with a PPM file" do
    { "P0 1 1 1\n1" => "invalid PPM", "P" => "invalid PPM", "P3" => "invalid PPM", "P3 " => "truncated PPM", "P3 # 1 1" => "truncated PPM", "P3 1 -1 255\n1 1 1" => "invalid PPM number", "P3 0 1 255\n" => "invalid PPM dimensions", "P3 1 0 255\n" => "invalid PPM dimensions",
      "P3 1 1 0\n0 0 0" => "invalid PPM dimensions", "P3 1 1 65536\n0 0 0" => "invalid PPM dimensions", "P6 1 1 255" => "truncated PPM header", "P6 1 1 255\n12" => "invalid PPM pixel data length", "P6 1 1 255\n1234" => "invalid PPM pixel data length",
      "P6 1 1 256\n123" => "invalid PPM pixel data length", "P3 1 1 9\n1 2 3 4" => "extra PPM samples", "P3 1 1 9\n1 2 3 #4\n4" => "extra PPM samples", "P3 1 1 9\n1 2 10" => "PPM sample exceeds maximum", "P5 1 1 9\n\n" => "PPM sample exceeds maximum",
      "P4 9 1\n1" => "invalid PBM pixel data length", "P1 2 1\n2 1" => "invalid PBM pixel data", "P1 2 1\n1" => "invalid PBM pixel data" }.each do |text, message|
      expect { Tessel::PPM.decode(text) }.to raise_error(Tessel::DecodeError, message), text.inspect
    end
    expect(Tessel::PPM.decode("P5 2 2 255\n1234", max_pixels: 4).height).to eq(2)
    expect { Tessel::PPM.decode("P5 2 2 255\n1234", max_pixels: 3) }.to raise_error(Tessel::LimitError, "image exceeds pixel limit")
  end

  it "writes PPM files as bytes and as text" do
    image = Tessel::Image.from_rgba(2, 1, [1, 2, 3, 255, 40, 50, 60, 9].pack("C*"))
    expect(Tessel::PPM.encode(image)).to eq("P6\n2 1\n255\n\1\2\3()*".b.sub("()*", [40, 50, 60].pack("C*")))
    expect(Tessel::PPM.encode(image, binary: false)).to eq("P3\n2 1\n255\n1 2 3\n40 50 60\n")
  end

  it "rejects malformed PNG text and decodes Latin-1 tEXt" do
    png = Tessel::PNG.encode(Tessel::Image.new(1, 1))
    header = png.byteslice(0, 33)
    image_data = png.byteslice(33..)
    broken = header.dup
    Tessel::PNG::Chunk.write(broken, "iTXt", "name\0\1\1\0\0value".b)
    expect { Tessel.decode(broken + image_data) }.to raise_error(Tessel::DecodeError)

    valid = header.dup
    Tessel::PNG::Chunk.write(valid, "tEXt", "Title\0caf\xE9".b)
    expect(Tessel.decode(valid + image_data).metadata["Title"]).to eq("café")
  end

  it "reads compressed zTXt metadata within the metadata limit" do
    png = Tessel::PNG.encode(Tessel::Image.new(1, 1))
    with_text = lambda do |data|
      output = png.byteslice(0, 33).dup
      Tessel::PNG::Chunk.write(output, "zTXt", data)
      output << png.byteslice(33..)
    end

    comment = with_text.call("Comment\0\0".b + Zlib::Deflate.deflate("Z\xFCrich".b))
    expect(Tessel.decode(comment).metadata).to eq("Comment" => "Zürich")
    expect { Tessel.decode(comment, max_metadata_bytes: 10) }.to raise_error(Tessel::LimitError, /max_metadata_bytes/)
    expect { Tessel.decode(with_text.call("Comment\0\1xx")) }.to raise_error(Tessel::DecodeError)
    expect { Tessel.decode(with_text.call("Comment\0")) }.to raise_error(Tessel::DecodeError)
  end

  it "rejects misplaced and duplicate PNG palette or transparency chunks" do
    rgb = Tessel::PNG.encode(Tessel::Image.new(1, 1), color_type: :rgb)
    header = rgb.byteslice(0, 33)
    image_data = rgb.byteslice(33...-12)

    misplaced = header.dup
    Tessel::PNG::Chunk.write(misplaced, "PLTE", "\0\0\0".b)
    misplaced << image_data
    Tessel::PNG::Chunk.write(misplaced, "tRNS", "\0".b * 6)
    Tessel::PNG::Chunk.write(misplaced, "IEND", "")
    expect { Tessel.decode(misplaced) }.to raise_error(Tessel::DecodeError)

    duplicate = header.dup
    2.times { Tessel::PNG::Chunk.write(duplicate, "PLTE", "\0\0\0".b) }
    duplicate << rgb.byteslice(33..)
    expect { Tessel.decode(duplicate) }.to raise_error(Tessel::DecodeError)
  end

  it "rejects PNG streams that expand beyond their declared size" do
    image = Tessel::Image.new(1, 1)
    png = Tessel::PNG.encode(image)
    output = Tessel::SIGNATURE.dup
    output << png.byteslice(8, 25)
    Tessel::PNG::Chunk.write(output, "IDAT", Zlib::Deflate.deflate("\0".b * 100_000))
    Tessel::PNG::Chunk.write(output, "IEND", "")

    expect { Tessel.decode(output) }.to raise_error(Tessel::LimitError)
  end

  it "limits expanded PNG text metadata" do
    png = Tessel::PNG.encode(Tessel::Image.new(1, 1))
    large_text = "a".b * 1_100_000
    [Zlib::Deflate.deflate(large_text), large_text].each_with_index do |text, index|
      output = png.byteslice(0, 33).dup
      flag = index.zero? ? "\1".b : "\0".b
      Tessel::PNG::Chunk.write(output, "iTXt", "note\0".b + flag + "\0\0\0".b + text)
      output << png.byteslice(33..)
      expect { Tessel.decode(output) }.to raise_error(Tessel::LimitError, /metadata/)
    end

    compressed = png.byteslice(0, 33).dup
    Tessel::PNG::Chunk.write(compressed, "iTXt", "note\0\1\0\0\0".b + Zlib::Deflate.deflate("safe text"))
    expect(Tessel.decode(compressed + png.byteslice(33..)).metadata["note"]).to eq("safe text")

    plain = png.byteslice(0, 33).dup
    Tessel::PNG::Chunk.write(plain, "tEXt", "note\0".b + large_text)
    expect { Tessel.decode(plain + png.byteslice(33..)) }.to raise_error(Tessel::LimitError, /metadata/)
    expect(Tessel.decode(plain + png.byteslice(33..), max_metadata_bytes: 1_200_000).metadata["note"].bytesize).to eq(large_text.bytesize)
    expect { Tessel.decode(png, max_metadata_bytes: -1) }.to raise_error(ArgumentError, /max_metadata_bytes/)
  end

  it "clips blits with negative source offsets" do
    source = Tessel::Image.new(2, 1, fill: [255, 0, 0])
    target = Tessel::Image.new(3, 1)
    target.blit(source, 0, 0, sx: -1, w: 3, blend: :copy)
    expect(target[0, 0]).to eq([0, 0, 0, 0])
    expect(target[1, 0]).to eq([255, 0, 0, 255])
  end

  it "crops from the requested source origin and snapshots overlapping blits" do
    image = Tessel::Image.from_rgba(3, 1, [1, 0, 0, 255, 2, 0, 0, 255, 3, 0, 0, 255].pack("C*"))
    expect(image.crop(1, 0, 2, 1).bytes).to eq([2, 0, 0, 255, 3, 0, 0, 255].pack("C*"))
    expect(image.crop(-1, 0, 2, 1)[0, 0]).to eq([0, 0, 0, 0])

    image.blit(image, 1, 0, w: 2, blend: :copy)
    expect((0..2).map { |x| image[x, 0][0] }).to eq([1, 1, 2])

    column = Tessel::Image.from_rgba(1, 3, [1, 0, 0, 255, 2, 0, 0, 255, 3, 0, 0, 255].pack("C*"))
    column.blit(column, 0, 1, h: 2, blend: :copy)
    expect((0..2).map { |y| column[0, y][0] }).to eq([1, 1, 2])
  end

  it "keeps a color unchanged when it is blended over itself on a translucent surface" do
    [[1, 2], [3, 3], [40, 60], [128, 128], [254, 1]].each do |source_alpha, destination_alpha|
      image = Tessel::Image.new(1, 1, fill: [255, 100, 7, destination_alpha])
      image.fill_rect(0, 0, 1, 1, [255, 100, 7, source_alpha], blend: :alpha)
      expect(image[0, 0].first(3)).to eq([255, 100, 7])
    end
  end

  it "blends a color over runs of one color as over single pixels" do
    random = Random.new(4)
    runs = [1, 2, 3, 4, 5, 31, 32, 33, 100, 6].flat_map { |length| [random.bytes(4)] * length } + Array.new(40) { random.bytes(4) }
    [0, 1, 7, 30].each do |left|
      [1, 3, 4, 40, 200, runs.length - left].each do |width|
        image = Tessel::Image.from_rgba(runs.length, 1, runs.join)
        expected = image.dup
        (left...(left + width)).each { |x| expected.fill_rect(x, 0, 1, 1, [200, 100, 50, 90], blend: :alpha) }
        expect(image.fill_rect(left, 0, width, 1, [200, 100, 50, 90], blend: :alpha).bytes).to eq(expected.bytes)
      end
    end
  end

  it "clips masks and scales their coverage by the color alpha" do
    mask = Struct.new(:width, :height, :bytes).new(3, 2, [255, 128, 0, 0, 255, 255].pack("C*"))
    target = Tessel::Image.new(2, 2, fill: "#000000")
    target.blit_mask(mask, -1, 0, [200, 100, 50, 128])

    expect([target[0, 0], target[1, 0]]).to eq([[50, 25, 12, 255], [0, 0, 0, 255]])
    expect([target[0, 1], target[1, 1]]).to eq([[100, 50, 25, 255], [100, 50, 25, 255]])
  end

  it "blends runs of a mask like single pixels" do
    random = Random.new(7)
    mask = Struct.new(:width, :height, :bytes).new(9, 6, Array.new(54) { [0, 255, 255, 90].sample(random: random) }.pack("C*"))
    background = Tessel::Image.from_rgba(7, 5, random.bytes(140))
    [[0, 0], [-3, -2], [4, 3], [-9, 0], [0, 5], [20, -20]].product([255, 128, 0]).each do |(dx, dy), alpha|
      expected = background.dup
      mask.bytes.each_byte.with_index do |coverage, index|
        expected.fill_rect(dx + index % 9, dy + index / 9, 1, 1, [200, 100, 50, alpha * coverage / 255], blend: :alpha)
      end
      expect(background.dup.blit_mask(mask, dx, dy, [200, 100, 50, alpha])).to eq(expected)
    end
  end

  describe "photo data in PNG files" do
    def with_chunk(type, data, image = Tessel::Image.from_rgba(3, 2, (0..23).map { |value| value | 1 }.pack("C*")))
      png = Tessel::PNG.encode(image)
      chunk = "".b
      Tessel::PNG::Chunk.write(chunk, type, data)
      png.byteslice(0, 33) + chunk + png.byteslice(33..)
    end

    def exif(orientation, order = "n")
      long = order == "n" ? "N" : "V"
      header = order == "n" ? "MM\0*" : "II*\0"
      header.b + [8].pack(long) + [2].pack(order) + [0x10f, 2, 1, 0].pack("#{order}2#{long}2") + [0x112, 3, 1, orientation, 0].pack("#{order}2#{long}#{order}2")
    end

    it "turns an image upright by its Exif orientation" do
      sizes = { 1 => [3, 2], 2 => [3, 2], 3 => [3, 2], 4 => [3, 2], 5 => [2, 3], 6 => [2, 3], 7 => [2, 3], 8 => [2, 3] }
      # The first stored pixel, seen upright.
      corners = { 1 => [0, 0], 2 => [2, 0], 3 => [2, 1], 4 => [0, 1], 5 => [0, 0], 6 => [1, 0], 7 => [1, 2], 8 => [0, 2] }
      %w[n v].product((1..8).to_a) do |order, orientation|
        image = Tessel.decode(with_chunk("eXIf", exif(orientation, order)))
        upright = image.upright

        expect([image.width, image.height, image.orientation]).to eq([3, 2, orientation])
        expect([upright.width, upright.height, upright.orientation]).to eq([*sizes[orientation], 1])
        expect(upright[*corners[orientation]]).to eq(image[0, 0])
        expect(Tessel.decode(Tessel::PNG.encode(upright)).upright).to eq(upright)
      end
    end

    it "ignores broken Exif data" do
      ["", "MM\0*", "MM\0*\xFF\xFF\xFF\xFF", exif(9), exif(6).byteslice(0, 30), "none"].each do |data|
        expect(Tessel.decode(with_chunk("eXIf", data)).orientation).to eq(1)
      end
      expect(Tessel::Image.new(1, 1).orientation).to eq(1)
    end

    it "keeps an RGB color profile" do
      profile = "\0".b * 12 + "mntrRGB XYZ " + "\1".b * 100
      image = Tessel.decode(with_chunk("iCCP", "Display P3\0\0".b + Zlib.deflate(profile)))

      copies = [image, image.dup, image.crop(0, 0, 1, 1), image.flip_vertical, image.flip_horizontal, image.rotate(90), image.scale_nearest(2, 2), Tessel::Quantize.remap(image)]
      expect(copies.map(&:icc_profile)).to all(eq(profile))
      %i[rgba rgb palette auto].each { |type| expect(Tessel.decode(Tessel::PNG.encode(image, color_type: type)).icc_profile).to eq(profile) }
      expect(Tessel::PNG.encode(image, color_type: :gray)).not_to include("iCCP")
      expect(Tessel::PNG.encode(image, icc_profile: nil)).not_to include("iCCP")
    end

    it "writes gray pixels with a color profile as RGB" do
      image = Tessel::Image.from_rgba(300, 1, Array.new(300) { |x| [x % 256] * 3 + [255 - x / 256] }.flatten.pack("C*"))
      image.icc_profile = "\0".b * 16 + "RGB "
      expect(Tessel::PNG.encode(image, color_type: :auto).getbyte(25)).to eq(6)
    end

    it "reads images whose color profile is broken, too large, or gray" do
      gray = "\0".b * 16 + "GRAY"
      ["", "name", "name\0\0broken", "name\0\1", "name\0\0".b + Zlib.deflate(gray), "name\0\0".b + Zlib.deflate("RGB " * 300_000)].each do |data|
        expect(Tessel.decode(with_chunk("iCCP", data)).icc_profile).to be_nil
      end
    end
  end

  it "mirrors and turns an image without changing its pixels or metadata" do
    letters = ->(image) { image.bytes.unpack("a4" * image.width * image.height).map { |pixel| pixel[0] }.each_slice(image.width).map(&:join) }
    image = described_class::Image.from_rgba(3, 2, %w[A B C D E F].map { |letter| "#{letter}bc\x80" }.join.b, metadata: { "Title" => "letters" })

    expect(letters.call(image.flip_horizontal)).to eq(%w[CBA FED])
    expect(letters.call(image.rotate(90))).to eq(%w[DA EB FC])
    expect(letters.call(image.rotate(180))).to eq(%w[FED CBA])
    expect(letters.call(image.rotate(270))).to eq(%w[CF BE AD])
    expect(image.rotate(-90).bytes).to eq(image.rotate(270).bytes)
    expect(image.rotate(720).bytes).to eq(image.bytes)
    expect([image.flip_horizontal, image.rotate(90)].map(&:metadata)).to all(eq("Title" => "letters"))
    expect(letters.call(image)).to eq(%w[ABC DEF])

    empty = described_class::Image.new(3, 0)
    expect([empty.rotate(90), empty.flip_horizontal].map { |result| [result.width, result.height] }).to eq([[0, 3], [3, 0]])
    [45, 90.5, Float::NAN, Float::INFINITY, nil, "90"].each { |degrees| expect { image.rotate(degrees) }.to raise_error(ArgumentError, /multiple of 90/) }
  end

  it "turns whole images upside down" do
    image = Tessel::Image.from_rgba(3, 4, Random.new(71).bytes(48), metadata: { "a" => "b" })
    flipped = image.flip_vertical
    expect(flipped.bytes).to eq(image.bytes.unpack("a12" * 4).reverse.join)
    expect(flipped.metadata).to eq("a" => "b")
  end

  it "takes numbers with fractions and texts of numbers as positions, and returns the image" do
    image = Tessel::Image.from_rgba("3", 4.9, Random.new(72).bytes(48).force_encoding("UTF-8"))
    expect([image.width, image.height, image.bytes.encoding]).to eq([3, 4, Encoding::BINARY])
    expect([image[1.9, 2.9], image["1", "2"]]).to eq([image[1, 2]] * 2)
    [->(one) { one[1.9, 2.9] = "red" }, ->(one) { one[1, 2] = "red" }].map { |draw| image.dup.tap(&draw) }.then { |a, b| expect(a).to eq(b) }
    drawn = lambda do |*numbers|
      mask = Struct.new(:width, :height, :bytes).new(2, 2, "\xFF".b * 4)
      a, b, c, d = numbers
      [image.dup.fill_rect(a, b, c, d, "blue"), image.dup.blit(image, a, b, sx: a, sy: b, w: c, h: d), image.dup.blit_mask(mask, a, b, "red"), image.scale_nearest(c, d), image.crop(a, b, c, d), image.dup.hspan(a, c, b, "lime")]
    end
    expect(drawn.call(1.9, 1.9, 2.9, 2.9)).to eq(drawn.call(1, 1, 2, 2))
    expect(image.hspan(0, 1, 1, "lime")).to equal(image)
    expect(image.clear("tomato")).to equal(image)
    [[-1, 0], [0, -1]].each { |sides| expect { Tessel::Image.from_rgba(*sides, "") }.to raise_error(ArgumentError, "width and height must be non-negative") }
  end

  it "draws a span in one row, and nothing for a mask without pixels" do
    image = Tessel::Image.new(4, 3).hspan(1, 2, 1, "red")
    expect((0...12).select { |place| image[place % 4, place / 4][3].positive? }).to eq([5, 6])
    empty = Struct.new(:width, :height, :bytes).new(0, 0, "")
    expect(image.dup.blit_mask(empty, 0, 0, "red")).to eq(image)
  end

  it "draws a single covered pixel over translucent pixels like any other" do
    mask = Struct.new(:width, :height, :bytes).new(1, 1, "\x80".b)
    [[255, 255, 255, 40], [0, 0, 0, 254], [255, 0, 255, 255]].each do |below|
      image = Tessel::Image.new(2, 1, fill: below).blit_mask(mask, 1, 0, [200, 10, 60, 255])
      expected = Tessel::Image.new(2, 1, fill: below).blit(Tessel::Image.new(1, 1, fill: [200, 10, 60, 128]), 1, 0)
      expect(image).to eq(expected)
    end
  end

  it "checks the colors of other objects and leaves them as they are" do
    color = Struct.new(:to_bytes)
    three = color.new([1, 2, 3])
    2.times { expect(Tessel::Color.pack(three).bytes).to eq([1, 2, 3, 255]) }
    expect(three.to_bytes).to eq([1, 2, 3])
    [[0, 0, -1], [0, 256, 0]].each { |channels| expect { Tessel::Color.pack(color.new(channels)) }.to raise_error(ArgumentError, "color channels must be between 0 and 255") }
  end

  it "reads files whose bytes are marked as text" do
    image = Tessel::Image.from_rgba(5, 3, Random.new(73).bytes(60).gsub(/(...)./mn) { $1 + "\xFF".b })
    { png: Tessel::PNG, ppm: Tessel::PPM, bmp: Tessel::BMP }.each_value do |format|
      bytes = format.encode(image).dup.force_encoding("UTF-8")
      expect([Tessel.decode(bytes), format.decode(bytes)]).to eq([image, image])
    end
  end

  it "exchanges pixels with rbgl" do
    Dir.mktmpdir do |directory|
      # The parts of rbgl and larb that it uses.
      File.write(File.join(directory, "rbgl.rb"), <<~RUBY)
        module Larb
          Color = Struct.new(:r, :g, :b, :a) { def self.rgba(...) = new(...) }
        end
        module RBGL
          module Engine
            Texture = Struct.new(:width, :height, :colors)
            Framebuffer = Struct.new(:width, :height, :to_rgba_bytes)
          end
        end
      RUBY
      adapter = File.expand_path("../lib/tessel/rbgl.rb", __dir__)
      begin
        $LOAD_PATH.unshift(directory)
        load adapter
        image = Tessel::Image.from_rgba(2, 1, [0, 51, 102, 153, 204, 255, 0, 255].pack("C*"))
        file = image.write(File.join(directory, "a.png"))
        textures = [RBGL::Engine::Texture.from_image(image), RBGL::Engine::Texture.from_png(file)]
        expect(textures.map { |texture| [texture.width, texture.height, texture.colors.map(&:to_a)] }).to eq([[2, 1, [[0.0, 0.2, 0.4, 0.6], [0.8, 1.0, 0.0, 1.0]]]] * 2)
        expect(RBGL::Engine::Framebuffer.new(2, 1, image.bytes).to_image).to eq(image)
      ensure
        $LOAD_PATH.delete(directory)
        $LOADED_FEATURES.reject! { |feature| feature.end_with?("/rbgl.rb") && File.dirname(feature) == File.realpath(directory) }
        %i[RBGL Larb].each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
      end
    end
  end

  it "scales to the nearest source pixel in both directions" do
    image = Tessel::Image.from_rgba(3, 2, Array.new(6) { |i| [i, 0, 0, 255] }.flatten.pack("C*"), metadata: { "a" => "b" })
    red = ->(scaled) { scaled.bytes.unpack("C*").each_slice(4).map(&:first) }

    expect(red.call(image.scale_nearest(6, 3))).to eq([0, 0, 1, 1, 2, 2, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5])
    expect(red.call(image.scale_nearest(2, 1))).to eq([0, 1])
    expect(image.scale_nearest(1, 1).metadata).to eq("a" => "b")
  end

  it "round trips pixels through every PNG filter and color type" do
    opaque = Tessel::Image.from_rgba(5, 4, Array.new(20) { |i| [i * 37 % 256, i * 91 % 256, i * 13 % 256, 255] }.flatten.pack("C*"))
    translucent = Tessel::Image.from_rgba(5, 4, Array.new(20) { |i| [i * 37 % 256, i * 91 % 256, i * 13 % 256, i * 12] }.flatten.pack("C*"))
    %i[none sub up average paeth adaptive].each do |filter|
      expect(Tessel.decode(Tessel::PNG.encode(translucent, filter: filter)).bytes).to eq(translucent.bytes)
      expect(Tessel.decode(Tessel::PNG.encode(opaque, filter: filter, color_type: :rgb)).bytes).to eq(opaque.bytes)
    end
  end

  it "round trips gray images and palettes of every width through each PNG filter" do
    random = Random.new(74)
    (1..35).each do |width|
      grays = Array.new(width * 3) { [random.rand(256)] * 3 }
      images = { gray: Tessel::Image.from_rgba(width, 3, grays.flat_map { |gray| [*gray, 255] }.pack("C*")), gray_alpha: Tessel::Image.from_rgba(width, 3, grays.flat_map { |gray| [*gray, random.rand(256)] }.pack("C*")) }
      images[:palette] = images[:gray_alpha]
      images.each do |type, image|
        %i[sub up average paeth adaptive].each { |filter| expect(Tessel.decode(Tessel::PNG.encode(image, filter: filter, color_type: type))).to eq(image), "#{type} #{filter} #{width}" }
      end
    end
  end

  it "picks the smallest color type that keeps every pixel" do
    type = ->(colors, **options) { Tessel::PNG.encode(Tessel::Image.from_rgba(colors.length, 1, colors.flatten.pack("C*")), color_type: :auto, **options).then { |bytes| [bytes.getbyte(25), bytes.getbyte(24)] } }
    grays = ->(count, alpha = 255) { Array.new(count) { |level| [level % 256] * 3 + [alpha == 255 ? 255 : 254 - level / 256] } }
    reds = ->(count, alpha = 255) { Array.new(count) { |level| [level % 256, level / 256, 0, alpha] } }
    expect([grays.call(16), grays.call(17), grays.call(256, 0), grays.call(257, 0), reds.call(256), reds.call(257), reds.call(257, 9)].map(&type)).to eq([[3, 4], [0, 8], [3, 8], [4, 8], [3, 8], [2, 8], [6, 8]])
    # A gray file cannot hold an RGB profile.
    expect(type.call(grays.call(17), icc_profile: "profile")).to eq([3, 8])
    image = Tessel::Image.from_rgba(17, 1, grays.call(17).flatten.pack("C*"))
    expect(%i[gray gray_alpha rgb rgba palette].map { |kind| Tessel::PNG.encode(image, color_type: kind, icc_profile: "profile").include?("iCCP") }).to eq([false, false, true, true, true])
  end

  it "filters every byte as the PNG specification defines" do
    paeth = lambda do |left, up, upper_left|
      estimate = left + up - upper_left
      [left, up, upper_left].min_by.with_index { |value, order| [(estimate - value).abs, order] }
    end
    predictors = [->(*) { 0 }, ->(left, _, _) { left }, ->(_, up, _) { up }, ->(left, up, _) { (left + up) / 2 }, paeth]
    random = Random.new(7)
    [1, 3, 4, 8].each do |bpp|
      # Close values make the distances of the Paeth predictor equal.
      row, above = Array.new(2) { Array.new(bpp * 60 + 1) { |index| random.rand(index < bpp * 30 ? 256 : 4) } }
      [above, nil].each do |previous|
        predictors.each_with_index do |predictor, type|
          filtered = row.each_with_index.map do |value, index|
            left, upper_left = [row, previous].map { |bytes| bytes && index >= bpp ? bytes[index - bpp] : 0 }
            (value - predictor.call(left, previous ? previous[index] : 0, upper_left)) & 255
          end
          arguments = [previous&.pack("C*"), bpp]
          expect(Tessel::PNG::Filters.filter(type, row.pack("C*"), *arguments).bytes).to eq(filtered)
          expect(Tessel::PNG::Filters.unfilter(type, filtered.pack("C*"), *arguments).bytes).to eq(row)
        end
      end
    end
  end

  it "decodes packed samples, palettes, 16-bit channels, and transparent colors" do
    png = lambda do |width, height, bit_depth, color_type, rows, extra = {}, interlace: 0|
      output = Tessel::SIGNATURE.dup
      Tessel::PNG::Chunk.write(output, "IHDR", [width, height, bit_depth, color_type, 0, 0, interlace].pack("N2C5"))
      extra.each { |type, data| Tessel::PNG::Chunk.write(output, type, data) }
      Tessel::PNG::Chunk.write(output, "IDAT", Zlib::Deflate.deflate(rows.pack("C*")))
      Tessel::PNG::Chunk.write(output, "IEND", "")
      Tessel.decode(output).bytes.unpack("C*").each_slice(4).to_a
    end

    expect(png.call(3, 1, 2, 0, [0, 0b00_01_11_00], { "tRNS" => [1].pack("n") })).to eq([[0, 0, 0, 255], [85, 85, 85, 0], [255, 255, 255, 255]])
    expect(png.call(2, 1, 4, 3, [0, 0x10], { "PLTE" => [1, 2, 3, 4, 5, 6].pack("C*"), "tRNS" => [9].pack("C") })).to eq([[4, 5, 6, 255], [1, 2, 3, 9]])
    expect(png.call(2, 1, 8, 2, [0, 1, 2, 3, 4, 5, 6], { "tRNS" => [4, 5, 6].pack("n3") })).to eq([[1, 2, 3, 255], [4, 5, 6, 0]])
    expect(png.call(1, 1, 16, 2, [0, 0x80, 0, 0, 1, 0xff, 0xff], { "tRNS" => [0x8000, 1, 0xffff].pack("n3") })).to eq([[128, 0, 255, 0]])
    expect(png.call(1, 1, 16, 4, [0, 0x80, 0, 0x40, 0])).to eq([[128, 128, 128, 64]])
    # Adam7 on 2x2: pass 1 holds (0, 0), pass 6 holds (1, 0), and pass 7 holds row 1.
    expect(png.call(2, 2, 8, 0, [0, 10, 0, 20, 0, 30, 40], interlace: 1).map(&:first)).to eq([10, 20, 30, 40])
    expect { png.call(1, 1, 8, 3, [0, 1], { "PLTE" => "\0\0\0" }) }.to raise_error(Tessel::DecodeError, /palette index/)
  end

  describe "PNG files of every kind" do
    # Encodes samples by the PNG specification, with a random filter for each row.
    def specified_png(width, height, bit_depth, color_type, samples, interlace: 0, chunks: {}, random: Random.new(1), split: 1000)
      channels = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }.fetch(color_type)
      bpp = [channels * bit_depth / 8, 1].max
      passes = interlace.zero? ? [[0, 0, 1, 1]] : [[0, 0, 8, 8], [4, 0, 8, 8], [0, 4, 4, 8], [2, 0, 4, 4], [0, 2, 2, 4], [1, 0, 2, 2], [0, 1, 1, 2]]
      raw = passes.flat_map do |left, top, right, down|
        columns = (left...width).step(right).to_a
        above = nil
        next [] if columns.empty?

        (top...height).step(down).flat_map do |y|
          row = [columns.flat_map { |x| samples[(y * width + x) * channels, channels] }.map { |sample| sample.to_s(2).rjust(bit_depth, "0") }.join].pack("B*").bytes
          type = random.rand(5)
          filtered = row.each_with_index.map do |value, index|
            before, corner = [row, above].map { |bytes| bytes && index >= bpp ? bytes[index - bpp] : 0 }
            up = above ? above[index] : 0
            guess = before + up - corner
            (value - [0, before, up, (before + up) / 2, [before, up, corner].min_by.with_index { |other, order| [(guess - other).abs, order] }][type]) & 255
          end
          above = row
          [type, *filtered]
        end
      end
      write_png([width, height, bit_depth, color_type, 0, 0, interlace], Zlib.deflate(raw.pack("C*")), chunks, split)
    end

    def write_png(header, data, chunks = {}, split = 1000)
      output = Tessel::SIGNATURE.dup
      add = ->(type, bytes) { output << [bytes.bytesize].pack("N") << type << bytes << [Zlib.crc32(type + bytes)].pack("N") }
      add.call("IHDR".b, header.pack("N2C5"))
      chunks.each { |type, bytes| add.call(type.b, bytes.b) }
      data.scan(/.{1,#{split}}/mn) { |part| add.call("IDAT".b, part) }
      add.call("IEND".b, "".b)
      output
    end

    it "decodes to the pixels that the specification defines" do
      random = Random.new(31)
      { 0 => [1, 2, 4, 8, 16], 2 => [8, 16], 3 => [1, 2, 4, 8], 4 => [8, 16], 6 => [8, 16] }.each do |color_type, depths|
        channels = { 0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4 }[color_type]
        depths.product([0, 1], [false, true]).each do |bit_depth, interlace, transparent|
          next if transparent && color_type >= 4

          [[1, 1], [3, 5], [10, 6]].each do |width, height|
            samples = Array.new(width * height * channels) { random.rand(1 << bit_depth) }
            # Rows repeat in many images.
            samples[width * channels, width * channels] = samples[0, width * channels] if height > 2
            palette = Array.new(1 << bit_depth) { Array.new(3) { random.rand(256) } } if color_type == 3
            alphas = Array.new((1 << bit_depth) / 2) { random.rand(256) }
            key = samples[0, channels]
            chunks = {}
            chunks["PLTE"] = palette.flatten.pack("C*") if palette
            chunks["tRNS"] = palette ? alphas.pack("C*") : key.pack("n*") if transparent
            maximum = (1 << bit_depth) - 1
            to_byte = ->(sample) { (sample * 255r / maximum).round(half: :up) }
            expected = samples.each_slice(channels).flat_map do |pixel|
              case color_type
              when 3 then [*palette[pixel[0]], (alphas[pixel[0]] if transparent) || 255]
              when 0, 2 then [*(color_type.zero? ? pixel * 3 : pixel).map(&to_byte), transparent && pixel == key ? 0 : 255]
              when 4 then [*[pixel[0]] * 3, pixel[1]].map(&to_byte)
              else pixel.map(&to_byte)
              end
            end

            png = specified_png(width, height, bit_depth, color_type, samples, interlace: interlace, chunks: chunks, random: random, split: [7, 1000].sample(random: random))
            image = Tessel.decode(png)
            expect([image.width, image.height, image.bytes.bytes == expected]).to eq([width, height, true]), "#{width}x#{height}, #{bit_depth} bits, type #{color_type}, interlace #{interlace}, #{transparent}"
          end
        end
      end
    end

    it "names what is wrong with a file" do
      rows = Zlib.deflate("\0\1\2\3\4".b * 2)
      good = [1, 2, 8, 6, 0, 0, 0]
      gray = Zlib.deflate("\0\1".b * 2)
      palette = "\0\0\0".b
      { [good.dup.tap { |header| header[0] = 0 }, rows] => "invalid PNG dimensions", [good.dup.tap { |header| header[1] = 0 }, rows] => "invalid PNG dimensions",
        [[1, 2, 8, 6, 1, 0, 0], rows] => "unsupported PNG compression or filter method", [[1, 2, 8, 6, 0, 1, 0], rows] => "unsupported PNG compression or filter method",
        [good, Zlib.deflate("\0\1\2\3\4".b)] => "PNG decompressed size mismatch", [good, Zlib.deflate("\5\1\2\3\4".b * 2)] => "unknown PNG filter: 5",
        [[1, 2, 8, 3, 0, 0, 0], gray] => "PNG palette is missing", [[1, 2, 8, 3, 0, 0, 0], gray, { "PLTE" => "\0\0" }] => "invalid PNG palette", [[1, 2, 8, 3, 0, 0, 0], gray, { "PLTE" => "" }] => "invalid PNG palette",
        [[1, 2, 8, 3, 0, 0, 0], gray, { "PLTE" => palette * 257 }] => "invalid PNG palette", [[1, 2, 8, 0, 0, 0, 0], gray, { "PLTE" => palette }] => "PNG palette is not allowed", [[1, 2, 8, 4, 0, 0, 0], gray, { "PLTE" => palette }] => "PNG palette is not allowed",
        [[1, 2, 1, 3, 0, 0, 0], gray, { "PLTE" => palette * 3 }] => "PNG palette exceeds bit depth", [[1, 2, 8, 3, 0, 0, 0], gray, { "PLTE" => palette }] => "PNG palette index out of range",
        [[1, 2, 8, 3, 0, 0, 0], gray, { "PLTE" => palette * 2, "tRNS" => "\0" * 3 }] => "invalid PNG transparency", [[1, 2, 8, 0, 0, 0, 0], gray, { "tRNS" => "\0" }] => "invalid PNG transparency",
        [[1, 2, 8, 2, 0, 0, 0], rows, { "tRNS" => "\0\0" }] => "invalid PNG transparency", [good, rows, { "tRNS" => "\0\0" }] => "invalid PNG transparency", [[1, 2, 8, 4, 0, 0, 0], rows, { "tRNS" => "\0\0" }] => "invalid PNG transparency",
        [good, "\0\0"] => /invalid PNG data: /, [good, rows, { "tEXt" => "key" }] => "invalid PNG tEXt chunk", [good, rows, { "tEXt" => "\0value" }] => "invalid PNG tEXt chunk",
        [good, rows, { "zTXt" => "key\0\1" }] => "invalid PNG zTXt compression", [good, rows, { "iTXt" => "key\0\0\0\0" }] => "invalid PNG iTXt chunk", [good, rows, { "iTXt" => "key\0\2\0\0\0" }] => "invalid PNG iTXt compression",
        [good, rows, { "iTXt" => "\0\0\0\0\0text" }] => "invalid PNG iTXt chunk", [good, rows, { "iTXt" => "key\0\0\1\0\0" }] => "invalid PNG iTXt compression", [good, rows, { "iTXt" => "key\0\0\0en\0name" }] => "invalid PNG iTXt chunk",
        [good, rows, { "iTXt" => "key\0\0\0\0\0\xFF".b }] => "invalid PNG iTXt text", [good, rows, { "iTXt" => "k\xFF\0\0\0\0\0text".b }] => "invalid PNG iTXt keyword" }.each do |arguments, message|
        expect { Tessel.decode(write_png(*arguments)) }.to raise_error(Tessel::DecodeError, message)
      end
      { [1, 2, 8, 1, 0, 0, 0] => "unsupported PNG color type 1", [1, 2, 4, 6, 0, 0, 0] => "unsupported PNG bit depth", [1, 2, 16, 3, 0, 0, 0] => "unsupported PNG bit depth", [1, 2, 8, 6, 0, 0, 2] => "unsupported PNG interlace method" }.each do |header, message|
        expect { Tessel.decode(write_png(header, rows)) }.to raise_error(Tessel::UnsupportedError, message)
      end
      expect { Tessel.decode(write_png(good, rows, { "CrIT" => "" })) }.to raise_error(Tessel::UnsupportedError, "unknown critical PNG chunk")
      [[16_385, 1], [1, 16_385]].each { |sides| expect { Tessel.decode(write_png([*sides, 8, 6, 0, 0, 0], rows)) }.to raise_error(Tessel::LimitError, "PNG dimensions exceed limit") }
      expect(Tessel.decode(specified_png(16_384, 1, 1, 0, [1] * 16_384)).width).to eq(16_384)
      expect(Tessel.decode(write_png(good, rows), max_pixels: 2).height).to eq(2)
      expect { Tessel.decode(write_png(good, rows), max_pixels: 1) }.to raise_error(Tessel::LimitError, "image exceeds pixel limit")
      expect { Tessel.decode(write_png(good, Zlib.deflate("\0\1\2\3\4".b * 2 + "\0"))) }.to raise_error(Tessel::LimitError, "PNG decompressed data exceeds expected size")
    end

    it "names the chunk and the place where a file is broken" do
      png = write_png([1, 1, 8, 6, 0, 0, 0], Zlib.deflate("\0\1\2\3\4"))
      header, data, last = png.byteslice(8, 25), png.byteslice(33...-12), png.byteslice(-12..)
      start = Tessel::SIGNATURE
      problem = lambda do |bytes, **options|
        Tessel::PNG.decode(bytes, **options) && nil
      rescue Tessel::DecodeError => error
        [error.message, error.offset, error.chunk]
      end

      expect(problem.call(png)).to be_nil
      expect(problem.call("GIF89a")).to eq(["invalid PNG signature", nil, nil])
      expect(problem.call(png.byteslice(0, 40))).to eq(["truncated PNG chunk", 33, nil])
      expect(problem.call(png.byteslice(0...-13))).to eq(["truncated PNG chunk", 33, "IDAT"])
      expect(problem.call(png.byteslice(0...-1))).to eq(["truncated PNG chunk", png.bytesize - 12, nil])
      expect(problem.call(png + "\0")).to eq(["trailing data after IEND", png.bytesize, nil])
      expect(problem.call(start + header + [0x8000_0000].pack("N") + data.byteslice(4..) + last)).to eq(["invalid PNG chunk length", 33, "IDAT"])
      expect(problem.call(start + header + [0x7fff_ffff].pack("N") + data.byteslice(4..) + last)).to eq(["truncated PNG chunk", 33, "IDAT"])
      expect(problem.call(start + header + data.sub("IDAT", "ID T") + last)).to eq(["invalid PNG chunk type", 33, "ID T"])
      damaged = start + header + data.dup.tap { |bytes| bytes.setbyte(-1, bytes.getbyte(-1) ^ 1) } + last
      expect(problem.call(damaged)).to eq(["PNG CRC mismatch", 33, "IDAT"])
      expect(Tessel::PNG.decode(damaged, verify_crc: false)[0, 0]).to eq([1, 2, 3, 4])
      text = "\0\0\0\0tEXt".b + [Zlib.crc32("tEXt")].pack("N")
      { start => "PNG is missing IEND", start + header + data => "PNG is missing IEND", start + header + last => "PNG is missing IDAT", start + data + last => "PNG must have one IHDR", start + header * 2 + data + last => "PNG must have one IHDR",
        start + header + data + "\0\0\0\1IENDa".b + [Zlib.crc32("IENDa")].pack("N") => "IEND must be empty", start + data + header + last => "PNG is missing IHDR", start + header + data + text + data + last => "PNG IDAT chunks must be consecutive",
        start + "\0\0\0\1IHDRa".b + [Zlib.crc32("IHDRa")].pack("N") + data + last => "invalid IHDR length" }.each { |bytes, message| expect(problem.call(bytes)).to eq([message, nil, nil]) }
      [["PLTE", "\0\0\0"], ["tRNS", "\0" * 6]].each do |type, bytes|
        late = write_png([1, 1, 8, 2, 0, 0, 0], Zlib.deflate("\0\1\2\3"), { type => bytes })
        chunk = late.byteslice(33, bytes.bytesize + 12)
        expect(problem.call(late)).to be_nil
        expect(problem.call(late.sub(chunk, chunk * 2))).to eq(["duplicate PNG #{type} chunk", nil, nil])
        expect(problem.call(late.sub(chunk, "").tap { |all| all.insert(-13, chunk) })).to eq(["invalid PNG chunk order", nil, nil])
      end
      expect(problem.call(write_png([1, 1, 8, 2, 0, 0, 0], Zlib.deflate("\0\1\2\3"), { "tRNS" => "\0" * 6, "PLTE" => "\0" * 3 }))).to eq(["invalid PNG chunk order", nil, nil])
    end

    it "reads the largest height, much data, and unknown chunks that are not needed" do
      tall = ->(height) { write_png([1, height, 1, 0, 0, 0, 0], Zlib.deflate("\0\x80".b * height)) }
      expect(Tessel.decode(tall.call(16_384)).height).to eq(16_384)
      expect { Tessel.decode(tall.call(16_385)) }.to raise_error(Tessel::LimitError, "PNG dimensions exceed limit")
      noise = Random.new(75).bytes(101 * 100)
      expect(Tessel.decode(write_png([800, 100, 1, 0, 0, 0, 0], Zlib.deflate(noise.gsub(/(.{100})./mn) { "\0".b + $1 }, 0), {}, 70_000)).bytes.unpack("Cx3" * 80_000)).to eq(noise.unpack("B800x" * 100).join.each_char.map { |bit| bit.to_i * 255 })
      large = Tessel::Image.from_rgba(120, 100, Random.new(76).bytes(48_000))
      expect(Tessel.decode(Tessel::PNG.encode(large))).to eq(large)
      pixel = Zlib.deflate("\0\1\2\3\4")
      expect(Tessel.decode(write_png([1, 1, 8, 6, 0, 0, 0], pixel, { "aaAa" => "x", "zzZz" => "" }))[0, 0]).to eq([1, 2, 3, 4])
      expect { Tessel.decode(write_png([1, 1, 8, 6, 0, 0, 0], pixel, { "AaAa" => "x" })) }.to raise_error(Tessel::UnsupportedError, "unknown critical PNG chunk")
      empty = write_png([1, 1, 8, 2, 0, 0, 0], pixel).sub(/....IDAT.{17}/mn, "\0\0\0\0IDAT".b + [Zlib.crc32("IDAT")].pack("N"))
      without = write_png([1, 1, 8, 2, 0, 0, 0], "", { "PLTE" => "\0\0\0" })
      [empty, without].each { |bytes| expect { Tessel.decode(bytes) }.to raise_error(Tessel::DecodeError, "PNG is missing IDAT") }
    end

    it "rounds samples of 16 bits to the nearest of 8 bits" do
      # The samples around each edge between two levels.
      samples = (0..254).flat_map { |level| [127, 128, 129, 130].map { |offset| level * 257 + offset } }
      image = Tessel.decode(write_png([samples.length, 1, 16, 0, 0, 0, 0], Zlib.deflate("\0".b + samples.pack("n*"))))
      expect(image.bytes.unpack("Cx3" * samples.length)).to eq(samples.map { |sample| (sample * 255r / 65_535).round })
    end

    it "ignores an orientation that does not exist" do
      read = ->(value) { Tessel.decode(write_png([1, 1, 8, 6, 0, 0, 0], Zlib.deflate("\0\1\2\3\4"), { "eXIf" => "II*\0".b + [8, 1, 0x112, 3, 1, value, 0].pack("VvvvVvv") })).orientation }
      expect([0, 1, 6, 8, 9].map(&read)).to eq([1, 1, 6, 8, 1])
    end

    it "reads texts of all kinds up to the limit for all of them together" do
      data = Zlib.deflate("\0\1\2\3\4")
      texts = { "tEXt" => "caf\xE9\0\xFCber".b, "zTXt" => "long\0\0".b + Zlib.deflate("z" * 3000), "iTXt" => "key\0\1\0de\0Name\0".b + Zlib.deflate("gr\u00FC\u00DFe" * 500) }
      png = write_png([1, 1, 8, 6, 0, 0, 0], data, texts)
      expect(Tessel.decode(png).metadata).to eq("caf\u00E9" => "\u00FCber", "long" => "z" * 3000, "key" => "gr\u00FC\u00DFe" * 500)
      total = 4 + 4 + 4 + 3000 + 3 + 7 * 500
      expect(Tessel.decode(png, max_metadata_bytes: total).metadata.length).to eq(3)
      expect { Tessel.decode(png, max_metadata_bytes: total - 1) }.to raise_error(Tessel::LimitError, "PNG metadata exceeds limit; pass a larger max_metadata_bytes to read it")
      texts.each_key do |type|
        size = { "tEXt" => 8, "zTXt" => 3004, "iTXt" => 3503 }[type]
        single = write_png([1, 1, 8, 6, 0, 0, 0], data, texts.slice(type))
        expect(Tessel.decode(single, max_metadata_bytes: size).metadata.length).to eq(1)
        [size - 1, 2, 0].each { |limit| expect { Tessel.decode(single, max_metadata_bytes: limit) }.to raise_error(Tessel::LimitError) }
      end
      plain = ->(key, value) { ["iTXt", "#{key}\0\0\0\0\0#{value}"] }
      [[plain.call("ab", "c" * 5)], [plain.call("a", "bc"), ["tEXt", "de\0fg"]], [["tEXt", "de\0fg"], plain.call("a", "bc")], [["zTXt", "de\0\0".b + Zlib.deflate("fg")], ["tEXt", "a\0bc"]]].each do |list|
        single = write_png([1, 1, 8, 6, 0, 0, 0], data, list)
        expect(Tessel.decode(single, max_metadata_bytes: 7).metadata.length).to eq(list.length)
        expect { Tessel.decode(single, max_metadata_bytes: 6) }.to raise_error(Tessel::LimitError), list.inspect
      end
      noise = Random.new(77).bytes(6000).unpack1("H*")
      expect(Tessel.decode(write_png([1, 1, 8, 6, 0, 0, 0], data, { "zTXt" => "a\0\0".b + Zlib.deflate(noise) })).metadata).to eq("a" => noise)
      expect { Tessel.decode(write_png([1, 1, 8, 6, 0, 0, 0], data, { "iTXt" => "key\0" })) }.to raise_error(Tessel::DecodeError, "invalid PNG iTXt chunk")
      expect(Tessel.decode(write_png([1, 1, 8, 6, 0, 0, 0], data), max_metadata_bytes: 0).metadata).to eq({})
      expect { Tessel.decode(png, max_metadata_bytes: 1.5) }.to raise_error(ArgumentError, "max_metadata_bytes must be non-negative")
    end

    it "writes chunks with the values of the image" do
      image = Tessel::Image.from_rgba(3, 1, [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 9].pack("C*"), metadata: { "a" => "b", "\u65E5" => "c", "d" => "\u672C", "e" * 80 => "f" })
      chunks = lambda do |**options|
        bytes = Tessel::PNG.encode(image, **options).byteslice(8..)
        list = []
        list << [bytes.byteslice(4, 4), bytes.byteslice(8, bytes.unpack1("N"))] && bytes = bytes.byteslice(bytes.unpack1("N") + 12..) until bytes.empty?
        list
      end
      rows = ->(list) { Zlib.inflate(list.assoc("IDAT")[1]).bytes }

      full = chunks.call
      expect(full.map(&:first)).to eq(%w[IHDR tEXt iTXt iTXt iTXt IDAT IEND])
      expect(full[0][1].unpack("N2C5")).to eq([3, 1, 8, 6, 0, 0, 0])
      expect(full[1..4].map(&:last)).to eq(["a\0b", "\u65E5\0\0\0\0\0c", "d\0\0\0\0\0\u672C", "#{"e" * 80}\0\0\0\0\0f"].map(&:b))
      expect(rows.call(full)).to eq([0, *image.bytes.bytes])
      # The brightness of red, green, and blue is 0.299, 0.587, and 0.114.
      { grayscale: [0, [0, 76, 150, 29]], gray: [0, [0, 76, 150, 29]], rgb: [2, [0, 255, 0, 0, 0, 255, 0, 0, 0, 255]], "gray_alpha" => [4, [0, 76, 255, 150, 255, 29, 9]] }.each do |type, (number, bytes)|
        list = chunks.call(color_type: type, metadata: {})
        expect([list[0][1].getbyte(9), rows.call(list)]).to eq([number, bytes])
      end
      expect(chunks.call(metadata: { Title: 1, "k" * 79 => "a", "k" * 80 => "b" }).map(&:first)[1..3]).to eq(%w[tEXt tEXt iTXt])
      list = chunks.call(color_type: :palette, metadata: {})
      # The translucent color leads, so tRNS needs one byte.
      expect([list.assoc("PLTE")[1].bytes, list.assoc("tRNS")[1].bytes, list[0][1].getbyte(8), rows.call(list)]).to eq([[0, 0, 255, 255, 0, 0, 0, 255, 0], [9], 2, [0, 0b01_10_00_00]])
      expect(chunks.call(level: 0, metadata: {}).assoc("IDAT")[1].bytesize).to be > chunks.call(metadata: {}).assoc("IDAT")[1].bytesize - 9
      { { color_type: :cmyk } => [Tessel::UnsupportedError, "unsupported PNG color type"], { filter: :best } => [ArgumentError, "unknown PNG filter: best; use none, sub, up, average, paeth, adaptive"],
        { metadata: { "" => "a" } } => [ArgumentError, "PNG metadata keys must not be empty or contain NUL"], { metadata: { "a\0" => "a" } } => [ArgumentError, "PNG metadata keys must not be empty or contain NUL"],
        { metadata: { "a" => "\xFF" } } => [ArgumentError, "PNG metadata must be valid text"] }.each { |options, (kind, message)| expect { Tessel::PNG.encode(image, **options) }.to raise_error(kind, message) }
      expect { Tessel::PNG.encode("image") }.to raise_error(TypeError, "image must be a Tessel::Image")
      [[0, 1], [1, 0]].each { |sides| expect { Tessel::PNG.encode(Tessel::Image.new(*sides)) }.to raise_error(ArgumentError, "PNG dimensions must be positive") }
      expect { Tessel::PNG::Chunk.write(+"", "IDA", "") }.to raise_error(ArgumentError, "PNG chunk type must be four bytes")
      [-1, 5].each { |type| expect { Tessel::PNG::Filters.filter(type, "a", nil, 1) }.to raise_error(ArgumentError, "unknown PNG filter: #{type}") }
    end

    it "chooses the filter whose bytes are closest to zero for each row" do
      random = Random.new(33)
      image = Tessel::Image.from_rgba(6, 12, Array.new(12) { |y| y % 4 == 3 ? [[y, 0, 0, 255]] * 6 : Array.new(6) { |x| [x * y, random.rand(9), 200 - y, 255 - x] } }.flatten.pack("C*"))
      bytes = Tessel::PNG.encode(image, filter: :adaptive)
      raw = Zlib.inflate(bytes.byteslice(41..)).unpack("a25" * 12)
      cost = ->(row) { row.bytes.sum { |byte| [byte, 256 - byte].min } }
      rows = image.bytes.unpack("a24" * 12)
      raw.each_with_index do |row, y|
        costs = (0..4).map { |type| cost.call(Tessel::PNG::Filters.filter(type, rows[y], y.zero? ? nil : rows[y - 1], 4)) }
        expect([cost.call(row.byteslice(1..)), row.getbyte(0)]).to eq([costs.min, costs.index(costs.min)])
      end
    end
  end

  describe "choosing colors" do
    def noise(width, height, random, alphas: [255], levels: 256)
      pixels = Array.new(width * height) { [*Array.new(3) { random.rand(levels) * 255 / (levels - 1) }, alphas.sample(random: random)] }
      [Tessel::Image.from_rgba(width, height, pixels.flatten.pack("C*")), pixels]
    end

    def nearest(palette, color)
      palette.each_index.min_by { |index| [palette[index].zip(color).sum { |a, b| (a - b)**2 }, index] }
    end

    # The indexes that error diffusion chooses. Errors are kept in sixteenths, and are rounded down when they are added to a pixel.
    def diffused(pixels, width, height, palette, serpentine)
      errors = Array.new(height + 1) { Array.new(width + 2) { [0, 0, 0] } }
      expected = []
      height.times do |y|
        backwards = serpentine && y.odd?
        ahead = backwards ? -1 : 1
        columns = backwards ? (width - 1).downto(0) : (0...width)
        columns.each do |x|
          *color, alpha = pixels[y * width + x]
          wanted = alpha.zero? ? color : color.zip(errors[y][x + 1]).map { |value, error| (value + error.div(16)).clamp(0, 255) }
          expected[y * width + x] = chosen = nearest(palette, wanted)
          next if alpha.zero?

          left = wanted.zip(palette[chosen]).map { |value, entry| value - entry }
          [[ahead, 0, 7], [-ahead, 1, 3], [0, 1, 5], [ahead, 1, 1]].each do |across, down, weight|
            place = errors[y + down][x + 1 + across]
            3.times { |channel| place[channel] += left[channel] * weight }
          end
        end
      end
      expected
    end

    it "gives each pixel the closest palette entry, and the first of equals" do
      random = Random.new(51)
      [1, 2, 3, 17, 64, 256].each do |count|
        image, pixels = noise(20, 11, random, alphas: [255, 255, 40, 0], levels: [6, 256].sample(random: random))
        palette = Array.new(count) { Array.new(3) { random.rand(256) } }
        palette << palette[0].dup if count == 3
        indexes, returned = Tessel::Quantize.quantize(image, palette: palette)
        expect(returned).to eq(palette)
        expect(indexes.bytes).to eq(pixels.map { |*color, _| nearest(palette, color) })
      end
    end

    it "adds the threshold of an 8x8 matrix before it chooses in ordered dithering" do
      # The Bayer matrix, built by doubling a smaller one.
      matrix = 3.times.reduce([[0]]) do |smaller, _|
        scaled = ->(offset) { smaller.map { |row| row.map { |value| value * 4 + offset } } }
        scaled.call(0).zip(scaled.call(3)).map(&:flatten).then { |top| top + scaled.call(2).zip(scaled.call(1)).map(&:flatten) }
      end
      bias = ->(x, y) { ((matrix[y % 8][x % 8] * 2 - 63) * 4 / 16r).floor }
      random = Random.new(52)
      image, pixels = noise(19, 21, random)
      palette = [0, 85, 170, 255].repeated_permutation(3).to_a
      expected = pixels.each_with_index.map { |(*color, _), index| nearest(palette, color.map { |value| (value + bias.call(index % 19, index / 19)).clamp(0, 255) }) }
      expect(Tessel::Quantize.quantize(image, palette: palette, dither: :ordered)[0].bytes).to eq(expected)
    end

    it "spreads the error of each pixel by the weights of Floyd and Steinberg" do
      random = Random.new(53)
      [[[0, 0, 0], [255, 255, 255]], [[20, 10, 200], [250, 30, 0], [0, 240, 60], [128, 128, 128]], [0, 51, 102, 153, 204, 255].repeated_permutation(3).to_a].product([true, false], [[13, 9], [1, 5], [6, 1]]).each do |palette, serpentine, (width, height)|
        image, pixels = noise(width, height, random, alphas: [255, 255, 255, 9, 0])
        chosen = Tessel::Quantize.quantize(image, palette: palette, dither: :floyd_steinberg, serpentine: serpentine)[0].bytes
        expect(chosen).to eq(diffused(pixels, width, height, palette, serpentine)), "#{palette.length} colors, #{width}x#{height}, #{serpentine}"
      end
    end

    it "spreads errors of one level, also when all pixels have the same color" do
      random = Random.new(55)
      colors = [0, 1, 2].repeated_permutation(3).to_a
      images = colors.product(colors).each_with_index.map { |(color, entry), index| [Array.new(8) { [*color, index.odd? ? 1 : 255] }, [entry, colors.sample(random: random)]] }
      images += Array.new(100) { [Array.new(8) { [*colors.sample(random: random), [0, 1, 255].sample(random: random)] }, colors.sample(2, random: random)] }
      images << [[[0, 0, 1, 255]] * 8, [[0, 1, 255], [255, 0, 0]]]
      # Of the error 9, seven sixteenths are 3 whole levels.
      images << [[[0, 0, 9, 255], [0, 0, 6, 255]] + [[0, 0, 0, 255]] * 6, [[0, 0, 0], [0, 0, 19]]]
      images.each do |pixels, palette|
        chosen = Tessel::Quantize.quantize(Tessel::Image.from_rgba(4, 2, pixels.flatten.pack("C*")), palette: palette, dither: :floyd_steinberg)[0].bytes
        expect(chosen).to eq(diffused(pixels, 4, 2, palette, true)), "#{palette} for #{pixels}"
      end
    end

    it "tells neighboring colors apart" do
      256.times do |level|
        3.times do |channel|
          color = [level] * 3
          neighbors = [level - 1, level + 1].select { |value| value.between?(0, 255) }.map { |value| color.dup.tap { |other| other[channel] = value } }
          image = Tessel::Image.from_rgba(1, 1, [*color, 255].pack("C*"))
          neighbors.each { |other| expect(Tessel::Quantize.quantize(image, palette: [other, color])[0]).to eq("\1"), "#{color} and #{other}" }
        end
      end
      dark = Tessel::Image.from_rgba(1, 1, "\0\0\1\xFF".b)
      expect(Tessel::Quantize.quantize(dark, palette: [[255, 255, 230], [230, 255, 255]])[0]).to eq("\1")
    end

    it "splits the box with the widest channel until there are enough colors" do
      random = Random.new(54)
      [[2, 256], [5, 256], [16, 7], [40, 256], [256, 256], [256, 4]].each do |colors, levels|
        image, pixels = noise(31, 17, random, alphas: [255, 255, 1, 0], levels: levels)
        boxes = [pixels.reject { |pixel| pixel[3].zero? }.map { |pixel| pixel.first(3) }]
        range = ->(box, channel) { box.map { |color| color[channel] }.minmax.then { |low, high| high - low } }
        while boxes.length < colors
          box = boxes.each_with_index.max_by { |colors_of_box, index| [(0..2).map { |channel| range.call(colors_of_box, channel) }.max, colors_of_box.length, -index] }[0]
          break if box.uniq.length == 1

          channel = (0..2).max_by { |number| [range.call(box, number), -number] }
          sorted = box.sort_by { |color| [color[channel], color] }
          # Equal colors stay together, and both boxes get at least one color.
          middle = sorted[(sorted.length + 1) / 2 - 1]
          split = sorted.rindex(middle) + 1
          split = sorted.index(middle) if split == sorted.length
          boxes[boxes.index { |other| other.equal?(box) }, 1] = [sorted[0...split], sorted[split..]]
        end
        expected = boxes.map { |box| box.transpose.map { |values| (values.sum.to_f / values.length).round } }.uniq
        expect(Tessel::Quantize.palette_for(image, colors: colors)).to eq(expected), "#{colors} colors, #{levels} levels"
      end
      # The first of two equal boxes is split.
      grays = Tessel::Image.from_rgba(4, 1, [0, 10, 100, 110].flat_map { |level| [level, level, level, 255] }.pack("C*"))
      expect(Tessel::Quantize.palette_for(grays, colors: 3)).to eq([[0] * 3, [10] * 3, [105] * 3])
    end

    it "reads evenly spaced pixels of all images when there are more than the limit" do
      images = [[7, 3], [1, 1], [5, 5], [4, 2]].map { |width, height| Array.new(width * height) { [width, height] } }
      place = -1
      colors = images.map { |pixels| pixels.map { [place += 1, 0, 0, 255] } }
      images = images.zip(colors).map { |sizes, pixels| Tessel::Image.from_rgba(*sizes[0], pixels.flatten.pack("C*")) }
      { 55 => 1, 54 => 2, 28 => 2, 27 => 3, 14 => 4, 11 => 5, 1 => 55, 1000 => 1 }.each do |limit, step|
        expect(Tessel::Quantize.palette_for(images, sample_limit: limit).map(&:first).sort).to eq((0...55).step(step).to_a), "limit #{limit}"
      end
      large = Tessel::Image.from_rgba(400, 251, [0, 0, 0, 255, 200, 0, 0, 255].pack("C*") * 50_200)
      expect(Tessel::Quantize.palette_for(large)).to eq([[0, 0, 0]])
      expect(Tessel::Quantize.palette_for(large, sample_limit: 10**400)).to eq([[0, 0, 0], [200, 0, 0]])
    end

    it "has fixed palettes" do
      cube = [0, 51, 102, 153, 204, 255].repeated_permutation(3).to_a
      expect(Tessel::Quantize.web_safe_palette).to eq(cube)
      expect(Tessel::Quantize.fixed_palette).to eq(cube + (0..39).map { |step| [(step * 255 / 39r).round] * 3 })
    end

    it "names what is wrong with the arguments" do
      image = Tessel::Image.new(2, 1, fill: "red")
      quantize = Tessel::Quantize
      { -> { quantize.palette_for(image, sample_limit: 0) } => "sample_limit must be positive", -> { quantize.palette_for(image, sample_limit: 1.5) } => "sample_limit must be positive", -> { quantize.palette_for(image, colors: 1) } => "colors must be between 2 and 256",
        -> { quantize.palette_for(image, colors: 257) } => "colors must be between 2 and 256", -> { quantize.palette_for(image, colors: 2.5) } => "colors must be between 2 and 256", -> { quantize.palette_for([]) } => "images must not be empty", -> { quantize.palette_for(Tessel::Image.new(0, 4)) } => "images must not be empty",
        -> { quantize.quantize(image, palette: []) } => "palette must not be empty", -> { quantize.quantize(image, palette: [[1, 2, 3]] * 257) } => "palette must contain at most 256 colors", -> { quantize.quantize(image, dither: :noise) } => "unknown dither: noise; use none, ordered, or floyd_steinberg" }.each do |step, message|
        expect(&step).to raise_error(ArgumentError, message)
      end
      { -> { quantize.palette_for([image, "image"]) } => "images must contain Tessel::Image values", -> { quantize.quantize("image") } => "image must be a Tessel::Image", -> { quantize.quantize(image, palette: "red") } => "palette must be an array" }.each { |step, message| expect(&step).to raise_error(TypeError, message) }
      ["red", [1, 2], [1, 2, 3, 4], [1, 2, 256], [-1, 2, 3], [1, 2, 3.0]].each { |color| expect { quantize.quantize(image, palette: [color]) }.to raise_error(TypeError, "palette colors must be RGB triples") }
      expect(quantize.quantize(image, palette: [[1, 2, 3]] * 256)[0]).to eq("\0\0")
      expect(quantize.palette_for(image, colors: 2)).to eq([[255, 0, 0]])
      expect(quantize.palette_for(Tessel::Image.new(2, 2))).to eq([[0, 0, 0]])
    end

    it "keeps the transparency, the metadata, and the profile of an image with fewer colors" do
      image = Tessel::Image.from_rgba(4, 1, [250, 9, 9, 255, 3, 4, 200, 70, 90, 90, 90, 0, 0, 0, 0, 1].pack("C*"), metadata: { "a" => "b" }, icc_profile: "profile")
      reduced = Tessel::Quantize.remap(image, palette: [[255, 0, 0], [0, 0, 255]])
      expect(reduced.bytes.unpack("C*")).to eq([255, 0, 0, 255, 0, 0, 255, 70, 0, 0, 0, 0, 255, 0, 0, 1])
      expect([reduced.width, reduced.height, reduced.metadata, reduced.icc_profile]).to eq([4, 1, { "a" => "b" }, "profile"])
      expect(Tessel::Quantize.remap(image, palette: [[1, 2, 3], [4, 5, 6]]).bytes.unpack("C*")).to eq([4, 5, 6, 255, 4, 5, 6, 70, 0, 0, 0, 0, 1, 2, 3, 1])
    end
  end

  it "builds a deterministic exact palette for a two-color image" do
    image = Tessel::Image.from_rgba(2, 1, [255, 0, 0, 255, 0, 0, 255, 255].pack("C*"))
    palette = Tessel::Quantize.palette_for(image, colors: 2)
    indices, result_palette = Tessel::Quantize.quantize(image, palette: palette)

    expect(palette).to contain_exactly([255, 0, 0], [0, 0, 255])
    expect(indices.bytes.uniq).to contain_exactly(0, 1)
    expect(result_palette).to eq(palette)
  end

  it "gives each group of similar colors its mean, whichever channel tells the groups apart" do
    groups = { [120, 33, 40] => 30, [124, 31, 40] => 10, [250, 30, 42] => 20, [250, 130, 40] => 19, [250, 130, 60] => 1 }
    palettes = {
      2 => [[121, 33, 40], [250, 80, 42]],
      3 => [[121, 33, 40], [250, 30, 42], [250, 130, 41]],
      4 => [[121, 33, 40], [250, 30, 42], [250, 130, 40], [250, 130, 60]],
      9 => groups.keys
    }
    [0, 1, 2].permutation do |order|
      pixels = groups.flat_map { |color, count| [[*color.values_at(*order), 255]] * count }
      image = Tessel::Image.from_rgba(16, 5, pixels.rotate(7).flatten.pack("C*"))
      palettes.each { |count, colors| expect(Tessel::Quantize.palette_for(image, colors: count)).to match_array(colors.map { |color| color.values_at(*order) }) }
    end
  end

  it "takes the colors of a palette from evenly spaced pixels of all images" do
    bands = lambda do |width|
      Tessel::Image.from_rgba(width, 1, Array.new(width) { |x| (x % 10).zero? ? [x, 0, 0, 255] : [0, 0, 255, 255] }.flatten.pack("C*"))
    end
    expect(Tessel::Quantize.palette_for(bands.call(50), sample_limit: 5)).to match_array([0, 10, 20, 30, 40].map { |red| [red, 0, 0] })
    expect(Tessel::Quantize.palette_for([bands.call(20), bands.call(20)], sample_limit: 4)).to contain_exactly([0, 0, 0], [10, 0, 0])
    expect(Tessel::Quantize.palette_for([bands.call(5), Tessel::Image.from_rgba(15, 1, Array.new(15) { |x| [x, 9, 9, 255] }.flatten.pack("C*"))], sample_limit: 2)).to contain_exactly([0, 0, 0], [5, 9, 9])
    expect(Tessel::Quantize.palette_for(bands.call(30), sample_limit: 10)).to include([0, 0, 255], [0, 0, 0])
  end

  it "ignores fully transparent pixels when building palettes" do
    image = Tessel::Image.from_rgba(2, 1, [255, 255, 255, 0, 12, 34, 56, 255].pack("C*"))
    expect(Tessel::Quantize.palette_for(image)).to eq([[12, 34, 56]])
  end

  it "supports deterministic ordered and Floyd-Steinberg dithering" do
    image = Tessel::Image.new(8, 2)
    16.times { |index| image[index % 8, index / 8] = [index * 16, index * 8, 255 - index * 16, 255] }
    palette = [[0, 0, 0], [255, 255, 255]]

    %i[ordered floyd_steinberg].each do |dither|
      first = Tessel::Quantize.quantize(image, palette: palette, dither: dither).first
      second = Tessel::Quantize.quantize(image, palette: palette, dither: dither).first
      expect(first).to eq(second)
      expect(first.bytes.uniq).to all(be_between(0, 1))
    end
  end

  it "scans odd Floyd-Steinberg rows in reverse when serpentine" do
    image = Tessel::Image.from_rgba(2, 2, ([127, 127, 127, 255] * 4).pack("C*"))
    indices, = Tessel::Quantize.quantize(image, palette: [[0, 0, 0], [255, 255, 255]], dither: :floyd_steinberg)

    expect(indices.bytes).to eq([0, 1, 1, 0])
  end

  it "spreads the error of each channel by the Floyd-Steinberg weights" do
    random = Random.new(7)
    width, height = 23, 9
    pixels = Array.new(width * height) { [*Array.new(3) { [0, 255, random.rand(256)].sample(random: random) }, random.rand(8).zero? ? 0 : 255] }
    palette = Array.new(9) { Array.new(3) { random.rand(256) } }
    image = Tessel::Image.from_rgba(width, height, pixels.flatten.pack("C*"))

    errors = Hash.new(0)
    expected = Array.new(pixels.length)
    height.times do |y|
      ahead = y.odd? ? -1 : 1
      (y.odd? ? (width - 1).downto(0) : 0...width).each do |x|
        *color, alpha = pixels[y * width + x]
        color = color.each_with_index.map { |value, channel| (value + errors[[x, y, channel]] / 16).clamp(0, 255) } if alpha.positive?
        distances = palette.map { |entry| entry.zip(color).sum { |a, b| (a - b)**2 } }
        expected[y * width + x] = index = distances.index(distances.min)
        next if alpha.zero?

        color.zip(palette[index]).each_with_index do |(value, chosen), channel|
          { [ahead, 0] => 7, [-ahead, 1] => 3, [0, 1] => 5, [ahead, 1] => 1 }.each { |(dx, dy), weight| errors[[x + dx, y + dy, channel]] += (value - chosen) * weight }
        end
      end
    end

    expect(Tessel::Quantize.quantize(image, palette: palette, dither: :floyd_steinberg).first.bytes).to eq(expected)
  end

  it "follows a palette that changes between two images" do
    image = Tessel::Image.new(1, 1, fill: [200, 200, 200])
    palette = [[0, 0, 0], [255, 255, 255]]
    first, = Tessel::Quantize.quantize(image, palette: palette)
    palette[0][0, 3] = [190, 190, 190]
    second, = Tessel::Quantize.quantize(image, palette: palette)

    expect([first, second].map(&:bytes)).to eq([[1], [0]])
  end

  it "does not diffuse color error from transparent pixels" do
    image = Tessel::Image.from_rgba(2, 1, [0, 255, 0, 0, 127, 127, 127, 255].pack("C*"))
    indices, = Tessel::Quantize.quantize(image, palette: [[0, 0, 0], [255, 255, 255]], dither: :floyd_steinberg)

    expect(indices.bytes).to eq([0, 0])
  end

  it "maps every pixel to the closest palette color and prefers the first of equally close colors" do
    levels = [0, 40, 90, 128, 200, 255]
    colors = levels.product(levels, levels)
    image = Tessel::Image.from_rgba(colors.length, 1, colors.flat_map { |color| [*color, 255] }.pack("C*"))
    palette = [[90, 90, 90], [0, 90, 0], [40, 40, 40], [90, 90, 90], [255, 90, 0], [200, 255, 128], [80, 40, 40]]
    indices, = Tessel::Quantize.quantize(image, palette: palette)

    expected = colors.map do |color|
      distances = palette.map { |entry| entry.zip(color).sum { |a, b| (a - b)**2 } }
      distances.index(distances.min)
    end
    expect(indices.bytes).to eq(expected)
  end

  it "maps colors to the closest entry of a full palette" do
    random = Random.new(1)
    palette = Array.new(256) { Array.new(3) { random.rand(256) } }
    colors = Array.new(500) { Array.new(3) { random.rand(256) } }
    image = Tessel::Image.from_rgba(500, 1, colors.flat_map { |color| [*color, 255] }.pack("C*"))
    indices, = Tessel::Quantize.quantize(image, palette: palette)

    distance = ->(color, entry) { entry.zip(color).sum { |a, b| (a - b)**2 } }
    expected = colors.map { |color| palette.each_index.min_by { |index| [distance.call(color, palette[index]), index] } }
    expect(indices.bytes).to eq(expected)
  end

  it "keeps palette colors as they are when it diffuses errors" do
    palette = [[10, 20, 30], [200, 100, 50], [0, 0, 0]]
    pixels = [[200, 100, 50, 255], [10, 20, 30, 128], [90, 90, 90, 0], [0, 0, 0, 255]]
    image = Tessel::Image.from_rgba(2, 2, pixels.flatten.pack("C*"))
    indices, = Tessel::Quantize.quantize(image, palette: palette, dither: :floyd_steinberg)
    expect(indices.bytes.values_at(0, 1, 3)).to eq([1, 0, 2])
  end

  it "quantizes an image without pixels" do
    %i[none ordered floyd_steinberg].each do |dither|
      expect(Tessel::Quantize.quantize(Tessel::Image.new(0, 3), palette: [[0, 0, 0]], dither: dither).first).to eq("")
    end
  end

  it "writes palette PNGs that keep every color and alpha value" do
    { 2 => 1, 4 => 2, 5 => 4, 16 => 4, 17 => 8, 256 => 8 }.each do |count, bit_depth|
      pixels = Array.new(259) { |i| [i % count, 255 - i % count, 7, i % count < 3 ? i % count * 100 : 255] }
      image = Tessel::Image.from_rgba(37, 7, pixels.flatten.pack("C*"), metadata: { "note" => "kept" })
      png = Tessel::PNG.encode(image, color_type: :palette, filter: :sub)

      expect(png.byteslice(24, 2).bytes).to eq([bit_depth, 3])
      expect(Tessel.decode(png).bytes).to eq(image.bytes)
      expect(Tessel.decode(png).metadata).to eq("note" => "kept")
    end
  end

  it "reads the size of a file without its pixels" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "image")
      size = ->(bytes) { File.binwrite(path, bytes) && Tessel.size(path) }
      image = Tessel::Image.new(300, 7)
      %w[a.png a.ppm a.bmp a.jpg].each do |name|
        image.write(File.join(directory, name))
        expect([name, Tessel.size(File.join(directory, name))]).to eq([name, [300, 7]])
      end
      jpeg = File.binread(File.join(directory, "a.jpg"))
      # A thumbnail in the Exif data has a frame of its own.
      expect(size.call(jpeg.sub("\xFF\xD8".b) { "\xFF\xD8\xFF\xFF\xE1".b + [jpeg.bytesize + 2].pack("n") + jpeg })).to eq([300, 7])
      expect(size.call("P6 # wide\n12\n# high\n 5 255\n")).to eq([12, 5])
      expect(size.call("P6 ##{"x" * 5000}\n12 5 255\n")).to eq([12, 5])
      segment = ->(marker, content) { [0xFF, marker, content.bytesize + 2].pack("CCn") + content }
      frame = ->(marker) { segment.call(marker, [8, 7, 300, 1, 1, 17, 0].pack("CnnC4")) }
      expect(size.call("\xFF\xD8".b + frame.call(0xC0))).to eq([300, 7])
      # Tables, reserved markers, stray bytes, and markers without content come before the frame.
      [0xC4, 0xC8, 0xCC, 0xBF, 0xD0, 0xFE].each { |marker| expect(size.call("\xFF\xD8".b + segment.call(0xDB, "\0") + (marker == 0xD0 ? "\xFF\xD0".b : frame.call(marker).sub("\1\x2C".b, "\0\1".b)) + frame.call(0xCF))).to eq([300, 7]), marker.to_s(16) }
      expect(size.call("\xFF\xD8".b + segment.call(0xDB, "\0" * 20) + "abc\xFF\0\xFF\1\xFF\xD0\xFF\xD8".b + frame.call(0xC1))).to eq([300, 7])
      # The frame of what follows the scan or the end is not that of the image.
      ["\xFF\xD9".b, segment.call(0xDA, "\0")].each { |stop| expect { size.call("\xFF\xD8".b + segment.call(0xDB, "\0" * 20) + stop + frame.call(0xC0)) }.to raise_error(Tessel::DecodeError, "invalid JPEG header") }
      expect(size.call("BM".b + [0, 0, 26, 40, 9, -4].pack("L<4l<2"))).to eq([9, 4])
      expect(size.call("BM".b + [0, 0, 26, 12, 9, 4].pack("L<4S<2"))).to eq([9, 4])

      ["\x89PNG\r\n\x1A\n".b, "BM", "P6 12", "P6 0 5 255\n", "\xFF\xD8\xFF".b, "\xFF\xD8\xFF\xC0\0\x11\x08\0".b, "\xFF\xD8\xFF\xD9".b].each do |broken|
        expect { size.call(broken) }.to raise_error(Tessel::DecodeError, /header/)
      end
      ["", "GIF89a"].each { |other| expect { size.call(other) }.to raise_error(Tessel::UnsupportedError) }
    end
  end

  describe "JPEG files" do
    fixtures = JSON.parse(File.read(File.join(__dir__, "fixtures/jpeg.json")))

    def jpeg(name)
      JSON.parse(File.read(File.join(__dir__, "fixtures/jpeg.json"))).dig(name, "data").unpack1("m0")
    end

    def with_segment(marker, content, name = "35x18_420_base")
      jpeg(name).sub("\xFF\xD8".b) { "\xFF\xD8\xFF".b + [marker, content.bytesize + 2].pack("Cn") + content.b }
    end

    fixtures.each do |name, fixture|
      it "decodes #{name} to the pixels of libjpeg" do
        image = Tessel.decode(jpeg(name))
        expect([image.width, image.height]).to eq(fixture["size"])
        expect(Digest::SHA256.hexdigest(image.to_rgb_bytes)).to eq(fixture["sha256"])
        expect(image[0, 0][3]).to eq(255)
      end
    end

    fixtures.select { |_, fixture| fixture["reduced"] }.each do |name, fixture|
      it "decodes #{name} at a half, a quarter, and an eighth of its size to the pixels of libjpeg-turbo" do
        images = [[18, 9], [9, 5], [5, 3]].map { |size| Tessel.decode(jpeg(name), min_size: size) }
        expect(images.map { |image| [image.width, image.height] }).to eq([[18, 9], [9, 5], [5, 3]])
        expect(images.map { |image| Digest::SHA256.hexdigest(image.to_rgb_bytes)[0, 16] }).to eq(fixture["reduced"])
      end
    end

    it "does not decode below min_size" do
      size = ->(*min_size) { Tessel.decode(jpeg("35x18_420_base"), min_size: min_size).then { |image| [image.width, image.height] } }
      expect([size[1, 1], size[1, 4], size[10, 1], size[19, 1], size[99, 99]]).to eq([[5, 3], [9, 5], [18, 9], [35, 18], [35, 18]])
      expect(Tessel.decode(jpeg("35x18_cmyk"), min_size: [9, 5]).width).to eq(9)
      expect(Tessel.decode(Tessel::PNG.encode(Tessel::Image.new(35, 18)), min_size: [1, 1]).width).to eq(35)
      expect { size[0, 1] }.to raise_error(ArgumentError, /min_size/)
      expect { Tessel.decode(jpeg("35x18_420_base"), min_size: [1, 1], max_pixels: 35 * 18 - 1) }.to raise_error(Tessel::LimitError)
    end

    it "reads the orientation and the color profile" do
      exif = "Exif\0\0MM\0*".b + [8, 1, 0x112, 3, 1, 6, 0].pack("NnnnNnn")
      expect(Tessel.decode(with_segment(0xE1, exif)).upright.then { |image| [image.width, image.height] }).to eq([18, 35])

      profile = "#{"\0" * 16}RGB #{"x" * 10}"
      expect(Tessel.decode(with_segment(0xE2, "ICC_PROFILE\0\1\1#{profile}")).icc_profile).to eq(profile.b)
      expect(Tessel.decode(jpeg("35x18_420_base")).icc_profile).to be_nil
    end

    it "writes the same files as cjpeg -optimize" do
      image = Tessel.decode(jpeg("35x18_rgb_base"))
      expect([30, 75, 90].map { |quality| Digest::SHA256.hexdigest(Tessel::JPEG.encode(image, quality: quality)) }).to eq(%w[
        0d7cbb21d2a3c14eb99bef14fd7763aee53423ce3a39f0c1bc1c60ff1d48c94e
        7cc887a038077b6c08752f1bae63b2e99a718f55fd1b5ad0d2344caf2771f476
        7f5f9135149aaaf8d481526114a90cb848e5bf4b8bba6f42bf34be809e909f72
      ])
    end

    # The files of `cjpeg -optimize -baseline`, from quality 90 on with `-sample 1x1`.
    it "writes noise as cjpeg does, for each size, quality, and rounding" do
      gray = ->(bytes) { bytes.unpack("C*").flat_map { |level| [level, level, level] }.pack("C*") }
      noise = ->(seed, width, height) { [width, height, Random.new(seed).bytes(width * height * 3)] }
      # Coefficients of these blocks lie at the edge between two numbers.
      edges = [8, 40, gray.call([10_357, 8_435, 32_213, 191, 27_219].map { |seed| Random.new(seed).bytes(64) }.join)]
      files = [3, 18, 49, 50, 51, 75, 90, 100].map { |quality| [noise.call(2, 61, 43), quality] }
      files.push([noise.call(1, 24, 24), 75], [noise.call(4, 25, 41), 75], [noise.call(3, 120, 104), 100], [edges, 100], [noise.call(15, 8, 8), 100])
      digests = files.map do |(width, height, colors), quality|
        image = Tessel::Image.from_rgba(width, height, colors.unpack("a3" * (width * height)).join("\xFF".b) << "\xFF".b)
        Digest::SHA256.hexdigest(Tessel::JPEG.encode(image, quality: quality))[0, 16]
      end
      expect(digests).to eq(%w[
        3bdbd866914cba90 a91524ea90812b2c feb925482795c29a cedd46e08e8f9e4e 5fbec3d5fcf57063
        6a869aea87263fb8 6eea572c148fa66a 8a3669c79313033b 99c2a7a91eedc94a 8790c5653b656fa0
        8aaec7b68498e161 0f3dcc2760f8d38f e462aa5d337462ca
      ])
    end

    it "keeps codes within 16 bits as cjpeg does" do
      # Each symbol is about as frequent as all rarer ones together, which makes the codes as long as possible.
      counts = [1]
      counts << (counts[0...-1].sum * 1.02).ceil + 2 while counts.length < 18
      counts.reverse!
      ends = counts.delete_at(5)
      steps = counts.each_with_index.flat_map { |count, index| [index < 11 ? [index, 1] : [index - 11, 2]] * count }.shuffle(random: Random.new(1))
      blocks = [[0]]
      steps.each do |zeros, value|
        blocks << [0] if blocks.last.length + zeros + 1 > 64
        blocks.last.concat([0] * zeros, [blocks.last.length.odd? ? value : -value])
      end
      blocks << [0] while blocks.length < ends || blocks.length % 16 != 0
      blocks.each { |block| block.fill(0, block.length...64) }
      file = Tessel::JPEG.encode(Tessel::Image.new(8, 8), quality: 90)
      table = file.byteslice(file.index("\xFF\xDB".b) + 5, 64).bytes
      image = Tessel::JPEG.decode(PlainJPEG.new(128, blocks.length / 2, [{ across: 1, down: 1, blocks: blocks.each_slice(16).to_a }], tables: { 0 => table }).to_s)
      expect(Digest::SHA256.hexdigest(Tessel::JPEG.encode(image, quality: 90))[0, 16]).to eq("8f3a5bf6cfe266fb")
    end

    it "draws translucent pixels over the background and keeps the color profile" do
      image = Tessel::Image.new(9, 9, fill: [255, 0, 0, 128])
      image.icc_profile = "#{"\0" * 16}RGB #{"x" * 70_000}".b
      Dir.mktmpdir do |directory|
        photo = Tessel.read(image.write(File.join(directory, "photo.jpg"), quality: 100))
        expect(photo[8, 8].zip([255, 127, 127, 255]).map { |a, b| (a - b).abs }.max).to be <= 1
        expect(photo.icc_profile).to eq(image.icc_profile)
      end

      black = Tessel.decode(Tessel::JPEG.encode(image, background: "black", icc_profile: nil))
      expect(black[0, 0][0]).to be_within(1).of(128)
      expect(black.icc_profile).to be_nil
      expect { Tessel::JPEG.encode(image, quality: 0) }.to raise_error(ArgumentError, /quality/)
      expect { Tessel::JPEG.encode(Tessel::Image.new(0, 1)) }.to raise_error(ArgumentError, /65535/)
    end

    it "names what is wrong with a file" do
      base = jpeg("35x18_420_base")
      frame = base.index("\xFF\xC0".b)
      expect { Tessel.decode(base, max_pixels: 629) }.to raise_error(Tessel::LimitError)
      expect { Tessel.decode(base.byteslice(0, base.bytesize - 60)) }.to raise_error(Tessel::DecodeError, /truncated/)
      expect { Tessel.decode(base.byteslice(0, frame)) }.to raise_error(Tessel::DecodeError, /no image data/)
      expect { Tessel.decode(with_segment(0xDD, "")) }.to raise_error(Tessel::DecodeError, /restart interval/)
      arithmetic = base.dup.tap { |bytes| bytes.setbyte(frame + 1, 0xC9) }
      expect { Tessel.decode(arithmetic) }.to raise_error(Tessel::UnsupportedError, /arithmetic coding/)
      huge = base.dup.tap { |bytes| bytes[frame + 5, 4] = [16_000, 16_000].pack("nn") }
      expect { Tessel.decode(huge) }.to raise_error(Tessel::DecodeError, /truncated/)
      scan = jpeg("35x18_gray_base").then { |bytes| bytes.byteslice(bytes.index("\xFF\xDA".b)..-3) }
      expect { Tessel.decode(jpeg("35x18_gray_base").delete_suffix("\xFF\xD9".b) + scan * 500) }.to raise_error(Tessel::LimitError, /500 scans/)
    end
  end

  # Writes the coefficients of an image as a baseline or a progressive JPEG file.
  # Blocks are lists of 64 values in the order of the file, and each channel holds its rows of blocks.
  class PlainJPEG
    # Codes of 2, 4, 9, and 16 bits.
    TABLES = { 0 => [*3..12, 0, 1, 2], 16 => Array.new(16) { |run| Array.new(11) { |size| (run << 4) | size } }.flatten }.transform_values do |symbols|
      lengths = symbols.each_index.map { |index| index.zero? ? 2 : (index < 3 ? 4 : (index < symbols.length / 2 ? 9 : 16)) }
      [(1..16).map { |length| lengths.count(length) }, symbols]
    end
    CODES = TABLES.transform_values do |counts, symbols|
      code = place = 0
      counts.each.with_index(1).each_with_object({}) do |(count, length), codes|
        symbols[place, count].each do |symbol|
          codes[symbol] = code.to_s(2).rjust(length, "0")
          code += 1
        end
        place += count
        code <<= 1
      end
    end

    attr_accessor :segments, :scans

    def initialize(width, height, channels, tables: { 0 => [1] * 64 }, interval: 0, ids: [1, 2, 3, 4], progressive: false)
      @width, @height, @channels, @tables, @interval, @ids, @progressive = width, height, channels, tables, interval, ids, progressive
      @across, @down = channels.map { |channel| channel[:across] }.max, channels.map { |channel| channel[:down] }.max
      @segments = []
      all = (0...channels.length).to_a
      @scans = [[all, 0, 63, 0, 0]]
      @scans = [[all, 0, 0, 0, 1], *all.flat_map { |index| [[[index], 1, 5, 0, 2], [[index], 6, 63, 0, 2]] }, *all.flat_map { |index| [[[index], 1, 63, 2, 1], [[index], 1, 63, 1, 0]] }, [all, 0, 0, 1, 0]] if progressive
    end

    def self.columns(width, height, across, down, most_across, most_down)
      [(width.fdiv(8 * most_across)).ceil * across, (height.fdiv(8 * most_down)).ceil * down]
    end

    def to_s
      output = "\xFF\xD8".b
      add = ->(marker, content) { output << [0xFF, marker, content.bytesize + 2].pack("CCn") << content.b }
      segments.each { |marker, content| add.call(marker, content) }
      @tables.each { |number, values| add.call(0xDB, [number, *values].pack(number > 15 ? "Cn64" : "C65")) }
      TABLES.each { |number, (counts, symbols)| add.call(0xC4, [number, *counts, *symbols].pack("C*")) }
      add.call(0xDD, [@interval].pack("n")) if @interval.positive?
      parts = @channels.each_with_index.flat_map { |channel, index| [@ids[index], channel[:across] * 16 + channel[:down], channel[:table] || 0] }
      add.call(@progressive ? 0xC2 : 0xC0, [8, @height, @width, @channels.length, *parts].pack("CnnC*"))
      scans.each do |channels, first, last, high, low|
        add.call(0xDA, [channels.length, *channels.flat_map { |index| [@ids[index], 0] }, first, last, high * 16 + low].pack("C*"))
        intervals(channels).each_with_index do |blocks, index|
          output << [0xFF, 0xD0 + (index - 1) % 8].pack("CC") if index.positive?
          bits = scan(blocks, first, last, high, low)
          output << [bits.ljust((bits.length + 7) / 8 * 8, "1")].pack("B*").gsub("\xFF".b, "\xFF\0".b)
        end
      end
      output << "\xFF\xD9".b
    end

    private

    # The blocks of a scan of one channel have no padding. Others come in units with some blocks of each channel.
    def intervals(channels)
      units = if channels.length == 1
        channel = @channels[channels[0]]
        columns, rows = (@width * channel[:across]).fdiv(8 * @across).ceil, (@height * channel[:down]).fdiv(8 * @down).ceil
        Array.new(columns * rows) { |place| [[channels[0], channel[:blocks][place / columns][place % columns]]] }
      else
        columns, rows = @width.fdiv(8 * @across).ceil, @height.fdiv(8 * @down).ceil
        Array.new(columns * rows) do |place|
          channels.flat_map do |index|
            channel = @channels[index]
            Array.new(channel[:across] * channel[:down]) { |block| [index, channel[:blocks][place / columns * channel[:down] + block / channel[:across]][place % columns * channel[:across] + block % channel[:across]]] }
          end
        end
      end
      units.each_slice(@interval.positive? ? @interval : units.length).map { |slice| slice.flatten(1) }
    end

    def number(value)
      return "" if value.zero?

      size = value.abs.bit_length
      (value.positive? ? value : value + (1 << size) - 1).to_s(2).rjust(size, "0")
    end

    def scan(blocks, first, last, high, low)
      bits = +""
      previous = Hash.new(0)
      skipped = 0
      waiting = +""
      finish = lambda do
        size = skipped.bit_length - 1
        bits << CODES[16].fetch(size << 4) << skipped.to_s(2)[1..] << waiting if skipped.positive?
        skipped = 0
        waiting = +""
      end
      blocks.each do |index, block|
        if first.zero?
          next bits << ((block[0] >> low) & 1).to_s if high.positive?

          difference = (block[0] >> low) - previous[index]
          previous[index] = block[0] >> low
          bits << CODES[0].fetch(difference.abs.bit_length) << number(difference)
          first_detail = 1
          next if @progressive
        end
        values = block.map { |value| value.negative? ? -(value.abs >> low) : value >> low }
        run = 0
        corrections = +""
        final = (first..last).select { |place| high.zero? ? values[place] != 0 : values[place].abs == 1 }.max || 0
        ((first_detail || first)..last).each do |place|
          value = values[place]
          next run += 1 if value.zero?

          while run > 15 && place <= final
            finish.call
            bits << CODES[16].fetch(0xF0) << corrections
            corrections = +""
            run -= 16
          end
          next corrections << (value.abs & 1).to_s if high.positive? && value.abs > 1

          finish.call
          bits << CODES[16].fetch((run << 4) | value.abs.bit_length) << number(value) << corrections
          corrections = +""
          run = 0
        end
        next if run.zero? && corrections.empty?

        skipped += 1
        waiting << corrections
        finish.call unless @progressive && skipped < 32_767
      end
      finish.call
      bits
    end
  end

  describe "JPEG files written by hand" do
    def random_blocks(random, columns, rows, largest: 90, dense: 0.2)
      Array.new(rows) do
        Array.new(columns) do
          kind = random.rand
          Array.new(64) { |place| place.zero? || (kind > 0.3 && random.rand < dense) ? random.rand(-largest..largest) : 0 }
        end
      end
    end

    # Flat blocks: each one has the level of its average.
    def flat(levels, **options)
      { across: 1, down: 1, blocks: levels.map { |row| row.map { |level| [(level - 128) * 8, *[0] * 63] } }, **options }
    end

    def colors(file, **options)
      image = Tessel::JPEG.decode(file.to_s, **options)
      Array.new((image.height + 7) / 8) { |y| Array.new((image.width + 7) / 8) { |x| image[x * 8, y * 8].first(3) } }
    end

    it "decodes blocks to the sums of cosines that the standard defines" do
      zigzag = (0..63).sort_by { |place| (place / 8 + place % 8).then { |sum| [sum, sum.even? ? place % 8 : place / 8] } }
      waves = Array.new(8) { |x| Array.new(8) { |u| Math.cos((2 * x + 1) * u * Math::PI / 16) * (u.zero? ? Math.sqrt(0.5) : 1) / 2 } }
      random = Random.new(61)
      table = Array.new(64) { |place| 1 + place % 5 }
      [[90, 0.2, table], [12, 0.9, table], [1000, 0.03, [1] * 64], [3, 0.1, [250] * 64]].each do |largest, dense, quantization|
        blocks = random_blocks(random, 4, 3, largest: largest, dense: dense)
        [{ 0 => quantization }, { 16 => quantization }].each do |tables|
          image = Tessel::JPEG.decode(PlainJPEG.new(32, 24, [{ across: 1, down: 1, blocks: blocks }], tables: tables).to_s)
          blocks.flatten(1).each_with_index do |block, index|
            values = Array.new(64, 0)
            block.each_with_index { |value, place| values[zigzag[place]] = value * quantization[place] }
            rows = values.each_slice(8).map { |row| waves.map { |wave| wave.zip(row).sum { |a, b| a * b } } }
            64.times do |place|
              level = 128 + (0..7).sum { |v| waves[place / 8][v] * rows[v][place % 8] }
              next unless level.between?(-300, 600)

              red, green, blue = image[index % 4 * 8 + place % 8, index / 4 * 8 + place / 8]
              expect([green, blue]).to eq([red, red])
              expect(red).to be_within(1.01).of(level.clamp(0, 255))
            end
          end
        end
      end
    end

    it "decodes progressive files and separate scans to the pixels of a baseline file" do
      random = Random.new(62)
      [[[1, 1]], [[2, 2], [1, 1], [1, 1]], [[1, 2], [1, 1], [1, 2]], [[4, 1], [1, 1], [2, 1]], [[1, 1]] * 4].product([[33, 19, [0, 3]], [8, 8, [1]]]).each do |factors, (width, height, intervals)|
        most = factors.transpose.map(&:max)
        channels = factors.map do |across, down|
          columns, rows = PlainJPEG.columns(width, height, across, down, *most)
          { across: across, down: down, blocks: random_blocks(random, columns, rows, dense: [0.02, 0.2, 0.7].sample(random: random)) }
        end
        expected = Tessel::JPEG.decode(PlainJPEG.new(width, height, channels).to_s)
        intervals.each do |interval|
          progressive = PlainJPEG.new(width, height, channels, interval: interval, progressive: true)
          baseline = PlainJPEG.new(width, height, channels, interval: interval)
          separate = PlainJPEG.new(width, height, channels, interval: interval)
          separate.scans = factors.each_index.map { |index| [[index], 0, 63, 0, 0] }
          [progressive, baseline, separate].each_with_index { |file, kind| expect(Tessel::JPEG.decode(file.to_s) == expected).to be(true), "#{factors} #{width}x#{height}, interval #{interval}, kind #{kind}" }
          next if interval.positive?

          [[width / 2, height / 2], [width / 4, height / 4], [1, 1]].each do |size|
            expect(Tessel::JPEG.decode(progressive.to_s, min_size: size)).to eq(Tessel::JPEG.decode(baseline.to_s, min_size: size))
          end
        end
      end
    end

    it "skips long runs of blocks without details in progressive files" do
      # One block with details after 600 without, and 60 more behind it.
      blocks = Array.new(661) { |index| [index % 100, *[0] * 62, index == 600 ? 80 : 0] }
      channels = [{ across: 1, down: 1, blocks: [blocks] }]
      files = [false, true].map { |progressive| Tessel::JPEG.decode(PlainJPEG.new(661 * 8, 8, channels, progressive: progressive).to_s) }
      expect(files[1] == files[0]).to be(true)
      expect(files[0].bytes.byteslice(600 * 32, 32).unpack("Cx3" * 8).uniq.length).to be > 1
    end

    it "converts the colors of three channels as JFIF defines" do
      random = Random.new(63)
      levels = Array.new(3) { Array.new(2) { Array.new(40) { [0, 1, 127, 128, 129, 255, random.rand(256)].sample(random: random) } } }
      channels = levels.map { |rows| flat(rows) }
      expected = levels[0].each_index.map do |y|
        levels[0][y].each_index.map do |x|
          luma, blue, red = levels.map { |rows| rows[y][x] }
          [luma + 1.402r * (red - 128), luma - 0.344136r * (blue - 128) - 0.714136r * (red - 128), luma + 1.772r * (blue - 128)].map { |value| value.round.clamp(0, 255) }
        end
      end
      plain = levels[0].each_index.map { |y| levels[0][y].each_index.map { |x| levels.map { |rows| rows[y][x] } } }
      jfif, adobe = [0xE0, "JFIF\0\1\1\0\0\1\0\1\0\0"], ->(transform) { [0xEE, "Adobe\0\x64\0\0\0\0#{transform.chr}"] }
      files = { [[1, 2, 3], []] => expected, [[1, 2, 3], [jfif]] => expected, ["RGB".bytes, []] => plain, ["RGB".bytes, [jfif]] => expected, ["RGB".bytes, [adobe.call(1)]] => expected, [[1, 2, 3], [adobe.call(0)]] => plain,
                ["RGB".bytes, [adobe.call(0)]] => plain, ["RGA".bytes, []] => expected, [[1, 2, 3], [[0xE0, "JFXX\0"], [0xEE, "Other"]]] => expected, [[1, 2, 3], [adobe.call(0), jfif]] => expected }
      files.each do |(ids, segments), result|
        file = PlainJPEG.new(320, 16, channels, ids: ids)
        file.segments = segments
        expect(colors(file)).to eq(result), [ids, segments].inspect
      end
    end

    it "reads four channels as inks" do
      levels = [[[0, 255, 200, 255]], [[0, 0, 100, 255]], [[0, 0, 50, 255]], [[0, 0, 51, 255]]]
      channels = levels.map { |rows| flat(rows) }
      # Without the Adobe segment, 255 is all of an ink. With it, 0 is.
      inks = PlainJPEG.new(32, 8, channels)
      expect(colors(inks)).to eq([[[255, 255, 255], [0, 255, 255], [44, 124, 164], [0, 0, 0]]])
      inks.segments = [[0xEE, "Adobe\0\x64\0\0\0\0\0"]]
      expect(colors(inks)).to eq([[[0, 0, 0], [0, 0, 0], [40, 20, 10], [255, 255, 255]]])
      # Transform 2 stores the inverted colors as brightness and two colors.
      inks = PlainJPEG.new(24, 8, [flat([[0, 255, 100]]), flat([[128] * 3]), flat([[128] * 3]), flat([[255, 255, 51]])])
      inks.segments = [[0xEE, "Adobe\0\x64\0\0\0\0\2"]]
      expect(colors(inks)).to eq([[[255] * 3, [0] * 3, [31] * 3]])
    end

    # Coefficients that differ in number and size.
    def coefficients(seed)
      random = Random.new(seed)
      dense, largest = [[0.06, 400], [0.2, 150], [1, 40]][seed % 3]
      Array.new(64) { |place| place.zero? || random.rand < dense ? random.rand(-largest..largest) : 0 }
    end

    def digest(bytes) = Digest::SHA256.hexdigest(bytes)[0, 16]

    # The digests are those of `djpeg -pnm -scale 8/8` to `1/8`, with an opaque alpha added.
    it "decodes blocks to the pixels of djpeg even where a sum lies at the edge between two levels" do
      # Each block notices when a certain factor or rounding of a transform is off by one.
      seeds = [22, 424, 173, 865, 407, 384, 359, 489, 551, 809, 364, 4960, 544, 940, 430, 93, 513, 9600, 2692, 1059, 42, 1679, 1451, 161, 1969, 6704, 204, 163, 433, 492, 399, 208, 1231, 334, 859,
               6577, 5879, 4151, 3237, 4954, 764, 19, 497, 1472, 20_155, 23_191, 98_855, 53_267, 98_567, 22_609]
      file = PlainJPEG.new(400, 8, [{ across: 1, down: 1, blocks: [seeds.map { |seed| coefficients(seed) }] }]).to_s
      expect([8, 4, 2, 1].map { |side| digest(Tessel::JPEG.decode(file, min_size: [50 * side, side]).bytes) }).to eq(%w[41ad81e97ac23a0d ea33fe63ec169ed5 91fce503c1445c3f 228112a52df9b85a])
    end

    it "decodes small images with fewer color samples to the pixels of djpeg" do
      small, large = [*1..6, 16, 17].product([1, 2, 3, 16, 18]), [[17, 35], [33, 32]]
      kinds = { [[1, 1]] * 3 => small, [[2, 1], [1, 1], [1, 1]] => small, [[1, 2], [1, 1], [1, 1]] => small, [[2, 2], [1, 1], [1, 1]] => small,
                [[1, 4], [1, 2], [1, 1]] => large, [[4, 1], [2, 1], [1, 1]] => large, [[3, 2], [1, 1], [1, 2]] => large, [[2, 3], [2, 1], [1, 1]] => large }
      digests = kinds.map do |factors, sizes_of_kind|
        across, down = factors.transpose.map(&:max)
        pixels = +"".b
        sizes_of_kind.each_with_index do |(width, height), index|
          random = Random.new(index)
          channels = factors.map do |right, below|
            columns, rows = PlainJPEG.columns(width, height, right, below, across, down)
            { across: right, down: below, blocks: Array.new(rows) { Array.new(columns) { coefficients(random.rand(10_000)).map { |value| value / 2 } } } }
          end
          file = PlainJPEG.new(width, height, channels).to_s
          sizes = [8, 4, 2, 1].map { |side| [width, height].map { |length| (length * side + 7) / 8 } }
          pixels << Tessel::JPEG.decode(file).bytes
          sizes.each_cons(2) { |size, smaller| pixels << Tessel::JPEG.decode(file, min_size: smaller).bytes if size != smaller }
        end
        digest(pixels)
      end
      expect(digests).to eq(%w[1060f5bdab6fb891 7632dd04b5343221 f4e4d557f7973a8d ec57a445fad123f3 feee8206db71f6dc 7b2b1242edd9b756 df2a1c4d8ea09478 4c59b2250de7f2a7])
    end

    it "picks the smallest size that covers the wanted one" do
      [[35, 18], [18, 35], [16, 9]].each do |width, height|
        file = PlainJPEG.new(width, height, [flat(Array.new((height + 7) / 8) { [128] * ((width + 7) / 8) })]).to_s
        [*1..height].product([1, width / 2]).each do |high, wide|
          side = [1, 2, 4, 8].find { |length| (width * length / 8r).ceil >= wide && (height * length / 8r).ceil >= high }
          image = Tessel::JPEG.decode(file, min_size: [wide, high])
          expect([image.width, image.height]).to eq([(width * side / 8r).ceil, (height * side / 8r).ceil]), "#{width}x#{height} for #{wide}x#{high}"
        end
      end
    end

    it "ignores the sampling factors of a single channel" do
      random = Random.new(67)
      blocks = random_blocks(random, 3, 5)
      [false, true].product([[1, 1], [2, 2], [1, 4], [3, 1]]).each do |progressive, (across, down)|
        file = PlainJPEG.new(24, 40, [{ across: 1, down: 1, blocks: blocks }], ids: [9], progressive: progressive).to_s
        plain = PlainJPEG.new(24, 40, [{ across: 1, down: 1, blocks: blocks }]).to_s
        frame = file.index([0xFF, progressive ? 0xC2 : 0xC0].pack("CC"))
        file.setbyte(frame + 11, across * 16 + down)
        [nil, [12, 20], [6, 10], [3, 5]].each { |size| expect(Tessel::JPEG.decode(file, min_size: size) == Tessel::JPEG.decode(plain, min_size: size)).to be(true), [progressive, across, down, size].inspect }
      end
    end

    it "reads the largest values and the coarsest first scan of progressive files" do
      random = Random.new(68)
      blocks = random_blocks(random, 12, 6, largest: 1000, dense: 0.3)
      files = [false, true].map { |progressive| PlainJPEG.new(96, 48, [{ across: 1, down: 1, blocks: blocks }], progressive: progressive) }
      expect(Tessel::JPEG.decode(files[1].to_s)).to eq(Tessel::JPEG.decode(files[0].to_s))
      coarse = PlainJPEG.new(24, 8, [{ across: 1, down: 1, blocks: [[-512, 256, 768].map { |value| [value, *[0] * 63] }] }], progressive: true)
      coarse.scans = [[[0], 0, 0, 0, 8]]
      expect(colors(coarse)).to eq([[[64] * 3, [160] * 3, [224] * 3]])
      # Averages that jump by up to 4000 need codes of 16 bits and values of 12 bits.
      jumps = [Array.new(400) { |index| [(index.even? ? -1 : 1) * random.rand(1024..2000), *Array.new(5) { random.rand(-3..3) }, *[0] * 58] }]
      steep = [false, true].map { |progressive| Tessel::JPEG.decode(PlainJPEG.new(3200, 8, [{ across: 1, down: 1, blocks: jumps }], progressive: progressive).to_s) }
      expect(steep[0]).to eq(steep[1])
    end

    it "smooths a channel with half of the samples and repeats others" do
      gray = ->(columns, rows) { flat(Array.new(rows) { [128] * columns }) }
      row = ->(file, y) { image = Tessel::JPEG.decode(file.to_s); (0...image.width).map { |x| image[x, y][2] - 128 } }
      blue = flat([[128, 188]])
      halves = PlainJPEG.new(32, 8, [gray.call(4, 1).merge(across: 2), blue, gray.call(2, 1)])
      # 60 * 1.772 is 106. A quarter of the way is 15 and 45, or 26.6 and 79.7.
      expect(row.call(halves, 3)).to eq([0] * 15 + [27, 80] + [106] * 15)
      quarters = PlainJPEG.new(64, 8, [gray.call(8, 1).merge(across: 4), blue, gray.call(2, 1)])
      expect(row.call(quarters, 3)).to eq([0] * 32 + [106] * 32)
      upright = PlainJPEG.new(8, 32, [gray.call(1, 4).merge(down: 2), flat([[128], [188]]), gray.call(1, 2)])
      expect(Array.new(32) { |y| row.call(upright, y)[4] }).to eq([0] * 15 + [27, 80] + [106] * 15)
    end

    it "names what is wrong with a file" do
      base = PlainJPEG.new(16, 8, [flat([[10, 200]])])
      change = ->(marker, place, bytes) { base.to_s.tap { |file| file[file.index([0xFF, marker].pack("CC")) + 4 + place, bytes.bytesize] = bytes.b } }
      with = ->(*segments) { base.dup.tap { |file| file.segments = segments }.to_s }
      start = base.to_s
      cut = ->(marker) { start.byteslice(0, start.index([0xFF, marker].pack("CC"))) }
      without = ->(marker) { place = start.index([0xFF, marker].pack("CC")); start.dup.tap { |file| file[place, 2 + file.byteslice(place + 2, 2).unpack1("n")] = "" } }
      expect(colors(base)).to eq([[[10] * 3, [200] * 3]])
      { change.call(0xC0, 0, "\x0C") => "unsupported JPEG: 12 bits per channel", change.call(0xC0, 5, "\2") => "invalid JPEG frame", change.call(0xC0, 1, "\0\0") => "unsupported JPEG: height after the image data",
        change.call(0xC0, 3, "\0\0") => "invalid JPEG dimensions", change.call(0xC0, 7, "\x01") => "invalid JPEG sampling factors", change.call(0xC0, 7, "\x10") => "invalid JPEG sampling factors", change.call(0xC0, 7, "\x51") => "invalid JPEG sampling factors", change.call(0xC0, 7, "\x15") => "invalid JPEG sampling factors",
        change.call(0xC0, 8, "\1") => "missing JPEG quantization table", change.call(0xDB, 0, "\x20") => "invalid JPEG quantization table", change.call(0xDB, 0, "\x10") => "invalid JPEG quantization table", change.call(0xC4, 16, "\xFF") => "invalid JPEG Huffman table",
        change.call(0xDA, 0, "\0") => "invalid JPEG scan", change.call(0xDA, 0, "\5") => "invalid JPEG scan", change.call(0xDA, 0, "\2") => "invalid JPEG scan", change.call(0xDA, 1, "\7") => "invalid JPEG scan", change.call(0xDA, 2, "\x10") => "missing JPEG Huffman table", change.call(0xDA, 2, "\1") => "missing JPEG Huffman table",
        without.call(0xC0) => "JPEG scan before its frame", without.call(0xDB) => "missing JPEG quantization table", cut.call(0xDA) => "JPEG has no image data", cut.call(0xC0) => "JPEG has no image data", with.call([0xC0, [8, 8, 8, 1, 1, 17, 0].pack("CnnC4")]) => "JPEG has more than one frame",
        with.call([0xC4, "\0" * 16]) => "invalid JPEG Huffman table", with.call([0xDB, ""]) => nil, with.call([0xDD, "\0"]) => "invalid JPEG restart interval", with.call([0xC0, [8, 8, 8, 2, 1, 17, 0, 2, 17, 0].pack("CnnC7")]) => "unsupported JPEG: 2 channels",
        with.call([0xC4, [1, 3, *[0] * 15, 1, 2, 3].pack("C*")]) => "invalid JPEG Huffman table", with.call([0xC4, [1, 1, 3, *[0] * 14, 1, 2, 3, 4].pack("C*")]) => "invalid JPEG Huffman table", with.call([0xC4, [1, 2, *[0] * 14, 1, 1, 2, 3].pack("C*")]) => "invalid JPEG Huffman table", with.call([0xC4, [1, 0, 4, 1, *[0] * 13, 1, 2, 3, 4, 5].pack("C*")]) => "invalid JPEG Huffman table",
        with.call([0xC4, [1, 0, 4, *[0] * 14, 1, 2, 3, 4].pack("C*")]) => nil, with.call([0xDB, "\x20#{"\1" * 128}"]) => "invalid JPEG quantization table",
        start.sub("\xFF\xC0\0\x0B".b, "\xFF\xC0\0\x0A".b).sub("\1\x11\0\xFF\xDA".b, "\1\x11\xFF\xDA".b) => "invalid JPEG frame", start.sub("\xFF\xC0\0\x0B".b, "\xFF\xC0\0\x0C".b).sub("\1\x11\0\xFF\xDA".b, "\1\x11\0\0\xFF\xDA".b) => nil,
        start.sub("\xFF\xDA\0\x08\1\1\0\0\x3F\0".b, "\xFF\xDA\0\x07\1\1\0\0\x3F".b) => "invalid JPEG scan", start.sub("\xFF\xDA\0\x08\1\1\0".b, "\xFF\xDA\0\x10\5#{"\1\0" * 5}".b) => "invalid JPEG scan",
        start.byteslice(0, start.index("\xFF\xC0".b) + 3) => "truncated JPEG segment", start.byteslice(0, start.index("\xFF\xC0".b) + 9) => "truncated JPEG segment", change.call(0xC0, -2, "\0\1") => "truncated JPEG segment" }.each do |file, message|
        if message
          expect { Tessel::JPEG.decode(file) }.to raise_error(message.start_with?("unsupported") ? Tessel::UnsupportedError : Tessel::DecodeError, message)
        else
          expect(Tessel::JPEG.decode(file).width).to eq(16)
        end
      end
      { 0xC3 => "lossless", 0xC5 => "differential", 0xC6 => "differential", 0xC7 => "differential", 0xC9 => "arithmetic coding", 0xCA => "arithmetic coding", 0xCB => "arithmetic coding", 0xCD => "arithmetic coding", 0xCE => "arithmetic coding", 0xCF => "arithmetic coding" }.each do |marker, name|
        expect { Tessel::JPEG.decode(start.sub("\xFF\xC0".b, [0xFF, marker].pack("CC"))) }.to raise_error(Tessel::UnsupportedError, "unsupported JPEG: #{name}")
      end
      expect(Tessel::JPEG.decode(start.sub("\xFF\xC0".b, "\xFF\xC1".b)).width).to eq(16)
      # Bytes that are no marker, a marker without content, and fill bytes before a marker are skipped.
      expect(colors(start.sub("\xFF\xDB".b, "ab\xFF\0\xFF\1\xFF\xD3\xFF\xD0\xFF\xFF\xFF\xD7\xFF\xD8\xFF\xDB".b))).to eq([[[10] * 3, [200] * 3]])
      expect(Tessel::JPEG.decode(start, max_pixels: 128).height).to eq(8)
      expect { Tessel::JPEG.decode(start, max_pixels: 127) }.to raise_error(Tessel::LimitError, "image exceeds pixel limit")
      [[1], [1, 2, 3], [0, 1], [1, 0], [-1, 5], [1, nil], "11", 5].each { |size| expect { Tessel::JPEG.decode(start, min_size: size) }.to raise_error(ArgumentError, "min_size must be a positive width and height") }
      scan = start.byteslice(start.index("\xFF\xDA".b)..-3)
      expect(Tessel::JPEG.decode(start.byteslice(0..-3) + scan * 499).width).to eq(16)
      expect { Tessel::JPEG.decode(start.byteslice(0..-3) + scan * 500) }.to raise_error(Tessel::LimitError, "JPEG has more than 500 scans")
    end

    # Returns the segments of a file up to its scan.
    def segments_of(file)
      place = 2
      list = []
      until list.last&.first == 0xDA
        length = file.byteslice(place + 2, 2).unpack1("n")
        list << [file.getbyte(place + 1), file.byteslice(place + 4, length - 2)]
        place += 2 + length
      end
      list
    end

    it "writes the coefficients that the cosine transform and the quality give" do
      zigzag = (0..63).sort_by { |place| (place / 8 + place % 8).then { |sum| [sum, sum.even? ? place % 8 : place / 8] } }
      waves = Array.new(8) { |u| Array.new(8) { |x| Math.cos((2 * x + 1) * u * Math::PI / 16) * (u.zero? ? Math.sqrt(0.5) : 1) / 2 } }
      random = Random.new(64)
      levels = Array.new(24) { |y| Array.new(40) { |x| (128 + 60 * Math.sin(x * y / 40.0) + random.rand(-(x + y)..(x + y))).round.clamp(0, 255) } }
      image = Tessel::Image.from_rgba(40, 24, levels.flatten.flat_map { |level| [level, level, level, 255] }.pack("C*"))
      [100, 91, 70, 50, 20, 5].each do |quality|
        file = Tessel::JPEG.encode(image, quality: quality)
        table = segments_of(file).assoc(0xDB)[1].bytes.drop(1)
        blocks = Array.new(3) do |row|
          Array.new(5) do |column|
            pixels = Array.new(8) { |y| levels[row * 8 + y][column * 8, 8].map { |level| level - 128 } }
            rows = pixels.map { |line| waves.map { |wave| wave.zip(line).sum { |a, b| a * b } } }
            zigzag.each_with_index.map { |place, index| (0..7).sum { |y| waves[place / 8][y] * rows[y][place % 8] }.fdiv(table[index]).round }
          end
        end
        expected, written = [PlainJPEG.new(40, 24, [{ across: 1, down: 1, blocks: blocks }], tables: { 0 => table }).to_s, file].map { |bytes| Tessel::JPEG.decode(bytes) }
        # A value halfway between two steps may go to either one.
        differences = [expected, written].map { |decoded| decoded.bytes.bytes }.transpose.map { |a, b| (a - b).abs }
        expect(differences.count(0)).to be > differences.length * 0.85
        expect(differences.max).to be <= 8
      end
    end

    it "writes the tables of the standard for quality 50, and a share of them for others" do
      luma = [16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, 14, 13, 16, 24, 40, 57, 69, 56, 14, 17, 22, 29, 51, 87, 80, 62,
              18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99]
      color = Array.new(64, 99).tap { |table| { 0 => 17, 1 => 18, 2 => 24, 3 => 47, 8 => 18, 9 => 21, 10 => 26, 11 => 66, 16 => 24, 17 => 26, 18 => 56, 24 => 47, 25 => 66 }.each { |place, value| table[place] = value } }
      zigzag = (0..63).sort_by { |place| (place / 8 + place % 8).then { |sum| [sum, sum.even? ? place % 8 : place / 8] } }
      image = Tessel::Image.new(17, 9, fill: [200, 40, 90])
      { 1 => 50r, 10 => 5r, 25 => 2r, 49 => 102 / 100r, 50 => 1r, 75 => 1 / 2r, 89 => 22 / 100r, 90 => 20 / 100r, 100 => 0r }.each do |quality, share|
        segments = segments_of(Tessel::JPEG.encode(image, quality: quality))
        tables = [luma, color].map { |table| zigzag.map { |place| (table[place] * share + 1 / 2r).floor.clamp(1, 255) } }
        expect(segments.map(&:first)).to eq([0xE0, 0xDB, 0xDB, 0xC0, 0xC4, 0xC4, 0xC4, 0xC4, 0xDA])
        expect(segments[0][1]).to eq("JFIF\0\1\1\0\0\1\0\1\0\0".b)
        expect(segments[1, 2].map { |_, content| content.bytes }).to eq([[0, *tables[0]], [1, *tables[1]]])
        # Below 90, the colors have half of the width and the height.
        expect(segments[3][1].bytes).to eq([8, 0, 9, 0, 17, 3, 1, quality < 90 ? 0x22 : 0x11, 0, 2, 0x11, 1, 3, 0x11, 1])
        expect(segments[4, 4].map { |_, content| content.getbyte(0) }).to eq([0x00, 0x10, 0x01, 0x11])
        segments[4, 4].each do |_, content|
          _, *counts = content.unpack("C17")
          expect(content.bytesize).to eq(17 + counts.sum)
          # The code of only ones stays free.
          expect(counts.each.with_index(1).sum { |count, length| count / (2r**length) }).to be < 1
        end
        expect(segments[8][1].bytes).to eq([3, 1, 0, 2, 0x11, 3, 0x11, 0, 63, 0])
      end
    end

    it "keeps flat colors, details, and any size" do
      random = Random.new(65)
      [[1, 1], [9, 17], [16, 7], [31, 24]].each do |width, height|
        [100, 90, 89, 60].each do |quality|
          color = Array.new(3) { random.rand(256) }
          flat = Tessel::JPEG.decode(Tessel::JPEG.encode(Tessel::Image.new(width, height, fill: color), quality: quality))
          expect([flat.width, flat.height]).to eq([width, height])
          expect(flat.bytes.unpack("C4" * (width * height)).each_slice(4).to_a.uniq.flat_map { |pixel| pixel.zip([*color, 255]).map { |a, b| (a - b).abs } }.max).to be <= { 100 => 2, 90 => 4 }.fetch(quality, 9)
        end
        # Colors that change slowly from pixel to pixel, and brightness that jumps.
        pixels = Array.new(width * height) { |index| [index % width * 3 + 60, index / width * 3 + 60, (index % width + index / width) * 2 + 60].map { |level| level + index % 7 * 9 } << 255 }
        details = Tessel::JPEG.decode(Tessel::JPEG.encode(Tessel::Image.from_rgba(width, height, pixels.flatten.pack("C*")), quality: 100))
        expect(details.bytes.bytes.zip(pixels.flatten).map { |a, b| (a - b).abs }.max).to be <= 3
        smooth = Tessel::JPEG.decode(Tessel::JPEG.encode(Tessel::Image.from_rgba(width, height, pixels.flatten.pack("C*")), quality: 89))
        expect(smooth.bytes.bytes.zip(pixels.flatten).sum { |a, b| (a - b).abs }.fdiv(width * height * 4)).to be < 4
      end
    end

    it "draws each translucent pixel over the background, rounded to the nearest level" do
      pixels = [[0, 100, 255, 128], [10, 20, 30, 1], [200, 0, 90, 254], [255, 255, 255, 0]].flat_map { |pixel| [pixel] * 8 }
      image = Tessel::Image.from_rgba(32, 8, (pixels * 8).flatten.pack("C*"))
      over = pixels.map { |*color, alpha| color.zip([240, 10, 77]).map { |front, back| ((front * alpha + back * (255 - alpha)) / 255r).round } << 255 }
      expect(Tessel::JPEG.encode(image, background: [240, 10, 77])).to eq(Tessel::JPEG.encode(Tessel::Image.from_rgba(32, 8, (over * 8).flatten.pack("C*"))))
      expect(Tessel::JPEG.encode(image)).to eq(Tessel::JPEG.encode(image, quality: 90, background: "white"))
    end

    it "splits a long color profile, and accepts images up to the largest size" do
      profile = Random.new(66).bytes(65_519 * 2 + 1)
      parts = segments_of(Tessel::JPEG.encode(Tessel::Image.new(1, 1), icc_profile: profile)).select { |marker, _| marker == 0xE2 }.map(&:last)
      expect(parts.map { |part| part.byteslice(0, 14) }).to eq((1..3).map { |number| "ICC_PROFILE\0".b + [number, 3].pack("CC") })
      expect(parts.map { |part| part.byteslice(14..) }.join).to eq(profile)
      # The largest size gets as far as the wrong color.
      [[65_535, 1], [1, 65_535]].each { |sides| expect { Tessel::JPEG.encode(Tessel::Image.new(*sides), background: "none") }.to raise_error(ArgumentError, /color/) }
      [[65_536, 1], [1, 65_536], [1, 0]].each { |sides| expect { Tessel::JPEG.encode(Tessel::Image.new(*sides)) }.to raise_error(ArgumentError, "JPEG images must have between 1 and 65535 pixels in width and height") }
      [101, 0, 50.0, "90"].each { |quality| expect { Tessel::JPEG.encode(Tessel::Image.new(1, 1), quality: quality) }.to raise_error(ArgumentError, "JPEG quality must be an integer between 1 and 100") }
    end

    it "names what is wrong with the data of a scan" do
      header = ->(file) { file.to_s.then { |bytes| bytes.byteslice(0, bytes.index("\xFF\xDA".b)) } }
      single = [flat([[128]])]
      decode = lambda do |bits, first: 0, last: 63, approximation: 0, progressive: first.positive?|
        data = [bits.ljust((bits.length + 7) / 8 * 8, "1")].pack("B*").gsub("\xFF".b, "\xFF\0".b)
        Tessel::JPEG.decode(header.call(PlainJPEG.new(8, 8, single, progressive: progressive)) + [0xFF, 0xDA, 8, 1, 1, 0, first, last, approximation].pack("CCnC*") + data)
      end
      zero, twelve, finish = PlainJPEG::CODES[0][0], PlainJPEG::CODES[0][12], PlainJPEG::CODES[16][0]
      expect(decode.call(zero + finish)[0, 0]).to eq([128, 128, 128, 255])
      expect(decode.call(twelve + "0" * 11 + "1" + finish)[0, 0]).to eq([0, 0, 0, 255])
      expect { decode.call("1" * 40) }.to raise_error(Tessel::DecodeError, "invalid JPEG Huffman code")
      expect { decode.call(zero + "1" * 40) }.to raise_error(Tessel::DecodeError, "invalid JPEG Huffman code")
      expect { decode.call("", first: 5, last: 4) }.to raise_error(Tessel::DecodeError, "invalid JPEG scan")
      expect { decode.call("", first: 5, last: 64) }.to raise_error(Tessel::DecodeError, "invalid JPEG scan")
      # Zeros that count past the end of the block do no harm.
      past = PlainJPEG::CODES[16][0xF1] + "1"
      expect(decode.call(zero + past * 5)[0, 0][3]).to eq(255)
      # Nor do they in a scan of a part of the block.
      expect(decode.call(past + finish, first: 1, last: 5, approximation: 6)).to eq(Tessel::Image.new(8, 8, fill: [128, 128, 128, 255]))
      # The largest run of finished blocks takes 14 bits more, here with 29 bits read before and with others.
      start, refine = [0x04, 0x10].map { |approximation| [0xFF, 0xDA, 8, 1, 1, 0, 1, 63, approximation].pack("CCnC*") }
      wide = header.call(PlainJPEG.new(320, 8, [flat([[128] * 40])], progressive: true))
      flat_blocks = PlainJPEG::CODES[16][0xE0] + "0" * 14
      (0..20).each do |count|
        bits = [PlainJPEG::CODES[16][1] + "1" + finish * count + flat_blocks + "1" * 64].pack("B*").gsub("\xFF".b, "\xFF\0".b)
        image = Tessel::JPEG.decode(wide + start + bits)
        expect([image[0, 0] == [128, 128, 128, 255], image.crop(8, 0, 312, 8)]).to eq([false, Tessel::Image.new(312, 8, fill: [128, 128, 128, 255])]), count.to_s
        bits = [finish * count + flat_blocks + "1" * 64].pack("B*").gsub("\xFF".b, "\xFF\0".b)
        expect(Tessel::JPEG.decode(wide + refine + bits)).to eq(Tessel::Image.new(320, 8, fill: [128, 128, 128, 255])), count.to_s
      end
      # A run of 16385 blocks ends right before one with a value.
      large = header.call(PlainJPEG.new(1024, 1032, [flat([[128] * 128] * 129)], progressive: true)) + start
      value = PlainJPEG::CODES[16][1] + "1"
      bits = [value + finish * 15 + PlainJPEG::CODES[16][0xE0] + "0" * 13 + "1" + value + flat_blocks + "1" * 64].pack("B*").gsub("\xFF".b, "\xFF\0".b)
      image = Tessel::JPEG.decode(large + bits + "\0" * 2048, min_size: [256, 258])
      levels = image.bytes.unpack("Cx3" * (256 * 258))
      expect(levels.each_index.select { |place| levels[place] != 128 }.map { |place| place / 512 * 128 + place % 256 / 2 }.uniq).to eq([0, 16_400])
      # No value has more than 12 bits.
      long = [[0xC4, [0, 0, 1, 1, *[0] * 13, 12, 13].pack("C*")], [0xC4, [16, 0, 2, 1, *[0] * 13, 0, 12, 13].pack("C*")]]
      coded = lambda do |bits, progressive, first = 0|
        file = header.call(PlainJPEG.new(8, 8, single, progressive: progressive)) + long.map { |marker, content| [0xFF, marker, content.bytesize + 2].pack("CCn") + content }.join
        file + [0xFF, 0xDA, 8, 1, 1, 0, first, progressive && first.zero? ? 0 : 63, 0].pack("CCnC*") + [bits.ljust(64, "0")].pack("B*")
      end
      { ["00" + "0" * 12 + "00", false] => nil, ["010", false] => 1, ["00" + "0" * 12 + "100", false] => 1, ["00", true] => nil, ["010", true] => 1, ["01" + "1" * 12 + "00", true, 1] => nil, ["100", true, 1] => 1 }.each do |arguments, fault|
        read = -> { Tessel::JPEG.decode(coded.call(*arguments)) }
        fault ? expect(&read).to(raise_error(Tessel::DecodeError, "invalid JPEG coefficient")) : expect(read.call.width).to(eq(8))
      end
      restart = header.call(PlainJPEG.new(24, 8, [flat([[128, 128, 128]])], interval: 1)) + "\xFF\xDA\0\x08\1\1\0\0\x3F\0".b
      block = [(zero + finish).ljust(16, "1")].pack("B*").gsub("\xFF".b, "\xFF\0".b)
      expect(Tessel::JPEG.decode(restart + block + "\xFF\xD0".b + block + "\xFF\xFF\xD1".b + block).width).to eq(24)
      expect { Tessel::JPEG.decode(restart + block + "\xFF\xD0".b + block) }.to raise_error(Tessel::DecodeError, "truncated JPEG data")
      many = header.call(PlainJPEG.new(800, 8, [flat([[128] * 100])])) + "\xFF\xDA\0\x08\1\1\0\0\x3F\0".b
      expect { Tessel::JPEG.decode(many + block) }.to raise_error(Tessel::DecodeError, "truncated JPEG data")
      expect { Tessel::JPEG.decode(many.sub("\xFF\xC0".b, "\xFF\xC2".b) + block) }.to raise_error(Tessel::DecodeError, "truncated JPEG data")
    end

    it "joins the parts of a color profile in their order and keeps only RGB profiles" do
      profile = "#{"a" * 16}RGB #{"b" * 30}"
      part = ->(number, count, text) { [0xE2, "ICC_PROFILE\0".b + [number, count].pack("CC") + text] }
      read = lambda do |channels, *segments|
        file = PlainJPEG.new(8, 8, [flat([[9]])] * channels)
        file.segments = segments
        Tessel::JPEG.decode(file.to_s).icc_profile
      end
      expect(read.call(3, part.call(2, 2, profile[20..]), part.call(1, 2, profile[0, 20]))).to eq(profile)
      expect(read.call(3, part.call(1, 2, profile[0..-2]), part.call(2, 2, profile[-1]))).to eq(profile)
      expect(read.call(1, part.call(1, 1, profile), part.call(1, 1, "again"))).to eq(profile)
      expect(read.call(3, part.call(1, 1, ""), [0xE2, "MPF\0" + "x" * 20], part.call(1, 1, profile))).to eq(profile)
      expect([read.call(3, part.call(1, 1, profile.sub("RGB ", "CMYK"))), read.call(4, part.call(1, 1, profile)), read.call(3)]).to eq([nil, nil, nil])
    end
  end

  it "refuses palette PNG output for more than 256 colors" do
    image = Tessel::Image.from_rgba(257, 1, Array.new(257) { |i| [i % 256, i / 256, 0, 255] }.flatten.pack("C*"))
    expect { Tessel::PNG.encode(image, color_type: :palette) }.to raise_error(Tessel::UnsupportedError, /256 colors.* 257 pairs/)

    reduced = Tessel::Quantize.remap(image, colors: 16)
    expect(Tessel.decode(Tessel::PNG.encode(reduced, color_type: :palette)).bytes).to eq(reduced.bytes)
  end

  it "remaps an image to palette colors and keeps its alpha" do
    image = Tessel::Image.from_rgba(3, 1, [250, 9, 9, 255, 9, 9, 240, 90, 200, 200, 200, 0].pack("C*"), metadata: { "a" => "b" })
    remapped = Tessel::Quantize.remap(image, palette: [[255, 0, 0], [0, 0, 255]])

    expect((0..2).map { |x| remapped[x, 0] }).to eq([[255, 0, 0, 255], [0, 0, 255, 90], [0, 0, 0, 0]])
    expect(remapped.metadata).to eq("a" => "b")
  end

  it "provides the fixed 256-color and web-safe palettes" do
    expect(Tessel::Quantize.fixed_palette.length).to eq(256)
    expect(Tessel::Quantize.web_safe_palette.length).to eq(216)
  end

  it "blits only the part of an image that both images have" do
    pixel = ->(value) { [value, 0, 0, 255].pack("C4") }
    source = Tessel::Image.from_rgba(3, 3, (1..9).map(&pixel).join)
    reds = ->(*place, **part) { Tessel::Image.new(3, 3).blit(source, *place, blend: :copy, **part).bytes.unpack("Cx3" * 9) }

    expect(reds.call(-1, -2)).to eq([8, 9, 0, 0, 0, 0, 0, 0, 0])
    expect(reds.call(1, 1, sx: -1, sy: 1)).to eq([0, 0, 0, 0, 0, 4, 0, 0, 7])
    expect(reds.call(0, 0, sx: 1, sy: 1, w: 1, h: 9)).to eq([5, 0, 0, 8, 0, 0, 0, 0, 0])
    [[3, 0], [0, 3], [-3, 0], [0, -3]].each { |place| expect(reds.call(*place)).to eq([0] * 9) }
    expect(reds.call(0, 0, w: -1)).to eq([0] * 9)
    expect(reds.call(0, 0, h: 10**12)).to eq([*1..9])
  end
end

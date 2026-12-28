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

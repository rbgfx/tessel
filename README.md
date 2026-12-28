<h1 align="center">Tessel</h1>

<p align="center">Dependency-light image I/O and mutable RGBA8 image surfaces for Ruby graphics.</p>

<p align="center">
  <a href="https://rubygems.org/gems/tessel"><img src="https://badge.fury.io/rb/tessel.svg" alt="Gem Version"></a>
  <a href="https://rubygems.org/gems/tessel"><img src="https://img.shields.io/gem/dt/tessel?label=downloads" alt="Downloads"></a>
  <a href="https://www.ruby-lang.org/"><img src="https://img.shields.io/badge/ruby-%3E%3D3.1-CC342D?logo=ruby&amp;logoColor=white" alt="Ruby Version"></a>
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-750014.svg" alt="License"></a>
</p>

[Features](#features) · [Installation](#installation) · [Quick Start](#quick-start)

***

Tessel is the shared pixel layer for the rbgfx ecosystem. It reads and writes common image formats and gives drawing code a small, predictable RGBA8 surface.

## Features

- PNG decoding and encoding, including filters, Adam7 interlace, palettes, and
  text metadata, color profiles, and photo orientation.
- JPEG input, baseline and progressive, and baseline output, with the same pixels as libjpeg.
- PPM input and output, and input of the related formats PGM (gray) and PBM (black and white).
- BMP input (1, 4, 8, 16, 24, and 32-bit, including run-length encoding and color masks)
  and 32-bit output.
- Straight-alpha RGBA8 pixels with row-major, top-down storage.
- Clipped rectangles, horizontal spans, alpha blits, masks, crop, resize, flips, and quarter turns.
- Median-cut palettes, fixed palettes, nearest-color mapping, and ordered or
  Floyd–Steinberg dithering for indexed image output.
- Explicit decode, unsupported-format, and pixel-limit errors.
- Optional RBGL framebuffer conversion.

## Installation

Add Tessel to your Gemfile:

~~~ruby
gem "tessel"
~~~

Then run:

~~~sh
bundle install
~~~

Or install the released gem directly:

~~~sh
gem install tessel
~~~

### Requirements

- Ruby 3.1 or newer.
- No runtime gems beyond Ruby's standard library are required.

## Quick Start

~~~ruby
require "tessel"

image = Tessel::Image.new(320, 180, fill: "#101827")
image.fill_rect(20, 20, 80, 40, "#e85d75")
image.write("out.png", filter: :adaptive)

copy = Tessel.read("out.png")
puts [copy.width, copy.height, copy[20, 20]].inspect

palette = Tessel::Quantize.palette_for([image, copy], colors: 32)
indices, palette = Tessel::Quantize.quantize(image, palette: palette, dither: :floyd_steinberg)
puts "#{indices.bytesize} indexed pixels, #{palette.length} colors"
~~~

Use <code>fill_rect</code>, <code>hspan</code>, <code>blit</code>, and
<code>blit_mask</code> for drawing. Image operations clip to the surface
boundaries. A color is an array of three or four channel values, a hex string
(`#rgb`, `#rgba`, `#rrggbb`, or `#rrggbbaa`), or a CSS name such as `"tomato"` or `:tomato`.

`fill_rect` and `hspan` replace the pixels, also with a translucent color. Pass
`blend: :alpha` to see the picture through it, for example to darken a strip for a
caption:

~~~ruby
poster = image.dup
poster.fill_rect(0, 140, 320, 40, "#00000080", blend: :alpha)
~~~

`blit_mask` draws a color through a mask with one byte for each pixel, where 0 leaves
the pixel alone and 255 covers it. Any object with `width`, `height`, and `bytes` is
a mask. This one draws a disc with smooth edges:

~~~ruby
Mask = Struct.new(:width, :height, :bytes)
coverage = 40.times.flat_map do |y|
  40.times.map { |x| ((20 - Math.hypot(x - 19.5, y - 19.5)).clamp(0, 1) * 255).round }
end
poster.blit_mask(Mask.new(40, 40, coverage.pack("C*")), 140, 60, "#fbbf24")
~~~

`flip_horizontal`, `flip_vertical`, and `rotate` return a new image. `rotate`
turns clockwise by a multiple of 90 degrees, and a negative value turns the
other way:

~~~ruby
sprite = Tessel::Image.new(32, 16, fill: "#38bdf8")
sprite.fill_rect(24, 0, 8, 8, "#e85d75")

facing_left = sprite.flip_horizontal
facing_down = sprite.rotate(90)
puts [facing_down.width, facing_down.height].inspect # => [16, 32]
~~~

`==` compares the size and the pixels of two images, not their metadata. As hash
keys and in `uniq`, images still compare by identity, because their pixels can
change. Use `uniq(&:bytes)` to drop repeated pictures:

~~~ruby
puts Tessel.read("out.png") == image # => true
puts [image, copy].uniq(&:bytes).length # => 1
~~~

`Tessel::Quantize.palette_for(images, colors:)` samples visible pixels from one
image or an array of images and builds a deterministic median-cut RGB palette.
`Quantize.quantize(image, palette:, dither:)` returns a binary string with one
palette index per pixel and the palette used. Supported dithering modes are
`:none`, `:ordered`, and `:floyd_steinberg`. Transparent pixels do not affect
palette generation. `Quantize.remap` takes the same options and returns an image
that uses only the palette colors and keeps its alpha. `fixed_palette` returns the 6×6×6 color cube plus 40 gray
levels; `web_safe_palette` returns the 216 web-safe colors.

PNG files for publishing are usually smaller with `color_type: :auto`. It looks
at the pixels and writes a palette for up to 256 colors, gray for images without
color, and otherwise RGB, or RGBA when the image is translucent. No pixel
changes. The default is always RGBA, which is the fastest to write and read:

~~~ruby
image.write("published.png", color_type: :auto)
~~~

`color_type: :palette` always writes a palette and raises an error for more than
256 colors. Reduce larger images first, which makes a screenshot about half as
large but changes some colors. Each distinct pair of color and alpha counts as
one color, so leave room for transparent pixels:

~~~ruby
Tessel::Quantize.remap(image, colors: 255, dither: :floyd_steinberg)
  .write("small.png", color_type: :palette)
~~~

`remap` keeps every alpha level, so an image with soft shadows can still have too
many pairs. Put it on a background first:

~~~ruby
page = Tessel::Image.new(image.width, image.height, fill: "#ffffff")
page.blit(image, 0, 0)
Tessel::Quantize.remap(page).write("flat.png", color_type: :palette)
~~~

### Photos and color profiles

`Tessel.read` opens JPEG files too. It is pure Ruby, so a photo of 12 megapixels
takes about 7 seconds, or 20 seconds when it is progressive. `ruby --yjit` needs
about a third of that. Writing one takes 11 to 16 seconds, or 4 with `--yjit`.

`write` saves a JPEG file for the extension `.jpg` or `.jpeg`. `quality:` is 90
unless you set it, from 1 to 100. Below 90, the file stores the colors at half the
size, which suits photos but blurs colored text. Transparent pixels are drawn over
`background:`, which is white by default:

~~~ruby
Tessel.read("out.png").write("out.jpg", quality: 80, background: "#101827")
~~~

To show a photo small, pass the size that you need. The photo comes out at a half, a
quarter, or an eighth of its size, but not smaller than that, with the same pixels as
`djpeg -scale` of libjpeg-turbo. A quarter of a photo of 12 megapixels takes about 1.5
seconds. Other formats keep their size:

~~~ruby
small = Tessel.read("out.jpg", min_size: [400, 300])
~~~

Phones store many photos sideways and note in the Exif data how to turn them. PNG
files converted from such photos keep that note, and viewers and browsers follow
it. `Tessel.read` returns the pixels as stored, and `upright` turns them:

~~~ruby
photo = Tessel.read("out.png").upright
~~~

`orientation` returns the note, from 1 to 8, where 1 is upright. The files that
Tessel writes have no Exif data, so turn a photo upright before you write it.

Screenshots from a Mac and photos from a phone often have a color profile, such as
Display P3. Tessel does not convert colors. It keeps an RGB profile in
`icc_profile` and writes it to PNG and JPEG files, so the colors look the same. JPEG files
for print hold inks (CMYK), which Tessel turns into RGB without a profile, so their
colors are only close. Pass
`icc_profile: nil` to leave it out:

~~~ruby
photo.write("without-profile.png", icc_profile: nil)
~~~

### Size without the pixels

`Tessel.size` reads only the start of a file, so it answers at once for a large photo.
It returns the size as stored, before `upright` turns the photo:

~~~ruby
width, height = Tessel.size("out.jpg")
~~~

### Limits for untrusted files

`Tessel.read` and `Tessel.decode` raise `Tessel::DecodeError` for broken files,
`Tessel::UnsupportedError` for other formats, and `Tessel::LimitError` for files
that are too large. `rescue Tessel::Error` catches all three. Lower `max_pixels:`
for uploads. PNG text of more than 1 MiB, which some editors write, needs a
larger `max_metadata_bytes:`:

~~~ruby
upload = Tessel.read("small.png", max_pixels: 4_000_000)
photo = Tessel.read("out.png", max_metadata_bytes: 16 * 1024 * 1024)
~~~

## Development

~~~sh
bundle install
bundle exec rake verify
~~~

Performance scripts are available for local, workload-specific checks:

~~~sh
ruby bench/decode_bench.rb
ruby bench/encode_bench.rb
ruby bench/raster_bench.rb
~~~

## Contributing

Bug reports and pull requests are welcome at [rbgfx/tessel](https://github.com/rbgfx/tessel).

## License

[MIT](LICENSE.txt)

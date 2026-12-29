# Changelog

## [0.7.0] - 2026-12-29

- Read, write, and reduce images inside of a `Ractor`, for example to use several cores on Windows, which has no `fork`. Writing a PNG raised a `Ractor::IsolationError`.
- Read PGM (gray) and PBM (black and white) files, which scanners, OCR tools, and numeric software write.
- Catch `DecodeError`, `UnsupportedError`, and `LimitError` with `rescue Tessel::Error` too. They are still kinds of `ArgumentError`.
- Name the problem when `PNG.encode` gets something other than an image. It raised a `NoMethodError` for `metadata`.

## [0.6.2] - 2026-12-28

- Take the CSS color names as symbols too, such as `:tomato`, and show the accepted forms in the error for other values.
- Choose the palette of many or large images in less time with `Quantize.palette_for`, which reads only the pixels that it samples.
- Choose the colors of a palette in about 70% of the time for images with many colors, such as photos. The palette is the same. A GIF with a palette for each frame is written about 12% faster.
- Copy small images, and images that lie partly outside of the other one, in about half of the time in `blit`.
- Describe the whole public API in the RBS signatures. `Image.new`, `fill_rect`, `write`, and others were missing, so that a type checker rejected them.

## [0.6.1] - 2026-12-26

- Write JPEG files that are 6 to 30% smaller, with the same pixels. The codes in a file now fit its image, as with `cjpeg -optimize`. Large images take up to 9% longer to write.
- Fill areas with a translucent color faster in `fill_rect`. An area of 300x200 pixels takes 0.2 ms in place of 14 where the image below has one color. Over a photo, it takes about a quarter of the time, or about 70% with YJIT. The result is the same.
- Filter the rows of PNG files in about half the time when writing, and undo the sub and up filters in 30 to 60% less time when reading.
- Name the valid values when an option has an unknown one.
- Fill single pixels and short rows with `fill_rect` and `hspan` with fewer objects, which makes shapes with many rows 5 to 20% faster to draw with YJIT.

## [0.6.0] - 2026-12-26

- Read a JPEG file at a half, a quarter, or an eighth of its size with `Tessel.read(path, min_size: [width, height])`, for previews and thumbnails. A quarter of a photo of 12 megapixels takes about 1.4 seconds in place of 6. The pixels are the same as those of `djpeg -scale`.
- Add `Tessel.size(path)`, which returns the width and the height of a file without decoding its pixels.
- Draw smooth text about 20% faster with `blit_mask`, over opaque pixels. The result is the same.

## [0.5.0] - 2026-12-25

- Read JPEG files, baseline and progressive, with any sampling factors, in gray, color, or CMYK. `orientation`, `upright`, and `icc_profile` work as for PNG files. The pixels are the same as those of libjpeg.
- Write JPEG files with `image.write("photo.jpg", quality: 90, background: "#ffffff")`. The files are the same as those of cjpeg.

## [0.4.1] - 2026-12-25

- Read BMP files with the short OS/2 header, and run-length encoded files whose runs end after the last pixel of a row. They raised an error.
- Speed up `blit_mask`, which draws the text of Glyphic: text of 32 pixels takes about 40% less time and large text less than half. The result is the same.
- Speed up ordered dithering by about 20% to 40%, depending on the number of colors in the image.

## [0.4.0] - 2026-12-25

- Accept the CSS color names, such as `"tomato"` or `"transparent"`, wherever a color is expected. Names of four letters, such as `"blue"`, were read as four channel values and gave an unrelated color.
- Keep the RGB color profile of PNG files in `Image#icc_profile`, and write it to PNG files. Screenshots from a Mac and photos in Display P3 looked duller after they were written again. Pass `icc_profile: nil` to `write` to leave it out.
- Read the orientation of photos with `Image#orientation`, and turn a photo upright with `Image#upright`. A phone photo that was converted to PNG lay on its side after it was written again.
- Write the same pixels as a PNG file that is usually smaller with `color_type: :auto`, which chooses palette, gray, RGB, or RGBA output for each image.
- Compare images by size and pixels with `==`, so a file that was written and read again equals its source. Metadata does not count. `==` compared identity before; use `equal?` for that. Hash keys and `uniq` still compare identity.
- Speed up Floyd–Steinberg dithering, most of all of many images with one palette, such as the frames of an animation. The output is the same.
- Speed up PNG output with `filter: :paeth`, up to twice as fast, and with `filter: :adaptive`, by about a third, without YJIT. The files are the same.
- Speed up palette PNG output, and reading and writing of PNG images with repeated rows, such as screenshots.

## [0.3.0] - 2026-12-24

- Write palette PNGs with `color_type: :palette` for images of up to 256 colors.
- Add `Quantize.remap` to reduce an image to a palette and keep its alpha.
- Accept `#rgb` and `#rgba` colors.
- Speed up palette generation and color quantization, most of all on photographic images and on images whose colors are all in the palette.
- Speed up PNG encoding and decoding, most of all for unfiltered RGBA images, the default output.
- Speed up reading of RGB PNG files without transparency, such as browser screenshots.
- Speed up setting single pixels from channel arrays, and BMP and PPM input and output.
- Speed up adaptive PNG output, and reading and writing of `sub` and `up` filtered rows.
- Speed up alpha blits, translucent fills, `scale_nearest`, `to_rgb_bytes`, and PPM output.
- Fix wrong colors when translucent pixels are blended onto a translucent surface.
- Accept packed colors whose red channel is 35, the byte of a hash sign.
- Reject metadata that would make a written PNG unreadable: empty keys, keys with NUL, and invalid text.
- Read compressed PNG `zTXt` metadata, which was ignored.
- Read 32-bit BMP files whose fourth byte is unused as opaque instead of fully transparent.
- Read uncompressed BMP files with 1, 4, or 8-bit palettes.
- Read 16-bit and run-length encoded BMP files.
- Read 32-bit BMP files with color masks, such as those written by ImageMagick and macOS.
- Show only the class and size in `Image#inspect`. It printed every pixel, which flooded `p` and test failures.
- Name `max_metadata_bytes:` when the text of a PNG file exceeds the limit, and count the colors when an image has too many for a palette PNG.
- Add `Image#flip_horizontal`, and `Image#rotate` for quarter turns.

## [0.2.1] - 2026-09-26

- Limit decoded PNG text metadata to prevent excessive memory use.

## [0.2.0] - 2026-09-25

- Add shared median-cut quantization and indexed color dithering.
- Add fixed 256-color and web-safe palettes.

## [0.1.0] - 2026-09-23

- Initial release.

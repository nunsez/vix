# Upstream V changes for reusable gzip output

Context: `vix.middleware.gzip` reuses a `compress.deflate.Compressor` per request scratch slot
and writes the RFC 1952 framing into `Response.body_buf`. On V 0.5.3 (`7cc1990`) the
middleware still allocates ~3 008 B/op for a 4 KiB response because the DEFLATE encoder creates
a fresh output buffer on every call. Reusing the compressor tables already removed ~69 400
B/op; this note lists the remaining upstream change.

## Where the allocation happens

`vlib/compress/deflate/deflate_compress.v`:

- `BitWriter.init(input_len)` always creates a new `[]u8{len: w.cap}`.
- `Compressor.reset(data)` replaces the writer with `c.w = BitWriter{}` and calls `w.init`, so
  the previous output buffer is discarded before every compression.
- `BitWriter.output()` returns the buffer and resets `w.buf` to `[]u8{}`; `Compressor.compress_raw`
  returns that buffer, so every call hands ownership to the caller and allocates again next time.
- `deflate.compress_gzip` also allocates a separate payload through `compress_level` and then
  copies it into another newly allocated wrapper slice.

## Requested API

1. **Raw DEFLATE into a caller buffer.** Add a reusable-output entry point to
   `compress.deflate.Compressor`:

   ```v ignore
   pub fn (mut c Compressor) compress_raw_into(data []u8, mut out []u8) !int
   ```

   `out` is cleared and filled with the raw RFC 1951 stream; the return value is `out.len` (or
   return a view of `out`). `BitWriter` should write into `out` or reuse its existing buffer
   capacity instead of calling `init` with a new allocation on every reset. Keep
   `compress_raw(data []u8) ![]u8` as a thin wrapper so existing callers and output bytes stay
   unchanged.

2. **Gzip framing into the same buffer.** Add either a method on the DEFLATE compressor or a
   gzip compressor type:

   ```v ignore
   pub fn (mut c Compressor) compress_gzip_into(data []u8, mut out []u8) !int
   // or: compress.gzip.Compressor{new(level), compress_into(data, mut out) !int}
   ```

   It should write the 10-byte RFC 1952 header (XFL 2 for level 9, 4 for level 1, otherwise 0),
   the raw DEFLATE payload, CRC32 and ISIZE into `out`. This lets a framework write a compressed
   response directly into its own reusable buffer and removes the need for callers to import
   `hash.crc32` and hand-roll the gzip trailer.

3. **Drop the caller's input view after compression.** `Compressor.compress_raw` leaves
   `c.input` pointing at the caller's slice after it returns. A reused request-scoped compressor
   therefore keeps the last response body reachable until the next call, and under `-prealloc`
   that slice can point into a freed request arena. Clear `c.input` (and any raw views derived
   from it) before returning, or expose a `release_input()`/`reset_state()` the caller can invoke
   in its per-request reset.

4. **Documentation.** Document that the compressor owns only its tables and stream state, not
   the output buffer, and that `*_into` clears the caller's buffer and preserves its capacity.

## Acceptance checks

- Compress the same body repeatedly through one `Compressor` and one `mut out`; after the
  first capacity growth the loop allocates 0 B/op (`gc_heap_usage().total_bytes`), and
  `gzip.decompress(out)` round-trips every body size.
- A shorter body after a larger one produces no stale bytes: `out.len` is the exact stream
  length and the trailer length equals the current input length.
- `compress_gzip_into` at levels 0, 1, 6 and 9 produces a valid gzip stream with the expected
  XFL byte and a trailer matching the input CRC32 and length; output matches the one-shot
  wrapper for the same level.
- Existing `compress_raw`, `compress_gzip` and `compress(..., format: .gzip)` keep their
  signatures and produce identical bytes.
- Add tests in `vlib/compress/deflate/deflate_test.v` for buffer reuse, shrinking input and
  the level/XFL/trailer rows.

With this in place, `vix.middleware.gzip` can compress straight into `Response.body_buf` with
no per-request allocation from the codec; until then the middleware keeps the reusable tables
and the response buffer, and pays only `compress_raw`'s output allocation.

//! Independent zlib streams for workspace chunks.

const std = @import("std");
const protocol = @import("../protocol.zig");
const flate = std.compress.flate;

pub const Encoder = struct {
    window: [flate.max_window_len]u8 = undefined,
    output: [protocol.SYNC_CHUNK_SIZE]u8 = undefined,

    /// Return a smaller representation, valid until the next call.
    pub fn encode(self: *Encoder, data: []const u8) ?[]const u8 {
        std.debug.assert(data.len <= self.output.len);
        // The compressor requires more than eight bytes of output space.
        if (data.len <= 9) return null;
        var output = std.Io.Writer.fixed(self.output[0 .. data.len - 1]);
        var compressor = flate.Compress.init(&output, &self.window, .zlib, .fastest) catch return null;
        compressor.writer.writeAll(data) catch return null;
        compressor.finish() catch return null;
        return output.buffered();
    }
};

/// Decode exactly one zlib stream within the declared output size.
pub fn decode(data: []const u8, buffer: []u8, size: usize) error{InvalidCompressedChunk}![]const u8 {
    if (size > protocol.SYNC_CHUNK_SIZE or size > buffer.len or data.len >= size)
        return error.InvalidCompressedChunk;

    const output = buffer[0..size];
    var input = std.Io.Reader.fixed(data);
    var writer = std.Io.Writer.fixed(output);
    var reader = flate.Decompress.init(&input, .zlib, &.{});
    const written = reader.reader.streamRemaining(&writer) catch
        return error.InvalidCompressedChunk;
    if (written != output.len or input.bufferedLen() != 0 or
        reader.container_metadata.zlib.adler != std.hash.Adler32.hash(output))
        return error.InvalidCompressedChunk;
    return output;
}

test "compresses a full chunk and preserves its data" {
    const input: [protocol.SYNC_CHUNK_SIZE]u8 = @splat('a');
    var encoder: Encoder = .{};
    const encoded = encoder.encode(&input).?;
    var output: [input.len]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &input, try decode(encoded, &output, input.len));
}

test "skips compression when it would grow the chunk" {
    var encoder: Encoder = .{};
    var input: [512]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(0);
    rng.random().bytes(&input);
    try std.testing.expect(encoder.encode(&input) == null);
    try std.testing.expect(encoder.encode("tiny") == null);
}

test "rejects invalid compressed chunks" {
    const input: [1024]u8 = @splat('a');
    var encoder: Encoder = .{};
    const encoded = encoder.encode(&input).?;
    var output: [input.len + 1]u8 = undefined;
    const expectError = std.testing.expectError;
    try expectError(error.InvalidCompressedChunk, decode(encoded, &output, protocol.SYNC_CHUNK_SIZE + 1));
    try expectError(error.InvalidCompressedChunk, decode(encoded, &output, input.len - 1));
    try expectError(error.InvalidCompressedChunk, decode(encoded, &output, input.len + 1));
    try expectError(error.InvalidCompressedChunk, decode(encoded[0 .. encoded.len - 1], &output, input.len));
    encoder.output[encoded.len] = 0;
    try expectError(error.InvalidCompressedChunk, decode(encoder.output[0 .. encoded.len + 1], &output, input.len));
    encoder.output[encoded.len - 1] ^= 1;
    try expectError(error.InvalidCompressedChunk, decode(encoded, &output, input.len));
}

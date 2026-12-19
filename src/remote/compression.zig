//! Independent zlib streams for bulk remote payloads.

const std = @import("std");
const flate = std.compress.flate;

pub const Payload = struct {
    data: []const u8,
    uncompressed_size: u16 = 0,
};

pub fn Encoder(comptime max_size: usize) type {
    if (max_size > std.math.maxInt(u16))
        @compileError("payload size must fit the uncompressed size field");

    return struct {
        const Self = @This();

        window: [flate.max_window_len]u8 = undefined,
        output: [max_size]u8 = undefined,

        /// Encode the payload if the result is smaller. The result can borrow
        /// from the input or from the encoder until its next use.
        pub fn encode(encoder: ?*Self, data: []const u8) Payload {
            const self = encoder orelse return .{ .data = data };
            const encoded = self.compress(data) orelse return .{ .data = data };
            return .{ .data = encoded, .uncompressed_size = @intCast(data.len) };
        }

        fn compress(self: *Self, data: []const u8) ?[]const u8 {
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
}

/// Decode exactly one zlib stream within the declared output size.
pub fn decode(data: []const u8, buffer: []u8, size: usize) error{InvalidCompressedPayload}![]const u8 {
    if (size > buffer.len or data.len >= size) return error.InvalidCompressedPayload;

    const output = buffer[0..size];
    var input = std.Io.Reader.fixed(data);
    var writer = std.Io.Writer.fixed(output);
    var reader = flate.Decompress.init(&input, .zlib, &.{});
    const written = reader.reader.streamRemaining(&writer) catch
        return error.InvalidCompressedPayload;
    if (written != output.len or input.bufferedLen() != 0 or
        reader.container_metadata.zlib.adler != std.hash.Adler32.hash(output))
        return error.InvalidCompressedPayload;
    return output;
}

test "compresses a full chunk and preserves its data" {
    const input: [32768]u8 = @splat('a');
    const ChunkEncoder = Encoder(input.len);
    var encoder: ChunkEncoder = .{};
    const encoded = ChunkEncoder.encode(&encoder, &input);
    var output: [input.len]u8 = undefined;
    try std.testing.expectEqual(input.len, encoded.uncompressed_size);
    try std.testing.expectEqualSlices(u8, &input, try decode(encoded.data, &output, encoded.uncompressed_size));
}

test "skips compression when it would grow the chunk" {
    var input: [512]u8 = undefined;
    const ChunkEncoder = Encoder(input.len);
    var encoder: ChunkEncoder = .{};
    var rng = std.Random.DefaultPrng.init(0);
    rng.random().bytes(&input);
    const encoded = ChunkEncoder.encode(&encoder, &input);
    try std.testing.expectEqual(0, encoded.uncompressed_size);
    try std.testing.expectEqualSlices(u8, &input, encoded.data);
    try std.testing.expectEqual(0, ChunkEncoder.encode(&encoder, "tiny").uncompressed_size);
}

test "rejects invalid compressed chunks" {
    const input: [1024]u8 = @splat('a');
    const ChunkEncoder = Encoder(input.len);
    var encoder: ChunkEncoder = .{};
    const encoded = ChunkEncoder.encode(&encoder, &input).data;
    var output: [input.len + 1]u8 = undefined;
    const expectError = std.testing.expectError;
    try expectError(error.InvalidCompressedPayload, decode(encoded, &output, output.len + 1));
    try expectError(error.InvalidCompressedPayload, decode(encoded, &output, input.len - 1));
    try expectError(error.InvalidCompressedPayload, decode(encoded, &output, input.len + 1));
    try expectError(error.InvalidCompressedPayload, decode(encoded[0 .. encoded.len - 1], &output, input.len));
    encoder.output[encoded.len] = 0;
    try expectError(error.InvalidCompressedPayload, decode(encoder.output[0 .. encoded.len + 1], &output, input.len));
    encoder.output[encoded.len - 1] ^= 1;
    try expectError(error.InvalidCompressedPayload, decode(encoded, &output, input.len));
}

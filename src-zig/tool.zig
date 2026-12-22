//! Root of the `aerogel-tool` executable; the tool is in `packager/`. It stays
//! here because a Zig program can only import files at or below its root file.

pub const main = @import("packager/cli.zig").main;

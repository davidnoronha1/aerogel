//! "No sandbox" backend for every OS without one (macOS, BSD, Windows).
//! It never restricts anything and says so: `apply` returns `.unsupported_os`.

const sandbox = @import("../sandbox.zig");

pub const mechanism: []const u8 = "none";
pub const available = false;

pub fn abiVersion() i32 {
    return -1;
}

pub fn apply(policy: sandbox.Policy) !sandbox.Outcome {
    _ = policy;
    return .unsupported_os;
}

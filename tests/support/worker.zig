/// glibc places static TLS on each thread's stack. The test runner uses more
/// static TLS than the daemon, so its worker threads need larger stacks.
pub const stack_size: usize = 1024 * 1024;

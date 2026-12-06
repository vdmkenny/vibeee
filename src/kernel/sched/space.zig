//! Whether a thread runs a program or is one of the kernel's own.
//!
//! A kernel thread runs in the kernel's address space: the boot page
//! directory, which is at a real address and not at zero. Zero is the space
//! of a thread not yet given one, or of one whose space is already gone.
//! Neither kind returns to userspace, which is the only place a kill is
//! acted on, so neither is stopped, killed or chosen when memory runs out.

pub const Kind = enum { kernel, program };

pub fn kindOf(pd_phys: usize, kernel_pd_phys: usize) Kind {
    if (pd_phys == 0 or pd_phys == kernel_pd_phys) return .kernel;
    return .program;
}

const testing = @import("std").testing;

test "a thread in the boot page directory is the kernel's, wherever it is" {
    const boot: usize = 0x0010_3000;
    try testing.expectEqual(Kind.kernel, kindOf(boot, boot));
    try testing.expectEqual(Kind.kernel, kindOf(0, boot));
    try testing.expectEqual(Kind.program, kindOf(0x0200_0000, boot));
}

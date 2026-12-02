//! Tolerant C source analysis shared by `mc lsp` and `mc lint`: a tokenizer
//! that never fails (ctoken.zig) and a declaration recognizer on top of it
//! (csyntax.zig). Neither is a preprocessor or a full parser.

pub const ctoken = @import("ctoken.zig");
pub const csyntax = @import("csyntax.zig");

test {
    _ = ctoken;
    _ = csyntax;
}

//! Standalone static numerical checks. See docs/verification/image.md.
comptime {
    _ = @import("proof_image_alpha.zig");
    _ = @import("proof_image_geometry.zig");
    _ = @import("proof_image_png.zig");
    _ = @import("proof_image_color.zig");
    _ = @import("proof_image_jpeg.zig");
    _ = @import("proof_image_vp8l.zig");
}

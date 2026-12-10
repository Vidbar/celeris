//! Components to look at on their own: `zig build preview -Dpreview=Hello`.
//! Each one is a `pub const preview_<Name>` struct with a `build` method, and
//! every field needs a default.

const fw = @import("celeris").framework;

pub const preview_Hello = struct {
    pub fn build(_: *@This(), ctx: *fw.component.BuildContext) !void {
        const b = ctx.builder;

        const root = try b.openBox();
        try b.flexColumn(root);
        try b.alignItems(root, .center);
        try b.justifyContent(root, .center);
        try b.width(root, 100, .percent);
        try b.height(root, 100, .percent);

        const label = try ctx.text("Hello preview");
        try b.fontSize(label, 24);

        b.close(); // root
    }
};

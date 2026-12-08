const std = @import("std");
const fw = @import("celeris").framework;

const App = struct {
    pub fn build(self: *App, ctx: *fw.component.BuildContext) !void {
        _ = self;
        const b = ctx.builder;

        const root = try b.openBox();
        try b.flexColumn(root);
        try b.alignItems(root, .center);
        try b.justifyContent(root, .center);
        try b.width(root, 100, .percent);
        try b.height(root, 100, .percent);

        const label = try ctx.text("Hello from Celeris");
        try b.fontSize(label, 24);

        b.close(); // root
    }
};

pub fn main() !void {
    var router = fw.events.EventRouter.init(std.heap.c_allocator);
    defer router.deinit();

    var app = App{};
    try fw.runApp(&app, &router, .{
        .title = "celeris_app",
        .width = 640,
        .height = 400,
    });
}

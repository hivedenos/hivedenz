const std = @import("std");

pub const id_len = 64;
pub const Id = [id_len]u8;

pub fn parseId(value: []const u8) ?Id {
    if (value.len != id_len) return null;
    for (value) |digit| switch (digit) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return value[0..id_len].*;
}

/// Tracks only execs started by this service, for the latest 128 successful starts.
pub const Registry = struct {
    mutex: std.Io.Mutex = .init,
    entries: [128]Entry = undefined,
    next: usize = 0,
    count: usize = 0,

    const Entry = struct {
        exec: Id,
        container: Id,
    };

    pub fn remember(self: *Registry, io: std.Io, entry: Entry) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.entries[self.next] = entry;
        self.next = (self.next + 1) % self.entries.len;
        self.count = @min(self.count + 1, self.entries.len);
    }

    pub fn lookup(self: *Registry, io: std.Io, exec: *const Id) ?Id {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var index = self.next;
        for (0..self.count) |_| {
            index = if (index == 0) self.entries.len - 1 else index - 1;
            const entry = &self.entries[index];
            if (std.mem.eql(u8, &entry.exec, exec)) return entry.container;
        }
        return null;
    }
};

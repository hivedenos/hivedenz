const httpz = @import("httpz");
const Auth = @import("../features/auth/service.zig").Service;
const errors = @import("errors.zig");

pub fn authorize(
    auth: *const Auth,
    req: *httpz.Request,
    res: *httpz.Response,
) bool {
    res.header("Cache-Control", "no-store");

    var values = req.headers.getAll("authorization");
    if (values.next()) |value| {
        if (values.next() == null and auth.verify(value)) {
            return true;
        }
    }

    res.header("WWW-Authenticate", "Bearer");
    errors.send(
        res,
        401,
        "invalid_token",
        "A valid bearer token is required.",
    );

    return false;
}

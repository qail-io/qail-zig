const std = @import("std");
const ast = @import("../ast/mod.zig");
const raw_cmd = @import("../ast/raw_cmd.zig");
const sanitize = @import("../sanitize.zig");
const trusted_policy_sql = @import("../ast/trusted_policy_sql.zig");

const QailCmd = ast.QailCmd;
const Expr = ast.Expr;
const Condition = ast.Condition;
const TableConstraint = ast.TableConstraint;
const Constraint = ast.Constraint;
const PolicyDef = ast.PolicyDef;
const Value = ast.Value;

/// Returns true when a command uses the raw-SQL runtime escape hatch.
pub fn isRawRuntimeCommand(cmd: *const QailCmd) bool {
    return cmd.kind == .raw or cmd.raw_sql != null;
}

fn valueHasTrustedOnlyEscapeHatch(value: *const Value) bool {
    return switch (value.*) {
        .array => |items| blk: {
            for (items) |item| {
                if (valueHasTrustedOnlyEscapeHatch(&item)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn conditionHasTrustedOnlyEscapeHatch(cond: *const Condition) bool {
    return exprHasTrustedOnlyEscapeHatch(&cond.left) or valueHasTrustedOnlyEscapeHatch(&cond.value);
}

fn mergeHasTrustedOnlyEscapeHatch(merge: *const ast.Merge) bool {
    switch (merge.source) {
        .table => {},
        .query => |query| {
            if (cmdHasTrustedOnlyEscapeHatch(query.query)) return true;
        },
    }

    for (merge.on) |*condition| {
        if (conditionHasTrustedOnlyEscapeHatch(condition)) return true;
    }

    for (merge.clauses) |clause| {
        for (clause.condition) |*condition| {
            if (conditionHasTrustedOnlyEscapeHatch(condition)) return true;
        }

        switch (clause.action) {
            .update => |assignments| {
                for (assignments) |*assignment| {
                    if (exprHasTrustedOnlyEscapeHatch(&assignment.expr)) return true;
                }
            },
            .insert => |insert| {
                for (insert.values) |*value| {
                    if (exprHasTrustedOnlyEscapeHatch(value)) return true;
                }
            },
            .delete, .do_nothing => {},
        }
    }

    return false;
}

fn constraintHasTrustedOnlyEscapeHatch(constraint: Constraint) bool {
    return switch (constraint) {
        .default, .check, .references, .generated => true,
        else => false,
    };
}

fn tableConstraintHasTrustedOnlyEscapeHatch(constraint: TableConstraint) bool {
    return switch (constraint) {
        .check => true,
        else => false,
    };
}

fn policyHasTrustedOnlyEscapeHatch(policy: *const PolicyDef) bool {
    if (policy.using_expr) |using_expr| {
        var expr = using_expr;
        if (exprHasTrustedOnlyEscapeHatch(&expr)) return true;
    }
    if (policy.with_check_expr) |with_check_expr| {
        var expr = with_check_expr;
        if (exprHasTrustedOnlyEscapeHatch(&expr)) return true;
    }

    return false;
}

fn exprHasTrustedOnlyEscapeHatch(expr: *const Expr) bool {
    return switch (expr.*) {
        .binary => |b| exprHasTrustedOnlyEscapeHatch(b.left) or exprHasTrustedOnlyEscapeHatch(b.right),
        .func_call => |f| blk: {
            for (f.args) |*arg| {
                if (exprHasTrustedOnlyEscapeHatch(arg)) break :blk true;
            }
            break :blk false;
        },
        .case_expr => |c| blk: {
            for (c.when_clauses) |*w| {
                if (conditionHasTrustedOnlyEscapeHatch(&w.condition) or exprHasTrustedOnlyEscapeHatch(&w.result)) break :blk true;
            }
            if (c.else_value) |else_expr| {
                if (exprHasTrustedOnlyEscapeHatch(else_expr)) break :blk true;
            }
            break :blk false;
        },
        .subquery, .exists_subquery, .raw => true,
        .coalesce => |c| blk: {
            for (c.exprs) |*e| {
                if (exprHasTrustedOnlyEscapeHatch(e)) break :blk true;
            }
            break :blk false;
        },
        .cast => |c| exprHasTrustedOnlyEscapeHatch(c.expr),
        .column_def => |d| blk: {
            if (d.default_value != null or d.references != null) break :blk true;
            for (d.constraints) |constraint| {
                if (constraintHasTrustedOnlyEscapeHatch(constraint)) break :blk true;
            }
            break :blk false;
        },
        .col_mod => |m| exprHasTrustedOnlyEscapeHatch(m.col),
        .special_func => |s| blk: {
            for (s.args) |arg| {
                if (exprHasTrustedOnlyEscapeHatch(arg.expr)) break :blk true;
            }
            break :blk false;
        },
        .array_constructor => |a| blk: {
            for (a.elements) |*e| {
                if (exprHasTrustedOnlyEscapeHatch(e)) break :blk true;
            }
            break :blk false;
        },
        .row_constructor => |r| blk: {
            for (r.elements) |*e| {
                if (exprHasTrustedOnlyEscapeHatch(e)) break :blk true;
            }
            break :blk false;
        },
        .subscript => |s| exprHasTrustedOnlyEscapeHatch(s.base) or exprHasTrustedOnlyEscapeHatch(s.index),
        .collate => |c| exprHasTrustedOnlyEscapeHatch(c.expr),
        .field_access => |f| exprHasTrustedOnlyEscapeHatch(f.expr),
        .unary => |u| exprHasTrustedOnlyEscapeHatch(u.operand),
        else => false,
    };
}

fn cmdHasTrustedOnlyEscapeHatch(cmd: *const QailCmd) bool {
    if (isRawRuntimeCommand(cmd)) return true;

    switch (cmd.kind) {
        .call, .do_block, .session_set, .session_reset => return true,
        .alter_set_default, .create_function, .create_trigger, .create_enum, .lock_table => {
            if (cmd.payload != null) return true;
        },
        else => {},
    }

    if (cmd.payload != null) {
        switch (cmd.kind) {
            .alter_enum_add_value,
            .alter_add_constraint,
            .comment_on,
            .drop_policy,
            .drop_trigger,
            .grant,
            .notify,
            .rename_col,
            .revoke,
            => {},
            else => return true,
        }
    }

    if (cmd.source_query) |source_query| {
        if (cmdHasTrustedOnlyEscapeHatch(source_query)) return true;
    }

    for (cmd.columns) |*expr| {
        if (exprHasTrustedOnlyEscapeHatch(expr)) return true;
    }
    for (cmd.distinct_on) |*expr| {
        if (exprHasTrustedOnlyEscapeHatch(expr)) return true;
    }
    for (cmd.returning) |*expr| {
        if (exprHasTrustedOnlyEscapeHatch(expr)) return true;
    }

    for (cmd.where_clauses) |*clause| {
        if (conditionHasTrustedOnlyEscapeHatch(&clause.condition)) return true;
    }
    for (cmd.having_clauses) |*clause| {
        if (conditionHasTrustedOnlyEscapeHatch(&clause.condition)) return true;
    }

    for (cmd.assignments) |assignment| {
        if (valueHasTrustedOnlyEscapeHatch(&assignment.value)) return true;
    }
    for (cmd.insert_values) |value| {
        if (valueHasTrustedOnlyEscapeHatch(&value)) return true;
    }

    if (cmd.on_conflict) |oc| {
        for (oc.update_columns) |assignment| {
            if (valueHasTrustedOnlyEscapeHatch(&assignment.value)) return true;
        }
    }
    if (cmd.merge) |*merge| {
        if (mergeHasTrustedOnlyEscapeHatch(merge)) return true;
    }

    for (cmd.ctes) |cte| {
        if (cte.base_query) |query| {
            if (cmdHasTrustedOnlyEscapeHatch(query)) return true;
        }
        if (cte.recursive_query) |query| {
            if (cmdHasTrustedOnlyEscapeHatch(query)) return true;
        }
    }
    for (cmd.set_ops) |set_op| {
        if (set_op.query) |query| {
            if (cmdHasTrustedOnlyEscapeHatch(query)) return true;
        }
    }
    if (cmd.policy_def) |*policy| {
        if (policyHasTrustedOnlyEscapeHatch(policy)) return true;
    }
    for (cmd.table_constraints) |constraint| {
        if (tableConstraintHasTrustedOnlyEscapeHatch(constraint)) return true;
    }

    return false;
}

/// Reject raw runtime commands from the public execution path.
pub fn rejectPublicRuntimeCmd(cmd: *const QailCmd) !void {
    if (cmdHasTrustedOnlyEscapeHatch(cmd)) return error.RawSqlForbidden;
    if (sanitize.validateCmd(cmd)) |_| return error.UnsafeIdentifier;
}

/// Reject raw runtime commands from public batched execution paths.
pub fn rejectPublicRuntimeCmds(cmds: []const *const QailCmd) !void {
    for (cmds) |cmd| try rejectPublicRuntimeCmd(cmd);
}

test "raw policy allows regular ast commands" {
    const cmd = @import("../ast/mod.zig").QailCmd.get("users");
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy rejects unsafe table identifiers in public ast commands" {
    const cmd = QailCmd.get("users; DROP TABLE users");
    try std.testing.expectError(error.UnsafeIdentifier, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects unsafe column identifiers in public ast commands" {
    const cmd = QailCmd.get("users").select(&.{Expr.col("name; DROP TABLE users")});
    try std.testing.expectError(error.UnsafeIdentifier, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy allows escaped data payloads in public notify commands" {
    const cmd = QailCmd.notifyChannel("events", "x'); DROP TABLE users; --");
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy rejects unsafe identifier payloads in public ast commands" {
    const privs = [_][]const u8{"SELECT"};
    const cmd = QailCmd.grant("users", &privs, "app_role; DROP ROLE app_role");
    try std.testing.expectError(error.UnsafeIdentifier, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects raw default payloads in public ast commands" {
    const cmd = QailCmd{
        .kind = .alter_set_default,
        .table = "users",
        .columns = &.{Expr.col("role")},
        .payload = "current_user; DROP TABLE users",
    };
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects unexpected payload fields in public ast commands" {
    const cmd = QailCmd{
        .kind = .get,
        .table = "users",
        .payload = "SELECT 1",
    };
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy allows qualified safe identifiers in public ast commands" {
    const cmd = QailCmd.get("pg_catalog.pg_database")
        .select(&.{Expr.col("pg_database.datname")});
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy rejects raw command helper" {
    const raw = @import("../ast/raw_cmd.zig").command("SELECT 1");
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&raw));
}

test "raw policy rejects command slices containing raw sql" {
    const good = @import("../ast/mod.zig").QailCmd.get("users");
    const bad = @import("../ast/raw_cmd.zig").command("SELECT 1");
    const cmds = [_]*const QailCmd{ &good, &bad };
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmds(&cmds));
}

test "raw policy rejects expr.raw in public ast commands" {
    const cols = [_]Expr{.{ .raw = "pg_sleep(1)" }};
    const cmd = QailCmd.get("users").select(&cols);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects distinct on escape hatch expressions in public ast commands" {
    const distinct_on = [_]Expr{.{ .exists_subquery = .{ .sql = "SELECT 1 FROM pg_class LIMIT 1" } }};
    const cmd = QailCmd.get("users").select(&.{Expr.col("id")}).distinctOn(&distinct_on);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects returning escape hatch expressions in public ast commands" {
    const returning = [_]Expr{.{ .subquery = .{ .sql = "SELECT pg_sleep(1)" } }};
    const cmd = QailCmd.get("users").returningCols(&returning);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects where escape hatch expressions in public ast commands" {
    const left: Expr = .{ .exists_subquery = .{ .sql = "SELECT 1 FROM pg_roles LIMIT 1" } };
    const where = [_]ast.WhereClause{.{
        .condition = .{
            .left = left,
            .op = .eq,
            .value = .{ .int = 1 },
        },
    }};
    const cmd = QailCmd.get("users").where(&where);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects having escape hatch expressions in public ast commands" {
    const left: Expr = .{ .subquery = .{ .sql = "SELECT count(*) FROM pg_class" } };
    const having = [_]ast.WhereClause{.{
        .condition = .{
            .left = left,
            .op = .eq,
            .value = .{ .int = 1 },
        },
    }};
    const cmd = QailCmd.get("users")
        .groupBy(&.{"id"})
        .havingClauses(&having);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects subquery expressions in public ast commands" {
    const cols = [_]Expr{.{ .subquery = .{ .sql = "SELECT count(*) FROM users" } }};
    const cmd = QailCmd.get("users").select(&cols);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects raw cte base query in public ast commands" {
    var raw_query = raw_cmd.command("SELECT 1");
    const ctes = [_]ast.CTEDef{ast.CTEDef.fromQuery("danger", &raw_query)};
    const cmd = QailCmd.get("users").withCtes(&ctes);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects raw set op query in public ast commands" {
    var raw_query = raw_cmd.command("SELECT id FROM admins");
    const set_ops = [_]ast.SetOpDef{ast.SetOpDef.fromQuery(.union_all, &raw_query)};
    const cmd = QailCmd.get("users").select(&.{Expr.col("id")}).withSetOps(&set_ops);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects raw ddl fragments in public ast commands" {
    const defs = [_]Expr{.{ .column_def = .{
        .name = "created_at",
        .data_type = "timestamptz",
        .default_value = "now()",
    } }};
    const cmd = QailCmd.make("users").select(&defs);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));

    const constraints = [_]TableConstraint{.{ .check = "price > 0" }};
    const constrained = QailCmd.make("products").withConstraints(&constraints);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&constrained));
}

test "raw policy rejects raw source query in public ast commands" {
    var raw_query = raw_cmd.command("SELECT * FROM users");
    const cmd = QailCmd.createMaterializedView("mv_users").withSourceQuery(&raw_query);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy allows typed source query in public ast commands" {
    const source = QailCmd.get("users").select(&.{Expr.col("id")});
    const cmd = QailCmd.createMaterializedView("mv_users").withSourceQuery(&source);
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy allows typed cte queries in public ast commands" {
    const source = QailCmd.get("orders").select(&.{Expr.col("user_id")});
    const ctes = [_]ast.CTEDef{ast.CTEDef.fromQuery("active_orders", &source)};
    const cmd = QailCmd.get("active_orders").withCtes(&ctes);
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy allows typed recursive cte queries in public ast commands" {
    const base = QailCmd.get("users").select(&.{Expr.col("id")});
    const recursive = QailCmd.get("active_users").select(&.{Expr.col("id")});
    const ctes = [_]ast.CTEDef{
        ast.CTEDef.fromQuery("active_users", &base).recursiveUnionAll(&recursive).fromSourceTable("users"),
    };
    const cmd = QailCmd.get("active_users").withCtes(&ctes);
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy allows typed set op queries in public ast commands" {
    const rhs = QailCmd.get("admins").select(&.{Expr.col("id")});
    const set_ops = [_]ast.SetOpDef{ast.SetOpDef.fromQuery(.union_all, &rhs)};
    const cmd = QailCmd.get("users").withSetOps(&set_ops);
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy allows typed distinct on, returning, and having clauses" {
    const distinct_on = [_]Expr{Expr.col("id")};
    const returning = [_]Expr{ Expr.col("id"), Expr.col("name") };
    const having = [_]ast.WhereClause{.{
        .condition = .{
            .left = Expr.col("id"),
            .op = .eq,
            .value = .{ .int = 1 },
        },
    }};
    const cmd = QailCmd.get("users")
        .select(&.{ Expr.col("id"), Expr.col("name") })
        .distinctOn(&distinct_on)
        .groupBy(&.{"id"})
        .havingClauses(&having)
        .returningCols(&returning);
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy allows typed policy predicates in public ast commands" {
    const left = Expr.col("tenant_id");
    const right = Expr.int(42);
    const predicate: Expr = .{
        .binary = .{
            .left = &left,
            .op = .eq,
            .right = &right,
        },
    };
    const policy = PolicyDef.create("tenant_only", "orders")
        .restrictive()
        .toRole("app_user")
        .usingExpr(predicate)
        .withCheckExpr(predicate);
    const cmd = QailCmd.createPolicy(policy);
    try rejectPublicRuntimeCmd(&cmd);
}

test "raw policy rejects policy sql in public ast commands" {
    const policy = trusted_policy_sql.usingSql(
        PolicyDef.create("tenant_only", "users"),
        "tenant_id = current_setting('app.tenant_id')::uuid",
    );
    const cmd = QailCmd.createPolicy(policy);
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy rejects raw ddl payloads in public ast commands" {
    var function_cmd = QailCmd.createFunction("touch_users()");
    function_cmd.payload = "() RETURNS void LANGUAGE plpgsql AS $$ BEGIN NULL; END $$";
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&function_cmd));

    var enum_cmd = QailCmd{ .kind = .create_enum, .table = "mood", .payload = "'happy', 'sad'" };
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&enum_cmd));

    var lock_cmd = QailCmd.lockTable("users");
    lock_cmd.payload = "ACCESS EXCLUSIVE";
    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&lock_cmd));
}

test "raw policy allows checked alter constraint payload" {
    const cmd = QailCmd.alterAddConstraint("events", "events_kind_check", "kind <> 'semi;inside'");
    try rejectPublicRuntimeCmd(&cmd);

    const unsafe = QailCmd.alterAddConstraint("users", "users_active_check", "active); DROP TABLE users; --");
    try std.testing.expectError(error.UnsafeIdentifier, rejectPublicRuntimeCmd(&unsafe));
}

test "raw policy lets the driver run create and alter sequence with checked options" {
    for ([_]ast.CmdKind{ .create_sequence, .alter_sequence }) |kind| {
        const options = [_]ast.Expr{Expr.col("owned_by orders.id")};
        const cmd = QailCmd{ .kind = kind, .table = "order_seq", .columns = &options };
        try rejectPublicRuntimeCmd(&cmd);

        const unsafe_options = [_]ast.Expr{Expr.col("cache 10; DROP TABLE users")};
        const unsafe = QailCmd{ .kind = kind, .table = "order_seq", .columns = &unsafe_options };
        try std.testing.expectError(error.UnsafeIdentifier, rejectPublicRuntimeCmd(&unsafe));
    }
}

test "raw policy rejects raw expression nested in merge" {
    const on = [_]ast.Condition{.{
        .left = Expr.col("users.id"),
        .op = .eq,
        .value = Value.fromColumn("s.id"),
    }};
    const assignments = [_]ast.MergeAssignment{.{
        .column = "name",
        .expr = .{ .raw = "pg_sleep(1)" },
    }};
    const clauses = [_]ast.MergeClause{.{
        .match_kind = .matched,
        .action = .{ .update = &assignments },
    }};
    const merge = ast.Merge{
        .source = ast.MergeSource.fromTableAs("staging_users", "s"),
        .on = &on,
        .clauses = &clauses,
    };
    const cmd = QailCmd.mergeInto("users").withMerge(merge);

    try std.testing.expectError(error.RawSqlForbidden, rejectPublicRuntimeCmd(&cmd));
}

test "raw policy allows typed lock table mode" {
    const cmd = QailCmd.lockTable("users").lockTableMode(.access_exclusive);
    try rejectPublicRuntimeCmd(&cmd);
}

test "source: public driver raw runtime api is not re-exported" {
    const ast_mod = @embedFile("../ast/mod.zig");
    try std.testing.expect(std.mem.indexOf(u8, ast_mod, "pub const raw_cmd =") == null);
    try std.testing.expect(std.mem.indexOf(u8, ast_mod, "pub const trusted_policy_sql =") == null);
    try std.testing.expect(std.mem.indexOf(u8, ast_mod, "pub const trusted_nested_query =") == null);

    const expr_src = @embedFile("../ast/expr.zig");
    try std.testing.expect(std.mem.indexOf(u8, expr_src, "pub fn raw(") == null);

    const cmd_src = @embedFile("../ast/cmd.zig");
    try std.testing.expect(std.mem.indexOf(u8, cmd_src, "pub fn raw(") == null);

    const driver_mod = @embedFile("mod.zig");
    try std.testing.expect(std.mem.indexOf(u8, driver_mod, "pub const raw_sql =") == null);
    try std.testing.expect(std.mem.indexOf(u8, driver_mod, "pub const raw_cmd =") == null);
    try std.testing.expect(std.mem.indexOf(u8, driver_mod, "pub const cursor =") == null);

    const driver_src = @embedFile("driver.zig");
    try std.testing.expect(std.mem.indexOf(u8, driver_src, "pub fn executeRaw(") == null);
}

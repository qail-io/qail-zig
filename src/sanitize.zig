//! AST structural sanitization for untrusted input.
//!
//! This validator is intended for ASTs that originate from untrusted sources
//! (binary endpoints, external APIs, etc.). It rejects unsafe identifiers and
//! any raw SQL escape hatches that bypass the AST.

const std = @import("std");
const ast = @import("ast/mod.zig");
const sequence_option = @import("ast/sequence_option.zig");

const QailCmd = ast.QailCmd;
const Expr = ast.Expr;
const Condition = ast.Condition;
const Value = ast.Value;
const PolicyDef = ast.PolicyDef;
const TableConstraint = ast.TableConstraint;

pub const SanitizeError = struct {
    field: []const u8,
    value: []const u8,
    reason: []const u8,
};

const MAX_IDENT_LEN: usize = 63; // Postgres NAMEDATALEN - 1
const MAX_RAW_FUNCTION_LEN: usize = 1024;

fn isSafeIdent(s: []const u8) bool {
    if (s.len == 0) return false;

    var parts = std.mem.splitScalar(u8, s, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (part.len == 0 or part.len > MAX_IDENT_LEN) return false;
        for (part) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
            if (!ok) return false;
        }
    }
    return count > 0;
}

fn isSafeParam(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn shortValue(value: []const u8) []const u8 {
    return if (value.len > 40) value[0..40] else value;
}

fn identError(field: []const u8, value: []const u8) SanitizeError {
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "identifier parts must match [a-zA-Z0-9_] and be <= 63 chars",
    };
}

fn tableRefError(field: []const u8, value: []const u8) SanitizeError {
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "table references must be identifier or identifier [AS] alias",
    };
}

fn rawError(field: []const u8) SanitizeError {
    return .{
        .field = field,
        .value = "",
        .reason = "raw SQL fragments are not allowed in untrusted ASTs",
    };
}

fn conditionShapeError(reason: []const u8) SanitizeError {
    return .{
        .field = "condition.value",
        .value = "",
        .reason = reason,
    };
}

fn insertTargetError(value: []const u8) SanitizeError {
    return .{
        .field = "insert.column",
        .value = shortValue(value),
        .reason = "insert target columns must be named identifiers",
    };
}

fn sequenceOptionError(value: []const u8) SanitizeError {
    return .{
        .field = "sequence.option",
        .value = shortValue(value),
        .reason = "sequence options must be named and match the PostgreSQL option grammar",
    };
}

fn checkIdent(field: []const u8, value: []const u8) ?SanitizeError {
    if (!isSafeIdent(value)) return identError(field, value);
    return null;
}

fn checkSequenceOption(expr: *const Expr) ?SanitizeError {
    const text = switch (expr.*) {
        .named => |name| name,
        else => return sequenceOptionError(""),
    };
    const option = sequence_option.parse(text) orelse return sequenceOptionError(text);
    switch (option) {
        .owned_by => |*column| for (column.slice()) |part| {
            if (checkIdent("sequence.owned_by", part)) |err| return err;
        },
        else => {},
    }
    return null;
}

fn checkTableRef(field: []const u8, value: []const u8) ?SanitizeError {
    var parts = std.mem.tokenizeAny(u8, value, " \t\r\n");
    const table = parts.next() orelse return tableRefError(field, value);
    const second = parts.next();
    const third = parts.next();
    if (parts.next() != null) return tableRefError(field, value);

    if (checkIdent(field, table)) |err| return err;

    if (second == null) return null;
    if (third == null) {
        if (std.ascii.eqlIgnoreCase(second.?, "as")) return tableRefError(field, value);
        return checkIdent(field, second.?);
    }
    if (!std.ascii.eqlIgnoreCase(second.?, "as")) return tableRefError(field, value);
    return checkIdent(field, third.?);
}

fn isKnownPrivilege(privilege: []const u8) bool {
    const trimmed = std.mem.trim(u8, privilege, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "SELECT") or
        std.ascii.eqlIgnoreCase(trimmed, "INSERT") or
        std.ascii.eqlIgnoreCase(trimmed, "UPDATE") or
        std.ascii.eqlIgnoreCase(trimmed, "DELETE") or
        std.ascii.eqlIgnoreCase(trimmed, "TRUNCATE") or
        std.ascii.eqlIgnoreCase(trimmed, "REFERENCES") or
        std.ascii.eqlIgnoreCase(trimmed, "TRIGGER") or
        std.ascii.eqlIgnoreCase(trimmed, "USAGE") or
        std.ascii.eqlIgnoreCase(trimmed, "CREATE") or
        std.ascii.eqlIgnoreCase(trimmed, "CONNECT") or
        std.ascii.eqlIgnoreCase(trimmed, "TEMP") or
        std.ascii.eqlIgnoreCase(trimmed, "TEMPORARY") or
        std.ascii.eqlIgnoreCase(trimmed, "EXECUTE") or
        std.ascii.eqlIgnoreCase(trimmed, "ALL") or
        std.ascii.eqlIgnoreCase(trimmed, "ALL PRIVILEGES");
}

fn checkPrivilege(field: []const u8, value: []const u8) ?SanitizeError {
    if (isKnownPrivilege(value)) return null;
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "grant privileges must be known PostgreSQL privilege keywords",
    };
}

fn isKnownForeignKeyAction(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "CASCADE") or
        std.ascii.eqlIgnoreCase(trimmed, "SET NULL") or
        std.ascii.eqlIgnoreCase(trimmed, "SET DEFAULT") or
        std.ascii.eqlIgnoreCase(trimmed, "RESTRICT") or
        std.ascii.eqlIgnoreCase(trimmed, "NO ACTION");
}

fn checkForeignKeyAction(field: []const u8, value: []const u8) ?SanitizeError {
    if (isKnownForeignKeyAction(value)) return null;
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "foreign key actions must be known PostgreSQL action keywords",
    };
}

fn isKnownForeignKeyDeferrable(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "DEFERRABLE") or
        std.ascii.eqlIgnoreCase(trimmed, "DEFERRABLE INITIALLY DEFERRED") or
        std.ascii.eqlIgnoreCase(trimmed, "DEFERRABLE INITIALLY IMMEDIATE") or
        std.ascii.eqlIgnoreCase(trimmed, "NOT DEFERRABLE");
}

fn checkForeignKeyDeferrable(field: []const u8, value: []const u8) ?SanitizeError {
    if (isKnownForeignKeyDeferrable(value)) return null;
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "foreign key deferrability must be a known PostgreSQL deferrability clause",
    };
}

fn actionAllowsTableAlias(kind: ast.CmdKind) bool {
    return switch (kind) {
        .get, .cnt, .set, .del, .search, .over, .with, .explain, .explain_analyze => true,
        else => false,
    };
}

fn checkParam(field: []const u8, value: []const u8) ?SanitizeError {
    if (!isSafeParam(value)) {
        return .{
            .field = field,
            .value = shortValue(value),
            .reason = "named parameters must match [a-zA-Z_][a-zA-Z0-9_]*",
        };
    }
    return null;
}

fn checkRawFunctionValue(field: []const u8, value: []const u8) ?SanitizeError {
    if (value.len <= MAX_RAW_FUNCTION_LEN and
        std.mem.indexOfScalar(u8, value, 0) == null and
        std.mem.indexOfScalar(u8, value, ';') == null and
        std.mem.indexOf(u8, value, "--") == null and
        std.mem.indexOf(u8, value, "/*") == null and
        std.mem.indexOf(u8, value, "*/") == null)
    {
        return null;
    }
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "raw function values cannot contain NUL, statement separators, or comments",
    };
}

fn containsUnquotedStatementDelimiter(value: []const u8) bool {
    var i: usize = 0;
    var in_single = false;
    var in_double = false;

    while (i < value.len) {
        const b = value[i];
        if (b == 0) return true;

        if (in_single) {
            if (b == '\'') {
                if (i + 1 < value.len and value[i + 1] == '\'') {
                    i += 2;
                    continue;
                }
                in_single = false;
            }
            i += 1;
            continue;
        }

        if (in_double) {
            if (b == '"') {
                if (i + 1 < value.len and value[i + 1] == '"') {
                    i += 2;
                    continue;
                }
                in_double = false;
            }
            i += 1;
            continue;
        }

        switch (b) {
            '\'' => in_single = true,
            '"' => in_double = true,
            ';' => return true,
            '-' => if (i + 1 < value.len and value[i + 1] == '-') return true,
            '/' => if (i + 1 < value.len and value[i + 1] == '*') return true,
            '*' => if (i + 1 < value.len and value[i + 1] == '/') return true,
            else => {},
        }
        i += 1;
    }

    return false;
}

fn checkSqlExprFragment(field: []const u8, value: []const u8) ?SanitizeError {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len != 0 and !containsUnquotedStatementDelimiter(trimmed)) return null;
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "SQL expression fragments cannot be empty or contain unquoted NUL, statement separators, or comments",
    };
}

fn isSafeSqlTypeFragment(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or
        std.mem.indexOfScalar(u8, trimmed, 0) != null or
        std.mem.indexOfScalar(u8, trimmed, ';') != null or
        std.mem.indexOfScalar(u8, trimmed, '\'') != null or
        std.mem.indexOfScalar(u8, trimmed, '"') != null or
        std.mem.indexOf(u8, trimmed, "--") != null or
        std.mem.indexOf(u8, trimmed, "/*") != null or
        std.mem.indexOf(u8, trimmed, "*/") != null)
    {
        return false;
    }

    for (trimmed) |c| {
        const ok = std.ascii.isAlphanumeric(c) or
            c == '_' or c == '.' or c == ' ' or c == '(' or c == ')' or
            c == ',' or c == '[' or c == ']' or c == '%' or c == '+' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn checkSqlTypeFragment(field: []const u8, value: []const u8) ?SanitizeError {
    if (isSafeSqlTypeFragment(value)) return null;
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "SQL type fragments cannot contain quotes, NUL, statement separators, comments, or unsafe characters",
    };
}

fn checkSqlKeyword(field: []const u8, value: []const u8) ?SanitizeError {
    if (value.len != 0 and std.mem.indexOfScalar(u8, value, 0) == null) {
        for (value) |c| {
            if (!std.ascii.isAlphabetic(c) and c != '_') break;
        } else return null;
    }
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "SQL function keywords must match [a-zA-Z_]+",
    };
}

fn checkCommentFragment(field: []const u8, value: []const u8) ?SanitizeError {
    if (std.mem.indexOfScalar(u8, value, 0) != null or
        std.mem.indexOfScalar(u8, value, ';') != null or
        std.mem.indexOfScalar(u8, value, '"') != null or
        std.mem.indexOf(u8, value, "--") != null or
        std.mem.indexOf(u8, value, "/*") != null or
        std.mem.indexOf(u8, value, "*/") != null)
    {
        return rawError(field);
    }
    return null;
}

fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

fn isExplicitCommentTarget(trimmed: []const u8) bool {
    return startsWithIgnoreCase(trimmed, "TABLE ") or
        startsWithIgnoreCase(trimmed, "COLUMN ") or
        startsWithIgnoreCase(trimmed, "FUNCTION ") or
        startsWithIgnoreCase(trimmed, "TYPE ") or
        startsWithIgnoreCase(trimmed, "POLICY ") or
        startsWithIgnoreCase(trimmed, "CONSTRAINT ") or
        startsWithIgnoreCase(trimmed, "INDEX ") or
        startsWithIgnoreCase(trimmed, "SEQUENCE ") or
        startsWithIgnoreCase(trimmed, "VIEW ") or
        startsWithIgnoreCase(trimmed, "MATERIALIZED VIEW ") or
        startsWithIgnoreCase(trimmed, "SCHEMA ");
}

fn checkCommentTarget(field: []const u8, value: []const u8) ?SanitizeError {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return identError(field, value);

    if (isExplicitCommentTarget(trimmed)) {
        if (containsUnquotedStatementDelimiter(trimmed)) return rawError(field);
        return null;
    }

    return checkIdent(field, trimmed);
}

fn checkCommentText(field: []const u8, value: []const u8) ?SanitizeError {
    if (std.mem.indexOfScalar(u8, value, 0) == null) return null;
    return .{
        .field = field,
        .value = shortValue(value),
        .reason = "comment text cannot contain NUL",
    };
}

fn checkValue(field: []const u8, value: *const Value) ?SanitizeError {
    return switch (value.*) {
        .column => |c| checkIdent("value.column", c),
        .function => |f| checkRawFunctionValue("value.function", f),
        .named_param => |p| checkParam("value.named_param", p),
        .array => |arr| blk: {
            for (arr) |v| {
                if (checkValue(field, &v)) |err| break :blk err;
            }
            break :blk null;
        },
        else => null,
    };
}

fn checkCondition(cond: *const Condition) ?SanitizeError {
    if (cond.column.len != 0) {
        if (checkIdent("condition.column", cond.column)) |err| return err;
    } else {
        if (checkExpr("condition.left", &cond.left)) |err| return err;
    }
    if (checkConditionShape(cond)) |err| return err;
    if (checkValue("condition.value", &cond.value)) |err| return err;
    return null;
}

fn checkConditionShape(cond: *const Condition) ?SanitizeError {
    switch (cond.op) {
        .in, .not_in => switch (cond.value) {
            .array => |values| {
                if (values.len == 0) {
                    return conditionShapeError(
                        "IN conditions require a non-empty array or array parameter",
                    );
                }
            },
            .param, .named_param => {},
            else => return conditionShapeError(
                "IN conditions require a non-empty array or array parameter",
            ),
        },
        .between, .not_between => switch (cond.value) {
            .range => {},
            .array => |values| {
                if (values.len != 2) {
                    return conditionShapeError(
                        "BETWEEN conditions require a range or exactly two array values",
                    );
                }
            },
            else => return conditionShapeError(
                "BETWEEN conditions require a range or exactly two array values",
            ),
        },
        .exists, .not_exists => return conditionShapeError(
            "EXISTS conditions require a typed subquery value",
        ),
        else => {},
    }
    return null;
}

fn checkJsonPath(key: []const u8) ?SanitizeError {
    // Allow numeric indexes, otherwise enforce safe identifier.
    if (std.fmt.parseInt(i64, key, 10)) |_| {
        return null;
    } else |_| {}
    return checkIdent("json.path", key);
}

fn checkExpr(field: []const u8, expr: *const Expr) ?SanitizeError {
    return switch (expr.*) {
        .star => null,
        .named => |name| checkIdent(field, name),
        .aliased => |a| blk: {
            if (checkIdent(field, a.name)) |err| break :blk err;
            break :blk checkIdent("expr.alias", a.alias);
        },
        .aggregate => |a| blk: {
            if (!(a.column.len == 1 and a.column[0] == '*')) {
                if (checkIdent(field, a.column)) |err| break :blk err;
            }
            if (a.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .literal => |v| checkValue("expr.literal", &v),
        .binary => |b| blk: {
            if (checkExpr(field, b.left)) |err| break :blk err;
            if (checkExpr(field, b.right)) |err| break :blk err;
            if (b.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .json_access => |j| blk: {
            if (checkIdent(field, j.column)) |err| break :blk err;
            for (j.path) |seg| {
                if (checkJsonPath(seg.key)) |err| break :blk err;
            }
            if (j.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .func_call => |f| blk: {
            if (checkIdent("expr.func", f.name)) |err| break :blk err;
            for (f.args) |*arg| {
                if (checkExpr("expr.arg", arg)) |err| break :blk err;
            }
            if (f.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .case_expr => |c| blk: {
            for (c.when_clauses) |*w| {
                if (checkCondition(&w.condition)) |err| break :blk err;
                if (checkExpr("expr.case", &w.result)) |err| break :blk err;
            }
            if (c.else_value) |else_expr| {
                if (checkExpr("expr.case_else", else_expr)) |err| break :blk err;
            }
            if (c.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .subquery => rawError("expr.subquery"),
        .exists_subquery => rawError("expr.exists_subquery"),
        .coalesce => |c| blk: {
            for (c.exprs) |*e| {
                if (checkExpr("expr.coalesce", e)) |err| break :blk err;
            }
            if (c.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .cast => |c| blk: {
            if (checkExpr(field, c.expr)) |err| break :blk err;
            if (checkSqlTypeFragment("expr.cast_type", c.target_type)) |err| break :blk err;
            if (c.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .column_def => |d| blk: {
            if (checkIdent("column_def.name", d.name)) |err| break :blk err;
            if (checkSqlTypeFragment("column_def.type", d.data_type)) |err| break :blk err;
            if (d.default_value) |value| {
                if (checkSqlExprFragment("column_def.default", value)) |err| break :blk err;
            }
            if (d.references) |target| {
                if (checkSqlExprFragment("column_def.references", target)) |err| break :blk err;
            }
            for (d.constraints) |constraint| {
                if (checkColumnDefConstraint(constraint)) |err| break :blk err;
            }
            break :blk null;
        },
        .window => |w| blk: {
            if (w.name.len != 0) {
                if (checkIdent("window.name", w.name)) |err| break :blk err;
            }
            if (checkIdent("window.func", w.func)) |err| break :blk err;
            for (w.partition) |p| {
                if (checkIdent("window.partition", p)) |err| break :blk err;
            }
            for (w.order) |o| {
                if (checkIdent("window.order", o.column)) |err| break :blk err;
            }
            if (w.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .col_mod => |m| checkExpr(field, m.col),
        .special_func => |s| blk: {
            if (checkIdent("expr.special_func", s.name)) |err| break :blk err;
            for (s.args) |arg| {
                if (arg.keyword) |kw| {
                    if (checkSqlKeyword("expr.special_func_kw", kw)) |err| break :blk err;
                }
                if (checkExpr("expr.special_func_arg", arg.expr)) |err| break :blk err;
            }
            if (s.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .array_constructor => |a| blk: {
            for (a.elements) |*e| {
                if (checkExpr("expr.array", e)) |err| break :blk err;
            }
            if (a.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .row_constructor => |r| blk: {
            for (r.elements) |*e| {
                if (checkExpr("expr.row", e)) |err| break :blk err;
            }
            if (r.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .subscript => |s| blk: {
            if (checkExpr("expr.subscript.base", s.base)) |err| break :blk err;
            if (checkExpr("expr.subscript.index", s.index)) |err| break :blk err;
            if (s.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .collate => |c| blk: {
            if (checkExpr("expr.collate", c.expr)) |err| break :blk err;
            if (checkIdent("expr.collation", c.collation)) |err| break :blk err;
            if (c.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .field_access => |f| blk: {
            if (checkExpr("expr.field_access", f.expr)) |err| break :blk err;
            if (checkIdent("expr.field", f.field)) |err| break :blk err;
            if (f.alias) |alias| {
                if (checkIdent("expr.alias", alias)) |err| break :blk err;
            }
            break :blk null;
        },
        .unary => |u| checkExpr(field, u.operand),
        .raw => rawError("expr.raw"),
    };
}

fn checkColumnDefConstraint(constraint: ast.Constraint) ?SanitizeError {
    return switch (constraint) {
        .primary_key, .nullable, .unique, .not_null => null,
        .default => |value| checkSqlExprFragment("column_def.default", value),
        .check => |values| blk: {
            for (values) |value| {
                if (checkSqlExprFragment("column_def.check", value)) |err| break :blk err;
            }
            break :blk null;
        },
        .references => |target| checkSqlExprFragment("column_def.references", target),
        .comment => |value| checkCommentFragment("column_def.comment", value),
        .generated => |generation| switch (generation) {
            .stored => |expr| checkSqlExprFragment("column_def.generated", expr),
            .virtual => |expr| checkSqlExprFragment("column_def.generated", expr),
        },
    };
}

fn checkPolicy(policy: *const PolicyDef) ?SanitizeError {
    if (checkIdent("policy.name", policy.name)) |err| return err;
    if (checkIdent("policy.table", policy.table)) |err| return err;
    if (policy.role) |role| {
        if (checkIdent("policy.role", role)) |err| return err;
    }
    if (policy.using_expr) |using_expr| {
        var expr = using_expr;
        if (checkExpr("policy.using", &expr)) |err| return err;
    }
    if (policy.with_check_expr) |with_check_expr| {
        var expr = with_check_expr;
        if (checkExpr("policy.with_check", &expr)) |err| return err;
    }
    return null;
}

fn checkMerge(merge: *const ast.Merge) ?SanitizeError {
    if (merge.target_alias) |alias| {
        if (checkIdent("merge.target_alias", alias)) |err| return err;
    }

    switch (merge.source) {
        .table => |table| {
            if (table.alias) |alias| {
                if (checkIdent("merge.source.table", table.name)) |err| return err;
                if (checkIdent("merge.source.alias", alias)) |err| return err;
            } else {
                if (checkTableRef("merge.source.table", table.name)) |err| return err;
            }
        },
        .query => |query| {
            if (validateCmd(query.query)) |err| return err;
            if (query.alias) |alias| {
                if (checkIdent("merge.source.alias", alias)) |err| return err;
            }
        },
    }

    for (merge.on) |*cond| {
        if (checkCondition(cond)) |err| return err;
    }

    for (merge.clauses) |clause| {
        for (clause.condition) |*cond| {
            if (checkCondition(cond)) |err| return err;
        }

        switch (clause.action) {
            .update => |assignments| {
                for (assignments) |assignment| {
                    if (checkIdent("merge.update.column", assignment.column)) |err| return err;
                    var expr = assignment.expr;
                    if (checkExpr("merge.update.expr", &expr)) |err| return err;
                }
            },
            .insert => |insert| {
                for (insert.columns) |column| {
                    if (checkIdent("merge.insert.column", column)) |err| return err;
                }
                for (insert.values) |*value| {
                    if (checkExpr("merge.insert.expr", value)) |err| return err;
                }
            },
            .delete, .do_nothing => {},
        }
    }

    return null;
}

fn checkConstraint(constraint: TableConstraint) ?SanitizeError {
    return switch (constraint) {
        .unique => |cols| blk: {
            for (cols) |c| {
                if (checkIdent("constraint.column", c)) |err| break :blk err;
            }
            break :blk null;
        },
        .primary_key => |cols| blk: {
            for (cols) |c| {
                if (checkIdent("constraint.column", c)) |err| break :blk err;
            }
            break :blk null;
        },
        .foreign_key => |fk| blk: {
            if (fk.name) |name| {
                if (checkIdent("constraint.name", name)) |err| break :blk err;
            }
            for (fk.columns) |c| {
                if (checkIdent("constraint.column", c)) |err| break :blk err;
            }
            if (checkTableRef("constraint.ref_table", fk.ref_table)) |err| break :blk err;
            for (fk.ref_columns) |c| {
                if (checkIdent("constraint.ref_column", c)) |err| break :blk err;
            }
            if (fk.on_delete) |action| {
                if (checkForeignKeyAction("constraint.on_delete", action)) |err| break :blk err;
            }
            if (fk.on_update) |action| {
                if (checkForeignKeyAction("constraint.on_update", action)) |err| break :blk err;
            }
            if (fk.deferrable) |mode| {
                if (checkForeignKeyDeferrable("constraint.deferrable", mode)) |err| break :blk err;
            }
            break :blk null;
        },
        .check => rawError("constraint.check"),
    };
}

/// Validate a QailCmd AST from an untrusted source.
///
/// Returns null when valid, or a SanitizeError describing the first violation.
pub fn validateCmd(cmd: *const QailCmd) ?SanitizeError {
    // Block dangerous actions from untrusted paths.
    switch (cmd.kind) {
        .call, .do_block, .session_set, .session_reset, .raw => {
            return .{
                .field = "command",
                .value = "",
                .reason = "procedural or raw actions are not allowed in untrusted ASTs",
            };
        },
        else => {},
    }

    if (cmd.table.len != 0) {
        if (cmd.kind == .comment_on) {
            if (checkCommentTarget("comment.target", cmd.table)) |err| return err;
        } else if (actionAllowsTableAlias(cmd.kind)) {
            if (checkTableRef("table", cmd.table)) |err| return err;
        } else {
            if (checkIdent("table", cmd.table)) |err| return err;
        }
    }
    if (cmd.table_alias) |alias| {
        if (checkIdent("table_alias", alias)) |err| return err;
    }

    switch (cmd.kind) {
        .add, .put, .upsert => {
            for (cmd.columns) |*col| {
                switch (col.*) {
                    .named => |name| {
                        if (checkIdent("insert.column", name)) |err| return err;
                    },
                    else => return insertTargetError(""),
                }
            }
        },
        .create_sequence, .alter_sequence => {
            for (cmd.columns) |*col| {
                if (checkSequenceOption(col)) |err| return err;
            }
        },
        else => {
            for (cmd.columns) |*col| {
                if (checkExpr("columns", col)) |err| return err;
            }
        },
    }
    for (cmd.distinct_on) |*col| {
        if (checkExpr("distinct_on", col)) |err| return err;
    }
    for (cmd.returning) |*col| {
        if (checkExpr("returning", col)) |err| return err;
    }

    for (cmd.where_clauses) |*clause| {
        if (checkCondition(&clause.condition)) |err| return err;
    }
    for (cmd.having_clauses) |*clause| {
        if (checkCondition(&clause.condition)) |err| return err;
    }

    for (cmd.joins) |join| {
        if (join.alias) |alias| {
            if (checkIdent("join.table", join.table)) |err| return err;
            if (checkIdent("join.alias", alias)) |err| return err;
        } else {
            if (checkTableRef("join.table", join.table)) |err| return err;
        }
        if (checkIdent("join.on_left", join.on_left)) |err| return err;
        if (checkIdent("join.on_right", join.on_right)) |err| return err;
    }

    for (cmd.order_by) |order| {
        if (checkIdent("order_by", order.column)) |err| return err;
    }
    for (cmd.group_by) |col| {
        if (checkIdent("group_by", col)) |err| return err;
    }

    for (cmd.assignments) |assign| {
        if (checkIdent("assignment.column", assign.column)) |err| return err;
        if (checkValue("assignment.value", &assign.value)) |err| return err;
    }
    for (cmd.insert_values) |*val| {
        if (checkValue("insert_values", val)) |err| return err;
    }

    if (cmd.on_conflict) |oc| {
        for (oc.columns) |c| {
            if (checkIdent("on_conflict.column", c)) |err| return err;
        }
        for (oc.update_columns) |u| {
            if (checkIdent("on_conflict.update", u.column)) |err| return err;
            if (checkValue("on_conflict.value", &u.value)) |err| return err;
        }
    }

    if (cmd.merge) |*merge| {
        if (checkMerge(merge)) |err| return err;
    }

    for (cmd.ctes) |cte| {
        if (checkIdent("cte.name", cte.name)) |err| return err;
        for (cte.columns) |c| {
            if (checkIdent("cte.column", c)) |err| return err;
        }
        if (cte.source_table) |table| {
            if (checkIdent("cte.source_table", table)) |err| return err;
        }
        if (cte.base_query) |query| {
            if (validateCmd(query)) |err| return err;
        }
        if (cte.recursive_query) |query| {
            if (validateCmd(query)) |err| return err;
        }
    }

    for (cmd.set_ops) |set_op| {
        if (set_op.query) |query| {
            if (validateCmd(query)) |err| return err;
        }
    }
    if (cmd.source_query) |query| {
        if (validateCmd(query)) |err| return err;
    }

    for (cmd.from_tables) |t| {
        if (checkTableRef("from_tables", t)) |err| return err;
    }
    for (cmd.using_tables) |t| {
        if (checkTableRef("using_tables", t)) |err| return err;
    }

    if (cmd.policy_def) |*p| {
        if (checkPolicy(p)) |err| return err;
    }

    if (cmd.index_def) |idx| {
        if (checkIdent("index.name", idx.name)) |err| return err;
        if (checkIdent("index.table", idx.table)) |err| return err;
        for (idx.columns) |c| {
            if (checkIdent("index.column", c)) |err| return err;
        }
    }

    for (cmd.table_constraints) |constraint| {
        if (checkConstraint(constraint)) |err| return err;
    }

    if (cmd.channel) |ch| {
        switch (cmd.kind) {
            .alter_add_constraint, .alter_drop_constraint => {},
            else => if (checkIdent("channel", ch)) |err| return err,
        }
    }
    if (cmd.savepoint_name) |name| {
        if (checkIdent("savepoint", name)) |err| return err;
    }

    for (cmd.privileges) |p| {
        if (checkPrivilege("privilege", p)) |err| return err;
    }

    if (cmd.payload) |payload| {
        switch (cmd.kind) {
            .notify, .alter_enum_add_value => {},
            .comment_on => if (checkCommentText("comment.text", payload)) |err| return err,
            .alter_add_constraint => {
                if (cmd.channel == null) {
                    return .{
                        .field = "channel",
                        .value = "",
                        .reason = "constraint actions require a constraint name",
                    };
                }
                if (checkIdent("channel", cmd.channel.?)) |err| return err;
                if (checkSqlExprFragment("payload", payload)) |err| return err;
            },
            .grant, .revoke => {
                if (checkIdent("role", payload)) |err| return err;
            },
            .drop_policy => {
                if (checkIdent("policy.name", payload)) |err| return err;
            },
            .drop_trigger => {
                if (checkIdent("trigger.table", payload)) |err| return err;
            },
            .rename_col => {
                if (checkIdent("rename.target", payload)) |err| return err;
            },
            else => return rawError("payload"),
        }
    }

    switch (cmd.kind) {
        .alter_add_constraint => {
            if (cmd.payload == null) {
                return .{
                    .field = "payload",
                    .value = "",
                    .reason = "add constraint requires a check expression",
                };
            }
        },
        .alter_drop_constraint => {
            const name = cmd.channel orelse {
                return .{
                    .field = "channel",
                    .value = "",
                    .reason = "constraint actions require a constraint name",
                };
            };
            if (checkIdent("channel", name)) |err| return err;
        },
        else => {},
    }

    if (cmd.vector_name) |name| {
        if (checkIdent("vector_name", name)) |err| return err;
    }

    if (cmd.raw_sql != null) return rawError("raw_sql");

    return null;
}

test {
    _ = @import("sanitize/tests.zig");
}

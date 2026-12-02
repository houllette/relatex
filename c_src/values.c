#include "relatex.h"
#include <math.h>

static Term value_term(Conversion *ctx, relate_value value, unsigned depth);

/* Only issued for a successful engine result. An auto-commit write may
 * already be durable when the caller receives this classification. */
static Term decode_error(ErlNifEnv *env, const char *why) {
    return tagged(env, "error", tagged(env, "decode", rx_text(env, why)));
}

static Term refusal(Conversion *ctx, const char *why) {
    ctx->error = decode_error(ctx->env, why);
    return atom(ctx->env, "nil");
}

static Term number(ErlNifEnv *env, double value) {
    if (isfinite(value)) return enif_make_double(env, value);
    return tagged(env, "float", atom(env, isnan(value) ? "nan" :
                                     value < 0 ? "negative_infinity" : "infinity"));
}

static Term string_value(Conversion *ctx, relate_value value) {
    size_t len;
    const char *s = relate_value_string(value, &len);
    return s ? rx_bytes(ctx->env, s, len) : refusal(ctx, "invalid string value");
}

static Term list_value(Conversion *ctx, relate_value value, unsigned depth) {
    if (depth >= RX_MAX_DEPTH) return refusal(ctx, "result nesting exceeds 64 levels");
    long long count = relate_value_list_len(value);
    if (count < 0) return refusal(ctx, "invalid list value");
    Term list = enif_make_list(ctx->env, 0);
    for (long long i = count; i > 0 && !ctx->error; --i) {
        Term item = value_term(ctx, relate_value_list_get(value, i - 1), depth + 1);
        list = enif_make_list_cell(ctx->env, item, list);
    }
    return list;
}

static Term map_value(Conversion *ctx, relate_value value, unsigned depth) {
    if (depth >= RX_MAX_DEPTH) return refusal(ctx, "result nesting exceeds 64 levels");
    long long count = relate_value_map_len(value);
    if (count < 0) return refusal(ctx, "invalid map value");
    Term map = enif_make_new_map(ctx->env);
    for (long long i = 0; i < count && !ctx->error; ++i) {
        size_t len;
        const char *key = relate_value_map_key(value, i, &len);
        if (!key || memchr(key, 0, len)) return refusal(ctx, "map key cannot be read by C ABI v2");
        Term item = value_term(ctx, relate_value_map_get(value, key), depth + 1);
        if (!enif_make_map_put(ctx->env, map, rx_bytes(ctx->env, key, len), item, &map))
            return refusal(ctx, "could not construct result map");
    }
    return map;
}

static Term tagged_map(Conversion *ctx, const char *tag, const char *const names[],
                       Term values[], size_t count) {
    /* Eight fields on a relationship and nine on a zoned datetime. */
    Term keys[9], map;
    if (count > sizeof(keys) / sizeof(keys[0])) return refusal(ctx, "invalid field count");
    for (size_t i = 0; i < count; ++i) keys[i] = atom(ctx->env, names[i]);
    if (!enif_make_map_from_arrays(ctx->env, keys, values, count, &map))
        return refusal(ctx, "could not construct result fields");
    return tagged(ctx->env, tag, map);
}

typedef relate_status (*Component)(relate_value, int64_t *);

static Term component(Conversion *ctx, relate_value value, Component get) {
    int64_t n;
    if (get(value, &n) != RELATE_OK) return refusal(ctx, "invalid integer component");
    return enif_make_int64(ctx->env, n);
}

static Term element_id(Conversion *ctx, const char *id) {
    if (id) return rx_text(ctx->env, id);
    if (ctx->system_namespace) return atom(ctx->env, "nil");
    return refusal(ctx, "missing entity element ID");
}

static Term node(Conversion *ctx, relate_value value, unsigned depth) {
    const char *const names[] = {"id", "element_id", "labels", "properties"};
    Term fields[] = {
        component(ctx, value, relate_value_id),
        element_id(ctx, relate_value_element_id(value)),
        list_value(ctx, value, depth), map_value(ctx, value, depth)
    };
    return tagged_map(ctx, "node", names, fields, 4);
}

static Term relationship(Conversion *ctx, relate_value value, unsigned depth) {
    const char *const names[] = {"id", "element_id", "start_id", "end_id", "start_element_id",
                                 "end_element_id", "type", "properties"};
    Term fields[] = {
        component(ctx, value, relate_value_id), element_id(ctx, relate_value_element_id(value)),
        component(ctx, value, relate_value_start_id), component(ctx, value, relate_value_end_id),
        element_id(ctx, relate_value_start_element_id(value)),
        element_id(ctx, relate_value_end_element_id(value)),
        string_value(ctx, value), map_value(ctx, value, depth)
    };
    return tagged_map(ctx, "relationship", names, fields, 8);
}

static Term temporal(Conversion *ctx, relate_value value, const char *tag,
                     int date, int time, int zoned) {
    static const struct { const char *name; Component get; } parts[] = {
        {"year", relate_value_year}, {"month", relate_value_month}, {"day", relate_value_day},
        {"hour", relate_value_hour}, {"minute", relate_value_minute}, {"second", relate_value_second},
        {"nanosecond", relate_value_nanosecond}, {"offset_seconds", relate_value_offset_seconds}
    };
    Term fields[9];
    const char *names[9];
    size_t count = 0, end = zoned ? 8 : time ? 7 : 3;
    for (size_t i = date ? 0 : 3; i < end; ++i) {
        names[count] = parts[i].name;
        fields[count++] = component(ctx, value, parts[i].get);
    }
    if (zoned) {
        const char *zone = relate_value_zone(value);
        if (!zone) return refusal(ctx, "invalid temporal zone");
        names[count] = "zone";
        fields[count++] = rx_text(ctx->env, zone);
    }
    return tagged_map(ctx, tag, names, fields, count);
}

static Term duration(Conversion *ctx, relate_value value) {
    int64_t months, days, seconds, nanos;
    if (relate_value_duration(value, &months, &days, &seconds, &nanos) != RELATE_OK)
        return refusal(ctx, "invalid duration");
    const char *const names[] = {"months", "days", "seconds", "nanoseconds"};
    Term fields[] = {enif_make_int64(ctx->env, months), enif_make_int64(ctx->env, days),
                     enif_make_int64(ctx->env, seconds), enif_make_int64(ctx->env, nanos)};
    return tagged_map(ctx, "duration", names, fields, 4);
}

static Term point(Conversion *ctx, relate_value value) {
    int32_t srid, dim;
    double x, y, z;
    if (relate_value_point(value, &srid, &dim, &x, &y, &z) != RELATE_OK || (dim != 2 && dim != 3))
        return refusal(ctx, "invalid point");
    Term coords[3] = {number(ctx->env, x), number(ctx->env, y), 0};
    if (dim == 3) coords[2] = number(ctx->env, z);
    const char *const names[] = {"srid", "coordinates"};
    Term fields[] = {enif_make_int(ctx->env, srid), enif_make_list_from_array(ctx->env, coords, dim)};
    return tagged_map(ctx, "point", names, fields, 2);
}

static Term vector(Conversion *ctx, relate_value value) {
    long long dim = relate_value_vector_dim(value);
    const char *type = relate_value_vector_dtype(value);
    if (dim < 0 || !type) return refusal(ctx, "invalid vector");
    int integer = rx_integer_vector_dtype(type);
    Term coords = enif_make_list(ctx->env, 0);
    for (long long i = dim; i > 0; --i) {
        Term coord;
        if (integer) {
            int64_t n;
            if (relate_value_vector_int(value, i - 1, &n) != RELATE_OK)
                return refusal(ctx, "invalid integer vector coordinate");
            coord = enif_make_int64(ctx->env, n);
        } else {
            double f;
            if (relate_value_vector_float(value, i - 1, &f) != RELATE_OK)
                return refusal(ctx, "invalid floating vector coordinate");
            coord = number(ctx->env, f);
        }
        coords = enif_make_list_cell(ctx->env, coord, coords);
    }
    const char *const names[] = {"dtype", "coordinates"};
    Term fields[] = {rx_text(ctx->env, type), coords};
    return tagged_map(ctx, "vector", names, fields, 2);
}

static Term value_term(Conversion *ctx, relate_value value, unsigned depth) {
    ErlNifEnv *env = ctx->env;
    switch (relate_value_kind(value)) {
        case RELATE_V_NULL: return atom(env, "nil");
        case RELATE_V_BOOL: {
            uint8_t b;
            if (relate_value_bool(value, &b) != RELATE_OK) return refusal(ctx, "invalid boolean");
            return atom(env, b ? "true" : "false");
        }
        case RELATE_V_INT: return component(ctx, value, relate_value_int);
        case RELATE_V_FLOAT: {
            double f;
            if (relate_value_float(value, &f) != RELATE_OK) return refusal(ctx, "invalid float");
            return number(env, f);
        }
        case RELATE_V_STRING: return string_value(ctx, value);
        case RELATE_V_LIST: return list_value(ctx, value, depth);
        case RELATE_V_MAP: return map_value(ctx, value, depth);
        case RELATE_V_NODE: return node(ctx, value, depth);
        case RELATE_V_RELATIONSHIP: return relationship(ctx, value, depth);
        case RELATE_V_PATH: {
            const char *const names[] = {"elements"};
            Term fields[] = {list_value(ctx, value, depth)};
            return tagged_map(ctx, "path", names, fields, 1);
        }
        case RELATE_V_DATE: return temporal(ctx, value, "date", 1, 0, 0);
        case RELATE_V_TIME: return temporal(ctx, value, "time", 0, 1, 1);
        case RELATE_V_LOCAL_TIME: return temporal(ctx, value, "local_time", 0, 1, 0);
        case RELATE_V_DATETIME: return temporal(ctx, value, "datetime", 1, 1, 1);
        case RELATE_V_LOCAL_DATETIME: return temporal(ctx, value, "local_datetime", 1, 1, 0);
        case RELATE_V_DURATION: return duration(ctx, value);
        case RELATE_V_POINT: return point(ctx, value);
        case RELATE_V_VECTOR: return vector(ctx, value);
        default: return refusal(ctx, "unsupported C ABI result value kind");
    }
}

Term rx_read_result(Conversion *ctx, relate_query_result result) {
    ErlNifEnv *env = ctx->env;
    if (relate_result_is_error(result)) {
        const char *message = relate_result_error_json(result);
        return message ? tagged(env, "error", rx_text(env, message))
                       : rx_binding_error(env, "missing statement error");
    }
    long long m = relate_column_count(result), n = relate_row_count(result);
    const char *ns = relate_result_namespace(result), *type = relate_result_query_type(result);
    if (m < 0 || n < 0 || !ns || !type) return decode_error(env, "missing result metadata");
    ctx->system_namespace = strcmp(ns, "system") == 0;
    Term columns = enif_make_list(env, 0);
    Term rows = enif_make_list(env, 0);
    for (long long j = m; j > 0; --j) {
        const char *name = relate_column_name(result, j - 1);
        if (!name) return decode_error(env, "missing result column name");
        columns = enif_make_list_cell(env, rx_text(env, name), columns);
    }
    for (long long i = n; i > 0; --i) {
        Term row = enif_make_list(env, 0);
        for (long long j = m; j > 0; --j) {
            Term cell = value_term(ctx, relate_value_at(result, i - 1, j - 1), 0);
            if (ctx->error) return ctx->error;
            row = enif_make_list_cell(env, cell, row);
        }
        rows = enif_make_list_cell(env, row, rows);
    }
    const char *stats = relate_result_stats(result), *notes = relate_result_notifications(result);
    if (!stats || !notes) return decode_error(env, "missing statement statistics or notifications");
    const char *bookmark = relate_result_bookmark(result), *plan = relate_result_plan_json(result);
    Term keys[] = {
        atom(env, "columns"), atom(env, "rows"), atom(env, "namespace"), atom(env, "query_type"),
        atom(env, "stats"), atom(env, "notifications"), atom(env, "bookmark"), atom(env, "plan"),
        atom(env, "elapsed_ms"), atom(env, "parse_ms"), atom(env, "plan_ms"), atom(env, "execute_ms")
    };
    Term values[] = {
        columns, rows, rx_text(env, ns), rx_text(env, type), rx_text(env, stats), rx_text(env, notes),
        bookmark ? rx_text(env, bookmark) : atom(env, "nil"), plan ? rx_text(env, plan) : atom(env, "nil"),
        enif_make_double(env, relate_result_elapsed_ms(result)), enif_make_double(env, relate_result_parse_ms(result)),
        enif_make_double(env, relate_result_plan_ms(result)), enif_make_double(env, relate_result_execute_ms(result))
    };
    Term fields;
    if (!enif_make_map_from_arrays(env, keys, values, sizeof(keys) / sizeof(keys[0]), &fields))
        return decode_error(env, "could not construct result metadata");
    return tagged(env, "ok", fields);
}

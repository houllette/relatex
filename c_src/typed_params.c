#include "params.h"

typedef enum {
    DATE, LOCAL_TIME, TIME, LOCAL_DATETIME, DATETIME, DURATION, POINT, VECTOR
} TypedKind;

static int field(ErlNifEnv *env, Term map, const char *name, Term *out) {
    return enif_get_map_value(env, map, atom(env, name), out);
}

static int signed_integer(ErlNifEnv *env, Term term, int64_t *out) {
    ErlNifSInt64 number;
    if (!enif_get_int64(env, term, &number)) return 0;
    *out = number;
    return 1;
}

static int int_fields(ErlNifEnv *env, Term map, const char *const names[],
                      int64_t values[], size_t count) {
    for (size_t i = 0; i < count; ++i) {
        Term term;
        if (!field(env, map, names[i], &term) || !signed_integer(env, term, &values[i])) return 0;
    }
    return 1;
}

static int temporal(Conversion *ctx, relate_params parent, const char *key,
                    TypedKind kind, Term map) {
    static const char *const date_fields[] = {"year", "month", "day"};
    static const char *const time_fields[] = {"hour", "minute", "second", "nanosecond"};
    ErlNifEnv *env = ctx->env;
    int64_t date[3], time[4], offset;
    char *err = NULL;
    relate_status status;
    int has_date = kind == DATE || kind == LOCAL_DATETIME || kind == DATETIME;
    if (has_date && !int_fields(env, map, date_fields, date, 3))
        return rx_param_refused(ctx, "expected signed 64-bit year, month and day");
    if (kind != DATE && !int_fields(env, map, time_fields, time, 4))
        return rx_param_refused(ctx, "expected signed 64-bit hour, minute, second and nanosecond");

    if (kind == DATE) {
        status = relate_params_put_date(parent, key, date[0], date[1], date[2], &err);
    } else if (kind == LOCAL_TIME) {
        status = relate_params_put_local_time(parent, key, time[0], time[1], time[2], time[3], &err);
    } else if (kind == LOCAL_DATETIME) {
        status = relate_params_put_local_datetime(parent, key, date[0], date[1], date[2],
                                                  time[0], time[1], time[2], time[3], &err);
    } else {
        Term offset_term, zone_term;
        if (!field(env, map, "offset_seconds", &offset_term) || !signed_integer(env, offset_term, &offset) ||
            !field(env, map, "zone", &zone_term))
            return rx_param_refused(ctx, "expected signed 64-bit offset_seconds and a zone binary");
        char *zone = rx_copy_cstring(env, zone_term, 4096);
        if (!zone) return rx_param_refused(ctx, "zone must be a binary of at most 4096 bytes without NUL");
        /* The walker uses an empty binary for an offset-only value; the builder uses NULL. */
        const char *region = zone[0] ? zone : NULL;
        if (kind == TIME)
            status = relate_params_put_time(parent, key, time[0], time[1], time[2], time[3], offset, region, &err);
        else
            status = relate_params_put_datetime(parent, key, date[0], date[1], date[2],
                                                time[0], time[1], time[2], time[3], offset, region, &err);
        enif_free(zone);
    }
    return rx_check_put(ctx, status, &err);
}

static int duration(Conversion *ctx, relate_params parent, const char *key, Term map) {
    static const char *const names[] = {"months", "days", "seconds", "nanoseconds"};
    int64_t n[4];
    if (!int_fields(ctx->env, map, names, n, 4))
        return rx_param_refused(ctx, "expected signed 64-bit months, days, seconds and nanoseconds");
    char *err = NULL;
    relate_status status = relate_params_put_duration(parent, key, n[0], n[1], n[2], n[3], &err);
    return rx_check_put(ctx, status, &err);
}

static int point(Conversion *ctx, relate_params parent, const char *key, Term map) {
    ErlNifEnv *env = ctx->env;
    Term srid_term, coords, head;
    int64_t srid;
    if (!field(env, map, "srid", &srid_term) || !signed_integer(env, srid_term, &srid) ||
        srid < INT32_MIN || srid > INT32_MAX || !field(env, map, "coordinates", &coords))
        return rx_param_refused(ctx, "expected a signed 32-bit point srid and coordinates");
    double xyz[3];
    unsigned dim = 0;
    while (dim < 3 && enif_get_list_cell(env, coords, &head, &coords)) {
        if (!rx_get_float(env, head, &xyz[dim++]))
            return rx_param_refused(ctx, "expected floating point coordinates");
    }
    if (dim < 2 || !enif_is_empty_list(env, coords))
        return rx_param_refused(ctx, "expected a proper list of two or three point coordinates");
    char *err = NULL;
    relate_status status = relate_params_put_point(parent, key, (int32_t)srid, xyz[0], xyz[1],
                                               dim == 3 ? &xyz[2] : NULL, &err);
    return rx_check_put(ctx, status, &err);
}

int rx_integer_vector_dtype(const char *dtype) {
    return !strcmp(dtype, "INTEGER8") || !strcmp(dtype, "INTEGER16") ||
           !strcmp(dtype, "INTEGER32") || !strcmp(dtype, "INTEGER");
}

static int vector(Conversion *ctx, relate_params parent, const char *key, Term map) {
    ErlNifEnv *env = ctx->env;
    Term dtype_term, coords;
    unsigned dim;
    if (!field(env, map, "dtype", &dtype_term) || !field(env, map, "coordinates", &coords) ||
        !enif_get_list_length(env, coords, &dim))
        return rx_param_refused(ctx, "expected a binary vector dtype and a proper list of coordinates");

    /* v1.5.0 bounds each builder to 16 MiB; bound the staging buffer before allocating it. */
    if (dim > (16u * 1024 * 1024) / sizeof(int64_t))
        return rx_param_refused(ctx, "vector coordinates exceed the 16 MiB parameter budget");
    char *dtype = rx_copy_cstring(env, dtype_term, 4096);
    if (!dtype) return rx_param_refused(ctx, "vector dtype must be a binary of at most 4096 bytes without NUL");

    int integer = rx_integer_vector_dtype(dtype);
    size_t stride = integer ? sizeof(int64_t) : sizeof(double);
    void *buffer = dim ? enif_alloc(dim * stride) : NULL;
    if (dim && !buffer) {
        enif_free(dtype);
        return rx_param_refused(ctx, "could not allocate vector coordinates");
    }
    int ok = 1;
    for (unsigned i = 0; i < dim; ++i) {
        Term item;
        enif_get_list_cell(env, coords, &item, &coords); /* validated length above */
        if (integer ? !signed_integer(env, item, &((int64_t *)buffer)[i])
                    : !rx_get_float(env, item, &((double *)buffer)[i])) {
            ok = rx_param_refused(ctx, integer ? "expected signed 64-bit vector coordinates"
                                               : "expected floating point vector coordinates");
            break;
        }
    }
    if (ok) {
        char *err = NULL;
        relate_status status = integer ? relate_params_put_vector_int(parent, key, dtype, buffer, dim, &err)
                                       : relate_params_put_vector_float(parent, key, dtype, buffer, dim, &err);
        ok = rx_check_put(ctx, status, &err);
    }
    if (buffer) enif_free(buffer);
    enif_free(dtype);
    return ok;
}

int rx_bind_typed(Conversion *ctx, relate_params parent, const char *key, Term value) {
    static const struct { const char *tag; TypedKind kind; size_t fields; } types[] = {
        {"date", DATE, 3}, {"local_time", LOCAL_TIME, 4}, {"time", TIME, 6},
        {"local_datetime", LOCAL_DATETIME, 7}, {"datetime", DATETIME, 9},
        {"duration", DURATION, 4}, {"point", POINT, 2}, {"vector", VECTOR, 2}
    };
    const Term *pair;
    int arity;
    size_t fields;
    if (enif_get_tuple(ctx->env, value, &arity, &pair) && arity == 2 &&
        enif_get_map_size(ctx->env, pair[1], &fields)) {
        for (size_t i = 0; i < sizeof(types) / sizeof(types[0]); ++i) {
            if (!enif_is_identical(pair[0], atom(ctx->env, types[i].tag))) continue;
            if (fields != types[i].fields)
                return rx_param_refused(ctx, "tagged parameter has missing or unexpected fields");
            switch (types[i].kind) {
                case DURATION: return duration(ctx, parent, key, pair[1]);
                case POINT: return point(ctx, parent, key, pair[1]);
                case VECTOR: return vector(ctx, parent, key, pair[1]);
                default: return temporal(ctx, parent, key, types[i].kind, pair[1]);
            }
        }
    }
    return rx_param_refused(ctx, "unsupported tagged parameter");
}

#include "params.h"
#include <math.h>

int rx_param_refused(Conversion *ctx, const char *reason) {
    ctx->error = rx_binding_error(ctx->env, reason);
    return 0;
}

int rx_check_put(Conversion *ctx, relate_status status, char **error) {
    if (status == RELATE_OK) return 1;
    ctx->error = rx_abi_error(ctx->env, error);
    return 0;
}

static int bind_value(Conversion *ctx, relate_params parent, const char *key, Term value, unsigned depth);

static int bind_map(Conversion *ctx, relate_params parent, Term map, unsigned depth) {
    ErlNifMapIterator iter;
    if (!enif_map_iterator_create(ctx->env, map, &iter, ERL_NIF_MAP_ITERATOR_FIRST))
        return rx_param_refused(ctx, "parameters must be a map with binary keys");
    Term name, value;
    int ok = 1;
    while (enif_map_iterator_get_pair(ctx->env, &iter, &name, &value)) {
        char *key = rx_copy_cstring(ctx->env, name, 4096);
        if (!key) {
            ok = rx_param_refused(ctx, "parameter names must be UTF-8 binaries of at most 4096 bytes without NUL");
            break;
        }
        ok = bind_value(ctx, parent, key, value, depth);
        enif_free(key);
        if (!ok) break;
        enif_map_iterator_next(ctx->env, &iter);
    }
    enif_map_iterator_destroy(ctx->env, &iter);
    return ok;
}

static int bind_list(Conversion *ctx, relate_params parent, Term list, unsigned depth) {
    Term item, tail = list;
    while (enif_get_list_cell(ctx->env, tail, &item, &tail)) {
        if (!bind_value(ctx, parent, NULL, item, depth)) return 0;
    }
    return enif_is_empty_list(ctx->env, tail) || rx_param_refused(ctx, "expected a proper list");
}

int rx_get_float(ErlNifEnv *env, Term value, double *out) {
    const Term *tuple;
    int arity;
    if (enif_get_double(env, value, out)) return 1;
    if (!enif_get_tuple(env, value, &arity, &tuple) || arity != 2 ||
        !enif_is_identical(tuple[0], atom(env, "float"))) return 0;
    if (enif_is_identical(tuple[1], atom(env, "nan"))) *out = NAN;
    else if (enif_is_identical(tuple[1], atom(env, "infinity"))) *out = INFINITY;
    else if (enif_is_identical(tuple[1], atom(env, "negative_infinity"))) *out = -INFINITY;
    else return 0;
    return 1;
}

static int bind_value(Conversion *ctx, relate_params parent, const char *key, Term value, unsigned depth) {
    ErlNifEnv *env = ctx->env;
    char *err = NULL;
    ErlNifBinary binary;
    ErlNifSInt64 integer;
    double real;
    relate_status status;
    if (enif_is_identical(value, atom(env, "nil")))
        status = relate_params_put_null(parent, key, &err);
    else if (enif_is_identical(value, atom(env, "true")) || enif_is_identical(value, atom(env, "false")))
        status = relate_params_put_bool(parent, key, enif_is_identical(value, atom(env, "true")), &err);
    else if (enif_get_int64(env, value, &integer))
        status = relate_params_put_int(parent, key, integer, &err);
    else if (rx_get_float(env, value, &real))
        status = relate_params_put_float(parent, key, real, &err);
    else if (enif_inspect_binary(env, value, &binary))
        status = relate_params_put_string(parent, key, (const char *)binary.data, binary.size, &err);
    else if (enif_is_list(env, value) || enif_is_map(env, value)) {
        if (depth >= RX_MAX_DEPTH) return rx_param_refused(ctx, "parameter nesting exceeds 64 levels");
        int is_map = enif_is_map(env, value);
        relate_params child = NULL;
        status = is_map ? relate_params_put_map(parent, key, &child, &err)
                        : relate_params_put_list(parent, key, &child, &err);
        if (!rx_check_put(ctx, status, &err)) return 0;
        return is_map ? bind_map(ctx, child, value, depth + 1)
                      : bind_list(ctx, child, value, depth + 1);
    } else if (enif_is_tuple(env, value)) {
        return rx_bind_typed(ctx, parent, key, value);
    } else {
        return rx_param_refused(ctx, "unsupported parameter value (integers must fit signed 64 bits)");
    }
    return rx_check_put(ctx, status, &err);
}

int rx_bind_params(Conversion *ctx, relate_params root, Term map) {
    return bind_map(ctx, root, map, 0);
}

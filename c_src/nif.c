#include "handles.h"

Term rx_bytes(ErlNifEnv *env, const char *ptr, size_t size) {
    Term out;
    unsigned char *dest = enif_make_new_binary(env, size, &out);
    if (size) {
        if (!dest) return enif_raise_exception(env, atom(env, "enomem"));
        memcpy(dest, ptr, size);
    }
    return out;
}

Term rx_text(ErlNifEnv *env, const char *ptr) {
    return rx_bytes(env, ptr, strlen(ptr));
}

Term rx_binding_error(ErlNifEnv *env, const char *message) {
    return tagged(env, "error", tagged(env, "binding", rx_text(env, message)));
}

Term rx_abi_error(ErlNifEnv *env, char **error) {
    if (!*error) return rx_binding_error(env, "C ABI call failed without an error description");
    Term out = tagged(env, "error", rx_text(env, *error));
    relate_free_string(*error);
    *error = NULL;
    return out;
}

char *rx_copy_cstring(ErlNifEnv *env, Term term, size_t maximum) {
    ErlNifBinary b;
    if (!enif_inspect_binary(env, term, &b) || b.size > maximum || b.size == SIZE_MAX ||
        (b.size && memchr(b.data, 0, b.size))) return NULL;
    char *s = enif_alloc(b.size + 1);
    if (!s) return NULL;
    if (b.size) memcpy(s, b.data, b.size);
    s[b.size] = '\0';
    return s;
}

static const char timeout_error[] = "statement timeout must be an unsigned 64-bit integer";
static const char namespace_error[] = "namespace must be a binary without NUL";

/* A session holds its own lock from publication in the root's child list
 * through connect. Root close acquires that lock before freeing the shared
 * database, so normal connections and checkpoints never need to serialize
 * through the root's default connection. */
static Term open_handle(ErlNifEnv *env, Store *root, char *uri, int read_only,
                        Term namespace_term, ErlNifUInt64 timeout) {
    char *name = NULL;
    if (!enif_is_identical(namespace_term, atom(env, "nil"))) {
        name = rx_copy_cstring(env, namespace_term, SIZE_MAX);
        if (!name) {
            if (uri) enif_free(uri);
            return rx_binding_error(env, namespace_error);
        }
    }
    if (uri) rx_retire_orphan(env, uri);
    Handle *handle = rx_new_handle(env, uri, root);
    if (!handle) {
        if (uri) enif_free(uri);
        if (name) enif_free(name);
        return rx_binding_error(env, "could not allocate Relatex handle");
    }
    char *error = NULL;
    Store *store = handle->store;
    Term reply;
    enif_mutex_lock(store->lock);
    if (!rx_monitor_handle(env, handle)) {
        reply = rx_binding_error(env, "Relatex database is closing or owner could not be monitored");
        rx_close_store(store);
    } else if ((!root && (read_only ? relate_database_open_read_only : relate_database_open)(
            uri, &store->db, &error) != RELATE_OK) ||
        relate_connect_namespace(rx_database(store), name, &store->conn, &error) != RELATE_OK ||
        relate_conn_set_statement_timeout(store->conn, timeout, &error) != RELATE_OK) {
        reply = rx_abi_error(env, &error);
        rx_close_store(store);
    } else {
        reply = tagged(env, "ok", enif_make_resource(env, handle));
    }
    enif_mutex_unlock(store->lock);
    enif_release_resource(handle);
    if (name) enif_free(name);
    return reply;
}

static Term open_db(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    ErlNifUInt64 timeout;
    if (!enif_get_uint64(env, argv[1], &timeout))
        return rx_binding_error(env, timeout_error);
    int read_only = enif_is_identical(argv[2], atom(env, "true"));
    if (!read_only && !enif_is_identical(argv[2], atom(env, "false")))
        return rx_binding_error(env, "read_only must be true or false");
    char *uri = rx_copy_cstring(env, argv[0], SIZE_MAX);
    if (!uri) return rx_binding_error(env, "database URI must be a binary without NUL");
    return open_handle(env, NULL, uri, read_only, argv[3], timeout);
}

static Term connect_session(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    Conversion ctx = {.env = env};
    Store *root = rx_get_store(&ctx, argv[0]);
    if (!root) return ctx.error;
    if (root->root) return rx_binding_error(env, "sessions must be opened on a database owner");
    ErlNifUInt64 timeout;
    if (!enif_get_uint64(env, argv[2], &timeout)) return rx_binding_error(env, timeout_error);
    return open_handle(env, root, NULL, 0, argv[1], timeout);
}

static Term query(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    Conversion ctx = {.env = env};
    Store *store = rx_lock_store(&ctx, argv[0]);
    if (!store) return ctx.error;
    char *cypher = rx_copy_cstring(env, argv[1], SIZE_MAX);
    char *error = NULL;
    relate_params params = relate_params_new();
    relate_query_result result = NULL;
    Term reply;
    if (!cypher) reply = rx_binding_error(env, "Cypher statement must be a binary without NUL");
    else if (!params) reply = rx_binding_error(env, "could not allocate parameters");
    else if (!rx_bind_params(&ctx, params, argv[2])) reply = ctx.error;
    else if (relate_query_params(store->conn, cypher, params, &result, &error) != RELATE_OK)
        reply = rx_abi_error(env, &error);
    else reply = rx_read_result(&ctx, result);
    relate_destroy_result(result);
    relate_params_free(params);
    if (cypher) enif_free(cypher);
    enif_mutex_unlock(store->lock);
    return reply;
}

static Term close_db(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    Conversion ctx = {.env = env};
    Store *store = rx_get_store(&ctx, argv[0]);
    if (!store) return ctx.error;
    /* Close is idempotent, including a session revoked by its root. */
    enif_mutex_lock(store->lock);
    relate_status status = rx_close_store(store);
    enif_mutex_unlock(store->lock);
    return status == RELATE_OK ? atom(env, "ok") : rx_binding_error(env, "failed to close Relate database");
}

static Term checkpoint(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    Conversion ctx = {.env = env};
    Store *store = rx_lock_store(&ctx, argv[0]);
    if (!store) return ctx.error;
    char *error = NULL;
    relate_status status = relate_checkpoint(rx_database(store), &error);
    enif_mutex_unlock(store->lock);
    return status == RELATE_OK ? atom(env, "ok") : rx_abi_error(env, &error);
}

static Term set_namespace(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    Conversion ctx = {.env = env};
    Store *store = rx_lock_store(&ctx, argv[0]);
    if (!store) return ctx.error;
    char *name = rx_copy_cstring(env, argv[1], SIZE_MAX);
    if (!name) {
        enif_mutex_unlock(store->lock);
        return rx_binding_error(env, namespace_error);
    }
    char *error = NULL;
    relate_status status = relate_conn_set_namespace(store->conn, name, &error);
    enif_free(name);
    enif_mutex_unlock(store->lock);
    return status == RELATE_OK ? atom(env, "ok") : rx_abi_error(env, &error);
}

static Term set_timeout(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    ErlNifUInt64 timeout;
    if (!enif_get_uint64(env, argv[1], &timeout))
        return rx_binding_error(env, timeout_error);
    Conversion ctx = {.env = env};
    Store *store = rx_lock_store(&ctx, argv[0]);
    if (!store) return ctx.error;
    char *error = NULL;
    relate_status status = relate_conn_set_statement_timeout(store->conn, timeout, &error);
    enif_mutex_unlock(store->lock);
    return status == RELATE_OK ? atom(env, "ok") : rx_abi_error(env, &error);
}

static Term transaction_call(ErlNifEnv *env, Term term,
                             relate_status (*operation)(relate_connection, char **)) {
    Conversion ctx = {.env = env};
    Store *store = rx_lock_store(&ctx, term);
    if (!store) return ctx.error;
    char *error = NULL;
    relate_status status = operation(store->conn, &error);
    enif_mutex_unlock(store->lock);
    return status == RELATE_OK ? atom(env, "ok") : rx_abi_error(env, &error);
}

static Term begin_tx(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    return transaction_call(env, argv[0], relate_conn_begin);
}

static Term rollback_tx(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    return transaction_call(env, argv[0], relate_conn_rollback);
}

static Term commit_tx(ErlNifEnv *env, int argc, const Term argv[]) {
    (void)argc;
    Conversion ctx = {.env = env};
    Store *store = rx_lock_store(&ctx, argv[0]);
    if (!store) return ctx.error;
    char *bookmark = NULL, *error = NULL;
    relate_status status = relate_conn_commit(store->conn, &bookmark, &error);
    enif_mutex_unlock(store->lock);
    if (status != RELATE_OK) return rx_abi_error(env, &error);
    Term reply = tagged(env, "ok", bookmark ? rx_text(env, bookmark) : atom(env, "nil"));
    relate_free_string(bookmark);
    return reply;
}

static ErlNifFunc functions[] = {
    {"open", 4, open_db, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"connect", 3, connect_session, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"checkpoint", 1, checkpoint, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"set_namespace", 2, set_namespace, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"set_statement_timeout", 2, set_timeout, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"close", 1, close_db, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"query", 3, query, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"begin_tx", 1, begin_tx, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"commit_tx", 1, commit_tx, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"rollback_tx", 1, rollback_tx, ERL_NIF_DIRTY_JOB_IO_BOUND},
};

ERL_NIF_INIT(Elixir.Relatex.Native, functions, rx_load_handles, NULL, NULL, rx_unload_handles)

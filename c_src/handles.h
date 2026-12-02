#ifndef RELATEX_HANDLES_H
#define RELATEX_HANDLES_H
#include "relatex.h"
#include <stdatomic.h>

typedef struct Runtime Runtime;
typedef struct Store {
    ErlNifMutex *lock;
    relate_database db; /* owned by the root only */
    relate_connection conn;
    /* Lifecycle fields below are managed by handles.c. */
    Runtime *runtime;
    char *uri;
    ErlNifPid owner;
    size_t refs;
    int registered, queued;
    atomic_bool closing;
    /* root is NULL on the database's default connection. Each attached
     * session retains its root and has its own connection lock. */
    struct Store *root, *children, *next_active, *next_pending;
} Store;

typedef struct { Store *store; } Handle;

/* The caller holds this connection's lock and it is registered with the
 * root. Root close disconnects each registered child before freeing db. */
static inline relate_database rx_database(Store *store) {
    return store->root ? store->root->db : store->db;
}

int rx_load_handles(ErlNifEnv *env, void **data, Term info);
void rx_unload_handles(ErlNifEnv *env, void *data);
Handle *rx_new_handle(ErlNifEnv *env, char *uri, Store *root);
int rx_monitor_handle(ErlNifEnv *env, Handle *handle);
void rx_retire_orphan(ErlNifEnv *env, const char *uri);
Store *rx_get_store(Conversion *ctx, Term term);
Store *rx_lock_store(Conversion *ctx, Term term);
relate_status rx_close_store(Store *store);
#endif

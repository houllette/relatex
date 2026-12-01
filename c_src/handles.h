#ifndef RELATEX_HANDLES_H
#define RELATEX_HANDLES_H
#include "relatex.h"

typedef struct Runtime Runtime;
typedef struct Store {
    ErlNifMutex *lock;
    relate_database db;
    relate_connection conn;
    /* Lifecycle fields below are managed by handles.c. */
    Runtime *runtime;
    char *uri;
    ErlNifPid owner;
    size_t refs;
    int registered, queued;
    struct Store *next_active, *next_pending;
} Store;

typedef struct { Store *store; } Handle;

int rx_load_handles(ErlNifEnv *env, void **data, Term info);
void rx_unload_handles(ErlNifEnv *env, void *data);
Handle *rx_new_handle(ErlNifEnv *env, char *uri);
int rx_monitor_handle(ErlNifEnv *env, Handle *handle);
void rx_retire_orphan(ErlNifEnv *env, const char *uri);
Store *rx_lock_store(Conversion *ctx, Term term);
relate_status rx_close_store(Store *store);
#endif

#include "handles.h"

/* A store's native lifetime can outlast its BEAM resource while a reaper
 * finishes disk I/O. References are held by the resource, the open-store
 * index, a pending cleanup, and an opener reclaiming an orphan. The runtime
 * lock protects these references and lists; each store's lock protects its
 * two Relate handles. Never wait for a store lock while holding the index. */
struct Runtime {
    ErlNifResourceType *type;
    ErlNifMutex *lock;
    ErlNifCond *ready;
    ErlNifTid worker;
    Store *active, *pending;
    int stopping;
};

static void release(Store *store) {
    Runtime *rt = store->runtime;
    enif_mutex_lock(rt->lock);
    size_t remaining = --store->refs;
    enif_mutex_unlock(rt->lock);
    if (remaining == 0) {
        enif_mutex_destroy(store->lock);
        enif_free(store->uri);
        enif_free(store);
    }
}

/* The caller holds store->lock and a reference. Keep the entry indexed
 * until close returns and Relate releases its filesystem lock. */
relate_status rx_close_store(Store *store) {
    relate_status cs = store->conn ? relate_disconnect(store->conn) : RELATE_OK;
    relate_status ds = store->db ? relate_database_close(store->db) : RELATE_OK;
    store->conn = NULL;
    store->db = NULL;
    Runtime *rt = store->runtime;
    enif_mutex_lock(rt->lock);
    if (store->registered) {
        Store **entry = &rt->active;
        while (*entry != store) entry = &(*entry)->next_active;
        *entry = store->next_active;
        store->registered = 0;
        --store->refs; /* the caller's reference still protects the store */
    }
    enif_mutex_unlock(rt->lock);
    return cs == RELATE_OK && ds == RELATE_OK ? RELATE_OK : RELATE_ERROR;
}

static void retire(Store *store) {
    enif_mutex_lock(store->lock);
    rx_close_store(store);
    enif_mutex_unlock(store->lock);
    release(store);
}

/* A restarted OTP owner can get its :DOWN before the GC or monitor callback
 * has closed the previous connection. Retire only a dead owner or an already
 * abandoned resource for this exact URI. A competing live opener still gets
 * the native store lock error. */
void rx_retire_orphan(ErlNifEnv *env, const char *uri) {
    if (!*uri || strcmp(uri, ":memory:") == 0) return;
    Runtime *rt = enif_priv_data(env);
    for (;;) {
        enif_mutex_lock(rt->lock);
        Store *prior = rt->active;
        while (prior) {
            if (strcmp(prior->uri, uri) == 0 &&
                (prior->queued || !enif_is_process_alive(env, &prior->owner))) break;
            prior = prior->next_active;
        }
        if (prior) ++prior->refs;
        enif_mutex_unlock(rt->lock);
        if (!prior) return;
        retire(prior);
    }
}

/* Both GC and owner death can occur on ordinary BEAM schedulers. Give the
 * worker an independent reference. Repeated notifications are idempotent. */
static void abandon(Store *store) {
    Runtime *rt = store->runtime;
    enif_mutex_lock(rt->lock);
    if (store->registered && !store->queued) {
        store->queued = 1;
        ++store->refs;
        store->next_pending = rt->pending;
        rt->pending = store;
        enif_cond_signal(rt->ready);
    }
    enif_mutex_unlock(rt->lock);
}

static void destroy_handle(ErlNifEnv *env, void *obj) {
    (void)env;
    Store *store = ((Handle *)obj)->store;
    if (store) {
        abandon(store);
        release(store);
    }
}

static void owner_down(ErlNifEnv *env, void *obj, ErlNifPid *pid, ErlNifMonitor *monitor) {
    (void)env; (void)pid; (void)monitor;
    abandon(((Handle *)obj)->store);
}

static void *reap(void *arg) {
    Runtime *rt = arg;
    enif_mutex_lock(rt->lock);
    for (;;) {
        while (!rt->pending && !rt->stopping) enif_cond_wait(rt->ready, rt->lock);
        Store *store = rt->pending;
        if (!store) break;
        rt->pending = store->next_pending;
        enif_mutex_unlock(rt->lock);
        retire(store);
        enif_mutex_lock(rt->lock);
    }
    enif_mutex_unlock(rt->lock);
    return NULL;
}

int rx_load_handles(ErlNifEnv *env, void **data, Term info) {
    (void)info;
    if (relate_abi_version() != 2) return -1;
    Runtime *rt = enif_alloc(sizeof(*rt));
    if (!rt) return -1;
    memset(rt, 0, sizeof(*rt));
    ErlNifResourceTypeInit type = {.dtor = destroy_handle, .down = owner_down};
    rt->type = enif_open_resource_type_x(env, "relatex_store", &type, ERL_NIF_RT_CREATE, NULL);
    rt->lock = enif_mutex_create("relatex_store_index");
    rt->ready = enif_cond_create("relatex_reaper_ready");
    if (!rt->type || !rt->lock || !rt->ready ||
        enif_thread_create("relatex_reaper", &rt->worker, reap, rt, NULL) != 0) {
        if (rt->lock) enif_mutex_destroy(rt->lock);
        if (rt->ready) enif_cond_destroy(rt->ready);
        enif_free(rt);
        return -1;
    }
    *data = rt;
    return 0;
}

void rx_unload_handles(ErlNifEnv *env, void *data) {
    (void)env;
    Runtime *rt = data;
    enif_mutex_lock(rt->lock);
    rt->stopping = 1;
    enif_cond_signal(rt->ready);
    enif_mutex_unlock(rt->lock);
    enif_thread_join(rt->worker, NULL);
    enif_mutex_destroy(rt->lock);
    enif_cond_destroy(rt->ready);
    enif_free(rt);
}

Handle *rx_new_handle(ErlNifEnv *env, char *uri) {
    Runtime *rt = enif_priv_data(env);
    Handle *h = enif_alloc_resource(rt->type, sizeof(*h));
    if (!h) return NULL;
    h->store = NULL;
    Store *store = enif_alloc(sizeof(*store));
    if (store) {
        memset(store, 0, sizeof(*store));
        store->lock = enif_mutex_create("relatex_store");
        if (store->lock) {
            store->runtime = rt;
            store->uri = uri;
            store->refs = 1;
            enif_self(env, &store->owner);
            h->store = store;
            return h;
        }
        enif_free(store);
    }
    enif_release_resource(h);
    return NULL;
}

/* Publish before calling Relate so a crash during native open is covered. */
int rx_monitor_handle(ErlNifEnv *env, Handle *h) {
    Store *store = h->store;
    Runtime *rt = store->runtime;
    enif_mutex_lock(rt->lock);
    store->next_active = rt->active;
    rt->active = store;
    ++store->refs;
    store->registered = 1;
    enif_mutex_unlock(rt->lock);
    ErlNifMonitor monitor;
    return enif_monitor_process(env, h, &store->owner, &monitor) == 0;
}

Store *rx_lock_store(Conversion *ctx, Term term) {
    Runtime *rt = enif_priv_data(ctx->env);
    Handle *h;
    if (!enif_get_resource(ctx->env, term, rt->type, (void **)&h)) {
        ctx->error = rx_binding_error(ctx->env, "invalid Relatex handle");
        return NULL;
    }
    Store *store = h->store;
    /* The OTP owner serializes commands. Unexpected concurrent direct NIF
     * calls cannot consume the dirty pool waiting for the same connection. */
    if (enif_mutex_trylock(store->lock) != 0) {
        ctx->error = rx_binding_error(ctx->env, "Relatex handle is busy");
        return NULL;
    }
    if (!store->conn) {
        enif_mutex_unlock(store->lock);
        ctx->error = rx_binding_error(ctx->env, "Relatex handle is closed");
        return NULL;
    }
    return store;
}

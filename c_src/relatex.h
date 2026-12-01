#ifndef RELATEX_H
#define RELATEX_H

#include <erl_nif.h>
#include <relate.h>
#include <stdint.h>
#include <string.h>

typedef ERL_NIF_TERM Term;

/* Bound the recursive walk on the dirty scheduler's C stack. */
#define RX_MAX_DEPTH 64
typedef struct {
    ErlNifEnv *env;
    Term error;
    int system_namespace;
} Conversion;

static inline Term atom(ErlNifEnv *env, const char *literal) {
    return enif_make_atom(env, literal);
}

static inline Term tagged(ErlNifEnv *env, const char *literal, Term value) {
    return enif_make_tuple2(env, atom(env, literal), value);
}

Term rx_bytes(ErlNifEnv *env, const char *ptr, size_t size);
Term rx_text(ErlNifEnv *env, const char *ptr);
Term rx_binding_error(ErlNifEnv *env, const char *message);
Term rx_abi_error(ErlNifEnv *env, char **error);
char *rx_copy_cstring(ErlNifEnv *env, Term term, size_t maximum);
int rx_integer_vector_dtype(const char *dtype);
int rx_bind_params(Conversion *ctx, relate_params root, Term map);
Term rx_read_result(Conversion *ctx, relate_query_result result);

#endif

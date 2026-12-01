#ifndef RELATEX_PARAMS_H
#define RELATEX_PARAMS_H

#include "relatex.h"

int rx_param_refused(Conversion *ctx, const char *reason);
int rx_check_put(Conversion *ctx, relate_status status, char **error);
int rx_get_float(ErlNifEnv *env, Term value, double *out);
int rx_bind_typed(Conversion *ctx, relate_params parent, const char *key, Term value);

#endif

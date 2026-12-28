// Runs the real Filler on a worker thread inside a test Electron app, which may read its own accessibility tree.
#include <node_api.h>
#include <stdlib.h>
#include <string.h>
char *passrat_fill(const char *site, const char *pw, const char *mark);
typedef struct { napi_async_work w; napi_deferred d; char site[256], pw[256], mark[256]; char *r; } Job;
static void run(napi_env e, void *p) { Job *j = p; j->r = passrat_fill(j->site, j->pw, j->mark); }
static void done(napi_env e, napi_status s, void *p) {
  Job *j = p; napi_value v; napi_create_string_utf8(e, j->r, NAPI_AUTO_LENGTH, &v);
  napi_resolve_deferred(e, j->d, v); napi_delete_async_work(e, j->w); free(j->r); free(j);
}
static napi_value fill(napi_env e, napi_callback_info i) {
  size_t n = 3; napi_value a[3], pr, nm; Job *j = calloc(1, sizeof *j);
  napi_get_cb_info(e, i, &n, a, NULL, NULL);
  napi_get_value_string_utf8(e, a[0], j->site, 256, NULL); napi_get_value_string_utf8(e, a[1], j->pw, 256, NULL); napi_get_value_string_utf8(e, a[2], j->mark, 256, NULL);
  napi_create_promise(e, &j->d, &pr); napi_create_string_utf8(e, "fill", NAPI_AUTO_LENGTH, &nm);
  napi_create_async_work(e, NULL, nm, run, done, j, &j->w); napi_queue_async_work(e, j->w); return pr;
}
NAPI_MODULE_INIT() { napi_value f; napi_create_function(env, "fill", NAPI_AUTO_LENGTH, fill, NULL, &f); napi_set_named_property(env, exports, "fill", f); return exports; }

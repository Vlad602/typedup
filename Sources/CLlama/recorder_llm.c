#include "recorder_llm.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "llama.h"

struct RecorderLLM {
    struct llama_model *model;
    struct llama_context *ctx;
    const struct llama_vocab *vocab;
    int n_ctx;
    // Tokens the context holds now, in order: the next prompt reuses the shared prefix.
    llama_token *cache;
    int cached;
    llama_token_data *candidates;   // one per vocabulary entry, for the grammar's slow path
    int n_vocab;
};

static void quiet_log(enum ggml_log_level level, const char *text, void *user) {
    (void)level; (void)text; (void)user;   // the app logs through os.Logger; llama.cpp stays silent
}

RecorderLLM *recorder_llm_load(const char *model_path, int n_ctx) {
    static int backend_ready = 0;
    if (!backend_ready) {
        llama_log_set(quiet_log, NULL);
        llama_backend_init();
        backend_ready = 1;
    }
    struct llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = -1;   // all layers on the GPU
    struct llama_model *model = llama_model_load_from_file(model_path, mp);
    if (!model) return NULL;

    struct llama_context_params cp = llama_context_default_params();
    cp.n_ctx = (uint32_t)n_ctx;
    cp.n_batch = (uint32_t)n_ctx;
    cp.no_perf = true;
    struct llama_context *ctx = llama_init_from_model(model, cp);
    if (!ctx) { llama_model_free(model); return NULL; }

    RecorderLLM *llm = calloc(1, sizeof(RecorderLLM));
    llm->model = model;
    llm->ctx = ctx;
    llm->vocab = llama_model_get_vocab(model);
    llm->n_ctx = (int)llama_n_ctx(ctx);
    llm->cache = malloc(sizeof(llama_token) * (size_t)llm->n_ctx);
    llm->cached = 0;
    llm->n_vocab = llama_vocab_n_tokens(llm->vocab);
    llm->candidates = malloc(sizeof(llama_token_data) * (size_t)llm->n_vocab);
    return llm;
}

void recorder_llm_free(RecorderLLM *llm) {
    if (!llm) return;
    llama_free(llm->ctx);
    llama_model_free(llm->model);
    free(llm->cache);
    free(llm->candidates);
    free(llm);
}

// Feeds `n` tokens to the context and records them in the cache.
static int feed(RecorderLLM *llm, llama_token *tokens, int n) {
    int batch = (int)llama_n_batch(llm->ctx);
    for (int i = 0; i < n; i += batch) {
        int k = n - i < batch ? n - i : batch;
        if (llama_decode(llm->ctx, llama_batch_get_one(tokens + i, k)) != 0) return -1;
        memcpy(llm->cache + llm->cached, tokens + i, sizeof(llama_token) * (size_t)k);
        llm->cached += k;
    }
    return 0;
}

// Greedy choice under the grammar, the way llama.cpp's own sampler does it: take the best token,
// and only if the grammar rejects it, filter the whole vocabulary and take the best allowed one.
// Same answer as filtering first (the best allowed token is the same), without running the
// grammar over ~150k tokens at every step — that made a question take minutes instead of a second.
static llama_token next_token(RecorderLLM *llm, struct llama_sampler *grammar) {
    const float *logits = llama_get_logits_ith(llm->ctx, -1);
    if (!logits) return -1;
    llama_token best = 0;
    for (llama_token j = 1; j < llm->n_vocab; j++) if (logits[j] > logits[best]) best = j;
    if (!grammar) return best;

    llama_token_data one = { best, logits[best], 0 };
    llama_token_data_array single = { &one, 1, -1, false };
    llama_sampler_apply(grammar, &single);
    if (!isinf(one.logit)) return best;

    for (llama_token j = 0; j < llm->n_vocab; j++) {
        llm->candidates[j].id = j;
        llm->candidates[j].logit = logits[j];
        llm->candidates[j].p = 0;
    }
    llama_token_data_array all = { llm->candidates, (size_t)llm->n_vocab, -1, false };
    llama_sampler_apply(grammar, &all);
    llama_token pick = -1;
    float top = -INFINITY;
    for (size_t j = 0; j < all.size; j++) {
        if (all.data[j].logit > top) { top = all.data[j].logit; pick = all.data[j].id; }
    }
    return pick;
}

int recorder_llm_complete(RecorderLLM *llm, const char *prompt, const char *grammar, int max_tokens,
                          char *out, int out_cap) {
    if (!llm || !prompt || !out || out_cap < 1) return -1;
    out[0] = 0;
    int len = (int)strlen(prompt);
    llama_token *tokens = malloc(sizeof(llama_token) * (size_t)(len + 8));
    int n = llama_tokenize(llm->vocab, prompt, len, tokens, len + 8, true, true);
    if (n <= 0 || n + max_tokens > llm->n_ctx) { free(tokens); return -1; }

    // Keep the prefix shared with what the context already holds; at least one token is fed,
    // so the logits belong to this prompt.
    int keep = 0;
    while (keep < llm->cached && keep < n - 1 && llm->cache[keep] == tokens[keep]) keep++;
    llama_memory_seq_rm(llama_get_memory(llm->ctx), 0, keep, -1);
    llm->cached = keep;
    if (feed(llm, tokens + keep, n - keep) != 0) {
        llama_memory_clear(llama_get_memory(llm->ctx), true);
        llm->cached = 0;
        free(tokens);
        return -1;
    }
    free(tokens);

    struct llama_sampler *g = NULL;
    if (grammar) {
        g = llama_sampler_init_grammar(llm->vocab, grammar, "root");
        if (!g) return -1;
    }

    int written = 0;
    for (int i = 0; i < max_tokens; i++) {
        llama_token t = next_token(llm, g);
        if (t < 0) break;
        if (g) llama_sampler_accept(g, t);
        if (llama_vocab_is_eog(llm->vocab, t)) break;
        char piece[256];
        int m = llama_token_to_piece(llm->vocab, t, piece, (int)sizeof(piece), 0, false);
        if (m > 0) {
            int room = out_cap - 1 - written;
            int copy = m < room ? m : room;
            memcpy(out + written, piece, (size_t)copy);
            written += copy;
            out[written] = 0;
        }
        if (llm->cached >= llm->n_ctx) break;
        if (feed(llm, &t, 1) != 0) break;
    }
    if (g) llama_sampler_free(g);
    return written;
}

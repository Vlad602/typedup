#ifndef RECORDER_LLM_H
#define RECORDER_LLM_H

// A small C face for llama.cpp (Vendor/llama, Scripts/build-llama.sh), so Swift can ask a local
// language model short, closed questions without touching its API: load a model file, complete a
// prompt greedily with the answer held to a grammar, free. Nothing here reaches the network.
//
// Not thread-safe: one caller at a time per instance.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RecorderLLM RecorderLLM;

/// Loads a GGUF model with a context of `n_ctx` tokens, all layers on the GPU (Metal).
/// Returns NULL if the file cannot be loaded.
RecorderLLM *recorder_llm_load(const char *model_path, int n_ctx);
void recorder_llm_free(RecorderLLM *llm);

/// Completes `prompt` (special tokens such as <|im_start|> are parsed) with greedy sampling,
/// the output held to the GBNF `grammar` (root rule "root"; NULL = free text), at most
/// `max_tokens` tokens. Writes the answer, NUL-terminated, into `out` (cut at `out_cap` - 1 bytes).
/// The prompt prefix shared with the previous call is not computed again.
/// Returns the answer's length, or -1 on failure (prompt too long, decode error, bad grammar).
int recorder_llm_complete(RecorderLLM *llm, const char *prompt, const char *grammar, int max_tokens,
                          char *out, int out_cap);

#ifdef __cplusplus
}
#endif

#endif

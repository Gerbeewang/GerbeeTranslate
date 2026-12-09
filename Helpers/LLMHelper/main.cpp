// GerbeeTranslate LLM Runtime
// 独立 Helper 进程，通过 stdin/stdout 的 JSON-RPC 与主程序通信，不开放任何网络端口。
// 引擎：llama.cpp + Metal（Apple Silicon GPU）。进程退出即释放全部统一内存与 Metal 资源。
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <thread>
#include <string>
#include <vector>

#include "llama.h"
#include "ggml-backend.h"

namespace {

double now_ms() {
    using namespace std::chrono;
    return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

std::string json_escape(const std::string& s) {
    std::string o;
    o.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"':  o += "\\\""; break;
            case '\\': o += "\\\\"; break;
            case '\n': o += "\\n"; break;
            case '\r': o += "\\r"; break;
            case '\t': o += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    snprintf(buf, sizeof(buf), "\\u%04x", c);
                    o += buf;
                } else {
                    o += (char)c;
                }
        }
    }
    return o;
}

// 轻量扫描器：只解析主程序发来的固定结构
struct Scanner {
    const std::string& s;
    size_t i = 0;
    explicit Scanner(const std::string& str) : s(str) {}
    void ws() { while (i < s.size() && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r')) ++i; }
    bool lit(const char* t) {
        size_t n = strlen(t);
        if (s.compare(i, n, t) == 0) { i += n; return true; }
        return false;
    }
    bool str(std::string& out) {
        ws();
        if (i >= s.size() || s[i] != '"') return false;
        ++i;
        out.clear();
        while (i < s.size()) {
            char c = s[i++];
            if (c == '"') return true;
            if (c == '\\' && i < s.size()) {
                char e = s[i++];
                switch (e) {
                    case '"': out += '"'; break;
                    case '\\': out += '\\'; break;
                    case '/': out += '/'; break;
                    case 'n': out += '\n'; break;
                    case 'r': out += '\r'; break;
                    case 't': out += '\t'; break;
                    case 'b': out += '\b'; break;
                    case 'f': out += '\f'; break;
                    case 'u': {
                        if (i + 4 <= s.size()) {
                            unsigned cp = (unsigned)strtoul(s.substr(i, 4).c_str(), nullptr, 16);
                            i += 4;
                            // 代理对
                            if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 <= s.size() && s[i] == '\\' && s[i + 1] == 'u') {
                                unsigned lo = (unsigned)strtoul(s.substr(i + 2, 4).c_str(), nullptr, 16);
                                if (lo >= 0xDC00 && lo <= 0xDFFF) {
                                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                                    i += 6;
                                }
                            }
                            if (cp < 0x80) out += (char)cp;
                            else if (cp < 0x800) {
                                out += (char)(0xC0 | (cp >> 6));
                                out += (char)(0x80 | (cp & 0x3F));
                            } else if (cp < 0x10000) {
                                out += (char)(0xE0 | (cp >> 12));
                                out += (char)(0x80 | ((cp >> 6) & 0x3F));
                                out += (char)(0x80 | (cp & 0x3F));
                            } else {
                                out += (char)(0xF0 | (cp >> 18));
                                out += (char)(0x80 | ((cp >> 12) & 0x3F));
                                out += (char)(0x80 | ((cp >> 6) & 0x3F));
                                out += (char)(0x80 | (cp & 0x3F));
                            }
                        }
                        break;
                    }
                    default: out += e;
                }
            } else {
                out += c;
            }
        }
        return false;
    }
    bool num(double& out) {
        ws();
        size_t st = i;
        if (i < s.size() && (s[i] == '-' || s[i] == '+')) ++i;
        bool any = false;
        while (i < s.size() && (isdigit((unsigned char)s[i]) || s[i] == '.' || s[i] == 'e' || s[i] == 'E' || s[i] == '-' || s[i] == '+')) {
            ++i; any = true;
        }
        if (!any) return false;
        out = strtod(s.substr(st, i - st).c_str(), nullptr);
        return true;
    }
    bool boolean(bool& out) {
        ws();
        if (lit("true")) { out = true; return true; }
        if (lit("false")) { out = false; return true; }
        return false;
    }
};

bool find_key(const std::string& json, const char* key, size_t& val_start) {
    std::string pat = std::string("\"") + key + "\"";
    size_t p = json.find(pat);
    if (p == std::string::npos) return false;
    size_t q = p + pat.size();
    while (q < json.size() && (json[q] == ' ' || json[q] == '\t')) ++q;
    if (q >= json.size() || json[q] != ':') return false;
    val_start = q + 1;
    return true;
}

bool get_string(const std::string& json, const char* key, std::string& out) {
    size_t p;
    if (!find_key(json, key, p)) return false;
    Scanner sc(json);
    sc.i = p;
    return sc.str(out);
}

bool get_num(const std::string& json, const char* key, double& out) {
    size_t p;
    if (!find_key(json, key, p)) return false;
    Scanner sc(json);
    sc.i = p;
    return sc.num(out);
}

bool get_bool(const std::string& json, const char* key, bool& out) {
    size_t p;
    if (!find_key(json, key, p)) return false;
    Scanner sc(json);
    sc.i = p;
    return sc.boolean(out);
}

// 读取 JSON 数组中的字符串元素
bool get_string_array(const std::string& json, const char* key, std::vector<std::string>& out) {
    size_t p;
    if (!find_key(json, key, p)) return false;
    Scanner sc(json);
    sc.i = p;
    sc.ws();
    if (sc.i >= sc.s.size() || sc.s[sc.i] != '[') return false;
    ++sc.i;
    out.clear();
    while (sc.i < sc.s.size()) {
        sc.ws();
        if (sc.i < sc.s.size() && sc.s[sc.i] == ']') { ++sc.i; return true; }
        if (sc.i < sc.s.size() && sc.s[sc.i] == ',') { ++sc.i; continue; }
        std::string v;
        if (!sc.str(v)) return false;
        out.push_back(v);
    }
    return false;
}

// ───────────────────────── 引擎 ─────────────────────────
struct GenParams {
    std::string system_prompt;
    std::string user_prompt;
    std::string grammar;      // 保留字段；b13068 上对多字节 token 会崩溃，默认不启用
    bool disable_thinking = true; // 抑制 reasoning 模型的 <think> 输出
    int n_predict = 1024;
    float temperature = 0.2f;
    float top_p = 0.9f;
    int top_k = 40;
    int n_ctx = 4096;
    int n_gpu_layers = -1;    // -1 = 全部层卸载到 Metal
    int n_threads = 0;        // 0 = 自动
};

class Engine {
public:
    ~Engine() { unload(); }

    bool load(const std::string& path, const GenParams& gp, std::string& err) {
        unload();
        llama_backend_init();

        llama_model_params mp = llama_model_default_params();
        mp.n_gpu_layers = gp.n_gpu_layers;

        double t0 = now_ms();
        model_ = llama_model_load_from_file(path.c_str(), mp);
        if (!model_) {
            err = "无法加载 GGUF 模型: " + path;
            return false;
        }
        load_ms_ = now_ms() - t0;

        llama_context_params cp = llama_context_default_params();
        cp.n_ctx = (uint32_t)std::max(512, gp.n_ctx);
        cp.n_batch = 512;
        cp.n_ubatch = 512;
        cp.n_seq_max = 1;
        int hw = (int)std::thread::hardware_concurrency();
        int nt = gp.n_threads > 0 ? gp.n_threads : std::max(1, hw / 2);
        cp.n_threads = nt;
        cp.n_threads_batch = nt;
        cp.offload_kqv = true;
        cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO;

        ctx_ = llama_init_from_model(model_, cp);
        if (!ctx_) {
            llama_model_free(model_);
            model_ = nullptr;
            err = "无法创建 llama 上下文";
            return false;
        }
        vocab_ = llama_model_get_vocab(model_);
        n_ctx_ = llama_n_ctx(ctx_);
        backend_ = describe_backend();
        loaded_ = true;
        return true;
    }

    void unload() {
        if (ctx_) { llama_free(ctx_); ctx_ = nullptr; }
        if (model_) { llama_model_free(model_); model_ = nullptr; }
        vocab_ = nullptr;
        loaded_ = false;
    }

    bool loaded() const { return loaded_; }
    const std::string& backend() const { return backend_; }
    double load_ms() const { return load_ms_; }
    int n_ctx() const { return n_ctx_; }

    // 执行一次完整生成（prompt → 输出文本）
    bool generate(const GenParams& gp, std::string& out, std::string& err,
                  int* prompt_tokens, int* gen_tokens, double* ttft_ms, double* total_ms) {
        if (!loaded_) { err = "模型未加载"; return false; }

        // 1) 用模型自带 chat template 拼接对话
        const char* tmpl = llama_model_chat_template(model_, nullptr);
        llama_chat_message msgs[2];
        std::string sys = gp.system_prompt;
        std::string usr = gp.user_prompt;
        msgs[0].role = "system";
        msgs[0].content = sys.c_str();
        msgs[1].role = "user";
        msgs[1].content = usr.c_str();

        std::vector<char> buf(2 * (sys.size() + usr.size()) + 4096);
        int n = llama_chat_apply_template(tmpl, msgs, 2, true, buf.data(), (int32_t)buf.size());
        if (n > (int)buf.size()) {
            buf.resize(n + 1);
            n = llama_chat_apply_template(tmpl, msgs, 2, true, buf.data(), (int32_t)buf.size());
        }
        if (n < 0) { err = "chat template 应用失败"; return false; }
        std::string prompt(buf.data(), n);

        // 2) 抑制 reasoning 模型的思考过程。
        // llama_chat_apply_template 不支持 jinja 变量（无法传 enable_thinking=false），
        // 但 Qwen3 系列模板在 assistant 起始处看到空思考块即视为「已完成思考」，
        // 因此直接追加 "<think>\n\n</think>\n\n" 让模型跳过思考直接输出正文。
        // 非 reasoning 模型不含该标记，不受影响（模板已自行闭合）。
        if (gp.disable_thinking) {
            const std::string empty_think = "<think>\n\n</think>\n\n";
            if (prompt.size() >= empty_think.size() &&
                prompt.compare(prompt.size() - empty_think.size(), empty_think.size(), empty_think) != 0) {
                prompt += empty_think;
            }
        }

        // 2) 分词
        std::vector<llama_token> toks(prompt.size() + 64);
        int nt = llama_tokenize(vocab_, prompt.c_str(), (int32_t)prompt.size(),
                                toks.data(), (int32_t)toks.size(), true, true);
        if (nt < 0) {
            toks.resize(-nt);
            nt = llama_tokenize(vocab_, prompt.c_str(), (int32_t)prompt.size(),
                                toks.data(), (int32_t)toks.size(), true, true);
            if (nt < 0) { err = "分词失败"; return false; }
        }
        toks.resize(nt);
        if ((int)toks.size() >= n_ctx_ - 8) {
            err = "输入超出上下文长度（" + std::to_string(toks.size()) + " tokens / ctx " +
                  std::to_string(n_ctx_) + "），请调大上下文或减少截图文字";
            return false;
        }
        if (prompt_tokens) *prompt_tokens = (int)toks.size();

        // 3) 每次生成前清空 KV 缓存，避免与上一次任务串扰
        llama_memory_clear(llama_get_memory(ctx_), true);

        // 4) 采样链
        // 注意：b13068 的 GBNF grammar 在遇到多字节（中文）token 时会抛
        // "Unexpected empty grammar stack"，导致进程崩溃。因此不使用 grammar 约束，
        // 改为在提示词中要求严格 JSON，并由主程序做容错解析（见 TranslationParser）。
        llama_sampler_chain_params scp = llama_sampler_chain_default_params();
        scp.no_perf = true;
        llama_sampler* chain = llama_sampler_chain_init(scp);
        llama_sampler_chain_add(chain, llama_sampler_init_top_k(std::max(1, gp.top_k)));
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(std::clamp(gp.top_p, 0.01f, 1.0f), 1));
        llama_sampler_chain_add(chain, llama_sampler_init_temp(std::max(0.0f, gp.temperature)));
        llama_sampler_chain_add(chain, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));

        // 5) prefill：扩展 batch API（b13068 已移除旧 llama_decode/llama_batch_init）
        //    batch 容量受 n_batch 限制，提示词过长时分块提交，避免「batch 容量不足」。
        double t_start = now_ms();
        const uint32_t n_batch = llama_n_batch(ctx_);
        const size_t chunk = (size_t)std::max<uint32_t>(64, std::min<uint32_t>(n_batch, 512));
        for (size_t offset = 0; offset < toks.size(); offset += chunk) {
            size_t end = std::min(toks.size(), offset + chunk);
            llama_batch_ext* batch = llama_batch_ext_init(ctx_);
            if (!batch) {
                llama_sampler_free(chain);
                err = "无法创建 batch";
                return false;
            }
            int added = 0;
            for (size_t i = offset; i < end; ++i) {
                int idx = llama_batch_ext_add_token(batch, 0, toks[i]);
                if (idx < 0) break;
                llama_pos pos = (llama_pos)i;
                llama_batch_ext_set_pos(batch, idx, &pos);
                // 只有整段提示词的最后一个 token 需要输出 logits
                llama_batch_ext_set_output_logits(batch, idx, i + 1 == toks.size());
                ++added;
            }
            if (added != (int)(end - offset)) {
                llama_batch_ext_free(batch);
                llama_sampler_free(chain);
                err = "batch 容量不足（提示词过长）";
                return false;
            }
            int rc = llama_process(ctx_, LLAMA_PROCESS_TYPE_DECODE, batch);
            llama_batch_ext_free(batch);
            if (rc != 0) {
                llama_sampler_free(chain);
                err = "prefill 失败（rc=" + std::to_string(rc) + "）";
                return false;
            }
        }
        double t_first = now_ms();
        if (ttft_ms) *ttft_ms = t_first - t_start;

        // 6) 逐 token 生成
        out.clear();
        int n_gen = 0;
        int cur_pos = (int)toks.size();
        std::vector<char> piece(256);
        double t_gen0 = now_ms();
        while (n_gen < gp.n_predict) {
            // 采样器读取最后一个 token 的 logits
            llama_token id = llama_sampler_sample(chain, ctx_, -1);
            if (id < 0) break;
            if (llama_vocab_is_eog(vocab_, id)) break;
            llama_sampler_accept(chain, id);

            int len = llama_token_to_piece(vocab_, id, piece.data(), (int)piece.size(), 0, false);
            if (len > 0) out.append(piece.data(), len);
            ++n_gen;

            if (cur_pos >= n_ctx_ - 1) break; // 上下文用尽

            // 单 token 解码
            llama_batch_ext* b1 = llama_batch_ext_init(ctx_);
            if (!b1) break;
            int idx = llama_batch_ext_add_token(b1, 0, id);
            if (idx < 0) { llama_batch_ext_free(b1); break; }
            llama_pos p = (llama_pos)cur_pos;
            llama_batch_ext_set_pos(b1, idx, &p);
            llama_batch_ext_set_output_logits(b1, idx, true);
            int r = llama_process(ctx_, LLAMA_PROCESS_TYPE_DECODE, b1);
            llama_batch_ext_free(b1);
            if (r != 0) break;
            ++cur_pos;
        }
        llama_sampler_free(chain);

        if (gen_tokens) *gen_tokens = n_gen;
        if (total_ms) *total_ms = now_ms() - t_start;
        (void)t_gen0;
        return true;
    }

private:
    llama_model* model_ = nullptr;
    llama_context* ctx_ = nullptr;
    const llama_vocab* vocab_ = nullptr;
    bool loaded_ = false;
    int n_ctx_ = 0;
    double load_ms_ = 0;
    std::string backend_;

    static std::string describe_backend() {
        std::string s;
        size_t n = ggml_backend_dev_count();
        for (size_t i = 0; i < n; ++i) {
            ggml_backend_dev_t d = ggml_backend_dev_get(i);
            if (!d) continue;
            if (ggml_backend_dev_type(d) != GGML_BACKEND_DEVICE_TYPE_GPU) continue;
            size_t free_b = 0, total_b = 0;
            ggml_backend_dev_memory(d, &free_b, &total_b);
            if (!s.empty()) s += ", ";
            s += std::string(ggml_backend_dev_name(d) ? ggml_backend_dev_name(d) : "GPU");
            const char* desc = ggml_backend_dev_description(d);
            if (desc) s += std::string(" (") + desc + ")";
            s += " " + std::to_string((long long)(total_b / 1024 / 1024)) + "MB";
        }
        if (s.empty()) s = "CPU";
        return s;
    }
};

// llama.cpp / ggml 会向 stdout 打印大量初始化日志，会污染 JSON-RPC 协议流。
// 统一重定向到 stderr，主程序只从 stdout 读取协议响应。
void log_to_stderr(enum ggml_log_level level, const char* text, void* user_data) {
    (void)level;
    (void)user_data;
    if (text) fputs(text, stderr);
}

Engine g_engine;

// ───────────────────────── 协议 ─────────────────────────
void emit(const std::string& json) {
    fputs(json.c_str(), stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

bool read_line(std::string& out) {
    out.clear();
    int c;
    while ((c = fgetc(stdin)) != EOF) {
        if (c == '\n') return true;
        out += (char)c;
    }
    return !out.empty();
}

} // namespace

int main(int argc, char** argv) {
    (void)argc;
    (void)argv;
    setvbuf(stdout, nullptr, _IOLBF, 0);
    llama_log_set(log_to_stderr, nullptr);

    std::string line;
    while (read_line(line)) {
        if (line.empty()) continue;
        std::string cmd;
        if (!get_string(line, "cmd", cmd)) {
            emit("{\"error\":\"缺少 cmd\"}");
            continue;
        }
        if (cmd == "load") {
            std::string path;
            GenParams gp;
            double v;
            if (!get_string(line, "model", path)) { emit("{\"error\":\"缺少 model 参数\"}"); continue; }
            if (get_num(line, "n_ctx", v)) gp.n_ctx = (int)v;
            if (get_num(line, "n_gpu_layers", v)) gp.n_gpu_layers = (int)v;
            if (get_num(line, "n_threads", v)) gp.n_threads = (int)v;
            std::string err;
            if (!g_engine.load(path, gp, err)) {
                emit("{\"error\":\"" + json_escape(err) + "\"}");
                continue;
            }
            char buf[512];
            snprintf(buf, sizeof(buf), "{\"ok\":true,\"backend\":\"%s\",\"load_ms\":%lld,\"n_ctx\":%d}",
                     json_escape(g_engine.backend()).c_str(), (long long)g_engine.load_ms(), g_engine.n_ctx());
            emit(buf);
        } else if (cmd == "status") {
            char buf[512];
            snprintf(buf, sizeof(buf), "{\"ok\":true,\"loaded\":%s,\"backend\":\"%s\"}",
                     g_engine.loaded() ? "true" : "false", json_escape(g_engine.backend()).c_str());
            emit(buf);
        } else if (cmd == "generate") {
            if (!g_engine.loaded()) { emit("{\"error\":\"模型未加载\"}"); continue; }
            GenParams gp;
            double v;
            get_string(line, "system", gp.system_prompt);
            get_string(line, "user", gp.user_prompt);
            get_string(line, "grammar", gp.grammar);
            if (get_num(line, "n_predict", v)) gp.n_predict = (int)v;
            if (get_num(line, "temperature", v)) gp.temperature = (float)v;
            if (get_num(line, "top_p", v)) gp.top_p = (float)v;
            if (get_num(line, "top_k", v)) gp.top_k = (int)v;
            if (get_bool(line, "disable_thinking", gp.disable_thinking)) {}
            std::string out, err;
            int pt = 0, gt = 0;
            double ttft = 0, total = 0;
            if (!g_engine.generate(gp, out, err, &pt, &gt, &ttft, &total)) {
                emit("{\"error\":\"" + json_escape(err) + "\"}");
                continue;
            }
            char buf[256];
            snprintf(buf, sizeof(buf), ",\"prompt_tokens\":%d,\"gen_tokens\":%d,\"ttft_ms\":%lld,\"total_ms\":%lld}",
                     pt, gt, (long long)ttft, (long long)total);
            emit("{\"ok\":true,\"text\":\"" + json_escape(out) + "\"" + buf);
        } else if (cmd == "quit") {
            emit("{\"ok\":true}");
            break;
        } else {
            emit("{\"error\":\"未知命令: " + json_escape(cmd) + "\"}");
        }
    }
    g_engine.unload();
    return 0;
}

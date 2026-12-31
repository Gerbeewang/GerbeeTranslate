// GerbeeTranslate OCR Runtime
// 独立 Helper 进程，通过 stdin/stdout 的 JSON-RPC 与主程序通信，不开放任何网络端口。
// 引擎：ONNX Runtime + Core ML Execution Provider（不可用时自动回退 CPU）。
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

#include <onnxruntime_cxx_api.h>

#include "coreml_provider_factory.h"
#include "db_postprocess.h"
#include "image_ops.h"

namespace {

double now_ms() {
    using namespace std::chrono;
    return duration<double, std::milli>(steady_clock::now().time_since_epoch()).count();
}

// ───────────────────────── 极简 JSON 输出 ─────────────────────────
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

// ───────────────────────── 极简 JSON 解析 ─────────────────────────
// 只需支持主程序发来的固定结构，用轻量扫描实现，避免引入外部依赖。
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
    // 读取一个 JSON 字符串（处理转义）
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
                    case 'u': {
                        if (i + 4 <= s.size()) {
                            unsigned cp = (unsigned)strtoul(s.substr(i, 4).c_str(), nullptr, 16);
                            i += 4;
                            if (cp < 0x80) out += (char)cp;
                            else if (cp < 0x800) { out += (char)(0xC0 | (cp >> 6)); out += (char)(0x80 | (cp & 0x3F)); }
                            else { out += (char)(0xE0 | (cp >> 12)); out += (char)(0x80 | ((cp >> 6) & 0x3F)); out += (char)(0x80 | (cp & 0x3F)); }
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
    // 跳过任意值
    void skip() {
        ws();
        if (i >= s.size()) return;
        char c = s[i];
        if (c == '"') { std::string t; str(t); return; }
        if (c == '{' || c == '[') {
            char open = c, close = (c == '{') ? '}' : ']';
            int depth = 0;
            bool in_str = false;
            while (i < s.size()) {
                char d = s[i++];
                if (in_str) {
                    if (d == '\\') { ++i; continue; }
                    if (d == '"') in_str = false;
                    continue;
                }
                if (d == '"') in_str = true;
                else if (d == open) ++depth;
                else if (d == close) { if (--depth == 0) return; }
            }
            return;
        }
        while (i < s.size() && s[i] != ',' && s[i] != '}' && s[i] != ']') ++i;
    }
    // 读取数字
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

// 在对象中按键取值
bool get_string(const std::string& json, const char* key, std::string& out) {
    std::string pat = std::string("\"") + key + "\"";
    size_t p = json.find(pat);
    if (p == std::string::npos) return false;
    Scanner sc(json);
    sc.i = p + pat.size();
    sc.ws();
    if (sc.i >= sc.s.size() || sc.s[sc.i] != ':') return false;
    ++sc.i;
    return sc.str(out);
}

bool get_num(const std::string& json, const char* key, double& out) {
    std::string pat = std::string("\"") + key + "\"";
    size_t p = json.find(pat);
    if (p == std::string::npos) return false;
    Scanner sc(json);
    sc.i = p + pat.size();
    sc.ws();
    if (sc.i >= sc.s.size() || sc.s[sc.i] != ':') return false;
    ++sc.i;
    return sc.num(out);
}

bool get_bool(const std::string& json, const char* key, bool& out) {
    std::string pat = std::string("\"") + key + "\"";
    size_t p = json.find(pat);
    if (p == std::string::npos) return false;
    Scanner sc(json);
    sc.i = p + pat.size();
    sc.ws();
    if (sc.i >= sc.s.size() || sc.s[sc.i] != ':') return false;
    ++sc.i;
    return sc.boolean(out);
}

// ───────────────────────── 字典 ─────────────────────────
struct Dictionary {
    std::vector<std::string> chars; // 不含 blank；解码时 index 0 为 blank
    bool reverse = false;           // 阿拉伯语需要反转
    bool use_space = false;         // 末尾是否追加空格字符

    bool load(const std::string& path, std::string& err) {
        FILE* f = fopen(path.c_str(), "rb");
        if (!f) { err = "无法打开字典文件: " + path; return false; }
        chars.clear();
        std::string line;
        int c;
        while ((c = fgetc(f)) != EOF) {
            if (c == '\n') {
                if (!line.empty() && line.back() == '\r') line.pop_back();
                chars.push_back(line);
                line.clear();
            } else {
                line += (char)c;
            }
        }
        if (!line.empty()) {
            if (line.back() == '\r') line.pop_back();
            chars.push_back(line);
        }
        fclose(f);
        if (chars.empty()) { err = "字典文件为空: " + path; return false; }
        // 阿拉伯语词典：PaddleOCR 在路径含 arabic 时启用反转
        std::string lower = path;
        std::transform(lower.begin(), lower.end(), lower.begin(), ::tolower);
        reverse = lower.find("arabic") != std::string::npos;
        return true;
    }
};

// ───────────────────────── ONNX 会话封装 ─────────────────────────
struct Session {
    std::unique_ptr<Ort::Session> sess;
    std::string ep_name;          // 实际使用的 EP
    int coreml_nodes = 0;         // 被 CoreML 接管的节点数
    int total_nodes = 0;
    bool used_coreml = false;
    double load_ms = 0;
    std::string in_name, out_name;
};

std::unique_ptr<Session> create_session(const std::string& path, bool want_coreml,
                                        const std::string& cache_dir, std::string& err) {
    auto result = std::make_unique<Session>();
    try {
        static Ort::Env env(ORT_LOGGING_LEVEL_WARNING, "GerbeeTranslateOCR");
        Ort::SessionOptions so;
        so.SetIntraOpNumThreads(4);
        so.SetGraphOptimizationLevel(GraphOptimizationLevel::ORT_ENABLE_ALL);
        if (want_coreml) {
            // MLProgram 格式 + 允许动态形状；节点级自动回退由 ORT 负责
            uint32_t flags = COREML_FLAG_CREATE_MLPROGRAM;
            Ort::ThrowOnError(OrtSessionOptionsAppendExecutionProvider_CoreML(so, flags));
            if (!cache_dir.empty())
                so.AddConfigEntry("model.coreml.ModelCacheDirectory", cache_dir.c_str());
        }
        double t0 = now_ms();
        result->sess = std::make_unique<Ort::Session>(env, path.c_str(), so);
        result->load_ms = now_ms() - t0;
        result->used_coreml = want_coreml;

        Ort::AllocatorWithDefaultOptions alloc;
        result->in_name = result->sess->GetInputNameAllocated(0, alloc).get();
        result->out_name = result->sess->GetOutputNameAllocated(0, alloc).get();

        // 查询实际分配的 EP
        try {
            const size_t inputCount = result->sess->GetInputCount();
            std::vector<const OrtEpDevice*> devs(inputCount, nullptr);
            if (inputCount > 0) {
                Ort::ThrowOnError(Ort::GetApi().SessionGetEpDeviceForInputs(
                    *result->sess, devs.data(), devs.size()));
                if (devs[0]) {
                    const char* n = Ort::GetApi().EpDevice_EpName(devs[0]);
                    result->ep_name = n ? n : "unknown";
                }
            }
        } catch (...) {
            result->ep_name = want_coreml ? "CoreMLExecutionProvider" : "CPUExecutionProvider";
        }
        if (result->ep_name.empty())
            result->ep_name = want_coreml ? "CoreMLExecutionProvider" : "CPUExecutionProvider";
    } catch (const std::exception& e) {
        err = e.what();
        return nullptr;
    }
    return result;
}

// ───────────────────────── OCR 引擎 ─────────────────────────
struct ModelConfig {
    std::string det_path, rec_path, dict_path;
    int det_limit_side_len = 736;   // DetResizeForTest limit_side_len（min 模式）
    std::string det_limit_type = "min";
    int rec_height = 48;
    int rec_max_width = 320;
    float det_thresh = 0.2f;
    float det_box_thresh = 0.45f;
    float det_unclip_ratio = 1.4f;
    bool rec_normalize = true;      // PaddleOCR resize_norm_img 默认分支：x/255 → (x-0.5)/0.5，保持 BGR 顺序
    bool use_coreml = true;
    std::string cache_dir;
};

struct TextLine {
    gt::Quad quad;
    std::string text;
    double conf = 0;
    int order = 0;
};

class Engine {
public:
    bool load(const ModelConfig& cfg, std::string& err) {
        loaded_ = false;
        cfg_ = cfg;
        // det 使用 Core ML；rec 以 48×320 为常用尺寸，沿用启动更快的 CPU 推理。
        std::string e1, e2;
        det_ = create_session(cfg.det_path, cfg.use_coreml, cfg.cache_dir, e1);
        if (!det_) {
            if (cfg.use_coreml) {
                // CoreML 不可用 → 自动回退 CPU
                det_ = create_session(cfg.det_path, false, "", e2);
                if (!det_) { err = "det 模型加载失败: " + e1 + " / " + e2; return false; }
            } else {
                err = "det 模型加载失败: " + e1;
                return false;
            }
        }
        rec_ = create_session(cfg.rec_path, false, "", e2);
        if (!rec_) { err = "rec 模型加载失败: " + e2; return false; }

        try {
            const auto shape = rec_->sess->GetInputTypeInfo(0).GetTensorTypeAndShapeInfo().GetShape();
            if (shape.size() != 4 || (shape[1] > 0 && shape[1] != 3) ||
                shape[0] > 32 || shape[2] > 256 || shape[3] > max_rec_width) {
                err = "不支持的识别模型输入尺寸";
                return false;
            }
            fixed_batch_ = shape[0] > 0 ? (int)shape[0] : 0;
            if (shape[2] > 0) cfg_.rec_height = (int)shape[2];
            fixed_width_ = shape[3] > 0 ? (int)shape[3] : 0;
            if (cfg_.rec_height <= 0 || cfg_.rec_height > 256 ||
                (int64_t)std::max(1, fixed_batch_) * cfg_.rec_height * std::max(32, fixed_width_) > max_rec_pixels) {
                err = "识别模型输入超出单批次上限";
                return false;
            }
        } catch (const Ort::Exception& e) {
            err = std::string("读取识别模型尺寸失败: ") + e.what();
            return false;
        }

        if (!dict_.load(cfg.dict_path, e1)) { err = e1; return false; }
        loaded_ = true;
        return true;
    }

    bool loaded() const { return loaded_; }

    std::string backend_description() const {
        std::string s;
        if (det_) s += "det=" + det_->ep_name + (det_->used_coreml ? " (CoreML)" : " (CPU)");
        if (rec_) s += ", rec=" + rec_->ep_name + " (CPU)";
        return s;
    }
    double load_ms() const { return (det_ ? det_->load_ms : 0) + (rec_ ? rec_->load_ms : 0); }

    // 主流程：检测 → 裁剪 → 识别
    std::vector<TextLine> recognize(const gt::Image& img, double* det_ms, double* rec_ms) {
        std::vector<TextLine> lines;
        if (!loaded_ || img.empty()) return lines;
        double t0 = now_ms();
        auto quads = detect(img);
        if (det_ms) *det_ms = now_ms() - t0;

        if (quads.empty()) return lines;
        double t1 = now_ms();
        lines = recognize_lines(img, quads);
        if (rec_ms) *rec_ms = now_ms() - t1;

        // 阅读顺序排序：按行聚类（同一行的 y 中心接近），行内按 x
        sort_reading_order(lines);
        for (size_t i = 0; i < lines.size(); ++i) lines[i].order = (int)i + 1;
        return lines;
    }

private:
    ModelConfig cfg_;
    std::unique_ptr<Session> det_, rec_;
    Dictionary dict_;
    bool loaded_ = false;
    int fixed_batch_ = 0, fixed_width_ = 0;
    static constexpr int max_rec_width = 4096;
    static constexpr int max_rec_pixels = 6 * 48 * 1280; // 不超过旧版默认最大批次

    std::vector<gt::Quad> detect(const gt::Image& img) {
        int src_h = img.h, src_w = img.w;
        // DetResizeForTest：limit_type=min 时短边放大到 limit_side_len
        double ratio = 1.0;
        if (cfg_.det_limit_type == "min") {
            if (std::min(src_h, src_w) < cfg_.det_limit_side_len)
                ratio = (double)cfg_.det_limit_side_len / std::min(src_h, src_w);
        } else {
            if (std::max(src_h, src_w) > cfg_.det_limit_side_len)
                ratio = (double)cfg_.det_limit_side_len / std::max(src_h, src_w);
        }
        int rh = (int)(src_h * ratio), rw = (int)(src_w * ratio);
        if (std::max(rh, rw) > 4000) {
            double r2 = 4000.0 / std::max(rh, rw);
            rh = (int)(rh * r2);
            rw = (int)(rw * r2);
        }
        rh = std::max((int)std::lround(rh / 32.0) * 32, 32);
        rw = std::max((int)std::lround(rw / 32.0) * 32, 32);

        gt::Image resized = gt::resize_bilinear(img, rw, rh);

        // NormalizeImage: mean/std, BGR, HWC → CHW, scale 1/255
        std::vector<float> input((size_t)3 * rh * rw);
        const float mean[3] = {0.485f, 0.456f, 0.406f}; // BGR
        const float stdv[3] = {0.229f, 0.224f, 0.225f};
        for (int y = 0; y < rh; ++y) {
            const uint8_t* row = resized.row(y);
            for (int x = 0; x < rw; ++x) {
                for (int c = 0; c < 3; ++c) {
                    float v = row[x * 3 + c] / 255.0f;
                    input[(size_t)c * rh * rw + (size_t)y * rw + x] = (v - mean[c]) / stdv[c];
                }
            }
        }
        int64_t shape[4] = {1, 3, rh, rw};
        Ort::MemoryInfo mi = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
        Ort::Value in = Ort::Value::CreateTensor<float>(mi, input.data(), input.size(), shape, 4);
        const char* inames[] = {det_->in_name.c_str()};
        const char* onames[] = {det_->out_name.c_str()};
        auto outs = det_->sess->Run(Ort::RunOptions{nullptr}, inames, &in, 1, onames, 1);
        auto info = outs[0].GetTensorTypeAndShapeInfo();
        auto osh = info.GetShape();
        int oh = (int)osh[2], ow = (int)osh[3];
        const float* p = outs[0].GetTensorData<float>();
        std::vector<float> prob(p, p + (size_t)oh * ow);

        gt::DetOptions opt;
        opt.thresh = cfg_.det_thresh;
        opt.box_thresh = cfg_.det_box_thresh;
        opt.unclip_ratio = cfg_.det_unclip_ratio;
        return gt::boxes_from_bitmap(prob, ow, oh, src_w, src_h, opt);
    }

    std::vector<TextLine> recognize_lines(const gt::Image& img, const std::vector<gt::Quad>& quads) {
        std::vector<TextLine> lines;
        if (quads.empty()) return lines;

        // 裁剪并拉正每个文本行
        struct Crop { gt::Image img; size_t quad_idx; };
        std::vector<Crop> crops;
        for (size_t i = 0; i < quads.size(); ++i) {
            const auto& q = quads[i];
            double w1 = std::hypot(q.p[1][0] - q.p[0][0], q.p[1][1] - q.p[0][1]);
            double w2 = std::hypot(q.p[2][0] - q.p[3][0], q.p[2][1] - q.p[3][1]);
            double h1 = std::hypot(q.p[3][0] - q.p[0][0], q.p[3][1] - q.p[0][1]);
            double h2 = std::hypot(q.p[2][0] - q.p[1][0], q.p[2][1] - q.p[1][1]);
            int cw = std::max(1, (int)std::round(std::max(w1, w2)));
            int ch = std::max(1, (int)std::round(std::max(h1, h2)));
            if (cw < 3 || ch < 3) continue;
            gt::Image c = gt::warp_quad(img, q.p, cw, ch);
            // 高度明显大于宽度的竖排文本：旋转 90°
            if (ch > cw * 1.5) {
                gt::Image rot(cw, ch);
                for (int y = 0; y < ch; ++y)
                    for (int x = 0; x < cw; ++x) {
                        const uint8_t* s = c.at(x, ch - 1 - y);
                        uint8_t* d = rot.at(y, x);
                        d[0] = s[0]; d[1] = s[1]; d[2] = s[2];
                    }
                c = rot;
                std::swap(cw, ch);
            }
            crops.push_back({std::move(c), i});
        }
        if (crops.empty()) return lines;

        // 按宽高比排序，减少同批次填充浪费
        std::vector<size_t> order(crops.size());
        for (size_t i = 0; i < order.size(); ++i) order[i] = i;
        std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
            double ra = (double)crops[a].img.w / crops[a].img.h;
            double rb = (double)crops[b].img.w / crops[b].img.h;
            return ra < rb;
        });

        const int H = cfg_.rec_height;
        const int width_limit = std::min(max_rec_width, max_rec_pixels / H / std::max(1, fixed_batch_));
        const int base_width = std::clamp(cfg_.rec_max_width, 32, width_limit);
        const size_t batch_limit = fixed_batch_ ? fixed_batch_ : 6;
        std::vector<std::string> texts(crops.size());
        std::vector<double> confs(crops.size(), 0);

        for (size_t b = 0; b < order.size();) {
            // 动态识别模型的 320 是基准宽度。长行按实际宽高比展开，并减少同批行数，
            // 避免把整段文字压扁或同时分配多个超宽的 CTC 输出。
            size_t end = b;
            int W = fixed_width_ ? fixed_width_ : base_width;
            while (end < order.size() && end - b < batch_limit) {
                const auto& c = crops[order[end]].img;
                const int width = fixed_width_ ? fixed_width_ :
                    (int)std::clamp(H * ((double)c.w / c.h), (double)base_width, (double)width_limit);
                if (!fixed_batch_ && (end - b + 1) * H * width > max_rec_pixels) break;
                W = width;
                ++end;
            }

            // 固定批量模型的末批补零，只解码真实输入。
            const size_t batch = fixed_batch_ ? batch_limit : end - b;
            std::vector<float> input((size_t)3 * H * W * batch, 0.0f);
            for (size_t k = b; k < end; ++k) {
                size_t bi = k - b;
                const auto& c = crops[order[k]].img;
                double ratio = (double)c.w / c.h;
                int rw = std::min((int)std::ceil(H * ratio), W);
                rw = std::max(rw, 1);
                gt::Image r = gt::resize_bilinear(c, rw, H);
                for (int y = 0; y < H; ++y) {
                    const uint8_t* row = r.row(y);
                    for (int x = 0; x < rw; ++x) {
                        for (int ch = 0; ch < 3; ++ch) {
                            float v = row[x * 3 + ch];
                            // PaddleOCR resize_norm_img：/255 后 (x-0.5)/0.5，保持 BGR 顺序
                            if (cfg_.rec_normalize) v = (v / 255.0f - 0.5f) / 0.5f;
                            input[((size_t)bi * 3 + ch) * H * W + (size_t)y * W + x] = v;
                        }
                    }
                }
            }
            int64_t shape[4] = {(int64_t)batch, 3, H, W};
            Ort::MemoryInfo mi = Ort::MemoryInfo::CreateCpu(OrtArenaAllocator, OrtMemTypeDefault);
            Ort::Value in = Ort::Value::CreateTensor<float>(mi, input.data(), input.size(), shape, 4);
            const char* inames[] = {rec_->in_name.c_str()};
            const char* onames[] = {rec_->out_name.c_str()};
            auto outs = rec_->sess->Run(Ort::RunOptions{nullptr}, inames, &in, 1, onames, 1);
            auto osh = outs[0].GetTensorTypeAndShapeInfo().GetShape();
            if (osh.size() != 3 || osh[0] != shape[0] || osh[1] < 1 || osh[2] < 2)
                throw std::runtime_error("识别模型输出尺寸不匹配");
            int T = (int)osh[1], C = (int)osh[2];
            const float* p = outs[0].GetTensorData<float>();

            for (size_t k = b; k < end; ++k) {
                size_t bi = k - b;
                const float* base = p + (size_t)bi * T * C;
                std::string text;
                double sum_conf = 0;
                int n_char = 0;
                int prev = -1;
                for (int t = 0; t < T; ++t) {
                    const float* row = base + (size_t)t * C;
                    int best = 0;
                    float bestv = row[0];
                    for (int c = 1; c < C; ++c)
                        if (row[c] > bestv) { bestv = row[c]; best = c; }
                    if (best != 0 && best != prev) { // 0 = blank；去重
                        int di = best - 1;
                        if (di < (int)dict_.chars.size()) text += dict_.chars[di];
                        sum_conf += bestv;
                        ++n_char;
                    }
                    prev = best;
                }
                if (dict_.reverse) text = reverse_arabic(text);
                texts[order[k]] = text;
                confs[order[k]] = n_char ? sum_conf / n_char : 0;
            }
            b = end;
        }

        for (size_t i = 0; i < crops.size(); ++i) {
            // 丢弃纯空白结果（CTC 偶发输出单个空格字符）
            bool only_space = true;
            for (char c : texts[i])
                if (c != ' ' && c != '\t') { only_space = false; break; }
            if (texts[i].empty() || only_space) continue;
            TextLine tl;
            tl.quad = quads[crops[i].quad_idx];
            tl.text = texts[i];
            tl.conf = confs[i];
            lines.push_back(tl);
        }
        return lines;
    }

    // 阿拉伯语：PaddleOCR 的 pred_reverse —— 反转字符顺序并把连续拉丁/数字片段保持原序
    static std::string reverse_arabic(const std::string& in) {
        std::vector<std::string> parts;
        std::string cur;
        for (size_t i = 0; i < in.size();) {
            unsigned char c = in[i];
            size_t len = 1;
            if ((c & 0xE0) == 0xC0) len = 2;
            else if ((c & 0xF0) == 0xE0) len = 3;
            else if ((c & 0xF8) == 0xF0) len = 4;
            std::string ch = in.substr(i, len);
            i += len;
            bool is_latin = isascii(c) && isalnum(c);
            if (is_latin) {
                cur += ch;
            } else {
                if (!cur.empty()) { parts.push_back(cur); cur.clear(); }
                parts.push_back(ch);
            }
        }
        if (!cur.empty()) parts.push_back(cur);
        std::string out;
        for (auto it = parts.rbegin(); it != parts.rend(); ++it) out += *it;
        return out;
    }

    // 阅读顺序：先按行聚类，再行内从左到右
    static void sort_reading_order(std::vector<TextLine>& lines) {
        if (lines.empty()) return;
        auto cy = [](const TextLine& l) {
            return (l.quad.p[0][1] + l.quad.p[1][1] + l.quad.p[2][1] + l.quad.p[3][1]) / 4.0;
        };
        auto cx = [](const TextLine& l) {
            return (l.quad.p[0][0] + l.quad.p[1][0] + l.quad.p[2][0] + l.quad.p[3][0]) / 4.0;
        };
        auto hgt = [](const TextLine& l) {
            double h1 = std::hypot(l.quad.p[3][0] - l.quad.p[0][0], l.quad.p[3][1] - l.quad.p[0][1]);
            double h2 = std::hypot(l.quad.p[2][0] - l.quad.p[1][0], l.quad.p[2][1] - l.quad.p[1][1]);
            return (h1 + h2) / 2.0;
        };
        std::sort(lines.begin(), lines.end(), [&](const TextLine& a, const TextLine& b) {
            return cy(a) < cy(b);
        });
        std::vector<std::vector<size_t>> rows;
        for (size_t i = 0; i < lines.size(); ++i) {
            double y = cy(lines[i]);
            double h = hgt(lines[i]);
            bool placed = false;
            for (auto& row : rows) {
                double ry = 0, rh = 0;
                for (size_t j : row) { ry += cy(lines[j]); rh += hgt(lines[j]); }
                ry /= row.size();
                rh /= row.size();
                if (std::fabs(y - ry) < std::max(h, rh) * 0.6) {
                    row.push_back(i);
                    placed = true;
                    break;
                }
            }
            if (!placed) rows.push_back({i});
        }
        std::vector<size_t> final_order;
        for (auto& row : rows) {
            std::sort(row.begin(), row.end(), [&](size_t a, size_t b) {
                return cx(lines[a]) < cx(lines[b]);
            });
            for (size_t j : row) final_order.push_back(j);
        }
        std::vector<TextLine> sorted;
        sorted.reserve(lines.size());
        for (size_t j : final_order) sorted.push_back(lines[j]);
        lines.swap(sorted);
    }
};

Engine g_engine;

// ───────────────────────── 协议处理 ─────────────────────────
void emit(const std::string& json) {
    fputs(json.c_str(), stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

void handle_load(const std::string& req) {
    ModelConfig cfg;
    std::string err;
    if (!get_string(req, "det", cfg.det_path)) { emit("{\"error\":\"缺少 det 参数\"}"); return; }
    if (!get_string(req, "rec", cfg.rec_path)) { emit("{\"error\":\"缺少 rec 参数\"}"); return; }
    if (!get_string(req, "dict", cfg.dict_path)) { emit("{\"error\":\"缺少 dict 参数\"}"); return; }
    double v;
    if (get_num(req, "det_limit_side_len", v)) cfg.det_limit_side_len = (int)v;
    if (get_string(req, "det_limit_type", cfg.det_limit_type)) {}
    if (get_num(req, "rec_height", v)) cfg.rec_height = (int)v;
    if (get_num(req, "rec_max_width", v)) cfg.rec_max_width = (int)v;
    if (get_num(req, "det_thresh", v)) cfg.det_thresh = (float)v;
    if (get_num(req, "det_box_thresh", v)) cfg.det_box_thresh = (float)v;
    if (get_num(req, "det_unclip_ratio", v)) cfg.det_unclip_ratio = (float)v;
    if (get_bool(req, "rec_normalize", cfg.rec_normalize)) {}
    if (get_bool(req, "use_coreml", cfg.use_coreml)) {}
    get_string(req, "cache_dir", cfg.cache_dir);

    if (!g_engine.load(cfg, err)) {
        emit("{\"error\":\"" + json_escape(err) + "\"}");
        return;
    }
    std::ostringstream o;
    o << "{\"ok\":true,\"backend\":\"" << json_escape(g_engine.backend_description())
      << "\",\"load_ms\":" << (long long)g_engine.load_ms() << "}";
    emit(o.str());
}

// 读取整行请求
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
    // 关闭 stdout 缓冲外的任何干扰；协议为行分隔 JSON
    setvbuf(stdout, nullptr, _IOLBF, 0);

    std::string line;
    while (read_line(line)) {
        if (line.empty()) continue;
        std::string cmd;
        if (!get_string(line, "cmd", cmd)) {
            emit("{\"error\":\"缺少 cmd\"}");
            continue;
        }
        if (cmd == "load") {
            handle_load(line);
        } else if (cmd == "status") {
            std::ostringstream o;
            o << "{\"ok\":true,\"loaded\":" << (g_engine.loaded() ? "true" : "false")
              << ",\"backend\":\"" << json_escape(g_engine.backend_description()) << "\"}";
            emit(o.str());
        } else if (cmd == "recognize") {
            if (!g_engine.loaded()) {
                emit("{\"error\":\"模型未加载\"}");
                continue;
            }
            std::string path;
            if (!get_string(line, "image", path)) {
                emit("{\"error\":\"缺少 image 参数\"}");
                continue;
            }
            // 由主程序写入的原始 RGBA 文件（附带宽高），避免 base64 开销
            double wv = 0, hv = 0, stridev = 0;
            get_num(line, "width", wv);
            get_num(line, "height", hv);
            get_num(line, "stride", stridev);
            int w = (int)wv, h = (int)hv, stride = (int)stridev;
            if (w <= 0 || h <= 0 || stride <= 0) {
                emit("{\"error\":\"图像尺寸无效\"}");
                continue;
            }
            FILE* f = fopen(path.c_str(), "rb");
            if (!f) {
                emit("{\"error\":\"无法读取图像文件\"}");
                continue;
            }
            std::vector<uint8_t> rgba((size_t)stride * h);
            size_t got = fread(rgba.data(), 1, rgba.size(), f);
            fclose(f);
            if (got != rgba.size()) {
                emit("{\"error\":\"图像文件不完整\"}");
                continue;
            }
            gt::Image img = gt::from_rgba(rgba.data(), w, h, stride);

            double det_ms = 0, rec_ms = 0;
            std::vector<TextLine> lines;
            try {
                lines = g_engine.recognize(img, &det_ms, &rec_ms);
            } catch (const std::exception& e) {
                emit("{\"error\":\"" + json_escape(e.what()) + "\"}");
                continue;
            }

            std::ostringstream o;
            o << "{\"ok\":true,\"det_ms\":" << (long long)det_ms
              << ",\"rec_ms\":" << (long long)rec_ms
              << ",\"backend\":\"" << json_escape(g_engine.backend_description()) << "\",\"lines\":[";
            for (size_t i = 0; i < lines.size(); ++i) {
                const auto& l = lines[i];
                if (i) o << ",";
                o << "{\"text\":\"" << json_escape(l.text) << "\",\"conf\":" << l.conf
                  << ",\"order\":" << l.order << ",\"quad\":[";
                for (int k = 0; k < 4; ++k) {
                    if (k) o << ",";
                    o << "[" << l.quad.p[k][0] << "," << l.quad.p[k][1] << "]";
                }
                o << "]}";
            }
            o << "]}";
            emit(o.str());
        } else if (cmd == "quit") {
            emit("{\"ok\":true}");
            break;
        } else {
            emit("{\"error\":\"未知命令: " + json_escape(cmd) + "\"}");
        }
    }
    return 0;
}

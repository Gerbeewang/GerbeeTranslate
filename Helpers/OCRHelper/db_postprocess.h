// DB 检测后处理：连通域提取 → 最小外接矩形 → unclip 膨胀。
// 严格对应 PaddleOCR 的 DBPostProcess（box_type=quad, score_mode=fast）。
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

namespace gt {

struct Quad {
    double p[4][2]; // 左上、右上、右下、左下
    double score = 0;
};

// ───────────── 连通域标记（8 邻域，两遍扫描 + 并查集） ─────────────
namespace detail {

inline int find_root(std::vector<int>& parent, int x) {
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

} // namespace detail

// 返回每个连通域的像素索引集合（前景为 label != 0）
inline std::vector<std::vector<int>> connected_components(const std::vector<uint8_t>& mask, int w, int h) {
    std::vector<int> label((size_t)w * h, 0);
    std::vector<int> parent(1, 0);
    int next = 1;
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            int idx = y * w + x;
            if (!mask[idx]) continue;
            int best = 0;
            // 8 邻域已访问的邻居：左、左上、上、右上
            for (int dy = -1; dy <= 0; ++dy) {
                for (int dx = -1; dx <= 1; ++dx) {
                    if (dy == 0 && dx >= 0) continue;
                    int nx = x + dx, ny = y + dy;
                    if (nx < 0 || ny < 0 || nx >= w) continue;
                    int nl = label[(size_t)ny * w + nx];
                    if (nl && (best == 0 || nl < best)) best = nl;
                }
            }
            if (best == 0) {
                best = next++;
                parent.push_back(best);
            } else {
                // 合并
                for (int dy = -1; dy <= 0; ++dy) {
                    for (int dx = -1; dx <= 1; ++dx) {
                        if (dy == 0 && dx >= 0) continue;
                        int nx = x + dx, ny = y + dy;
                        if (nx < 0 || ny < 0 || nx >= w) continue;
                        int nl = label[(size_t)ny * w + nx];
                        if (nl) {
                            int ra = detail::find_root(parent, best);
                            int rb = detail::find_root(parent, nl);
                            if (ra != rb) parent[std::max(ra, rb)] = std::min(ra, rb);
                        }
                    }
                }
            }
            label[idx] = best;
        }
    }
    std::vector<int> remap(parent.size(), 0);
    int count = 0;
    for (int i = 1; i < (int)parent.size(); ++i) {
        int r = detail::find_root(parent, i);
        if (remap[r] == 0) remap[r] = ++count;
        remap[i] = remap[r];
    }
    std::vector<std::vector<int>> comps(count);
    for (int i = 0; i < w * h; ++i) {
        if (label[i]) comps[remap[label[i]] - 1].push_back(i);
    }
    return comps;
}

// ───────────── 凸包（Andrew monotone chain） ─────────────
struct Pt { double x, y; };

inline std::vector<Pt> convex_hull(std::vector<Pt> pts) {
    std::sort(pts.begin(), pts.end(), [](const Pt& a, const Pt& b) {
        return a.x < b.x || (a.x == b.x && a.y < b.y);
    });
    std::vector<Pt> h;
    auto cross = [](const Pt& o, const Pt& a, const Pt& b) {
        return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);
    };
    for (const auto& p : pts) {
        while (h.size() >= 2 && cross(h[h.size() - 2], h.back(), p) <= 0) h.pop_back();
        h.push_back(p);
    }
    size_t lower = h.size() + 1;
    for (int i = (int)pts.size() - 2; i >= 0; --i) {
        const auto& p = pts[i];
        while (h.size() >= lower && cross(h[h.size() - 2], h.back(), p) <= 0) h.pop_back();
        h.push_back(p);
    }
    if (!h.empty()) h.pop_back();
    return h;
}

// ───────────── 最小外接矩形（旋转卡壳） ─────────────
// 返回 4 个顶点（未排序）和短边长度
inline double min_area_rect(const std::vector<Pt>& hull, Pt out[4]) {
    size_t n = hull.size();
    double best_area = 1e30;
    double best_w = 0, best_h = 0, best_ang = 0;
    double best_cx = 0, best_cy = 0;
    for (size_t i = 0; i < n; ++i) {
        const Pt& a = hull[i];
        const Pt& b = hull[(i + 1) % n];
        double ex = b.x - a.x, ey = b.y - a.y;
        double len = std::hypot(ex, ey);
        if (len < 1e-9) continue;
        double ux = ex / len, uy = ey / len;
        double min_u = 1e30, max_u = -1e30, min_v = 1e30, max_v = -1e30;
        for (const auto& p : hull) {
            double u = p.x * ux + p.y * uy;
            double v = -p.x * uy + p.y * ux;
            min_u = std::min(min_u, u); max_u = std::max(max_u, u);
            min_v = std::min(min_v, v); max_v = std::max(max_v, v);
        }
        double w = max_u - min_u, h = max_v - min_v;
        double area = w * h;
        if (area < best_area) {
            best_area = area;
            best_w = w; best_h = h; best_ang = std::atan2(uy, ux);
            double cu = (min_u + max_u) / 2, cv = (min_v + max_v) / 2;
            best_cx = cu * ux - cv * uy;
            best_cy = cu * uy + cv * ux;
        }
    }
    double c = std::cos(best_ang), s = std::sin(best_ang);
    double hw = best_w / 2, hh = best_h / 2;
    Pt corners[4] = {
        {best_cx + (-hw) * c - (-hh) * s, best_cy + (-hw) * s + (-hh) * c},
        {best_cx + ( hw) * c - (-hh) * s, best_cy + ( hw) * s + (-hh) * c},
        {best_cx + ( hw) * c - ( hh) * s, best_cy + ( hw) * s + ( hh) * c},
        {best_cx + (-hw) * c - ( hh) * s, best_cy + (-hw) * s + ( hh) * c},
    };
    for (int i = 0; i < 4; ++i) out[i] = corners[i];
    return std::min(best_w, best_h);
}

// 对应 PaddleOCR get_mini_boxes：按 x 排序后重排为 左上、右上、右下、左下
inline void order_mini_box(const Pt in[4], double out[4][2]) {
    Pt pts[4] = {in[0], in[1], in[2], in[3]};
    std::sort(pts, pts + 4, [](const Pt& a, const Pt& b) {
        return a.x < b.x || (a.x == b.x && a.y < b.y);
    });
    int i1, i4, i2, i3;
    if (pts[1].y > pts[0].y) { i1 = 0; i4 = 1; } else { i1 = 1; i4 = 0; }
    if (pts[3].y > pts[2].y) { i2 = 2; i3 = 3; } else { i2 = 3; i3 = 2; }
    out[0][0] = pts[i1].x; out[0][1] = pts[i1].y;
    out[1][0] = pts[i2].x; out[1][1] = pts[i2].y;
    out[2][0] = pts[i3].x; out[2][1] = pts[i3].y;
    out[3][0] = pts[i4].x; out[3][1] = pts[i4].y;
}

// 对应 PaddleOCR order_points_clockwise：左上、右上、右下、左下
inline void order_clockwise(const double in[4][2], double out[4][2]) {
    double sum[4], diff[4];
    int lo = 0, hi = 0;
    for (int i = 0; i < 4; ++i) {
        sum[i] = in[i][0] + in[i][1];
        diff[i] = in[i][1] - in[i][0];
        if (sum[i] < sum[lo]) lo = i;
        if (sum[i] > sum[hi]) hi = i;
    }
    int rest[2], k = 0;
    for (int i = 0; i < 4; ++i)
        if (i != lo && i != hi) rest[k++] = i;
    int dlo = rest[0], dhi = rest[1];
    if (diff[rest[1]] < diff[rest[0]]) { dlo = rest[1]; dhi = rest[0]; }
    out[0][0] = in[lo][0];  out[0][1] = in[lo][1];
    out[1][0] = in[dlo][0]; out[1][1] = in[dlo][1];
    out[2][0] = in[hi][0];  out[2][1] = in[hi][1];
    out[3][0] = in[dhi][0]; out[3][1] = in[dhi][1];
}

// ───────────── box_score_fast：矩形区域内概率图均值 ─────────────
inline double box_score_fast(const std::vector<float>& prob, int w, int h, const double box[4][2]) {
    double minx = 1e30, maxx = -1e30, miny = 1e30, maxy = -1e30;
    for (int i = 0; i < 4; ++i) {
        minx = std::min(minx, box[i][0]); maxx = std::max(maxx, box[i][0]);
        miny = std::min(miny, box[i][1]); maxy = std::max(maxy, box[i][1]);
    }
    int x0 = std::clamp((int)std::floor(minx), 0, w - 1);
    int x1 = std::clamp((int)std::ceil(maxx), 0, w - 1);
    int y0 = std::clamp((int)std::floor(miny), 0, h - 1);
    int y1 = std::clamp((int)std::ceil(maxy), 0, h - 1);
    if (x1 < x0 || y1 < y0) return 0;
    int bw = x1 - x0 + 1, bh = y1 - y0 + 1;
    // 扫描线填充多边形掩码
    std::vector<uint8_t> mask((size_t)bw * bh, 0);
    double bx[4], by[4];
    for (int i = 0; i < 4; ++i) { bx[i] = box[i][0] - x0; by[i] = box[i][1] - y0; }
    for (int yy = 0; yy < bh; ++yy) {
        double yc = yy + 0.5;
        std::vector<double> xs;
        for (int i = 0; i < 4; ++i) {
            int j = (i + 1) % 4;
            double y1p = by[i], y2p = by[j];
            if ((y1p <= yc && y2p > yc) || (y2p <= yc && y1p > yc)) {
                double t = (yc - y1p) / (y2p - y1p);
                xs.push_back(bx[i] + t * (bx[j] - bx[i]));
            }
        }
        std::sort(xs.begin(), xs.end());
        for (size_t k = 0; k + 1 < xs.size(); k += 2) {
            int s = std::max(0, (int)std::ceil(xs[k] - 0.5));
            int e = std::min(bw - 1, (int)std::floor(xs[k + 1] - 0.5));
            for (int xx = s; xx <= e; ++xx) mask[(size_t)yy * bw + xx] = 1;
        }
    }
    double sum = 0;
    size_t cnt = 0;
    for (int yy = 0; yy < bh; ++yy) {
        for (int xx = 0; xx < bw; ++xx) {
            if (mask[(size_t)yy * bw + xx]) {
                sum += prob[(size_t)(y0 + yy) * w + (x0 + xx)];
                ++cnt;
            }
        }
    }
    return cnt ? sum / cnt : 0.0;
}

// ───────────── unclip：按面积/周长 × ratio 向外膨胀 ─────────────
// 矩形向外偏移 distance = area*ratio/perimeter；用顶点外移 + 重新求最小外接矩形近似
inline bool unclip_rect(const double box[4][2], double ratio, double out[4][2]) {
    double area = 0, perim = 0;
    for (int i = 0; i < 4; ++i) {
        int j = (i + 1) % 4;
        area += box[i][0] * box[j][1] - box[j][0] * box[i][1];
        perim += std::hypot(box[j][0] - box[i][0], box[j][1] - box[i][1]);
    }
    area = std::fabs(area) / 2.0;
    if (perim < 1e-9) return false;
    double d = area * ratio / perim;
    if (d <= 0) { for (int i = 0; i < 4; ++i) { out[i][0] = box[i][0]; out[i][1] = box[i][1]; } return true; }

    // 构造外扩多边形（矩形各边外移 d），再取凸包求最小外接矩形
    std::vector<Pt> pts;
    // 先求中心
    double cx = 0, cy = 0;
    for (int i = 0; i < 4; ++i) { cx += box[i][0]; cy += box[i][1]; }
    cx /= 4; cy /= 4;
    // 四条边的外法线
    for (int i = 0; i < 4; ++i) {
        int j = (i + 1) % 4;
        double ex = box[j][0] - box[i][0], ey = box[j][1] - box[i][1];
        double len = std::hypot(ex, ey);
        if (len < 1e-9) continue;
        double nx = ey / len, ny = -ex / len;
        // 保证法线朝外
        double mx = (box[i][0] + box[j][0]) / 2 - cx, my = (box[i][1] + box[j][1]) / 2 - cy;
        if (nx * mx + ny * my < 0) { nx = -nx; ny = -ny; }
        pts.push_back({box[i][0] + nx * d, box[i][1] + ny * d});
        pts.push_back({box[j][0] + nx * d, box[j][1] + ny * d});
    }
    if (pts.size() < 3) return false;
    auto hull = convex_hull(pts);
    if (hull.size() < 3) return false;
    Pt corners[4];
    double sside = min_area_rect(hull, corners);
    if (sside < 1e-6) return false;
    order_mini_box(corners, out);
    return true;
}

// ───────────── 主流程：boxes_from_bitmap ─────────────
struct DetOptions {
    float thresh = 0.2f;        // 概率图二值化阈值（v6 模型配置值）
    float box_thresh = 0.45f;    // 框置信度阈值
    float unclip_ratio = 1.4f;   // v6 模型配置值
    int max_candidates = 3000;
    int min_size = 3;
};

inline std::vector<Quad> boxes_from_bitmap(const std::vector<float>& prob, int w, int h,
                                           int dest_w, int dest_h, const DetOptions& opt) {
    std::vector<uint8_t> mask((size_t)w * h, 0);
    for (size_t i = 0; i < mask.size(); ++i) mask[i] = prob[i] > opt.thresh ? 1 : 0;

    auto comps = connected_components(mask, w, h);
    std::vector<Quad> out;
    int limit = std::min((int)comps.size(), opt.max_candidates);

    for (int ci = 0; ci < limit; ++ci) {
        const auto& idxs = comps[ci];
        if (idxs.size() < 4) continue;
        std::vector<Pt> pts;
        pts.reserve(idxs.size());
        for (int idx : idxs) pts.push_back({(double)(idx % w), (double)(idx / w)});
        auto hull = convex_hull(pts);
        if (hull.size() < 3) continue;

        Pt corners[4];
        double sside = min_area_rect(hull, corners);
        if (sside < opt.min_size) continue;

        double box[4][2];
        order_mini_box(corners, box);
        double score = box_score_fast(prob, w, h, box);
        if (score < opt.box_thresh) continue;

        double expanded[4][2];
        if (!unclip_rect(box, opt.unclip_ratio, expanded)) continue;

        // 二次求最小外接矩形（对应 PaddleOCR 的 unclip 后处理）
        std::vector<Pt> exp_pts;
        for (int i = 0; i < 4; ++i) exp_pts.push_back({expanded[i][0], expanded[i][1]});
        auto exp_hull = convex_hull(exp_pts);
        if (exp_hull.size() < 3) continue;
        Pt exp_corners[4];
        double exp_sside = min_area_rect(exp_hull, exp_corners);
        if (exp_sside < opt.min_size + 2) continue;

        double final_box[4][2];
        order_mini_box(exp_corners, final_box);

        Quad q;
        for (int i = 0; i < 4; ++i) {
            q.p[i][0] = std::clamp(std::round(final_box[i][0] / w * dest_w), 0.0, (double)dest_w);
            q.p[i][1] = std::clamp(std::round(final_box[i][1] / h * dest_h), 0.0, (double)dest_h);
        }
        q.score = score;
        out.push_back(q);
    }
    return out;
}

} // namespace gt

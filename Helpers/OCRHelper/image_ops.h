// 图像工具：缩放、裁剪、旋转、色彩转换。全部原生实现，不依赖外部 CV 库。
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace gt {

// BGR 三通道图像（与 PaddleOCR 一致）
struct Image {
    int w = 0, h = 0;
    std::vector<uint8_t> data; // h * w * 3

    Image() = default;
    Image(int w_, int h_) : w(w_), h(h_), data((size_t)w_ * h_ * 3, 0) {}

    bool empty() const { return w <= 0 || h <= 0; }
    size_t size() const { return data.size(); }
    const uint8_t* row(int y) const { return data.data() + (size_t)y * w * 3; }
    uint8_t* row(int y) { return data.data() + (size_t)y * w * 3; }
    const uint8_t* at(int x, int y) const { return row(y) + (size_t)x * 3; }
    uint8_t* at(int x, int y) { return row(y) + (size_t)x * 3; }
};

// 双线性插值缩放
inline Image resize_bilinear(const Image& src, int dst_w, int dst_h) {
    Image dst(dst_w, dst_h);
    if (src.empty() || dst_w <= 0 || dst_h <= 0) return dst;
    const double sx = (double)src.w / dst_w;
    const double sy = (double)src.h / dst_h;
    for (int y = 0; y < dst_h; ++y) {
        double fy = (y + 0.5) * sy - 0.5;
        int y0 = (int)std::floor(fy);
        double wy = fy - y0;
        int y1 = y0 + 1;
        y0 = std::clamp(y0, 0, src.h - 1);
        y1 = std::clamp(y1, 0, src.h - 1);
        uint8_t* out = dst.row(y);
        for (int x = 0; x < dst_w; ++x) {
            double fx = (x + 0.5) * sx - 0.5;
            int x0 = (int)std::floor(fx);
            double wx = fx - x0;
            int x1 = x0 + 1;
            x0 = std::clamp(x0, 0, src.w - 1);
            x1 = std::clamp(x1, 0, src.w - 1);
            const uint8_t* p00 = src.at(x0, y0);
            const uint8_t* p10 = src.at(x1, y0);
            const uint8_t* p01 = src.at(x0, y1);
            const uint8_t* p11 = src.at(x1, y1);
            for (int c = 0; c < 3; ++c) {
                double v = (1 - wx) * (1 - wy) * p00[c] + wx * (1 - wy) * p10[c] +
                           (1 - wx) * wy * p01[c] + wx * wy * p11[c];
                out[x * 3 + c] = (uint8_t)std::clamp(std::lround(v), 0L, 255L);
            }
        }
    }
    return dst;
}

// 裁剪（越界自动钳制）
inline Image crop(const Image& src, int x0, int y0, int w, int h) {
    x0 = std::max(0, x0);
    y0 = std::max(0, y0);
    w = std::min(w, src.w - x0);
    h = std::min(h, src.h - y0);
    Image dst(w, h);
    if (w <= 0 || h <= 0) return dst;
    for (int y = 0; y < h; ++y) {
        std::memcpy(dst.row(y), src.at(x0, y0 + y), (size_t)w * 3);
    }
    return dst;
}

// 双线性采样单点（用于透视/仿射变换）
inline void sample_bilinear(const Image& src, double fx, double fy, uint8_t out[3]) {
    int x0 = (int)std::floor(fx), y0 = (int)std::floor(fy);
    double wx = fx - x0, wy = fy - y0;
    int x1 = std::clamp(x0 + 1, 0, src.w - 1), y1 = std::clamp(y0 + 1, 0, src.h - 1);
    x0 = std::clamp(x0, 0, src.w - 1);
    y0 = std::clamp(y0, 0, src.h - 1);
    const uint8_t* p00 = src.at(x0, y0);
    const uint8_t* p10 = src.at(x1, y0);
    const uint8_t* p01 = src.at(x0, y1);
    const uint8_t* p11 = src.at(x1, y1);
    for (int c = 0; c < 3; ++c) {
        double v = (1 - wx) * (1 - wy) * p00[c] + wx * (1 - wy) * p10[c] +
                   (1 - wx) * wy * p01[c] + wx * wy * p11[c];
        out[c] = (uint8_t)std::clamp(std::lround(v), 0L, 255L);
    }
}

// 四边形（点序：左上、右上、右下、左下）拉正为 w×h，使用双线性映射
inline Image warp_quad(const Image& src, const double quad[4][2], int w, int h) {
    Image dst(w, h);
    if (src.empty() || w <= 0 || h <= 0) return dst;
    const double un = (w > 1) ? (double)(w - 1) : 1.0;
    const double vn = (h > 1) ? (double)(h - 1) : 1.0;
    for (int v = 0; v < h; ++v) {
        uint8_t* out = dst.row(v);
        const double vv = v / vn;
        for (int u = 0; u < w; ++u) {
            const double uu = u / un;
            const double sx = (1 - uu) * (1 - vv) * quad[0][0] + uu * (1 - vv) * quad[1][0] +
                              uu * vv * quad[2][0] + (1 - uu) * vv * quad[3][0];
            const double sy = (1 - uu) * (1 - vv) * quad[0][1] + uu * (1 - vv) * quad[1][1] +
                              uu * vv * quad[2][1] + (1 - uu) * vv * quad[3][1];
            sample_bilinear(src, sx, sy, out + u * 3);
        }
    }
    return dst;
}

// RGBA → BGR
inline Image from_rgba(const uint8_t* rgba, int w, int h, int stride) {
    Image img(w, h);
    for (int y = 0; y < h; ++y) {
        const uint8_t* src = rgba + (size_t)y * stride;
        uint8_t* dst = img.row(y);
        for (int x = 0; x < w; ++x) {
            dst[x * 3 + 0] = src[x * 4 + 2]; // B
            dst[x * 3 + 1] = src[x * 4 + 1]; // G
            dst[x * 3 + 2] = src[x * 4 + 0]; // R
        }
    }
    return img;
}

} // namespace gt

/**
 * 轻量频谱分析（零依赖，纯算法，可独立单测）
 *
 * 用途：EQ 流式管线里对**正在播放**的 PCM 做实时 FFT，聚合成 N 个频段的能量（0~1），
 * 回调给 ArkTS 驱动「跟着节拍闪的频谱」。
 *
 * 为什么自己写：工程里没有 FFT 库，也不值得为一个可视化效果引入第三方依赖。
 * 输入 256 点实数（radix-2 FFT），输出 BANDS 个频段能量，低频分辨率足够看鼓点。
 * 全程只用 <cmath>，不碰任何 SDK 头，能在本机用 g++ 直接跑测试。
 */
#ifndef LX_SPECTRUM_H
#define LX_SPECTRUM_H

#include <cmath>
#include <cstddef>
#include <vector>

namespace lxspectrum {

constexpr size_t FFT_SIZE = 256;   // 2^8，radix-2
constexpr size_t BANDS = 16;       // 输出频段数（与 ArkTS 音柱数一致）

/** 原地 radix-2 FFT（实部/虚部分开传，长度必须是 2 的幂） */
inline void fft(std::vector<float> &re, std::vector<float> &im) {
    const size_t n = re.size();
    if (n < 2) return;
    // 位反转置换
    for (size_t i = 1, j = 0; i < n; i++) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std::swap(re[i], re[j]);
            std::swap(im[i], im[j]);
        }
    }
    // 蝶形运算
    for (size_t len = 2; len <= n; len <<= 1) {
        const float ang = static_cast<float>(-2.0 * 3.141592653589793 / static_cast<double>(len));
        const float wr = std::cos(ang), wi = std::sin(ang);
        for (size_t i = 0; i < n; i += len) {
            float cr = 1.0f, ci = 0.0f;
            for (size_t k = 0; k < len / 2; k++) {
                const size_t a = i + k, b = a + len / 2;
                const float vr = re[b] * cr - im[b] * ci;
                const float vi = re[b] * ci + im[b] * cr;
                re[b] = re[a] - vr;
                im[b] = im[a] - vi;
                re[a] += vr;
                im[a] += vi;
                const float ncr = cr * wr - ci * wi;
                ci = cr * wi + ci * wr;
                cr = ncr;
            }
        }
    }
}

/**
 * 对一帧实数 PCM 算频谱能量。
 * @param samples 长度 >= FFT_SIZE 的 PCM 样本（单声道混合即可）
 * @param out 长度 BANDS 的输出，写入 0~1 的能量值
 */
inline void analyze(const float *samples, std::vector<float> &out) {
    std::vector<float> re(FFT_SIZE), im(FFT_SIZE, 0.0f);
    // 汉宁窗，抑制频谱泄漏
    for (size_t i = 0; i < FFT_SIZE; i++) {
        const float w = 0.5f - 0.5f * std::cos(static_cast<float>(2.0 * 3.141592653589793 * i / (FFT_SIZE - 1)));
        re[i] = samples[i] * w;
    }
    fft(re, im);
    out.assign(BANDS, 0.0f);
    // 取前半段（实信号对称），按对数分桶映射到 BANDS 段（低频给更多桶）
    const size_t half = FFT_SIZE / 2;
    for (size_t k = 1; k < half; k++) {
        const float mag = std::sqrt(re[k] * re[k] + im[k] * im[k]);
        // 对数映射：k=1..half -> band 0..BANDS-1
        const double t = std::log(static_cast<double>(k)) / std::log(static_cast<double>(half));
        size_t band = static_cast<size_t>(t * BANDS);
        if (band >= BANDS) band = BANDS - 1;
        out[band] += mag;
    }
    // 归一到 0~1（每桶能量取平均后压缩），再开方提升低能量段的可见度
    float maxv = 0.0f;
    for (size_t b = 0; b < BANDS; b++) {
        out[b] = std::sqrt(out[b] / static_cast<float>(half / BANDS + 1));
        if (out[b] > maxv) maxv = out[b];
    }
    if (maxv > 1e-6f) {
        for (size_t b = 0; b < BANDS; b++) out[b] = out[b] / maxv;
    }
}

}  // namespace lxspectrum

#endif  // LX_SPECTRUM_H

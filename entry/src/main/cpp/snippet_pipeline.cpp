#include "snippet_pipeline.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include "multimedia/player_framework/native_avsource.h"
#include "multimedia/player_framework/native_avdemuxer.h"
#include "multimedia/player_framework/native_avcodec_audiocodec.h"
#include "multimedia/player_framework/native_avformat.h"
#include "multimedia/player_framework/native_avcodec_base.h"
#include "multimedia/player_framework/native_avbuffer.h"

namespace lxeq {

namespace {

constexpr int64_t kHardDecodeTimeoutMs = 15000;
constexpr int64_t kMinSeekToleranceMs = 1500;
constexpr int kMaxConcurrent = 2;
constexpr int64_t kDecodeSampleStepMs = 200;

std::mutex gPocMutex;
std::condition_variable gPocCv;
int gPocActive = 0;
int gPocPeakActive = 0;
std::atomic<int64_t> gPocPeakRssKb{0};

int64_t nowMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

/** 读 /proc/self/status 的 VmRSS；拿不到返回 0（只影响诊断，不影响解码） */
int64_t readRssKb() {
    FILE *fp = std::fopen("/proc/self/status", "r");
    if (fp == nullptr) return 0;
    char line[256];
    int64_t rss = 0;
    while (std::fgets(line, sizeof(line), fp) != nullptr) {
        if (std::strncmp(line, "VmRSS:", 6) == 0) {
            long long kb = 0;
            if (std::sscanf(line + 6, "%lld", &kb) == 1 && kb > 0) {
                rss = static_cast<int64_t>(kb);
            }
            break;
        }
    }
    std::fclose(fp);
    return rss;
}

void noteRssPeak(int64_t *jobPeak) {
    const int64_t rss = readRssKb();
    if (rss <= 0) return;
    if (jobPeak != nullptr && rss > *jobPeak) *jobPeak = rss;
    int64_t cur = gPocPeakRssKb.load();
    while (rss > cur && !gPocPeakRssKb.compare_exchange_weak(cur, rss)) {
    }
}

bool isInterleavedSampleFormat(int32_t bits) {
    return bits == SAMPLE_U8 || bits == SAMPLE_S16LE || bits == SAMPLE_S24LE ||
           bits == SAMPLE_S32LE || bits == SAMPLE_F32LE;
}

bool isPlanarSampleFormat(int32_t bits) {
    return bits == SAMPLE_U8P || bits == SAMPLE_S16P || bits == SAMPLE_S24P ||
           bits == SAMPLE_S32P || bits == SAMPLE_F32P;
}

size_t planarBytesPerSample(int32_t bits) {
    switch (bits) {
        case SAMPLE_U8P: return 1u;
        case SAMPLE_S16P: return 2u;
        case SAMPLE_S24P: return 3u;
        case SAMPLE_S32P:
        case SAMPLE_F32P: return 4u;
        default: return 0u;
    }
}

enum class AppendResult {
    kOk = 0,
    kUnsupportedFormat = 1,
    kBadPlanarLayout = 2,
};

bool appendInterleavedAsFloat(const uint8_t *data, size_t bytes, int32_t bits,
                              std::vector<float> &out) {
    size_t bytesPerSample = 0;
    switch (bits) {
        case SAMPLE_U8: bytesPerSample = 1u; break;
        case SAMPLE_S16LE: bytesPerSample = 2u; break;
        case SAMPLE_S24LE: bytesPerSample = 3u; break;
        case SAMPLE_S32LE:
        case SAMPLE_F32LE: bytesPerSample = 4u; break;
        default: return false;
    }
    if (bytes > 0) out.reserve(out.size() + bytes / bytesPerSample);
    switch (bits) {
        case SAMPLE_U8:
            for (size_t i = 0; i < bytes; ++i) {
                out.push_back((static_cast<float>(data[i]) - 128.0f) / 128.0f);
            }
            break;
        case SAMPLE_S16LE: {
            const size_t n = bytes / 2;
            for (size_t i = 0; i < n; ++i) {
                int16_t s = 0;
                std::memcpy(&s, data + i * 2, 2);
                out.push_back(static_cast<float>(s) / 32768.0f);
            }
            break;
        }
        case SAMPLE_S24LE: {
            const size_t n = bytes / 3;
            for (size_t i = 0; i < n; ++i) {
                int32_t v = static_cast<int32_t>(data[i * 3]) |
                            (static_cast<int32_t>(data[i * 3 + 1]) << 8) |
                            (static_cast<int32_t>(data[i * 3 + 2]) << 16);
                if (v & 0x800000) v -= 0x1000000;
                out.push_back(static_cast<float>(v) / 8388608.0f);
            }
            break;
        }
        case SAMPLE_S32LE: {
            const size_t n = bytes / 4;
            for (size_t i = 0; i < n; ++i) {
                int32_t v = 0;
                std::memcpy(&v, data + i * 4, 4);
                out.push_back(static_cast<float>(v) / 2147483648.0f);
            }
            break;
        }
        case SAMPLE_F32LE: {
            const size_t n = bytes / 4;
            for (size_t i = 0; i < n; ++i) {
                float v = 0.0f;
                std::memcpy(&v, data + i * 4, 4);
                out.push_back(v);
            }
            break;
        }
        default:
            return false;
    }
    return true;
}

bool appendPlanarAsFloat(const uint8_t *data, size_t bytes, int32_t bits, int32_t channels,
                         std::vector<float> &out) {
    const size_t bytesPerSample = planarBytesPerSample(bits);
    if (bytesPerSample == 0 || channels <= 0) return false;
    const size_t frameBytes = bytesPerSample * static_cast<size_t>(channels);
    if (frameBytes == 0 || bytes % frameBytes != 0) return false;
    const size_t frames = bytes / frameBytes;
    if (frames == 0) return true;
    out.reserve(out.size() + frames * static_cast<size_t>(channels));
    switch (bits) {
        case SAMPLE_U8P:
            for (size_t f = 0; f < frames; ++f) {
                for (int32_t ch = 0; ch < channels; ++ch) {
                    const uint8_t v = data[static_cast<size_t>(ch) * frames + f];
                    out.push_back((static_cast<float>(v) - 128.0f) / 128.0f);
                }
            }
            break;
        case SAMPLE_S16P:
            for (size_t f = 0; f < frames; ++f) {
                for (int32_t ch = 0; ch < channels; ++ch) {
                    const uint8_t *p = data + (static_cast<size_t>(ch) * frames + f) * 2u;
                    int16_t s = 0;
                    std::memcpy(&s, p, 2);
                    out.push_back(static_cast<float>(s) / 32768.0f);
                }
            }
            break;
        case SAMPLE_S24P:
            for (size_t f = 0; f < frames; ++f) {
                for (int32_t ch = 0; ch < channels; ++ch) {
                    const uint8_t *p = data + (static_cast<size_t>(ch) * frames + f) * 3u;
                    int32_t v = static_cast<int32_t>(p[0]) |
                                (static_cast<int32_t>(p[1]) << 8) |
                                (static_cast<int32_t>(p[2]) << 16);
                    if (v & 0x800000) v -= 0x1000000;
                    out.push_back(static_cast<float>(v) / 8388608.0f);
                }
            }
            break;
        case SAMPLE_S32P:
            for (size_t f = 0; f < frames; ++f) {
                for (int32_t ch = 0; ch < channels; ++ch) {
                    const uint8_t *p = data + (static_cast<size_t>(ch) * frames + f) * 4u;
                    int32_t v = 0;
                    std::memcpy(&v, p, 4);
                    out.push_back(static_cast<float>(v) / 2147483648.0f);
                }
            }
            break;
        case SAMPLE_F32P:
            for (size_t f = 0; f < frames; ++f) {
                for (int32_t ch = 0; ch < channels; ++ch) {
                    const uint8_t *p = data + (static_cast<size_t>(ch) * frames + f) * 4u;
                    float v = 0.0f;
                    std::memcpy(&v, p, 4);
                    out.push_back(v);
                }
            }
            break;
        default:
            return false;
    }
    return true;
}

AppendResult appendAsFloat(const uint8_t *data, size_t bytes, int32_t bits, int32_t channels,
                           std::vector<float> &out) {
    if (isPlanarSampleFormat(bits)) {
        return appendPlanarAsFloat(data, bytes, bits, channels, out)
                   ? AppendResult::kOk
                   : AppendResult::kBadPlanarLayout;
    }
    if (isInterleavedSampleFormat(bits)) {
        return appendInterleavedAsFloat(data, bytes, bits, out)
                   ? AppendResult::kOk
                   : AppendResult::kUnsupportedFormat;
    }
    return AppendResult::kUnsupportedFormat;
}

void fft(std::vector<float> &re, std::vector<float> &im) {
    const int n = static_cast<int>(re.size());
    int j = 0;
    for (int i = 1; i < n; ++i) {
        int bit = n >> 1;
        while (j & bit) {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
        if (i < j) {
            std::swap(re[i], re[j]);
            std::swap(im[i], im[j]);
        }
    }
    for (int len = 2; len <= n; len <<= 1) {
        const double ang = -2.0 * 3.14159265358979323846 / static_cast<double>(len);
        for (int i = 0; i < n; i += len) {
            double wr = 1.0, wi = 0.0;
            const double cw = std::cos(ang), sw = std::sin(ang);
            for (int k = 0; k < len / 2; ++k) {
                const int u = i + k, v = i + k + len / 2;
                const double xr = re[v] * wr - im[v] * wi;
                const double xi = re[v] * wi + im[v] * wr;
                const double ur = re[u], ui = im[u];
                re[u] = static_cast<float>(ur + xr);
                im[u] = static_cast<float>(ui + xi);
                re[v] = static_cast<float>(ur - xr);
                im[v] = static_cast<float>(ui - xi);
                const double nwr = wr * cw - wi * sw;
                wi = wr * sw + wi * cw;
                wr = nwr;
            }
        }
    }
}

double rmsOf(const std::vector<float> &x) {
    if (x.empty()) return 0.0;
    double sum = 0.0;
    for (float v : x) sum += static_cast<double>(v) * static_cast<double>(v);
    return std::sqrt(sum / static_cast<double>(x.size()));
}

double zcrOf(const std::vector<float> &x) {
    if (x.size() < 2) return 0.0;
    int64_t crossings = 0;
    float prev = x[0];
    for (size_t i = 1; i < x.size(); ++i) {
        if ((prev >= 0.0f && x[i] < 0.0f) || (prev < 0.0f && x[i] >= 0.0f)) crossings++;
        prev = x[i];
    }
    return static_cast<double>(crossings) / static_cast<double>(x.size());
}

double spectralCentroidOf(const std::vector<float> &x, int32_t sampleRate) {
    const int n = 1024;
    if (sampleRate <= 0 || x.size() < static_cast<size_t>(n)) return 0.0;
    std::vector<float> re(static_cast<size_t>(n));
    std::vector<float> im(static_cast<size_t>(n));
    std::vector<float> window(static_cast<size_t>(n));
    for (int i = 0; i < n; ++i) {
        window[i] = static_cast<float>(0.5 - 0.5 * std::cos(2.0 * 3.14159265358979323846 * i / (n - 1)));
    }
    double sumFreq = 0.0;
    double sumMag = 0.0;
    for (size_t start = 0; start + static_cast<size_t>(n) <= x.size(); start += static_cast<size_t>(n / 2)) {
        for (int i = 0; i < n; ++i) {
            re[i] = x[start + static_cast<size_t>(i)] * window[i];
            im[i] = 0.0f;
        }
        fft(re, im);
        for (int k = 1; k <= n / 2; ++k) {
            const double mag = std::sqrt(static_cast<double>(re[k]) * re[k] +
                                         static_cast<double>(im[k]) * im[k]);
            const double freq = static_cast<double>(k) * sampleRate / n;
            sumFreq += freq * mag;
            sumMag += mag;
        }
    }
    return sumMag > 0.0 ? sumFreq / sumMag : 0.0;
}

/**
 * 简陋但可解释的 BPM：10ms 能量包络 → 正向差分（onset）→ 自相关 0.3~1s（60~200 BPM）。
 * 这是 POC 标量，不用于最终声学模型。
 */
double bpmOf(const std::vector<float> &x, int32_t sampleRate) {
    if (sampleRate <= 0 || x.size() < static_cast<size_t>(sampleRate * 2)) return 0.0;
    const int frame = std::max(1, sampleRate / 100);
    const size_t frames = x.size() / static_cast<size_t>(frame);
    if (frames < 120) return 0.0;
    std::vector<double> env(frames);
    for (size_t f = 0; f < frames; ++f) {
        double sum = 0.0;
        const size_t base = f * static_cast<size_t>(frame);
        for (int i = 0; i < frame; ++i) {
            const double v = x[base + static_cast<size_t>(i)];
            sum += v * v;
        }
        env[f] = std::sqrt(sum / frame);
    }
    std::vector<double> onset(frames, 0.0);
    for (size_t i = 1; i < frames; ++i) {
        const double diff = env[i] - env[i - 1];
        onset[i] = diff > 0.0 ? diff : 0.0;
    }
    const size_t minLag = 30;
    const size_t maxLag = std::min<size_t>(100, frames / 2);
    double best = -1.0;
    size_t bestLag = 0;
    for (size_t lag = minLag; lag <= maxLag; ++lag) {
        double num = 0.0, a = 0.0, b = 0.0;
        for (size_t i = lag; i < frames; ++i) {
            num += onset[i] * onset[i - lag];
            a += onset[i] * onset[i];
            b += onset[i - lag] * onset[i - lag];
        }
        const double denom = std::sqrt(a * b);
        const double score = denom > 0.0 ? num / denom : 0.0;
        if (score > best) {
            best = score;
            bestLag = lag;
        }
    }
    if (bestLag == 0 || best <= 0.0) return 0.0;
    return 60.0 / (static_cast<double>(bestLag) * 0.01);
}

void computeFeatures(const std::vector<float> &mono, int32_t sampleRate, SnippetSegment *seg,
                     int64_t *featureMs) {
    const int64_t t0 = nowMs();
    seg->energy = rmsOf(mono);
    seg->zcr = zcrOf(mono);
    seg->spectralCentroidHz = spectralCentroidOf(mono, sampleRate);
    seg->bpm = bpmOf(mono, sampleRate);
    if (featureMs != nullptr) *featureMs = nowMs() - t0;
}

void pushEos(OH_AVCodec *codec, uint32_t index, OH_AVBuffer *buffer) {
    if (codec == nullptr || buffer == nullptr) return;
    OH_AVCodecBufferAttr eos{};
    eos.size = 0;
    eos.flags = AVCODEC_BUFFER_FLAGS_EOS;
    OH_AVBuffer_SetBufferAttr(buffer, &eos);
    OH_AudioCodec_PushInputBuffer(codec, index);
}

struct DecodeCtx {
    OH_AVSource *source = nullptr;
    OH_AVDemuxer *demuxer = nullptr;
    OH_AVCodec *codec = nullptr;
    int32_t ownedFd = -1;
    int32_t audioTrack = -1;
    int32_t sampleRate = 0;
    int32_t channels = 0;
    int32_t bits = SAMPLE_S16LE;
    int64_t durationMs = 0;
};

void closeCtx(DecodeCtx *ctx) {
    if (ctx == nullptr) return;
    if (ctx->codec != nullptr) {
        OH_AudioCodec_Stop(ctx->codec);
        OH_AudioCodec_Destroy(ctx->codec);
        ctx->codec = nullptr;
    }
    if (ctx->demuxer != nullptr) {
        OH_AVDemuxer_Destroy(ctx->demuxer);
        ctx->demuxer = nullptr;
    }
    if (ctx->source != nullptr) {
        OH_AVSource_Destroy(ctx->source);
        ctx->source = nullptr;
    }
    if (ctx->ownedFd >= 0) {
        close(ctx->ownedFd);
        ctx->ownedFd = -1;
    }
}

bool openCtx(const std::string &input, bool isUrl, int64_t durationHintMs,
             std::string *message, DecodeCtx *ctx) {
    if (isUrl) {
        ctx->source = OH_AVSource_CreateWithURI(const_cast<char *>(input.c_str()));
        if (ctx->source == nullptr) {
            *message = "无法打开网络音频地址（格式不支持或网络不可用）";
            return false;
        }
    } else {
        struct stat st {};
        if (stat(input.c_str(), &st) != 0 || st.st_size <= 0) {
            *message = "无法读取音频文件大小";
            return false;
        }
        ctx->source = OH_AVSource_CreateWithURI(
            const_cast<char *>(("file://" + input).c_str()));
        if (ctx->source == nullptr) {
            int fd = open(input.c_str(), O_RDONLY);
            if (fd < 0) {
                *message = "无法打开音频文件";
                return false;
            }
            ctx->source = OH_AVSource_CreateWithFD(fd, 0, static_cast<int64_t>(st.st_size));
            if (ctx->source == nullptr) {
                close(fd);
                *message = "创建音视频源失败（文件损坏或格式不支持）";
                return false;
            }
            ctx->ownedFd = fd;
        }
    }
    ctx->demuxer = OH_AVDemuxer_CreateWithSource(ctx->source);
    if (ctx->demuxer == nullptr) {
        closeCtx(ctx);
        *message = "创建解封装器失败";
        return false;
    }

    int32_t trackCount = 0;
    int64_t srcDurationUs = 0;
    int64_t trackDurationUs = 0;
    OH_AVFormat *srcFmt = OH_AVSource_GetSourceFormat(ctx->source);
    if (srcFmt != nullptr) {
        OH_AVFormat_GetIntValue(srcFmt, OH_MD_KEY_TRACK_COUNT, &trackCount);
        OH_AVFormat_GetLongValue(srcFmt, OH_MD_KEY_DURATION, &srcDurationUs);
        OH_AVFormat_Destroy(srcFmt);
    }
    std::string mime;
    int32_t trackSr = 0;
    int32_t trackCh = 0;
    for (int32_t i = 0; i < trackCount; ++i) {
        OH_AVFormat *tf = OH_AVSource_GetTrackFormat(ctx->source, i);
        if (tf == nullptr) continue;
        const char *m = nullptr;
        if (OH_AVFormat_GetStringValue(tf, OH_MD_KEY_CODEC_MIME, &m) && m != nullptr &&
            std::strncmp(m, "audio/", 6) == 0) {
            ctx->audioTrack = i;
            mime = m;
            OH_AVFormat_GetLongValue(tf, OH_MD_KEY_DURATION, &trackDurationUs);
            OH_AVFormat_GetIntValue(tf, OH_MD_KEY_AUD_SAMPLE_RATE, &trackSr);
            OH_AVFormat_GetIntValue(tf, OH_MD_KEY_AUD_CHANNEL_COUNT, &trackCh);
            OH_AVFormat_Destroy(tf);
            break;
        }
        OH_AVFormat_Destroy(tf);
    }
    if (ctx->audioTrack < 0 || mime.empty()) {
        closeCtx(ctx);
        *message = "文件里找不到音频轨道";
        return false;
    }
    if (OH_AVDemuxer_SelectTrackByID(ctx->demuxer, ctx->audioTrack) != AV_ERR_OK) {
        closeCtx(ctx);
        *message = "选择音频轨道失败";
        return false;
    }

    const int64_t durationUs = trackDurationUs > 0 ? trackDurationUs : srcDurationUs;
    ctx->durationMs = durationUs > 0 ? durationUs / 1000 : durationHintMs;
    if (ctx->durationMs <= 0) {
        closeCtx(ctx);
        *message = "拿不到音频时长，无法计算 45% 与尾部位置";
        return false;
    }

    OH_AVFormat *trackFmt = OH_AVSource_GetTrackFormat(ctx->source, ctx->audioTrack);
    if (trackFmt == nullptr) {
        closeCtx(ctx);
        *message = "读取音频轨道格式失败";
        return false;
    }
    // 同步模式必须显式开启；不设置这个 key 的话 QueryInput/OutputBuffer 会返回
    // AV_ERR_INVALID_STATE（真机已踩：code=8）。
    OH_AVFormat_SetIntValue(trackFmt, OH_MD_KEY_ENABLE_SYNC_MODE, 1);
    ctx->codec = OH_AudioCodec_CreateByMime(mime.c_str(), false);
    if (ctx->codec == nullptr) {
        OH_AVFormat_Destroy(trackFmt);
        closeCtx(ctx);
        *message = "创建音频解码器失败（格式不支持）";
        return false;
    }
    if (OH_AudioCodec_Configure(ctx->codec, trackFmt) != AV_ERR_OK) {
        OH_AVFormat_Destroy(trackFmt);
        closeCtx(ctx);
        *message = "配置解码器失败";
        return false;
    }
    OH_AVFormat_Destroy(trackFmt);
    if (OH_AudioCodec_Prepare(ctx->codec) != AV_ERR_OK) {
        closeCtx(ctx);
        *message = "解码器 Prepare 失败";
        return false;
    }
    if (OH_AudioCodec_Start(ctx->codec) != AV_ERR_OK) {
        closeCtx(ctx);
        *message = "解码器 Start 失败";
        return false;
    }

    int32_t outSr = 0;
    int32_t outCh = 0;
    int32_t outBits = SAMPLE_S16LE;
    OH_AVFormat *outFmt = OH_AudioCodec_GetOutputDescription(ctx->codec);
    if (outFmt != nullptr) {
        OH_AVFormat_GetIntValue(outFmt, OH_MD_KEY_AUD_SAMPLE_RATE, &outSr);
        OH_AVFormat_GetIntValue(outFmt, OH_MD_KEY_AUD_CHANNEL_COUNT, &outCh);
        OH_AVFormat_GetIntValue(outFmt, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, &outBits);
        OH_AVFormat_Destroy(outFmt);
    }
    ctx->sampleRate = outSr > 0 ? outSr : trackSr;
    ctx->channels = outCh > 0 ? outCh : trackCh;
    ctx->bits = outBits;
    if (ctx->sampleRate <= 0 || ctx->channels <= 0) {
        closeCtx(ctx);
        *message = "解码器输出格式缺少采样率/声道数";
        return false;
    }
    if (!isInterleavedSampleFormat(ctx->bits) && !isPlanarSampleFormat(ctx->bits)) {
        closeCtx(ctx);
        *message = "解码器输出采样格式不可识别（OH_BitsPerSample=" +
                   std::to_string(ctx->bits) + "）";
        return false;
    }
    return true;
}

/**
 * 解码一个窗口。真值规则：
 * - target 之前的数据只计入 decodedAudioMs（用于发现“从头解码”退化），不进入特征；
 * - 只收 target 之后、够 snippetMs 的 PCM；
 * - 首包 PTS 比 target 早超过 1.5s 或解码量远超窗口，标 fallback。
 */
SnippetSegment decodeSegment(DecodeCtx *ctx, int64_t targetMs, int32_t snippetMs,
                             int32_t positionPercent, bool resetBefore,
                             const volatile bool *cancel) {
    SnippetSegment seg;
    seg.positionPercent = positionPercent;
    seg.targetMs = targetMs;
    const int64_t t0 = nowMs();
    int64_t jobRssPeak = 0;

    if (targetMs < 0) targetMs = 0;
    seg.targetMs = targetMs;
    if (resetBefore) {
        if (OH_AVDemuxer_SeekToTime(ctx->demuxer, targetMs, SEEK_MODE_CLOSEST_SYNC) != AV_ERR_OK) {
            seg.error = "seek 失败";
            seg.decodeWallMs = nowMs() - t0;
            return seg;
        }
        if (OH_AudioCodec_Flush(ctx->codec) != AV_ERR_OK) {
            seg.error = "seek 后 Flush 解码器失败";
            seg.decodeWallMs = nowMs() - t0;
            return seg;
        }
        // 同步模式 Flush 之后必须重新 Start 才会回到运行态（官方文档第 9 步）。
        if (OH_AudioCodec_Start(ctx->codec) != AV_ERR_OK) {
            seg.error = "seek 后重启解码器失败";
            seg.decodeWallMs = nowMs() - t0;
            return seg;
        }
    }

    const int64_t remainingMs = ctx->durationMs > targetMs ? ctx->durationMs - targetMs : 0;
    if (remainingMs <= 0) {
        seg.error = "目标位置超出音频时长";
        seg.decodeWallMs = nowMs() - t0;
        return seg;
    }
    const int64_t needMs = std::min<int64_t>(snippetMs, remainingMs);
    seg.truncated = needMs < snippetMs;
    const int64_t needFrames = needMs * ctx->sampleRate / 1000;
    if (needFrames <= 0) {
        seg.error = "有效片段长度为 0";
        seg.decodeWallMs = nowMs() - t0;
        return seg;
    }

    bool eosIn = false;
    bool eosOut = false;
    bool decoderError = false;
    std::string error;
    int64_t firstInputPtsUs = -1;
    int64_t firstOutPtsMs = -1;
    double clockMs = -1.0;
    bool outputPtsReliable = true;
    int64_t totalFrames = 0;
    std::vector<float> mono;
    mono.reserve(static_cast<size_t>(needFrames));
    const int64_t deadline = t0 + kHardDecodeTimeoutMs;
    int64_t lastRssCheck = 0;

    while (!eosOut && static_cast<int64_t>(mono.size()) < needFrames) {
        if (cancel != nullptr && *cancel) {
            error = "已取消";
            break;
        }
        bool progressed = false;

        if (!eosIn) {
            uint32_t inIdx = 0;
            const OH_AVErrCode q = OH_AudioCodec_QueryInputBuffer(ctx->codec, &inIdx, 0);
            if (q == AV_ERR_OK) {
                OH_AVBuffer *ib = OH_AudioCodec_GetInputBuffer(ctx->codec, inIdx);
                if (ib != nullptr) {
                    if (OH_AVDemuxer_ReadSampleBuffer(ctx->demuxer, ctx->audioTrack, ib) == AV_ERR_OK) {
                        OH_AVCodecBufferAttr attr{};
                        if (OH_AVBuffer_GetBufferAttr(ib, &attr) == AV_ERR_OK) {
                            if (firstInputPtsUs < 0 && attr.pts >= 0) {
                                firstInputPtsUs = attr.pts;
                            }
                            OH_AVBuffer_SetBufferAttr(ib, &attr);
                            OH_AudioCodec_PushInputBuffer(ctx->codec, inIdx);
                            progressed = true;
                        }
                    } else {
                        pushEos(ctx->codec, inIdx, ib);
                        eosIn = true;
                        progressed = true;
                    }
                }
            }
        }

        for (int guard = 0; guard < 128; ++guard) {
            uint32_t outIdx = 0;
            const OH_AVErrCode q = OH_AudioCodec_QueryOutputBuffer(ctx->codec, &outIdx, 0);
            if (q == AV_ERR_TRY_AGAIN_LATER) break;
            if (q == AV_ERR_STREAM_CHANGED) {
                OH_AVFormat *nf = OH_AudioCodec_GetOutputDescription(ctx->codec);
                if (nf != nullptr) {
                    int32_t sr = 0, ch = 0, bits = 0;
                    if (OH_AVFormat_GetIntValue(nf, OH_MD_KEY_AUD_SAMPLE_RATE, &sr) && sr > 0) {
                        ctx->sampleRate = sr;
                    }
                    if (OH_AVFormat_GetIntValue(nf, OH_MD_KEY_AUD_CHANNEL_COUNT, &ch) && ch > 0) {
                        ctx->channels = ch;
                    }
                    if (OH_AVFormat_GetIntValue(nf, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, &bits)) {
                        ctx->bits = bits;
                    }
                    OH_AVFormat_Destroy(nf);
                }
                continue;
            }
            if (q != AV_ERR_OK) {
                decoderError = true;
                error = "查询解码输出失败（code=" + std::to_string(static_cast<int>(q)) + "）";
                break;
            }
            OH_AVBuffer *ob = OH_AudioCodec_GetOutputBuffer(ctx->codec, outIdx);
            if (ob == nullptr) {
                OH_AudioCodec_FreeOutputBuffer(ctx->codec, outIdx);
                continue;
            }
            OH_AVCodecBufferAttr attr{};
            const OH_AVErrCode ar = OH_AVBuffer_GetBufferAttr(ob, &attr);
            const uint8_t *addr = OH_AVBuffer_GetAddr(ob);
            if (ar == AV_ERR_OK && attr.size > 0 && addr != nullptr) {
                std::vector<float> chunk;
                const AppendResult conv = appendAsFloat(addr, static_cast<size_t>(attr.size),
                                                        ctx->bits, ctx->channels, chunk);
                if (conv != AppendResult::kOk) {
                    error = conv == AppendResult::kBadPlanarLayout
                                ? "planar 输出布局异常"
                                : "解码输出采样格式不可识别";
                    decoderError = true;
                } else {
                    const size_t frames = chunk.size() / static_cast<size_t>(ctx->channels);
                    if (attr.pts >= 0) {
                        const double outMs = static_cast<double>(attr.pts) / 1000.0;
                        if (firstOutPtsMs < 0 && firstInputPtsUs >= 0) {
                            const double inMs = static_cast<double>(firstInputPtsUs) / 1000.0;
                            if (std::fabs(outMs - inMs) > 2000.0) {
                                // 有些解码器/容器会把 seek 后的 PTS 重置成相对时间；
                                // 首包与 demuxer PTS 对不上时，改用自己的时钟。
                                outputPtsReliable = false;
                            }
                        } else if (clockMs >= 0 && std::fabs(outMs - clockMs) > 2000.0) {
                            outputPtsReliable = false;
                        }
                    } else {
                        outputPtsReliable = false;
                    }
                    const double startMs = outputPtsReliable && attr.pts >= 0
                                               ? static_cast<double>(attr.pts) / 1000.0
                                               : (clockMs >= 0
                                                      ? clockMs
                                                      : (firstInputPtsUs >= 0
                                                             ? static_cast<double>(firstInputPtsUs) / 1000.0
                                                             : static_cast<double>(targetMs)));
                    if (firstOutPtsMs < 0) firstOutPtsMs = static_cast<int64_t>(startMs);
                    totalFrames += static_cast<int64_t>(frames);

                    int64_t skip = 0;
                    if (startMs < targetMs) {
                        skip = static_cast<int64_t>(std::ceil(
                            (static_cast<double>(targetMs) - startMs) * ctx->sampleRate / 1000.0));
                        if (skip < 0) skip = 0;
                    }
                    for (size_t f = static_cast<size_t>(skip); f < frames; ++f) {
                        float sum = 0.0f;
                        for (int32_t ch = 0; ch < ctx->channels; ++ch) {
                            sum += chunk[f * static_cast<size_t>(ctx->channels) +
                                         static_cast<size_t>(ch)];
                        }
                        mono.push_back(sum / static_cast<float>(ctx->channels));
                        if (static_cast<int64_t>(mono.size()) >= needFrames) break;
                    }
                    clockMs = startMs + static_cast<double>(frames) * 1000.0 / ctx->sampleRate;
                    progressed = true;
                }
            }
            if (ar == AV_ERR_OK && (attr.flags & AVCODEC_BUFFER_FLAGS_EOS)) {
                eosOut = true;
            }
            OH_AudioCodec_FreeOutputBuffer(ctx->codec, outIdx);
            if (decoderError) break;
        }
        if (decoderError) break;
        if (eosOut) break;

        const int64_t now = nowMs();
        if (now >= deadline) {
            seg.timeout = true;
            error = "解码超时（15s）";
            break;
        }
        if (now - lastRssCheck >= kDecodeSampleStepMs) {
            lastRssCheck = now;
            noteRssPeak(&jobRssPeak);
        }
        if (!progressed) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }

    seg.decodeWallMs = nowMs() - t0;
    seg.decodedAudioMs = totalFrames * 1000 / ctx->sampleRate;
    const int64_t firstPts = firstOutPtsMs >= 0
                                 ? firstOutPtsMs
                                 : (firstInputPtsUs >= 0 ? firstInputPtsUs / 1000 : -1);
    seg.firstPtsMs = firstPts;
    seg.preRollMs = firstPts >= 0 && targetMs > firstPts ? targetMs - firstPts : 0;
    seg.fallback = seg.preRollMs > kMinSeekToleranceMs;
    if (error.empty() && static_cast<int64_t>(mono.size()) < needFrames) {
        error = "解码出的音频不足窗口长度";
    }
    if (!error.empty()) seg.error = error;
    seg.ok = error.empty();
    if (!mono.empty()) {
        computeFeatures(mono, ctx->sampleRate, &seg, &seg.featureMs);
    }
    noteRssPeak(&jobRssPeak);
    return seg;
}

std::string jStr(const std::string &s) {
    std::string out;
    out.reserve(s.size() + 8);
    out.push_back('"');
    for (char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (static_cast<unsigned char>(c) < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned char>(c));
                    out += buf;
                } else {
                    out.push_back(c);
                }
        }
    }
    out.push_back('"');
    return out;
}

double round6(double v) {
    if (!std::isfinite(v)) return 0.0;
    return std::round(v * 1000000.0) / 1000000.0;
}

}  // namespace

std::string SnippetResult::toJson() const {
    std::string out;
    out.reserve(2048);
    out += "{";
    out += "\"ok\":" + std::string(ok ? "true" : "false");
    out += ",\"code\":" + std::to_string(code);
    out += ",\"message\":" + jStr(message);
    out += ",\"durationMs\":" + std::to_string(durationMs);
    out += ",\"sampleRate\":" + std::to_string(sampleRate);
    out += ",\"channels\":" + std::to_string(channels);
    out += ",\"bits\":" + std::to_string(bits);
    out += ",\"setupMs\":" + std::to_string(setupMs);
    out += ",\"wallMs\":" + std::to_string(wallMs);
    out += ",\"rssBeforeKb\":" + std::to_string(rssBeforeKb);
    out += ",\"rssAfterKb\":" + std::to_string(rssAfterKb);
    out += ",\"rssPeakKb\":" + std::to_string(rssPeakKb);
    out += ",\"queuedMs\":" + std::to_string(queuedMs);
    out += ",\"activeAtStart\":" + std::to_string(activeAtStart);
    out += ",\"peakActive\":" + std::to_string(peakActive);
    out += ",\"segments\":[";
    for (size_t i = 0; i < segments.size(); ++i) {
        const SnippetSegment &s = segments[i];
        if (i > 0) out += ",";
        out += "{";
        out += "\"ok\":" + std::string(s.ok ? "true" : "false");
        out += ",\"fallback\":" + std::string(s.fallback ? "true" : "false");
        out += ",\"truncated\":" + std::string(s.truncated ? "true" : "false");
        out += ",\"timeout\":" + std::string(s.timeout ? "true" : "false");
        out += ",\"positionPercent\":" + std::to_string(s.positionPercent);
        out += ",\"targetMs\":" + std::to_string(s.targetMs);
        out += ",\"firstPtsMs\":" + std::to_string(s.firstPtsMs);
        out += ",\"preRollMs\":" + std::to_string(s.preRollMs);
        out += ",\"decodedAudioMs\":" + std::to_string(s.decodedAudioMs);
        out += ",\"decodeWallMs\":" + std::to_string(s.decodeWallMs);
        out += ",\"featureMs\":" + std::to_string(s.featureMs);
        out += ",\"bpm\":" + std::to_string(round6(s.bpm));
        out += ",\"energy\":" + std::to_string(round6(s.energy));
        out += ",\"spectralCentroidHz\":" + std::to_string(round6(s.spectralCentroidHz));
        out += ",\"zcr\":" + std::to_string(round6(s.zcr));
        out += ",\"error\":" + jStr(s.error);
        out += "}";
    }
    out += "]}";
    return out;
}

SnippetResult extractSnippets(const std::string &input,
                              bool isUrl,
                              int32_t snippetMs,
                              int64_t durationHintMs,
                              const volatile bool *cancel) {
    SnippetResult r;
    const int64_t jobStart = nowMs();
    if (snippetMs < 1000) snippetMs = 10000;
    if (snippetMs > 30000) snippetMs = 30000;
    r.rssBeforeKb = readRssKb();
    noteRssPeak(nullptr);

    // 并发闸门：OH_AudioCodec / 系统解码器不是免费的，POC 固定最多 2 路。
    {
        std::unique_lock<std::mutex> lock(gPocMutex);
        r.activeAtStart = gPocActive;
        const int64_t q0 = nowMs();
        gPocCv.wait(lock, [] { return gPocActive < kMaxConcurrent; });
        r.queuedMs = nowMs() - q0;
        gPocActive++;
        if (gPocActive > gPocPeakActive) gPocPeakActive = gPocActive;
    }
    auto release = []() {
        std::lock_guard<std::mutex> lock(gPocMutex);
        gPocActive--;
        gPocCv.notify_one();
    };

    DecodeCtx ctx;
    std::string openError;
    const int64_t setupStart = nowMs();
    if (!openCtx(input, isUrl, durationHintMs, &openError, &ctx)) {
        r.code = 1;
        r.message = openError;
        r.setupMs = nowMs() - setupStart;
        r.wallMs = nowMs() - jobStart;
        r.rssAfterKb = readRssKb();
        r.rssPeakKb = gPocPeakRssKb.load();
        r.peakActive = gPocPeakActive;
        release();
        return r;
    }
    r.setupMs = nowMs() - setupStart;
    r.durationMs = ctx.durationMs;
    r.sampleRate = ctx.sampleRate;
    r.channels = ctx.channels;
    r.bits = ctx.bits;

    const int64_t targets[3] = {
        0,
        ctx.durationMs * 45 / 100,
        std::max<int64_t>(0, ctx.durationMs - snippetMs),
    };
    const int32_t percents[3] = {0, 45, 100};
    for (int i = 0; i < 3; ++i) {
        if (cancel != nullptr && *cancel) {
            SnippetSegment seg;
            seg.positionPercent = percents[i];
            seg.targetMs = targets[i];
            seg.error = "已取消";
            r.segments.push_back(seg);
            continue;
        }
        r.segments.push_back(decodeSegment(&ctx, targets[i], snippetMs, percents[i], i > 0, cancel));
    }
    closeCtx(&ctx);
    r.rssAfterKb = readRssKb();
    noteRssPeak(nullptr);
    r.rssPeakKb = gPocPeakRssKb.load();
    r.peakActive = gPocPeakActive;
    r.wallMs = nowMs() - jobStart;
    r.ok = !r.segments.empty();
    for (const SnippetSegment &s : r.segments) {
        if (!s.ok) r.ok = false;
    }
    if (!r.ok && r.message.empty()) {
        r.message = "至少一个片段未通过（详见 segments）";
    }
    release();
    return r;
}

}  // namespace lxeq

#ifndef LX_SNIPPET_PIPELINE_H
#define LX_SNIPPET_PIPELINE_H

#include <cstdint>
#include <string>
#include <vector>

namespace lxeq {

/** 一段被抽到的 10 秒窗口（POC：只算 4 个标量，不做 YAMNet 推理） */
struct SnippetSegment {
    bool ok = false;
    bool fallback = false;
    bool truncated = false;
    bool timeout = false;
    int32_t positionPercent = 0;
    int64_t targetMs = 0;
    /** 首个解码输出（或解封装输入）的 PTS；seek 失败从头解码时这里会是 0 附近 */
    int64_t firstPtsMs = -1;
    int64_t preRollMs = 0;
    /** 整个窗口实际解码出来的音频时长（含 pre-roll / 从头解码的部分） */
    int64_t decodedAudioMs = 0;
    int64_t decodeWallMs = 0;
    int64_t featureMs = 0;
    double bpm = 0.0;
    double energy = 0.0;
    double spectralCentroidHz = 0.0;
    double zcr = 0.0;
    std::string error;
};

struct SnippetResult {
    bool ok = false;
    int32_t code = 0;
    std::string message;
    int64_t durationMs = 0;
    int32_t sampleRate = 0;
    int32_t channels = 0;
    int32_t bits = 0;
    int64_t setupMs = 0;
    int64_t wallMs = 0;
    int64_t rssBeforeKb = 0;
    int64_t rssAfterKb = 0;
    int64_t rssPeakKb = 0;
    int64_t queuedMs = 0;
    int32_t activeAtStart = 0;
    int32_t peakActive = 0;
    std::vector<SnippetSegment> segments;

    std::string toJson() const;
};

/**
 * 纯 native 的 POC：对本地文件或网络 URL 解码 3 段（0 / 45% / 尾）各 snippetMs，
 * 并计算 BPM / RMS 能量 / 频谱质心 / 过零率。
 *
 * - 不依赖音效开关，不经过 AudioSuite，不写 WAV；
 * - 同步模式 OH_AudioCodec + OH_AVDemuxer，在线程池的工作线程里跑；
 * - 只做 POC 需要的统计，不进入任何推荐打分。
 */
SnippetResult extractSnippets(const std::string &input,
                              bool isUrl,
                              int32_t snippetMs,
                              int64_t durationHintMs,
                              const volatile bool *cancel);

}  // namespace lxeq

#endif  // LX_SNIPPET_PIPELINE_H

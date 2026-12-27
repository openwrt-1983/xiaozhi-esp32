#include "radio_player.h"

#include <algorithm>
#include <chrono>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include <esp_ae_rate_cvt.h>
#include <esp_http_client.h>
#include <esp_log.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#include "audio_codec.h"
#include "board.h"
#include "m3u8_player.h"
#include "mp3_player.h"
#include "m4a_player.h"
#include "flac_player.h"

#define TAG "RadioPlayer"

bool RadioPlayer_IsStopped(unsigned generation) {
    return RadioPlayer::GetInstance().IsStopped(generation);
}

RadioPlayer& RadioPlayer::GetInstance() {
    static RadioPlayer player;
    return player;
}

bool RadioPlayer::IsStopped(unsigned generation) const {
    return generation != generation_.load();
}

bool RadioPlayer::CheckStopped(unsigned generation) const {
    return IsStopped(generation);
}

namespace {
struct RadioTaskContext {
    RadioPlayer* player;
    unsigned generation;
    std::string name;
    std::string url;
};

// 格式检测：m3u8 / mp3 / m4a / flac / unknown
enum class Format { M3U8, MP3, M4A, FLAC, Unknown };

Format DetectFormat(const std::string& url) {
    auto lower = url;
    std::transform(lower.begin(), lower.end(), lower.begin(), [](unsigned char c) { return std::tolower(c); });
    if (lower.find(".m3u8") != std::string::npos) return Format::M3U8;
    if (lower.find(".mp3") != std::string::npos) return Format::MP3;
    if (lower.find(".m4a") != std::string::npos || lower.find(".aac") != std::string::npos)
        return Format::M4A;
    if (lower.find(".flac") != std::string::npos) return Format::FLAC;
    return Format::Unknown;
}

// 预读首字节嗅探格式（无后缀的 URL 用）
// 流前面可能有非音频数据（元数据/自定义头），所以多读一些字节搜索同步字
Format SniffFormat(const std::string& url) {
    esp_http_client_config_t config = {};
    config.url = url.c_str();
    config.timeout_ms = 5000;
    config.buffer_size = 4096;
    config.user_agent = "xiaozhi-esp32-radio/1.0";
    esp_http_client_handle_t client = esp_http_client_init(&config);
    if (!client) return Format::Unknown;
    if (esp_http_client_open(client, 0) != ESP_OK) {
        esp_http_client_close(client);
        esp_http_client_cleanup(client);
        return Format::Unknown;
    }
    // 读 4KB，搜索同步字（流前面可能有非音频数据）
    static uint8_t buf[4096];
    int n = esp_http_client_read(client, (char*)buf, sizeof(buf));
    esp_http_client_close(client);
    esp_http_client_cleanup(client);
    if (n < 2) return Format::Unknown;
    // 搜索 ADTS/AAC 同步字 0xFF 0xF?
    for (int i = 0; i + 1 < n; i++) {
        if (buf[i] == 0xFF && (buf[i+1] & 0xF6) == 0xF0) return Format::M4A;
    }
    // 搜索 MP3 帧同步 0xFF 0xE?
    for (int i = 0; i + 1 < n; i++) {
        if (buf[i] == 0xFF && (buf[i+1] & 0xE0) == 0xE0) return Format::MP3;
    }
    // 搜索 TS 流同步 0x47
    for (int i = 0; i < n; i++) {
        if (buf[i] == 0x47) return Format::M3U8;
    }
    return Format::Unknown;
}
} // namespace

void RadioPlayer::Play(const std::string& name, const std::string& url) {
    if (url.empty()) return;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        ++generation_;
        paused_ = false;
        cv_.notify_all();
    }
    auto generation = generation_.load();
    auto* ctx = new RadioTaskContext{this, generation, name, url};
    ESP_LOGI(TAG, "Play: %s (%s), gen=%u", name.c_str(), url.c_str(), generation);
    if (xTaskCreate([](void* arg) {
            auto* ctx = static_cast<RadioTaskContext*>(arg);
            ctx->player->Run(ctx->generation, ctx->name, ctx->url);
            delete ctx;
            vTaskDelete(nullptr);
        }, "radio_play", 6144, ctx, 5, nullptr) != pdPASS) {
        delete ctx;
        ESP_LOGE(TAG, "Cannot create radio task");
    }
}

void RadioPlayer::Run(unsigned generation, const std::string& name, std::string url) {
    auto* codec = Board::GetInstance().GetAudioCodec();
    if (!codec) return;
    codec->EnableOutput(true);
    codec->Start();

    // 共享输出回调：暂停等待 + 立体声下混 + 重采样 + I2S
    esp_ae_rate_cvt_handle_t resampler = nullptr;
    auto output = [&](std::vector<int16_t>& pcm, const esp_audio_dec_info_t& info) {
        while (paused_.load() && !IsStopped(generation)) {
            std::unique_lock<std::mutex> lock(mutex_);
            cv_.wait_for(lock, std::chrono::milliseconds(100));
        }
        if (IsStopped(generation) || !codec->output_enabled() || pcm.empty()) return;
        if (info.channel == 2) {
            std::vector<int16_t> mono(pcm.size() / 2);
            for (size_t i = 0; i < mono.size(); ++i) {
                mono[i] = (int16_t)(((int32_t)pcm[i * 2] + pcm[i * 2 + 1]) / 2);
            }
            pcm = std::move(mono);
        }
        if (info.sample_rate != (uint32_t)codec->output_sample_rate()) {
            if (!resampler) {
                esp_ae_rate_cvt_cfg_t rate_cfg = {};
                rate_cfg.src_rate = info.sample_rate;
                rate_cfg.dest_rate = codec->output_sample_rate();
                rate_cfg.channel = 1;
                rate_cfg.bits_per_sample = 16;
                rate_cfg.complexity = 2;
                rate_cfg.perf_type = ESP_AE_RATE_CVT_PERF_TYPE_MEMORY;
                esp_ae_rate_cvt_open(&rate_cfg, &resampler);
            }
            if (resampler) {
                uint32_t max_samples = 0;
                esp_ae_rate_cvt_get_max_out_sample_num(resampler, pcm.size(), &max_samples);
                std::vector<int16_t> converted(max_samples);
                uint32_t actual = max_samples;
                esp_ae_rate_cvt_process(resampler, (esp_ae_sample_t)pcm.data(), pcm.size(),
                                         (esp_ae_sample_t)converted.data(), &actual);
                converted.resize(actual);
                pcm = std::move(converted);
            }
        }
        if (!pcm.empty()) codec->OutputData(pcm);
    };

    Format fmt = DetectFormat(url);
    if (fmt == Format::Unknown) {
        ESP_LOGI(TAG, "No extension in URL, sniffing format: %s", url.c_str());
        fmt = SniffFormat(url);
    }
    ESP_LOGI(TAG, "Detected format: %s", fmt == Format::M3U8 ? "m3u8" :
             fmt == Format::MP3 ? "mp3" : fmt == Format::M4A ? "m4a" :
             fmt == Format::FLAC ? "flac" : "unknown");
    bool ok = false;
    switch (fmt) {
        case Format::M3U8:
            M3u8Player::Run(url, output, generation);
            ok = true;
            break;
        case Format::MP3:
            Mp3Player::Run(url, output, generation);
            ok = true;
            break;
        case Format::M4A:
            M4aPlayer::Run(url, output, generation);
            ok = true;
            break;
        case Format::FLAC:
            FlacPlayer::Run(url, output, generation);
            ok = true;
            break;
        default:
            ESP_LOGE(TAG, "Unknown format for %s", url.c_str());
            break;
    }

    if (resampler) esp_ae_rate_cvt_close(resampler);
    if (!IsStopped(generation) && !ok) {
        ESP_LOGE(TAG, "Radio playback failed for %s", name.c_str());
    }
    if (!IsStopped(generation)) codec->EnableOutput(false);
}

void RadioPlayer::Pause() {
    std::lock_guard<std::mutex> lock(mutex_);
    paused_ = true;
}

void RadioPlayer::Resume() {
    std::lock_guard<std::mutex> lock(mutex_);
    paused_ = false;
    cv_.notify_all();
}

void RadioPlayer::Stop() {
    std::lock_guard<std::mutex> lock(mutex_);
    ++generation_;
    paused_ = false;
    cv_.notify_all();
    if (auto* codec = Board::GetInstance().GetAudioCodec()) codec->EnableOutput(false);
}
RadioPlayer::RadioPlayer() = default;

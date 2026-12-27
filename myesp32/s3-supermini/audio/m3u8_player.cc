#include "m3u8_player.h"

#include <algorithm>
#include <cctype>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

#include <esp_audio_dec.h>
#include <esp_audio_dec_default.h>
#include <esp_heap_caps.h>
#include <esp_http_client.h>
#include <esp_log.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#define TAG "M3u8Player"

namespace {
constexpr size_t kMaxPlaylist = 16384;

std::string Trim(std::string value) {
    auto first = std::find_if_not(value.begin(), value.end(), [](unsigned char c) { return std::isspace(c); });
    auto last = std::find_if_not(value.rbegin(), value.rend(), [](unsigned char c) { return std::isspace(c); }).base();
    return first < last ? std::string(first, last) : std::string();
}

std::string ResolveUrl(const std::string& base, const std::string& ref) {
    auto scheme = base.find("://");
    if (scheme == std::string::npos) return ref;
    if (ref.rfind("http://", 0) == 0 || ref.rfind("https://", 0) == 0) return ref;
    auto host_start = scheme + 3;
    auto path_start = base.find('/', host_start);
    if (path_start == std::string::npos) return base.substr(0, host_start) + "/" + ref;
    if (!ref.empty() && ref[0] == '/') return base.substr(0, host_start) + ref;
    auto slash = base.rfind('/', path_start);
    return base.substr(0, slash == std::string::npos ? path_start : slash + 1) + ref;
}

bool FetchPlaylist(const std::string& url, std::vector<uint8_t>& data) {
    data.clear();
    esp_http_client_config_t config = {};
    config.url = url.c_str();
    config.timeout_ms = 1000;
    config.buffer_size = 2048;  // 播放列表是短文本，2KB 缓冲省堆
    config.user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
    esp_http_client_handle_t client = esp_http_client_init(&config);
    if (!client) return false;
    esp_err_t err = esp_http_client_open(client, 0);
    if (err != ESP_OK) {
        ESP_LOGW(TAG, "FetchPlaylist: open=%d url=%s", (int)err, url.c_str());
        esp_http_client_close(client);
        esp_http_client_cleanup(client);
        return false;
    }
    if (esp_http_client_fetch_headers(client) < 0) {
        ESP_LOGW(TAG, "FetchPlaylist: fetch_headers failed url=%s", url.c_str());
        esp_http_client_close(client);
        esp_http_client_cleanup(client);
        return false;
    }
    std::vector<uint8_t> chunk(1024);
    while (true) {
        int n = esp_http_client_read(client, reinterpret_cast<char*>(chunk.data()), chunk.size());
        if (n == -ESP_ERR_HTTP_EAGAIN) continue;  // 临时无数据，可重试（官方语义）
        if (n <= 0) break;
        if (data.size() + (size_t)n > kMaxPlaylist) break;
        data.insert(data.end(), chunk.begin(), chunk.begin() + n);
    }
    esp_http_client_close(client);
    esp_http_client_cleanup(client);
    return !data.empty();
}

bool SelectSegment(const std::string& playlist_url, std::string& segment_url) {
    std::vector<uint8_t> bytes;
    if (!FetchPlaylist(playlist_url, bytes)) return false;
    std::string text(bytes.begin(), bytes.end());
    if (text.compare(0, 7, "#EXTM3U") != 0) {
        ESP_LOGE(TAG, "Not an m3u8 playlist");
        return false;
    }
    std::vector<std::string> refs;
    size_t pos = 0;
    while (pos < text.size()) {
        auto end = text.find('\n', pos);
        std::string line = Trim(text.substr(pos, end == std::string::npos ? std::string::npos : end - pos));
        pos = end == std::string::npos ? text.size() : end + 1;
        if (line.empty() || line[0] == '#') continue;
        refs.push_back(line);
    }
    if (refs.empty()) return false;
    segment_url = ResolveUrl(playlist_url, refs.back());
    return true;
}

// 流式 TS 解码器：HTTP 响应增量读取，188 字节 TS 包边到边解析，
// 抽 AAC PES → 拆 ADTS 帧 → 喂解码器。不缓存整篇分片，PES 累积上限 12KB。
// 参考 trip5/ehRadio I2S_Audio 无 PSRAM 降级方案（processWebStreamTS + ts_parsePacket）。
void StreamTsDecode(esp_http_client_handle_t client,
                    const uint8_t* prefix, int prefix_len,
                    esp_audio_dec_handle_t decoder,
                    const std::function<void(std::vector<int16_t>&,
                                           const esp_audio_dec_info_t&)>& output,
                    const std::function<bool()>& is_stopped) {
    uint16_t aac_pid = 0x1FFF;
    uint16_t pmt_pid = 0x1FFF;
    bool pmt_parsed = false;
    static uint8_t ts_packet[188];
    int ts_ptr = 0;
    std::vector<uint8_t> pes;
    // 复用解码输出缓冲：旧写法每 ADTS 帧 new/free 一个 16KB vector（~21 帧/秒）
    std::vector<int16_t> pcm(8192);
    // 【关键】pes_pos 必须声明在 lambda 外：它是跨 TS 包的消费进度，
    // 放 lambda 内会每次调用清零，导致重复解码同一批帧（音频重复/杂音）
    size_t pes_pos = 0;

    auto decode_adts = [&]() {
        while (pes_pos + 7 <= pes.size()) {
            if (pes[pes_pos] != 0xFF || (pes[pes_pos + 1] & 0xF6) != 0xF0) break;
            size_t frame_len = ((size_t)(pes[pes_pos + 3] & 0x03) << 11) |
                               ((size_t)pes[pes_pos + 4] << 3) | (pes[pes_pos + 5] >> 5);
            if (frame_len < 7 || pes_pos + frame_len > pes.size()) break;
            esp_audio_dec_in_raw_t raw = {};
            raw.buffer = const_cast<uint8_t*>(pes.data() + pes_pos);
            raw.len = frame_len;
            esp_audio_dec_out_frame_t frame = {};
            frame.buffer = (uint8_t*)pcm.data();
            frame.len = 8192 * sizeof(int16_t);  // 常量满容量，resize 只收缩
            esp_audio_dec_info_t info = {};
            esp_err_t ret = esp_audio_dec_process(decoder, &raw, &frame);
            if (ret == ESP_AUDIO_ERR_OK) esp_audio_dec_get_info(decoder, &info);
            if (ret != ESP_AUDIO_ERR_OK) { ESP_LOGW(TAG, "AAC decode failed: %d", ret); break; }
            size_t decoded = frame.decoded_size / sizeof(int16_t);
            if (decoded > 0) {
                pcm.resize(decoded);
                output(pcm, info);
                pcm.resize(8192);  // 恢复尺寸复用（容量不变，无分配）
            }
            pes_pos += frame_len;
        }
        // compact：已消费前缀攒够 6KB，或未消费数据超 12KB 上限时一次清掉
        //（摊销 memmove；erase 后 pes_pos 归零，保持消费进度与缓冲起点对齐）
        size_t pending = pes.size() - pes_pos;
        if (pes_pos >= 6144 || (pes_pos > 0 && pending > 12288)) {
            pes.erase(pes.begin(), pes.begin() + pes_pos);
            pes_pos = 0;
        }
        // 兜底：pes_pos==0（无同步字垃圾）导致超限时截断尾部
        if (pes.size() - pes_pos > 12288) {
            pes.erase(pes.begin() + pes_pos, pes.begin() + pes_pos + (pes.size() - pes_pos - 12288));
        }
    };

    auto process_packet = [&](const uint8_t* p) {
        if (p[0] != 0x47) return;
        uint16_t pid = ((p[1] & 0x1F) << 8) | p[2];
        bool pusi = (p[1] & 0x40) != 0;
        int afc = (p[3] >> 4) & 0x03;
        int payload_start = 4;
        if (afc & 0x02) { int af_len = p[4]; payload_start = 5 + af_len; }
        if (payload_start >= 188) return;
        if (pid == 0 && pusi && pmt_pid == 0x1FFF) {
            int ss = payload_start + 1;
            if (ss + 12 > 188) return;
            int slen = 4 + (((p[ss + 1] & 0x0F) << 8) | p[ss + 2]);
            // PAT 条目：program_number(2B) + PMT_PID(2B)，4 字节对齐。
            // PID 13 位在条目 [i+2],[i+3]（原代码误取 [i+1],[i+2] 偏移错 1 字节，
            // 中国之声流 PMT 实际在 PID 0x1001，错位解析成 0x01F0 永远匹配不上 → 无声）
            for (int i = ss + 8; i + 4 <= std::min(payload_start + slen, 188); i += 4)
                pmt_pid = ((p[i + 2] & 0x1F) << 8) | p[i + 3];
            return;
        }
        if (pid == pmt_pid && pusi && !pmt_parsed) {
            int ss = payload_start + 1;
            if (ss + 12 > 188) return;
            int slen = 4 + (((p[ss + 1] & 0x0F) << 8) | p[ss + 2]);
            int end = std::min(payload_start + slen, 188);
            int i = ss + 12;
            uint16_t info_len = ((p[ss + 10] << 8) | p[ss + 11]) & 0x0FFF;
            i += info_len;
            for (; i + 4 <= end;) {
                uint8_t type = p[i];
                uint16_t es_pid = ((p[i + 1] & 0x1F) << 8) | p[i + 2];
                if (type == 0x0F) { aac_pid = es_pid; break; }
                i += 5 + (((p[i + 3] << 8) | p[i + 4]) & 0x0FFF);
            }
            pmt_parsed = true;
            return;
        }
        if (pid == aac_pid && aac_pid != 0x1FFF && payload_start < 188) {
            // OOM 防御：同 mp3/m4a——碎片化堆上 insert 扩容失败直接 abort
            //（无日志）。扩容前预检最大连续块，拿不出先压缩已消费前缀，
            // 仍不够丢数据降级续播：宁可掉一段音频，不炸机。
            size_t pkt_len = 188 - payload_start;
            size_t need = pes.size() + pkt_len;
            if (need > pes.capacity()) {
                if (pes_pos > 0) {
                    pes.erase(pes.begin(), pes.begin() + pes_pos);
                    pes_pos = 0;
                    need = pes.size() + pkt_len;
                }
                if (need > pes.capacity() &&
                    heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT) < need) {
                    size_t keep = std::max((size_t)12288, pes.capacity() - pkt_len);
                    size_t pending = pes.size();  // pes_pos 已归零
                    if (pending > keep) {
                        pes.erase(pes.begin(), pes.begin() + (pending - keep));
                        ESP_LOGW(TAG, "Heap fragmented: drop %u bytes, continue streaming",
                                 (unsigned)(pending - keep));
                    } else {
                        vTaskDelay(pdMS_TO_TICKS(20));
                        return;  // 本包不入缓冲，下个包继续
                    }
                }
            }
            pes.insert(pes.end(), p + payload_start, p + 188);
            decode_adts();
        }
    };

    auto feed = [&](const uint8_t* data, int len) {
        int pos = 0;
        while (pos < len) {
            int space = 188 - ts_ptr;
            int take = std::min(space, len - pos);
            memcpy(ts_packet + ts_ptr, data + pos, take);
            ts_ptr += take;
            pos += take;
            if (ts_ptr < 188) continue;
            ts_ptr = 0;
            process_packet(ts_packet);
        }
    };

    feed(prefix, prefix_len);
    static uint8_t chunk[1024];
    while (!is_stopped()) {
        int n = esp_http_client_read(client, (char*)chunk, sizeof(chunk));
        if (n == -ESP_ERR_HTTP_EAGAIN) continue;  // 临时无数据，可重试
        if (n <= 0) break;
        feed(chunk, n);
    }
    decode_adts();
}
} // namespace

void M3u8Player::Run(const std::string& url,
                     const std::function<void(std::vector<int16_t>&,
                                              const esp_audio_dec_info_t&)>& output,
                     unsigned generation) {
    static std::once_flag register_once;
    std::call_once(register_once, [] { esp_audio_dec_register_default(); });

    auto is_stopped = [generation]() -> bool {
        extern bool RadioPlayer_IsStopped(unsigned gen);
        return RadioPlayer_IsStopped(generation);
    };

    // AAC 预检：voaac 需 ~51.2KB 连续内存（官方 README）。碎片化堆中最大连续块
    // 不足时直接放弃（实测 free=93KB 但 largest=18KB 时 open 必败），
    // 3 次徒劳的大块分配尝试只会加剧碎片。HLS 无 MP3 回退，此路径下无法出声，
    // 由上层断流重连循环定期重试（一旦碎片缓解即自动恢复）。
    if (heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT) < 52 * 1024) {
        ESP_LOGW(TAG, "Skip AAC decoder: largest block < 52KB (free=%u, largest=%u)",
                 (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT),
                 (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT));
        return;
    }

    // 开 AAC 解码器：C3 无 PSRAM，voaac 初始化需一大块连续内存（官方 README：AAC-LC 需 51.2KB）。
    // aac_plus_enable 必须关：电台 HLS/ADTS 流均为 AAC-LC（实测中国之声 44.1kHz LC），
    // HE-AAC 的 SBR 缓冲会把内存需求推到 51KB 以上，碎片化堆里拿不出整块导致
    // "no enough memory for AAC buffer"（堆空闲 94KB 仍失败的真因）。
    esp_aac_dec_cfg_t aac_cfg = {};
    aac_cfg.aac_plus_enable = false;
    esp_audio_dec_cfg_t cfg = {ESP_AUDIO_TYPE_AAC, &aac_cfg, sizeof(aac_cfg)};
    esp_audio_dec_handle_t decoder = nullptr;
    for (int attempt = 0; attempt < 3; ++attempt) {
        if (esp_audio_dec_open(&cfg, &decoder) == ESP_AUDIO_ERR_OK && decoder) break;
        decoder = nullptr;
        if (attempt == 2 || is_stopped()) break;
        // 打印堆诊断：空闲总量 + 最大连续块，区分「堆不够」与「碎片化」
        ESP_LOGW(TAG, "Cannot open AAC decoder (attempt %d/3), free=%u largest=%u, retry in 800ms",
                 attempt + 1,
                 (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT),
                 (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT));
        vTaskDelay(pdMS_TO_TICKS(800));
    }
    if (!decoder) {
        ESP_LOGE(TAG, "Cannot open AAC decoder, free=%u largest=%u",
                 (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT),
                 (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT));
        return;
    }

    std::string previous_segment;
    int failures = 0;
    while (!is_stopped() && failures < 3) {
        std::string segment;
        if (!SelectSegment(url, segment)) {
            ESP_LOGW(TAG, "SelectSegment failed (%d/%d)", failures + 1, 3);
            if (++failures >= 3) break;
            vTaskDelay(pdMS_TO_TICKS(2000));
            continue;
        }
        failures = 0;
        ESP_LOGI(TAG, "Selected segment: %s", segment.c_str());
        if (segment == previous_segment) {
            std::vector<uint8_t> list;
            if (FetchPlaylist(url, list)) {
                std::string text(list.begin(), list.end());
                std::vector<std::string> refs;
                size_t pos = 0;
                while (pos < text.size()) {
                    auto end = text.find('\n', pos);
                    auto line = Trim(text.substr(pos, end == std::string::npos ? std::string::npos : end - pos));
                    pos = end == std::string::npos ? text.size() : end + 1;
                    if (!line.empty() && line[0] != '#') refs.push_back(line);
                }
                if (refs.size() >= 2 && segment == ResolveUrl(url, refs.back())) {
                    segment = ResolveUrl(url, refs[refs.size() - 2]);
                }
            }
        }
        if (segment == previous_segment) {
            vTaskDelay(pdMS_TO_TICKS(1000));
            continue;
        }
        previous_segment = segment;

        esp_http_client_config_t sconfig = {};
        sconfig.url = segment.c_str();
        sconfig.timeout_ms = 1000;
        sconfig.buffer_size = 2048;  // TS 包 188B，2KB 缓冲足够省堆
        sconfig.user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
        esp_http_client_handle_t sclient = esp_http_client_init(&sconfig);
        if (!sclient || esp_http_client_open(sclient, 0) != ESP_OK ||
            esp_http_client_fetch_headers(sclient) < 0) {
            if (sclient) { esp_http_client_close(sclient); esp_http_client_cleanup(sclient); }
            vTaskDelay(pdMS_TO_TICKS(1000));
            continue;
        }
        int sstatus = esp_http_client_get_status_code(sclient);
        if (sstatus != 200) {
            ESP_LOGW(TAG, "Segment fetch failed: %s (status=%d)", segment.c_str(), sstatus);
            failures++;
            esp_http_client_close(sclient);
            esp_http_client_cleanup(sclient);
            if (failures >= 3) break;
            vTaskDelay(pdMS_TO_TICKS(1000));
            continue;
        }
        ESP_LOGI(TAG, "Streaming %s", segment.c_str());
        uint8_t prefix[1] = {0};
        int prefix_len = esp_http_client_read(sclient, (char*)prefix, 1);
        bool is_ts = (prefix_len == 1 && prefix[0] == 0x47);
        if (is_ts) {
            StreamTsDecode(sclient, prefix, prefix_len, decoder, output, is_stopped);
        } else {
            // 裸 AAC/ADTS 分片
            std::vector<uint8_t> raw(prefix, prefix + prefix_len);
            static uint8_t rchunk[4096];
            while (true) {
                int rn = esp_http_client_read(sclient, (char*)rchunk, sizeof(rchunk));
                if (rn == -ESP_ERR_HTTP_EAGAIN) continue;  // 临时无数据，可重试
                if (rn <= 0) break;
                raw.insert(raw.end(), rchunk, rchunk + rn);
            }
            std::vector<int16_t> pcm(8192);
            esp_audio_dec_in_raw_t raw_in = {};
            raw_in.buffer = raw.data();
            raw_in.len = raw.size();
            esp_audio_dec_out_frame_t frame = {};
            frame.buffer = (uint8_t*)pcm.data();
            frame.len = pcm.size() * sizeof(int16_t);
            esp_audio_dec_info_t info = {};
            while (raw_in.len > 0 && !is_stopped()) {
                frame.decoded_size = 0;
                esp_err_t ret = esp_audio_dec_process(decoder, &raw_in, &frame);
                if (ret == ESP_AUDIO_ERR_OK) esp_audio_dec_get_info(decoder, &info);
                if (ret != ESP_AUDIO_ERR_OK || raw_in.consumed == 0) break;
                pcm.resize(frame.decoded_size / sizeof(int16_t));
                output(pcm, info);
                raw_in.buffer += raw_in.consumed;
                raw_in.len -= raw_in.consumed;
            }
        }
        esp_http_client_close(sclient);
        esp_http_client_cleanup(sclient);
    }
    esp_audio_dec_close(decoder);
}

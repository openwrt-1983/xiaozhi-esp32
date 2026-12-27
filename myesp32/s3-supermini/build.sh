#!/usr/bin/env bash
set -euo pipefail

# ============================================================================
#  s3_supermini（ESP32-S3 4MB+2MB PSRAM）一键编译脚本
#  用法:  ./build.sh           编译 + 验证 + 输出 + 分发
#         ./build.sh flash     编译 + 验证 + 输出 + 分发 + 烧录 (需接串口)
#         ./build.sh clean     清理 build 目录后编译
# ============================================================================

# ---- 路径配置（全部按脚本位置推导，移动硬盘挂载点变了也能用）----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 板级目录位于仓库根 myesp32/ 下，逐级向上查找工程根目录（找到 main/CMakeLists.txt 为止）。
# 铁律：官方源码只读——板级目录只放修改过的文件，本脚本把板级文件同步到仓库根 main/
# 对应位置后再编译（详见 myesp32/规矩/修改记录.md）。
PROJECT_DIR="$SCRIPT_DIR"
while [[ ! -f "$PROJECT_DIR/main/CMakeLists.txt" ]]; do
    PROJECT_DIR="$(dirname "$PROJECT_DIR")"
    if [[ "$PROJECT_DIR" == "/" ]]; then
        echo "[ERROR] 未找到 xiaozhi-esp32-radio 工程根目录" >&2
        exit 1
    fi
done
# /mnt/sdb1/esp32 这一层（项目在 esp32/ym/xiaozhi-esp32-radio）
# 向上搜索便携编译环境（env/ 目录），移动硬盘挂载点变了也能找到
ROOT_DIR="$PROJECT_DIR"
while [[ ! -d "$ROOT_DIR/env/esp-idf" ]]; do
    ROOT_DIR="$(dirname "$ROOT_DIR")"
    if [[ "$ROOT_DIR" == "/" ]]; then
        echo "[ERROR] 未找到便携编译环境 env/（从 $PROJECT_DIR 向上搜索）" >&2
        exit 1
    fi
done

# 便携编译环境（移动硬盘版）：<ROOT_DIR>/env/{esp-idf,.espressif,python}
# 本地旧环境已删除，这里为唯一编译环境；找不到直接报错，不再静默回退
ENV_DIR="$ROOT_DIR/env"
if [[ ! -d "$ENV_DIR/esp-idf" || ! -d "$ENV_DIR/.espressif" || ! -x "$ENV_DIR/python/bin/python3.12" ]]; then
    echo "[ERROR] 便携编译环境不完整: $ENV_DIR" >&2
    echo "        需要包含 esp-idf/ .espressif/ python/ 三个目录（随移动硬盘一起迁移）" >&2
    exit 1
fi
IDF_PATH="$ENV_DIR/esp-idf"
export IDF_TOOLS_PATH="$ENV_DIR/.espressif"
PY312_DIR="$ENV_DIR/python/bin"
export IDF_PATH
BOARD_SYMBOL="CONFIG_BOARD_TYPE_S3_SUPERMINI"
BOARD_NAME="s3-supermini"

# 输出目录（按 flash 大小分子文件夹：4MB / 8MB / 16MB）
OUT_DIR="$PROJECT_DIR/out"

# 分发目录：666 / sdc1 两处 + 板级 work 归档；md5 必须一致。
# 铁律：666 / sdc1 只放全量包，缺一不可，不允许静默跳过。
DIST_WORK="$SCRIPT_DIR/work"
DIST_666="/mnt/sdb1/esp32/666"
DIST_SDC="/mnt/sdc1/xz/xiaozhi-esp32-radio"
REQUIRED_DISTS=("$DIST_666" "$DIST_SDC")

# 产物文件名（带 2026 项目名规矩）
FW_NAME="xiaozhi-esp32-radio-s3-2026.bin"          # app 固件
ASSETS_NAME="generated_assets-s3-2026.bin"          # 资源
BOOTLOADER_NAME="bootloader-s3-2026.bin"           # bootloader
PARTITION_NAME="partition-table-s3-2026.bin"        # 分区表
MERGED_NAME="xiaozhi-esp32-radio-s3-2026-full.bin" # 全量合并包（唯一分发产物）

# ---- 颜色输出 ----
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; }

# ---- 切换到项目根目录 ----
cd "$PROJECT_DIR"

# ---- sdkconfig 策略（不还原）----
# 脚本会把板型/语言/WiFi 缓冲/分区/socket 等修正写进 sdkconfig，这些就是下一次构建和
# 手动 idf.py 构建应该保持的真实配置，因此构建成功后不还原。
# 历史教训：曾用 EXIT trap 恢复“构建前旧快照”，结果把修正全部回滚（且进程被 kill 时
# 还留下 .sdkconfig.build_snapshot），该机制已废弃，本脚本不依赖任何 trap。

# ---- 激活 ESP-IDF 环境 ----
info "激活 ESP-IDF ...（$IDF_PATH）"
# 系统 python3 是 3.14（IDF venv 要 3.12），强制用指定的 3.12
if [[ -x "$PY312_DIR/python3" ]]; then
    export PATH="$PY312_DIR:$PATH"
fi
# 便携 CMake 优先于系统 /usr/bin/cmake（系统 3.16 低于 ESP-IDF 6.1 要求）。
BUNDLED_CMAKE_BIN="$ROOT_DIR/build-tools/build-env/cmake/bin"
if [[ -x "$BUNDLED_CMAKE_BIN/cmake" ]]; then
    export PATH="$BUNDLED_CMAKE_BIN:$PATH"
fi
source "$IDF_PATH/export.sh" 2>/tmp/idf_export_err.log || true
if ! command -v idf.py &>/dev/null; then
    error "ESP-IDF 激活失败！idf.py 不在 PATH 中"
    cat /tmp/idf_export_err.log 2>/dev/null | tail -5
    error "请检查: $IDF_PATH/export.sh 是否存在"
    exit 1
fi
info "ESP-IDF 激活成功"

# ---- 清理模式 ----
if [[ "${1:-}" == "clean" ]]; then
    info "清理 build 目录 ..."
    idf.py fullclean
    shift
fi

# ---- 同步板级 sdkconfig → 工程根（板级目录是唯一源）----
# 板级 sdkconfig 已含：esp32s3 / S3_SUPERMINI / flash 4MB / AFE 唤醒词 / 中文 / USB 控制台。
# 教训（12-27）：工程根 sdkconfig 曾被重配成 FLASHSIZE_16MB，镜像头声明 16MB，
# 4MB 芯片启动即 assert 死循环。从此以板级副本为准，编译前同步。
SKC_SRC="$SCRIPT_DIR/sdkconfig"
if [[ -f "$SKC_SRC" ]]; then
    if [[ ! -f "$PROJECT_DIR/sdkconfig" ]] || ! cmp -s "$SKC_SRC" "$PROJECT_DIR/sdkconfig"; then
        cp "$SKC_SRC" "$PROJECT_DIR/sdkconfig"
        info "同步: 板级 sdkconfig → 工程根（板级配置为准）"
    fi
fi

# ---- S3 target 切换（主项目 sdkconfig 默认 C3；s3 板需切 esp32s3）----
# 保留项目全部自定义配置（电台接口/WiFi 缓冲/socket 上限等），只改 target 相关行。
TARGET_WANT="esp32s3"
if [[ ! -f sdkconfig ]]; then
    # 全新构建：无 sdkconfig，生成最小文件（target + PSRAM Quad 关闭），
    # 其余配置 cmake 会从 sdkconfig.defaults.esp32s3 补齐（含板型行）
    info "sdkconfig 不存在，生成最小 S3 配置 ..."
    echo "CONFIG_IDF_TARGET=\"${TARGET_WANT}\"" > sdkconfig
    echo "# CONFIG_SPIRAM_MODE_OCT is not set" >> sdkconfig
    # 板型必须写进生成的 sdkconfig（IDF 对已存在的 sdkconfig 只合并通用
    # defaults，sdkconfig.defaults.esp32s3 不会被读——板型行不写就回落默认板）
    echo "${BOARD_SYMBOL}=y" >> sdkconfig
    SWITCHED=1
fi
if ! grep -q "^CONFIG_IDF_TARGET=\"${TARGET_WANT}\"" sdkconfig; then
    info "sdkconfig 当前不是 ${TARGET_WANT}，备份并切换 target ..."
    cp sdkconfig sdkconfig.c3.bak
    sed -i "s/^CONFIG_IDF_TARGET_ARCH_RISCV=y/# CONFIG_IDF_TARGET_ARCH_RISCV is not set/" sdkconfig
    sed -i "s/^CONFIG_IDF_TARGET_ARCH=\"riscv\"/CONFIG_IDF_TARGET_ARCH=\"xtensa\"/" sdkconfig
    sed -i "s/^CONFIG_IDF_TARGET=\"esp32c3\"/CONFIG_IDF_TARGET=\"${TARGET_WANT}\"/" sdkconfig
    sed -i "s/^CONFIG_IDF_TARGET_ESP32C3=y/# CONFIG_IDF_TARGET_ESP32C3 is not set/" sdkconfig
    echo "CONFIG_IDF_TARGET_ESP32S3=y" >> sdkconfig
    # CPU 160 -> 240
    sed -i "s/^CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ_160=y/# CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ_160 is not set/" sdkconfig
    sed -i "s/^CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ=160/CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ=240/" sdkconfig
    echo "CONFIG_ESP_DEFAULT_CPU_FREQ_MHZ_240=y" >> sdkconfig
    # PSRAM：本板 ESP32-S3FH4R2 叠封 PSRAM 为 Quad SPI（4 线）——
    # 显式关闭 Octal 模式（Quad 是 Kconfig 默认；上游 defaults 里 MODE_OCT 是
    # 给 N16R8 八线板的，本板不能用，配了 PSRAM 初始化直接失败）
    sed -i "/^CONFIG_SPIRAM_MODE_OCT=/d" sdkconfig
    echo "# CONFIG_SPIRAM_MODE_OCT is not set" >> sdkconfig
    echo "CONFIG_SPIRAM=y" >> sdkconfig
    echo "CONFIG_SPIRAM_SPEED_80M=y" >> sdkconfig
    echo "CONFIG_SPIRAM_MALLOC_ALWAYSINTERNAL=1024" >> sdkconfig
    echo "CONFIG_SPIRAM_MALLOC_RESERVE_INTERNAL=102400" >> sdkconfig
    warn "已切换到 ${TARGET_WANT}（原 C3 配置备份为 sdkconfig.c3.bak）"
    SWITCHED=1
fi

# ---- 分区表同步（每次构建都做，不限 target 切换分支）----
# S3 分区表：no OTA slots, factory 3.4375MB + assets 512K
# 权威副本在 myesp32/s3-supermini/4m-s3-supermini.csv，编译前无条件 cp 到
# partitions/v2/ 并确保 sdkconfig 指向它（否则板级副本更新后不生效）。
PARTITION_CSV="$SCRIPT_DIR/4m-s3-supermini.csv"
if [[ -f "$PARTITION_CSV" ]]; then
    mkdir -p "$PROJECT_DIR/partitions/v2"
    cp "$PARTITION_CSV" "$PROJECT_DIR/partitions/v2/4m-s3-supermini.csv"
    if ! grep -q '^CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="partitions/v2/4m-s3-supermini.csv"' sdkconfig 2>/dev/null; then
        sed -i '/^CONFIG_PARTITION_TABLE_CUSTOM_FILENAME=/d' sdkconfig 2>/dev/null || true
        echo 'CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="partitions/v2/4m-s3-supermini.csv"' >> sdkconfig
    fi
    info "分区表已同步: 4m-s3-supermini.csv（factory 3.4375MB + assets 512K）"
fi

# ---- 手动导出 xtensa 工具链（idf_tools.py 未注册此工具链时的兜底）----
XTENSA_BIN=$(ls -d "$IDF_TOOLS_PATH/tools/xtensa-esp-elf"/*/xtensa-esp-elf/bin 2>/dev/null | head -1)
if [[ -n "$XTENSA_BIN" && -x "$XTENSA_BIN/xtensa-esp32s3-elf-gcc" ]]; then
    export PATH="$XTENSA_BIN:$PATH"
    info "已手动导出 xtensa 工具链: $XTENSA_BIN"
fi

# ---- sdkconfig 存在性 + 关键能力守卫（唤醒词 / 中文 / USB 控制台）----
if [[ ! -f "$PROJECT_DIR/sdkconfig" ]]; then
    error "找不到 sdkconfig: $PROJECT_DIR/sdkconfig"
    exit 1
fi
# ---- 关键能力守卫（语言 / USB 控制台）----
# 教训（2026-12-24）：重新生成 sdkconfig 会让 Kconfig 默认值覆盖这些项——
# 语言变英文、控制台变 UART0（与 USB 冲突），编出来的固件串口看不到东西。
#
# 唤醒词在 reconfigure 之后注入（见下方板型注入段），因为 reconfigure 会重生成
# sdkconfig 冲掉唤醒词配置。这里只预置语言和控制台。
for kv in "CONFIG_LANGUAGE_ZH_CN=y" "CONFIG_ESP_CONSOLE_USB_SERIAL_JTAG=y"; do
    grep -q "^${kv}$" sdkconfig || echo "${kv}" >> sdkconfig
done
info "关键配置预置通过：语言=简体中文 / 控制台=USB-Serial/JTAG（唤醒词在 reconfigure 后注入）"

# ---- WiFi 收发缓冲：S3 有 PSRAM/内部堆充足，恢复接近 IDF 默认 ----
# C3（无 PSRAM）时代为了省堆把 RX 缓冲压到 STATIC=2/DYNAMIC=4；S3 沿用后，AP 关联
# 握手阶段管理帧一竞争就丢（日志里 AUTH_EXPIRE reason=2 反复重试、甚至连不上）。
# 只升不降：STATIC_RX 至少 10，DYNAMIC_RX 至少 32（IDF 默认值）。
for kv in "CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM=10" "CONFIG_ESP_WIFI_DYNAMIC_RX_BUFFER_NUM=32"; do
    key="${kv%%=*}"
    want="${kv#*=}"
    cur=$(grep -m1 "^${key}=" sdkconfig 2>/dev/null | cut -d= -f2 || true)
    if [[ -z "$cur" ]]; then
        echo "${key}=${want}" >> sdkconfig
        info "WiFi 缓冲补齐: ${key}=${want}"
    elif [[ "$cur" =~ ^[0-9]+$ ]] && (( cur < want )); then
        sed -i "s/^${key}=.*/${key}=${want}/" sdkconfig
        warn "WiFi 缓冲提升: ${key} ${cur} -> ${want}"
    fi
done
info "WiFi 缓冲检查通过（STATIC_RX>=10 / DYNAMIC_RX>=32）"

# ---- lwIP socket 上限守卫：Web 配置页 + 小智 WebSocket 共存 ----
# 原来 10 个 socket 太紧（httpd 默认最多占 7 个），连上 WiFi 后小智的 WebSocket/DNS/SNTP
# 再占几个就满了，日志出现 httpd_accept_conn: error in accept (23)(ENFILE)。
# 提到 14 个（多占约 1~2KB 堆），同时 httpd 侧已限制 max_open_sockets=4 + LRU 回收。
if ! grep -q "^CONFIG_LWIP_MAX_SOCKETS=14$" sdkconfig; then
    warn "CONFIG_LWIP_MAX_SOCKETS 不是 14，自动修正（sdkconfig 被重新生成过？）"
    if grep -q "^CONFIG_LWIP_MAX_SOCKETS=" sdkconfig; then
        sed -i "s/^CONFIG_LWIP_MAX_SOCKETS=.*/CONFIG_LWIP_MAX_SOCKETS=14/" sdkconfig
    else
        echo "CONFIG_LWIP_MAX_SOCKETS=14" >> sdkconfig
    fi
fi
info "lwIP socket 上限检查通过：CONFIG_LWIP_MAX_SOCKETS=14"

# ---- 从 config.json 检测 flash 大小 ----
info "检测 flash 大小 ..."
FLASH_SIZE=""
for sz in 4 8 16 32; do
    if grep -q "CONFIG_ESPTOOLPY_FLASHSIZE_${sz}MB=y" "$SCRIPT_DIR/config.json" 2>/dev/null; then
        FLASH_SIZE="${sz}MB"
        break
    fi
done
if [[ -z "$FLASH_SIZE" ]]; then
    FLASH_SIZE="4MB"  # 默认
    warn "未能从 config.json 检测 flash 大小，默认 ${FLASH_SIZE}"
fi
info "flash 大小: $FLASH_SIZE"

# ---- 创建输出目录（4MB / 8MB / 16MB）----
info "创建输出目录结构 ..."
for sz in 4MB 8MB 16MB; do
    mkdir -p "$OUT_DIR/$sz"
done
OUT_FW_DIR="$OUT_DIR/$FLASH_SIZE"
info "固件输出目录: $OUT_FW_DIR"

# ---- 同步修改文件到 main/（防官方源码覆盖丢失）----
info "同步修改文件到 main/boards/aitver/myesp32/s3-supermini/ ..."
# 遍历 myesp32/s3-supermini/ 下所有源码文件，cp 到 main/boards/aitver/myesp32/s3-supermini/
# 官方 CMakeLists 用 boards/${BOARD_DIR}/ 引用板级源码，BOARD_DIR=aitver/myesp32/s3-supermini
# 跳过非源码文件（build.sh/readme.md/work/wifi_config/CMakeLists.txt/分区表）
find "$SCRIPT_DIR" -type f \( -name "*.cc" -o -name "*.h" -o -name "*.c" -o -name "*.txt" \) -print0 2>/dev/null | while IFS= read -r -d '' f; do
    rel="${f#$SCRIPT_DIR/}"
    case "$rel" in
        build.sh|readme.md|4m-s3-supermini.csv) continue ;;
        CMakeLists.txt) continue ;;
        work/*) continue ;;
        wifi_config/*) continue ;;
        wiring.md) continue ;;
    esac
    dst="$PROJECT_DIR/main/boards/aitver/myesp32/s3-supermini/$rel"
    mkdir -p "$(dirname "$dst")"
    if [[ ! -f "$dst" ]] || ! cmp -s "$f" "$dst"; then
        cp "$f" "$dst"
        info "  同步: $rel"
    fi
done
info "修改文件同步完成"

# ---- 同步 main 级音频组件（radio_player）到 main/audio/ ----
# radio_player 是 main 级音频组件（旧 fork 自带，官方仓库没有），不在板级目录下。
# application.cc 用 #include "radio_player.h" 引用，main/audio 在 include 路径里，
# 所以必须同步到 main/audio/ 而不是板级 audio/ 子目录。
info "同步 main 级音频组件到 main/audio/ ..."
for f in audio/radio_player.h audio/radio_player.cc; do
    src="$SCRIPT_DIR/$f"
    dst="$PROJECT_DIR/main/audio/$(basename $f)"
    if [[ -f "$src" ]]; then
        if [[ ! -f "$dst" ]] || ! cmp -s "$src" "$dst"; then
            cp "$src" "$dst"
            info "  同步: $f → main/audio/$(basename $f)"
        fi
    fi
done

# ---- 同步 main 级文件（旧 fork 自定义 API）到 main/ 对应位置 ----
# 旧 fork 在 main/audio、main/display、main/boards/common 里加了自定义 API
# （TryReleaseCodecWhenIdle、KeepScreenAlive、SetModeText 等），官方仓库没有。
# 板级 application.cc 依赖这些 API，必须同步到 main/ 对应位置。
info "同步 main 级自定义文件到 main/ ..."
MAIN_SYNC_LIST=(
    "application.cc:main"
    "application.h:main"
    "main.cc:main"
    "mcp_server.cc:main"
    "ota.cc:main"
    "settings.cc:main"
    "settings.h:main"
    "audio/audio_service.h:main/audio"
    "audio/audio_service.cc:main/audio"
    "audio/audio_codec.h:main/audio"
    "audio/audio_codec.cc:main/audio"
    "audio/codecs/es8311_audio_codec.h:main/audio/codecs"
    "audio/codecs/es8311_audio_codec.cc:main/audio/codecs"
    "audio/codecs/no_audio_codec.h:main/audio/codecs"
    "audio/codecs/no_audio_codec.cc:main/audio/codecs"
    "audio/wake_words/esp_wake_word.cc:main/audio/wake_words"
    "audio/flac_player.h:main/audio"
    "audio/flac_player.cc:main/audio"
    "audio/m3u8_player.h:main/audio"
    "audio/m3u8_player.cc:main/audio"
    "audio/m4a_player.h:main/audio"
    "audio/m4a_player.cc:main/audio"
    "audio/mp3_player.h:main/audio"
    "audio/mp3_player.cc:main/audio"
    "audio/minimp3/minimp3.h:main/audio/minimp3"
    "audio/minimp3/minimp3_impl.c:main/audio/minimp3"
    "audio/minimp3/minimp3_radio.h:main/audio/minimp3"
    "boards/common/board.h:main/boards/common"
    "boards/common/power_save_timer.h:main/boards/common"
    "boards/common/power_save_timer.cc:main/boards/common"
    "display/display.h:main/display"
    "display/oled_display.h:main/display"
    "display/oled_display.cc:main/display"
    "display/lvgl_display/lvgl_display.cc:main/display/lvgl_display"
    "led/single_led.h:main/led"
    "led/single_led.cc:main/led"
    "single_led.h:main"
    "single_led.cc:main"
    "heap_trace.h:main"
    "heap_trace.cc:main"
    "protocols/protocol.h:main/protocols"
    "protocols/websocket_protocol.cc:main/protocols"
)
for item in "${MAIN_SYNC_LIST[@]}"; do
    rel="${item%%:*}"
    dst_sub="${item#*:}"
    src="$SCRIPT_DIR/$rel"
    dst="$PROJECT_DIR/$dst_sub/$(basename $rel)"
    if [[ -f "$src" ]]; then
        if [[ ! -f "$dst" ]] || ! cmp -s "$src" "$dst"; then
            mkdir -p "$(dirname "$dst")"
            cp "$src" "$dst"
            info "  同步: $rel → $dst_sub/"
        fi
    fi
done

# ---- 同步项目级文件到 main/（Kconfig.projbuild + CMakeLists.txt）----
# 板级目录里的 Kconfig.projbuild 和 CMakeLists.main.txt 是 main/ 对应文件的副本，
# 含 S3_SUPERMINI 板型注册；编译前同步回 main/，否则 Kconfig 不认板型、CMakeLists 没分支。
info "同步项目级文件到 main/ ..."
# Kconfig.projbuild: s3_supermini/Kconfig.projbuild → main/Kconfig.projbuild
KC_SRC="$SCRIPT_DIR/Kconfig.projbuild"
KC_DST="$PROJECT_DIR/main/Kconfig.projbuild"
if [[ -f "$KC_SRC" ]]; then
    if [[ ! -f "$KC_DST" ]] || ! cmp -s "$KC_SRC" "$KC_DST"; then
        cp "$KC_SRC" "$KC_DST"
        info "  同步: Kconfig.projbuild → main/Kconfig.projbuild"
    fi
fi
# CMakeLists.main.txt: s3_supermini/CMakeLists.main.txt → main/CMakeLists.txt
CL_SRC="$SCRIPT_DIR/CMakeLists.main.txt"
CL_DST="$PROJECT_DIR/main/CMakeLists.txt"
if [[ -f "$CL_SRC" ]]; then
    if [[ ! -f "$CL_DST" ]] || ! cmp -s "$CL_SRC" "$CL_DST"; then
        cp "$CL_SRC" "$CL_DST"
        info "  同步: CMakeLists.main.txt → main/CMakeLists.txt"
    fi
fi

# ---- 预 reconfigure：下载 managed_components 依赖（首次编译时目录不存在）----
# 必须在项目文件同步之后：此时 main/ 里已有含 S3_SUPERMINI 的 Kconfig.projbuild
# 和 CMakeLists.txt，reconfigure 不会因板型不认而失败。
if [[ ! -d "$PROJECT_DIR/managed_components/78__esp-wifi-connect" ]]; then
    info "managed_components 不存在，先 reconfigure 下载依赖 ..."
    idf.py reconfigure 2>&1 | tail -5 || true
    if [[ ! -d "$PROJECT_DIR/managed_components/78__esp-wifi-connect" ]]; then
        error "依赖下载后仍找不到 managed_components/78__esp-wifi-connect，无法继续"
        exit 1
    fi
fi

# ---- 同步 wifi_config 修改文件到 managed_components（防官方覆盖丢失）----
# 铁律：板级目录是唯一源；这里逐个文件校验"源存在 + 复制成功"，任何一步失败都终止，
# 不再用 `|| true` 静默吞错（否则漏同步会静默沿用旧文件）。用 cmp 判断内容，只有内容
# 真变了才 cp，避免每次编译都刷新 mtime 导致组件/网页资源无谓重编。
WIFI_CONFIG_SRC="$SCRIPT_DIR/wifi_config"
WIFI_CONFIG_DST="$PROJECT_DIR/managed_components/78__esp-wifi-connect"
if [[ ! -d "$WIFI_CONFIG_SRC" ]]; then
    error "缺少板级 wifi_config 目录: $WIFI_CONFIG_SRC"
    exit 1
fi
info "同步 wifi_config 修改文件到 managed_components ..."
# 格式: 板级相对路径:组件目标子目录（空=组件根目录）
WIFI_SYNC_LIST=(
    "wifi_configuration_ap.cc:"
    "wifi_manager.cc:"
    "ssid_manager.cc:"
    "wifi_station.cc:"
    "dns_server.cc:"
    "wifi_config_group.cc:"
    "CMakeLists.txt:"
    "wifi_configuration.html:assets"
    "wifi_config_group.js:assets"
    "wifi_configuration_done.html:assets"
    "include/wifi_configuration_ap.h:"
    "include/wifi_manager.h:"
    "include/ssid_manager.h:"
    "include/wifi_station.h:"
    "include/dns_server.h:"
    "include/wifi_config_group.h:"
)
WIFI_SYNC_CHANGED=0
for item in "${WIFI_SYNC_LIST[@]}"; do
    rel="${item%%:*}"
    sub="${item#*:}"
    src="$WIFI_CONFIG_SRC/$rel"
    dstdir="$WIFI_CONFIG_DST${sub:+/$sub}"
    dst="$dstdir/$rel"
    if [[ ! -f "$src" ]]; then
        error "板级文件缺失，无法同步: $src"
        exit 1
    fi
    if [[ ! -d "$dstdir" ]]; then
        error "组件目标目录不存在: $dstdir（managed_components 是否完整？）"
        exit 1
    fi
    if [[ ! -f "$dst" ]] || ! cmp -s "$src" "$dst"; then
        if ! cp "$src" "$dst"; then
            error "同步失败: $src -> $dst"
            exit 1
        fi
        info "  同步: $rel -> ${sub:-组件根目录}"
        WIFI_SYNC_CHANGED=1
    fi
done
if [[ "$WIFI_SYNC_CHANGED" == "1" ]]; then
    info "  wifi_config 有更新（已同步）"
else
    info "  wifi_config 无变化（无需覆盖）"
fi

# ---- 压缩网页资源（每次编译都重新 gzip -9）----
# 配网页 170KB 直接走 ESP32-C3 的 lwIP/HTTP 发送要好几秒，且 httpd 单任务发送时
# 其它请求全被堵住 → 连上 WiFi 后配置页打开慢/打不开。这里每次编译前用 gzip -9 -n
# 重新生成 .gz（HTML 170KB→约 43KB、JS 15KB→约 3.7KB），固件内嵌入并在响应带
# Content-Encoding: gzip，由浏览器自动解压；-n 不写时间戳保证可复现。
info "压缩网页资源（gzip -9；内容没变则不动 .gz，避免触发重编）..."
COMPONENT_DIR="managed_components/78__esp-wifi-connect"
ASSET_DIR="$COMPONENT_DIR/assets"
if ! command -v gzip >/dev/null 2>&1; then
    error "找不到 gzip 命令，无法压缩网页资源"
    exit 1
fi
for f in wifi_configuration.html wifi_configuration_done.html wifi_config_group.js; do
    if [[ ! -f "$ASSET_DIR/$f" ]]; then
        error "缺少网页资源: $ASSET_DIR/$f"
        exit 1
    fi
    gzip -9 -n -c "$ASSET_DIR/$f" > "$ASSET_DIR/$f.gz.tmp"
    if [[ -f "$ASSET_DIR/$f.gz" ]] && cmp -s "$ASSET_DIR/$f.gz.tmp" "$ASSET_DIR/$f.gz"; then
        rm -f "$ASSET_DIR/$f.gz.tmp"
        info "  $f: 未变化"
    else
        mv "$ASSET_DIR/$f.gz.tmp" "$ASSET_DIR/$f.gz"
        info "  $f: $(stat -c %s "$ASSET_DIR/$f") → $(stat -c %s "$ASSET_DIR/$f.gz") 字节"
    fi
done

# ---- build 缓存 target 守卫：sdkconfig 与 build/CMakeCache target 不符时清 build ----
if [[ -f "$PROJECT_DIR/build/CMakeCache.txt" ]]; then
    CACHE_TARGET=$(grep -m1 "CONFIG_IDF_TARGET" "$PROJECT_DIR/build/CMakeCache.txt" | head -1 || true)
    if [[ -n "$CACHE_TARGET" && "$CACHE_TARGET" != *"${TARGET_WANT}"* ]]; then
        info "build 缓存 target（${CACHE_TARGET}）与 sdkconfig（${TARGET_WANT}）不符，清理 build ..."
        rm -rf "$PROJECT_DIR/build"
    fi
fi

# ---- x509 证书包占位（cryptography 包 GLIBC 不兼容，无法生成真实证书包）----
# cryptography 48 的 Rust 绑定需要 GLIBC_2.33，系统 2.31 装不了兼容版。
# 生成空文件让嵌入步骤通过（HTTP/配网页不受影响；MQTT TLS 以后需要再说）。
X509_BUNDLE="$PROJECT_DIR/build/esp-idf/mbedtls/x509_crt_bundle"
if [[ ! -f "$X509_BUNDLE" ]]; then
    mkdir -p "$(dirname "$X509_BUNDLE")"
    : > "$X509_BUNDLE"
    info "x509 证书包占位（空文件，cryptography 包 GLIBC 不兼容）"
fi

# ---- 快速路径：sdkconfig 已含全部关键配置则跳过 reconfigure（省 30-60 秒）----
# 检查板型 + 唤醒词 + 语言 + 控制台四项都在 sdkconfig 里且值正确。
# 如果都对，源文件也没变（上面 cmp -s 已保证），直接 ninja 增量编译。
NEED_RECONFIGURE=1
if grep -q "^${BOARD_SYMBOL}=y$" sdkconfig 2>/dev/null \
   && grep -q "^CONFIG_USE_AFE_WAKE_WORD=y$" sdkconfig 2>/dev/null \
   && grep -q "^CONFIG_LANGUAGE_ZH_CN=y$" sdkconfig 2>/dev/null \
   && grep -q "^CONFIG_ESP_CONSOLE_USB_SERIAL_JTAG=y$" sdkconfig 2>/dev/null \
   && [[ -f "$PROJECT_DIR/build/CMakeCache.txt" ]]; then
    NEED_RECONFIGURE=0
    info "sdkconfig 配置完整（板型/唤醒词/语言/控制台），跳过 reconfigure 直接编译 ..."
fi

if [[ "$NEED_RECONFIGURE" == "1" ]]; then
    info "运行 idf.py reconfigure ..."
    idf.py reconfigure

    # ---- 板型注入夹在 reconfigure 与 build 之间 ----
    BOARD_COUNT=$(grep -c "^CONFIG_BOARD_TYPE_.*=y" sdkconfig || true)
    if [[ "$BOARD_COUNT" == "1" && "$(grep "^CONFIG_BOARD_TYPE_.*=y" sdkconfig)" == "${BOARD_SYMBOL}=y" ]]; then
        info "板型已注入: ${BOARD_SYMBOL}=y（唯一）"
    else
        error "修正板型注入（现有 ${BOARD_COUNT} 个板型行，注入 ${BOARD_SYMBOL}）..."
        sed -i "/^CONFIG_BOARD_TYPE_/d" sdkconfig
        echo "${BOARD_SYMBOL}=y" >> sdkconfig
        info "已注入 ${BOARD_SYMBOL}=y"
    fi

    # ---- 唤醒词注入夹在 reconfigure 与 build 之间 ----
    # S3 必须用 AFE_WAKE_WORD（Kconfig 限制：ESP_WAKE_WORD 仅支持 C3/C5/C6/ESP32；
    # S3+PSRAM 只认 AFE/CUSTOM。之前错注 ESP_WAKE_WORD，每次重配都被丢弃，
    # 导致快速路径永远不生效、每次都全量重配（即组件清单刷屏 6-7 遍的根因），
    # 且固件里唤醒词实际是关闭状态）
    sed -i '/^CONFIG_WAKE_WORD_DISABLED=y$/d' sdkconfig
    sed -i '/^# CONFIG_WAKE_WORD_DISABLED is not set$/d' sdkconfig
    sed -i '/^CONFIG_USE_AFE_WAKE_WORD=y$/d' sdkconfig
    sed -i '/^# CONFIG_USE_AFE_WAKE_WORD is not set$/d' sdkconfig
    sed -i '/^CONFIG_USE_ESP_WAKE_WORD=y$/d' sdkconfig
    sed -i '/^# CONFIG_USE_ESP_WAKE_WORD is not set$/d' sdkconfig
    sed -i '/^CONFIG_USE_CUSTOM_WAKE_WORD=y$/d' sdkconfig
    sed -i '/^# CONFIG_USE_CUSTOM_WAKE_WORD is not set$/d' sdkconfig
    echo "CONFIG_USE_AFE_WAKE_WORD=y" >> sdkconfig
    info "唤醒词已注入: CONFIG_USE_AFE_WAKE_WORD=y"

    # ---- 语言/控制台最终校验 ----
    if ! grep -q "^CONFIG_USE_AFE_WAKE_WORD=y$" sdkconfig; then
        error "唤醒词配置在 reconfigure 后丢失（应为 AFE_WAKE_WORD）"
        exit 1
    fi
    if ! grep -q "^CONFIG_LANGUAGE_ZH_CN=y$" sdkconfig || ! grep -q "^CONFIG_ESP_CONSOLE_USB_SERIAL_JTAG=y$" sdkconfig; then
        error "语言/控制台配置在 reconfigure 后丢失（应为简体中文 + USB-Serial/JTAG）"
        exit 1
    fi
    info "最终校验通过：唤醒词=开启（AFE_WAKE_WORD）/ 语言=简体中文 / 控制台=USB-Serial/JTAG"
else
    # 快速路径：配置已完整，只做轻量校验（不 reconfigure、不注入）
    info "快速路径：板型=${BOARD_SYMBOL} / 唤醒词=AFE_WAKE_WORD / 语言=简体中文 / 控制台=USB-Serial/JTAG"
fi


# 多线程编译：ESP-IDF 6.1 的 idf.py 在 Ninja 下只有设了 IDF_PY_BUILD_JOBS
# 才会向 ninja 传 -j；不设则并行度上不去（实测只跑 ~2 任务、loadavg≈2）。
# 按 CPU 核数拉满，把多核吃满。
BUILD_JOBS=$(nproc 2>/dev/null || echo 8)
export IDF_PY_BUILD_JOBS="$BUILD_JOBS"
info "开始编译（全量约 2050 任务，-j $BUILD_JOBS 多线程）..."
idf.py build

# ---- 验证板子真编译进去 ----
info "验证板型代码是否编入固件 ..."
COUNT=$(grep -c "S3SuperMiniBoard" build/xiaozhi.bin || true)
if [[ "$COUNT" -gt 0 ]]; then
    info "验证通过: S3SuperMiniBoard 出现 ${COUNT} 次"
else
    error "验证失败: S3SuperMiniBoard 未找到！板型没编进去"
    error "请检查 sdkconfig 板型注入是否生效"
    exit 1
fi

# ---- 构建成功：把 kconfig 归一化后的 sdkconfig 回写板级目录（保持唯一源）----
# reconfigure/注入会让工程根 sdkconfig 重新排序归一化；不回写的话下次构建
# 会因内容不一致再同步、再重配，快速路径永远不生效。回写后下次构建直连增量。
if ! cmp -s "$PROJECT_DIR/sdkconfig" "$SCRIPT_DIR/sdkconfig"; then
    cp "$PROJECT_DIR/sdkconfig" "$SCRIPT_DIR/sdkconfig"
    info "已回写板级 sdkconfig（kconfig 归一化后）"
fi

# ---- 生成全量合并包（bootloader + partition + app + assets 一键烧录）----
info "生成全量合并包 ..."
idf.py merge-bin
MERGED_RAW="build/merged-binary.bin"
if [[ ! -f "$MERGED_RAW" ]]; then
    error "merged-binary.bin 未生成！"
    exit 1
fi

# 按 flash 大小用 0xFF 补齐到整片（4MB=4194304 字节，8MB/16MB 同理）。
# idf.py merge-bin 只输出到最后一个分区的末尾，不会补到整片大小；
# 不补齐的话超出部分残留旧数据，也不符合“整片镜像”的约定。
case "$FLASH_SIZE" in
    4MB)  FLASH_BYTES=4194304 ;;
    8MB)  FLASH_BYTES=8388608 ;;
    16MB) FLASH_BYTES=16777216 ;;
    32MB) FLASH_BYTES=33554432 ;;
    *)    FLASH_BYTES=4194304 ;;
esac
MERGED_SRC="build/${MERGED_NAME}"
info "补齐全量包到整片 ${FLASH_SIZE}（${FLASH_BYTES} 字节，0xFF 填充）..."
python3 - "$MERGED_RAW" "$MERGED_SRC" "$FLASH_BYTES" <<'PY'
import sys
src, dst, size = sys.argv[1], sys.argv[2], int(sys.argv[3])
data = open(src, 'rb').read()
if len(data) > size:
    sys.stderr.write(f"[ERROR] 合并包 {len(data)} 字节超过 flash 容量 {size} 字节\n")
    sys.exit(1)
padded = data + b'\xff' * (size - len(data))
open(dst, 'wb').write(padded)
print(f"  raw={len(data)} padded={len(padded)} fill={len(padded)-len(data)}")
PY

# ---- 输出 5 个产物到 out/<FLASH_SIZE>/；分发三处只分发全量包（规矩：分发只走全量镜像）----
FW_SRC="build/xiaozhi.bin"
ASSETS_SRC="build/generated_assets.bin"
BOOTLOADER_SRC="build/bootloader/bootloader.bin"
PARTITION_SRC="build/partition_table/partition-table.bin"

info "输出 5 个产物 → out/<FLASH_SIZE>/ ..."
mkdir -p "$OUT_FW_DIR"
cp "$BOOTLOADER_SRC" "$OUT_FW_DIR/$BOOTLOADER_NAME"
cp "$PARTITION_SRC"  "$OUT_FW_DIR/$PARTITION_NAME"
cp "$FW_SRC"         "$OUT_FW_DIR/$FW_NAME"
cp "$ASSETS_SRC"     "$OUT_FW_DIR/$ASSETS_NAME"
cp "$MERGED_SRC"     "$OUT_FW_DIR/$MERGED_NAME"

info "分发用户指定三处 + 板级 work 归档（只分发全量包）..."
# /mnt/sdc1 是 SD 卡挂载点：未挂载时 mkdir -p 会把文件写进系统盘同名目录且“成功”，
# md5 校验也照样通过 → 必须在分发前确认它确实是挂载点。
if ! mountpoint -q /mnt/sdc1; then
    error "SD 卡挂载点 /mnt/sdc1 未挂载，拒绝分发（避免静默写到系统盘）"
    exit 1
fi
# 用户指定的三处是硬性要求：任何一处复制失败都终止，不能只报警后继续。
for dist in "${REQUIRED_DISTS[@]}"; do
    if ! mkdir -p "$dist" || ! cp "$MERGED_SRC" "$dist/$MERGED_NAME"; then
        error "必须分发目录写入失败: $dist"
        exit 1
    fi
done
if ! mkdir -p "$DIST_WORK" || ! cp "$MERGED_SRC" "$DIST_WORK/$MERGED_NAME"; then
    error "板级 work 归档写入失败: $DIST_WORK"
    exit 1
fi

# ---- md5 校验分发处与 out 一致 ----
info "校验分发 md5 ..."
MD5_MAIN=$(md5sum "$OUT_FW_DIR/$MERGED_NAME" | awk '{print $1}')
for dist in "${REQUIRED_DISTS[@]}" "$DIST_WORK"; do
    MD5_DIST=$(md5sum "$dist/$MERGED_NAME" | awk '{print $1}')
    if [[ "$MD5_MAIN" != "$MD5_DIST" ]]; then
        error "md5 不一致: $dist/$MERGED_NAME ($MD5_DIST != $MD5_MAIN)"
        exit 1
    fi
    info "  [OK] $dist/$MERGED_NAME"
done
info "  $MERGED_NAME  md5: $MD5_MAIN"

# ---- 烧录模式 ----
if [[ "${1:-}" == "flash" ]]; then
    PORT="${2:-}"
    if [[ -z "$PORT" ]]; then
        error "请指定串口: ./build.sh flash /dev/ttyUSB0"
        exit 1
    fi
    info "烧录全量包到 $PORT (0x0 整片) ..."
    idf.py -p "$PORT" write_flash 0x0 "$OUT_FW_DIR/$MERGED_NAME"
    info "烧录完成！"
fi

# ---- sdkconfig 还原策略 ----
# 本脚本不还原 sdkconfig：构建成功时脚本写入的修正（板型/语言/控制台/WiFi 缓冲/
# 分区/socket 等）就是应保持的真实配置；若构建中途失败，sdkconfig 会停留在半修改状态，
# 重新运行本脚本会幂等重做全部修正，无需手动干预。之前声称的“EXIT trap 快照恢复”并不存在。

# ---- 汇总 ----
echo ""
echo "============================================"
info "编译完成！"
echo "  flash 大小:  $FLASH_SIZE"
echo "  输出目录:    $OUT_FW_DIR/（5 个产物）"
echo "    1. $BOOTLOADER_NAME  ($(du -h "$BOOTLOADER_SRC" | awk '{print $1}'))  bootloader"
echo "    2. $PARTITION_NAME   ($(du -h "$PARTITION_SRC" | awk '{print $1}'))  partition-table"
echo "    3. $FW_NAME          ($(du -h "$FW_SRC" | awk '{print $1}'))  app"
echo "    4. $ASSETS_NAME      ($(du -h "$ASSETS_SRC" | awk '{print $1}'))  assets"
echo "    5. $MERGED_NAME      ($(du -h "$MERGED_SRC" | awk '{print $1}'))  全量包（一键烧录 0x0）"
echo "  分发三处 + work 归档（只分发全量包，md5 已校验）:"
echo "    1. $DIST_666"
echo "    2. $DIST_SDC"
echo "    3. $DIST_WORK"
echo "============================================"

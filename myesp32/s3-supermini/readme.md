# s3_supermini

ESP32-S3 SuperMini 板级目录。目录及后续新建文件统一使用小写命名。

## 硬件配置（已确认）

- 主控：ESP32-S3-WROOM-1-N4R2（4MB Flash + 2MB PSRAM，Xtensa LX7 双核 240MHz）
- 屏幕：0.96" OLED（128×64，I2C，SSD1306/SSD1315），带 4 按键
- 音频：ES8311 + NS4150B Codec 音频模块
- 板载：BOOT 键（GPIO0）、RGB LED（GPIO46，当前未启用）

## 接线

**以 `wiring.md` 为唯一权威接线表**（2026-12-27 最终确认）：

| GPIO | 信号 | 用途 |
|---|---|---|
| 1 | SCL | I2C 时钟（OLED 与音频模块共用） |
| 2 | SDA | I2C 数据（OLED 与音频模块共用） |
| 4 / 5 / 6 / 7 | KEY1~4 | 4 个按键（播放暂停 / 切模式 / 停止电台 / 语音对话） |
| 8 | MCLK | I2S 主时钟（ES8311 需要） |
| 9 | SCLK | I2S 位时钟（mic 与 amp 共用） |
| 10 | DOUT | I2S 数据输出（→ 功放） |
| 11 | LRCK | I2S 声道时钟（mic 与 amp 共用） |
| 12 | DIN | I2S 数据输入（← 麦克风） |

接线原则：I2C 共用同一组 GPIO1/GPIO2；I2S 时钟 SCLK(9)/LRCK(11) 共用、单控制器全双工；按键直连 GPIO4~7。

## 自包含机制（官方源码更新覆盖后仍可编译）

本目录是自包含的板级源码包：保存了所有自研/修改过的文件副本。官方源码更新覆盖工程后，只保留本目录、运行 `./build.sh` 即可把全部改动铺回工程并正常编译：

> **修改规则（铁律）**：改代码一律优先改本目录下的对应副本（源），改完由 `./build.sh` 覆盖同步到工程；`main/`、`managed_components/` 下的同名文件只是同步产物，不要当作主要修改点（官方更新会覆盖掉它们）。

| 板级目录 / 文件 | 编译时同步到 | 说明 |
|---|---|---|
| 顶层 `*.cc/*.h`、`CMakeLists.txt`、`audio/`、`boards/`、`display/`、`led/`、`protocols/` 等 | `main/` 对应路径 | `build.sh` 遍历 `.cc/.h/.c/.txt` 覆盖同步 |
| `audio/codecs/es8311_audio_codec.{h,cc}` | `main/audio/codecs/` | ES8311 驱动（含 `SetInputGain` override） |
| `wifi_config/*`（含 `wifi_manager.cc`） | `managed_components/78__esp-wifi-connect/` | 配网组件（含 `EnsurePortal()` 修复） |
| `4m-s3-supermini.csv` | `partitions/v2/` | 分区表 |
| `config.h` / `config.json` / `s3_supermini_board.cc` | 板级构建直接引用（不覆盖 `main/`） | 板型定义 |

## 商品来源

- 名称：esp32-s3 开发板 esp32 supermini 开发板 esp32开发板 wifi 蓝牙
- 分享链接：https://qr.1688.com/s/bLNLxAkH
- 分享文案标记：cz4860

> AI生成

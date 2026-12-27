# s3_supermini 接线定义（最终确认）

用户于 2026-12-27 确认的板级丝印 / GPIO 接线，作为本板型的**唯一权威接线表**。

主控：ESP32-S3-WROOM-1-N4R2（4MB Flash + 2MB PSRAM）。
外接：0.96" OLED（SSD1306/SSD1315，I2C，128x64，带 4 按键）+ ES8311 + NS4150B 音频模块。

## 引脚总表

| GPIO | 丝印信号 | 用途 | 说明 |
|---|---|---|---|
| 1 | SCL | I2C 时钟 | OLED 与音频模块**共用** |
| 2 | SDA | I2C 数据 | OLED 与音频模块**共用** |
| 4 | KEY1 | 按键 1 | 电台播放/暂停（低电平有效，按下接地） |
| 5 | KEY2 | 按键 2 | 切换 小智 ↔ 网络电台 |
| 6 | KEY3 | 按键 3 | 停止电台播放 |
| 7 | KEY4 | 按键 4 | 小智语音对话（电台模式下先退回小智） |
| 8 | MCLK | I2S 主时钟 | ES8311 需要，接 `AUDIO_I2S_GPIO_MCLK = GPIO8` |
| 9 | SCLK | I2S 位时钟 | 麦克风与功放**共用**（mic SCK = amp BCLK） |
| 10 | DOUT | I2S 数据输出 | 主芯片 → 功放（amp DIN） |
| 11 | LRCK | I2S 声道时钟 | 麦克风与功放**共用**（mic WS = amp LRCK） |
| 12 | DIN | I2S 数据输入 | 麦克风 → 主芯片（mic SD） |

补充：板载 BOOT 键为 GPIO0；板载 RGB LED 为 GPIO46（当前未启用）。

## 接线原则

- **I2C 共用**：OLED 的 SCL/SDA 与 ES8311 音频模块的 SCL/SDA 接同一组 GPIO1/GPIO2。
  - OLED 地址：`0x3C`（SSD1306 驱动，命令集兼容 SSD1315）
  - ES8311 地址：默认 `0x30`（8-bit）/ `0x18`（7-bit）
- **I2S 直连**：8/9/10/11/12 五根线接音频模块；SCLK(9)、LRCK(11) 两路时钟共用，走单控制器全双工 Duplex。
- **按键直连**：4/5/6/7 接模块引出的 4 路按键。

## 当前代码对应关系

`config.h` 与 `s3_supermini_board.cc` 已按上表丝印实现：

- I2C：`DISPLAY_I2C_SCL_PIN = GPIO1`、`DISPLAY_I2C_SDA_PIN = GPIO2`（`InitializeI2c()` 创建 `display_i2c_bus_`）；OLED(0x3C) 与 ES8311(0x30/8-bit) 共用该总线。
- I2S + Codec：`Es8311AudioCodec(display_i2c_bus_, I2C_NUM_0, 24000, 24000, MCLK=8, BCLK=9, LRCK=11, DOUT=10, DIN=12, PA=NC, addr=0x30, use_mclk=true)`——经 I2C 初始化 ES8311 以打开麦克风 ADC 与功放；不再用 `NoAudioCodecDuplex` 纯 I2S 直通（那不会配置 codec，麦克风无数据）。
- 麦克风增益：网页拉条 1.0x~5.0x 映射到 ES8311 输入增益 dB（默认 2.0x → 30dB），`Es8311AudioCodec::SetInputGain` 已 override 为运行时可写寄存器。
- 按键：BOOT 键 `GPIO0`（点击=小智对话/配网）；外接 4 键 `KEY1~KEY4 = GPIO4~7` 已接入 `Button` 驱动（低电平有效），点击均唤醒屏幕：
  - KEY1(GPIO4) 电台播放/暂停（仅电台模式）
  - KEY2(GPIO5) 切换小智↔网络电台
  - KEY3(GPIO6) 停止电台（仅电台模式）
  - KEY4(GPIO7) 小智语音对话（电台模式下先退回小智）
- `radio_player.h` 新增 `IsPaused()` 只读方法，供 KEY1 播放/暂停切换判断状态（build.sh 会同步到 `main/audio/radio_player.h`）。

> 注：代码已改用 `Es8311AudioCodec` 经 I2C 初始化 ES8311，与硬件（ES8311 + NS4150B）一致；接线以本表为准。

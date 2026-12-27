#include <esp_log.h>
#include <esp_err.h>
#include <nvs.h>
#include <nvs_flash.h>
#include <driver/gpio.h>
#include <esp_event.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#include "application.h"
#include "wifi_configuration_ap.h"
#include "heap_trace.h"

#define TAG "main"

extern "C" void app_main(void)
{
    // Initialize NVS flash for WiFi configuration
    esp_err_t ret = nvs_flash_init();
    if (ret == ESP_ERR_NVS_NO_FREE_PAGES || ret == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        ESP_LOGW(TAG, "Erasing NVS flash to fix corruption");
        ESP_ERROR_CHECK(nvs_flash_erase());
        ret = nvs_flash_init();
    }
    ESP_ERROR_CHECK(ret);

    // 尽早接管 ESP_LOG 输出：写入 RAM 环形缓冲，供配网页“运行日志”实时查看
    WifiConfigurationAp::InitLogCapture();

    // 堆统计调试钩子：默认永不自动启用，避免 6.5KB 登记簿常驻吃掉 C3 本就临界
    // 的内部堆。RTC 临时开关在启动时强制清零（不进 NVS/配置文件），只有用户在
    // Web 调试页主动勾选时才按需分配登记簿，取消勾选即释放。
    htRtcSet(false);
    htSetEnabled(false);
    WifiConfigurationAp::SetHeapTraceCallbacks(
        [](int value) {
            bool on = value != 0;
            htRtcSet(on);        // 写 RTC（不落盘）
            htSetEnabled(on);    // 立即生效，无需等重启
        },
        []() { return htRtcOn() ? 1 : 0; },
        [](char* buf, size_t cap) { return htReport(buf, cap); });

    // Initialize and run the application
    auto& app = Application::GetInstance();
    app.Initialize();
    app.Run();  // This function runs the main event loop and never returns
}

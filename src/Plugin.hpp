#pragma once

#include <windows.h>

#include <atomic>
#include <memory>
#include <mutex>
#include "uevr/API.hpp"
#include "uevr/Plugin.hpp"
#include <utility/PointerHook.hpp>

#define PLUGIN_LOG_ONCE(...) { \
    static bool _logged_ = false; \
    if (!_logged_) { \
        _logged_ = true; \
        API::get()->log_info(__VA_ARGS__); \
    } }

#define PLUGIN_LOG_INFO(...) { \
        API::get()->log_info(__VA_ARGS__); \
    }

#define PLUGIN_LOG_ONCE_ERROR(...) { \
    static bool _logged_ = false; \
    if (!_logged_) { \
        _logged_ = true; \
        API::get()->log_error(__VA_ARGS__); \
    } }

// Global accessor for our plugin.
class Stalker2VR;
extern std::unique_ptr<Stalker2VR> g_plugin;

namespace SDK {
    struct FTransform;
}


class Stalker2VR : public uevr::Plugin {
public:
    Stalker2VR() = default;
    virtual ~Stalker2VR();

    void on_initialize() override;
    void on_pre_engine_tick(uevr::API::UGameEngine* engine, float delta) override;
private:
    static SDK::FTransform *on_get_weapon_forward(void *actor, SDK::FTransform *out_transform, int8_t type);

    // Aim hook: the pawn's WeaponInHands component, cached per pawn (see get_cached_weapon_in_hands).
    uevr::API::UObject* get_cached_weapon_in_hands();
    std::mutex m_weapon_cache_mutex{};
    uevr::API::UObject* m_cached_pawn{};
    uevr::API::UObject* m_cached_weapon{};
    uint64_t m_weapon_cache_time_ms{};
    // Thread check for the aim hook: on_pre_engine_tick's thread, and one-time log flags.
    std::atomic<DWORD> m_game_thread_id{0};
    std::atomic<bool> m_aim_thread_logged{false};
    std::atomic<bool> m_aim_offthread_logged{false};
    void hook();
    bool hook_aim();

    // If the aim function can't be resolved at startup, retry a few times from the engine tick.
    // Few and far apart: a find_uobject miss costs ~400 ms.
    static constexpr int AIM_RETRY_INTERVAL_TICKS = 300;
    static constexpr int AIM_MAX_RESOLVE_ATTEMPTS = 5;
    bool m_aim_hook_done{false};
    int m_aim_retry_ticks{0};
    int m_aim_resolve_attempts{0};

    int32_t m_on_get_weapon_forward_hook_id{};
    using get_weapon_forward_t = decltype(Stalker2VR::on_get_weapon_forward);
    get_weapon_forward_t* m_original_on_get_weapon_forward{};

    
};
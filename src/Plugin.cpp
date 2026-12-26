#include <cstring>
#include <iostream>

#include "Plugin.hpp"
#include "HandReach.hpp"
#include "glm/fwd.hpp"
#include "utility/Module.hpp"
#include "utility/Scan.hpp"

using namespace uevr;

std::unique_ptr<Stalker2VR> g_plugin = std::make_unique<Stalker2VR>();

namespace SDK {
    enum class ERelativeTransformSpace : uint8_t
    {
        RTS_World                                = 0,
        RTS_Actor                                = 1,
        RTS_Component                            = 2,
        RTS_ParentBoneSpace                      = 3,
        RTS_MAX                                  = 4,
    };

    struct FQuat
    {
        double X;
        double Y;
        double Z;
        double W;
    };
    struct FVector
    {
        double X;
        double Y;
        double Z;
    };
    struct FTransform
    {
        FQuat Rotation;
        FVector Translation;
        unsigned __int8 Pad_38[8];
        FVector Scale3D;
        unsigned __int8 Pad_58[8];
    };

    struct SceneComponent_GetSocketTransform final
    {
        API::FName                                   InSocketName;                                      // 0x0000(0x0008)(Parm, ZeroConstructor, IsPlainOldData, NoDestructor, HasGetValueTypeHash, NativeAccessSpecifierPublic)
        ERelativeTransformSpace                       TransformSpace;                                    // 0x0008(0x0001)(Parm, ZeroConstructor, IsPlainOldData, NoDestructor, HasGetValueTypeHash, NativeAccessSpecifierPublic)
        uint8_t                                         Pad_9[0x7];                                        // 0x0009(0x0007)(Fixing Size After Last Property [ Dumper-7 ])
        FTransform                             ReturnValue;                                       // 0x0010(0x0060)(Parm, OutParm, ReturnParm, IsPlainOldData, NoDestructor, HasGetValueTypeHash, NativeAccessSpecifierPublic)
    };
    static_assert(sizeof(SceneComponent_GetSocketTransform) == 0x70, "Size mismatch");
    static_assert(offsetof(SceneComponent_GetSocketTransform, ReturnValue) == 0x10, "Offset mismatch");

    struct SceneComponent_GetSocketLocation final
    {
    public:
        API::FName                                   InSocketName;                                      // 0x0000(0x0008)(Parm, ZeroConstructor, IsPlainOldData, NoDestructor, HasGetValueTypeHash, NativeAccessSpecifierPublic)
        FVector                                ReturnValue;                                       // 0x0008(0x0018)(Parm, OutParm, ZeroConstructor, ReturnParm, IsPlainOldData, NoDestructor, HasGetValueTypeHash, NativeAccessSpecifierPublic)
    };
    static_assert(alignof(SceneComponent_GetSocketLocation) == 0x000008, "Wrong alignment on SceneComponent_GetSocketLocation");
    static_assert(sizeof(SceneComponent_GetSocketLocation) == 0x000020, "Wrong size on SceneComponent_GetSocketLocation");
    static_assert(offsetof(SceneComponent_GetSocketLocation, InSocketName) == 0x000000, "Member 'SceneComponent_GetSocketLocation::InSocketName' has a wrong offset!");
    static_assert(offsetof(SceneComponent_GetSocketLocation, ReturnValue) == 0x000008, "Member 'SceneComponent_GetSocketLocation::ReturnValue' has a wrong offset!");

    // Function Engine.SceneComponent.GetSocketQuaternion
    // 0x0030 (0x0030 - 0x0000)
    struct alignas(0x10) SceneComponent_GetSocketQuaternion final
    {
    public:
        API::FName                                   InSocketName;                                      // 0x0000(0x0008)(Parm, ZeroConstructor, IsPlainOldData, NoDestructor, HasGetValueTypeHash, NativeAccessSpecifierPublic)
        uint8_t                                         Pad_8[0x8];                                        // 0x0008(0x0008)(Fixing Size After Last Property [ Dumper-7 ])
        FQuat                                  ReturnValue;                                       // 0x0010(0x0020)(Parm, OutParm, ReturnParm, IsPlainOldData, NoDestructor, HasGetValueTypeHash, NativeAccessSpecifierPublic)
    };
    static_assert(alignof(SceneComponent_GetSocketQuaternion) == 0x000010, "Wrong alignment on SceneComponent_GetSocketQuaternion");
    static_assert(sizeof(SceneComponent_GetSocketQuaternion) == 0x000030, "Wrong size on SceneComponent_GetSocketQuaternion");
    static_assert(offsetof(SceneComponent_GetSocketQuaternion, InSocketName) == 0x000000, "Member 'SceneComponent_GetSocketQuaternion::InSocketName' has a wrong offset!");
    static_assert(offsetof(SceneComponent_GetSocketQuaternion, ReturnValue) == 0x000010, "Member 'SceneComponent_GetSocketQuaternion::ReturnValue' has a wrong offset!");

}


Stalker2VR::~Stalker2VR() {

}

namespace {
    // At most one log line per 10 s per call site (the aim hook can run every frame).
    template <typename... Args>
    void log_error_limited(uint64_t& last_ms, const char* fmt, Args... args) {
        const auto now = GetTickCount64();
        if(last_ms != 0 && now - last_ms < 10000) return;
        last_ms = now;
        API::get()->log_error(fmt, args...);
    }

    // SkeletalMeshComponent class, resolved once. A find_uobject miss costs ~400 ms, so a failed lookup is only
    // retried a few times, 10 s apart (an engine class is always there once the engine is up).
    API::UClass* get_skeletal_mesh_component_class() {
        static API::UClass* s_class = nullptr;
        static uint64_t s_last_attempt_ms = 0;
        static int s_attempts = 0;
        if(s_class != nullptr) return s_class;
        const auto now = GetTickCount64();
        if(s_attempts >= 5 || (s_last_attempt_ms != 0 && now - s_last_attempt_ms < 10000)) return nullptr;
        s_last_attempt_ms = now;
        ++s_attempts;
        s_class = API::get()->find_uobject<API::UClass>(L"Class /Script/Engine.SkeletalMeshComponent");
        return s_class;
    }

    // Full scan of the pawn's skeletal mesh components for the WeaponInHands mesh. Only runs when the per-pawn
    // cache (Stalker2VR::get_cached_weapon_in_hands) is empty, invalid or due for its periodic re-check.
    API::UObject* find_weapon_in_hands(API::UObject* pawn) {
        static uint64_t s_last_error_ms = 0;
        struct {
            API::UClass* c;
            API::TArray<API::UObject*> return_value{};
        } component_params;
        component_params.c = get_skeletal_mesh_component_class();

        if (component_params.c == nullptr || pawn == nullptr) {
            log_error_limited(s_last_error_ms, "[aim] SkeletalMeshComponent class or local pawn not available");
            return nullptr;
        }

        pawn->call_function(L"K2_GetComponentsByClass", &component_params);

        for (auto mesh : component_params.return_value) {
            if(mesh == nullptr) continue;
            auto name = mesh->get_fname()->to_string();
            if(name.contains(L"WeaponInHands")) {
                return mesh;
            }
        }
        return nullptr;
    }
}

// The game reuses one WeaponInHands component per pawn across weapon swaps, so it is cached per pawn and only
// re-resolved when the local pawn changes, when UObjectHook no longer knows it, or once a second as a safety net
// (every 100 ms while the pawn has none). The old path did a class lookup, K2_GetComponentsByClass (an engine
// array) and a string per component on every call of the aim getter.
API::UObject* Stalker2VR::get_cached_weapon_in_hands() {
    constexpr uint64_t RECHECK_MS = 1000;
    constexpr uint64_t RECHECK_EMPTY_MS = 100;
    const auto pawn = API::get()->get_local_pawn(0);

    std::scoped_lock _{m_weapon_cache_mutex};
    if(pawn == nullptr) {
        m_cached_pawn = nullptr;
        m_cached_weapon = nullptr;
        return nullptr;
    }

    const auto now = GetTickCount64();
    if(pawn == m_cached_pawn) {
        const auto age = now - m_weapon_cache_time_ms;
        if(m_cached_weapon == nullptr) {
            if(age < RECHECK_EMPTY_MS) return nullptr;
        } else if(age < RECHECK_MS && API::UObjectHook::exists(m_cached_weapon)) {
            return m_cached_weapon;
        }
    }

    m_cached_pawn = pawn;
    m_cached_weapon = find_weapon_in_hands(pawn);
    m_weapon_cache_time_ms = now;
    return m_cached_weapon;
}

SDK::FTransform get_socket_transform(API::UObject* mesh, const API::FName& socket_name, uint8_t transform_space = 0) {
    {
        SDK::SceneComponent_GetSocketTransform socket_params{};

        socket_params.InSocketName = socket_name;
        socket_params.TransformSpace = (SDK::ERelativeTransformSpace)transform_space;
        mesh->call_function(L"GetSocketTransform", &socket_params);
        return socket_params.ReturnValue;
    }
}

SDK::FTransform* Stalker2VR::on_get_weapon_forward(/*SDK::APC*/void* actor, SDK::FTransform* out_transform,/* this flag is not used in any way*/ int8_t type) {
    auto original_fn = g_plugin->m_original_on_get_weapon_forward;
    auto res = original_fn(actor, out_transform, type);

    // Which thread calls the aim getter can't be told from the code: log it once (game thread = the thread
    // on_pre_engine_tick runs on), and once more if it is ever called from another one. Behaviour is unchanged.
    const auto tid = GetCurrentThreadId();
    const auto game_tid = g_plugin->m_game_thread_id.load();
    if(game_tid != 0) {
        if(!g_plugin->m_aim_thread_logged.exchange(true)) {
            API::get()->log_info("[aim] get_weapon_origin first called on thread %lu (%s, game thread %lu)",
                (unsigned long)tid, tid == game_tid ? "the game thread" : "NOT the game thread", (unsigned long)game_tid);
        }
        if(tid != game_tid && !g_plugin->m_aim_offthread_logged.exchange(true)) {
            API::get()->log_info("[aim] get_weapon_origin called off the game thread (thread %lu)", (unsigned long)tid);
        }
    }

    auto weapon = g_plugin->get_cached_weapon_in_hands();
    if(weapon) {
        /* another candidate is AimSocket */
        static const API::FName s_muzzle{L"Muzzle"};
        auto socket_transform = get_socket_transform(weapon, s_muzzle, 0);
        res->Rotation = socket_transform.Rotation;
        res->Translation = socket_transform.Translation;
    }
    return res;
}


void Stalker2VR::on_initialize() {
    PLUGIN_LOG_ONCE("Stalker2VR::on_initialize()");
    hook();
}

void Stalker2VR::on_pre_engine_tick(API::UGameEngine* engine, float delta) {
    m_game_thread_id.store(GetCurrentThreadId()); // for the aim hook's thread check
    if(!m_ready_told) { // The scripts send their settings again (Reload plugins).
        m_ready_told = true;
        API::get()->dispatch_lua_event("Stalker2.PluginReady", "");
    }
    hand_reach::on_tick();
    if(!m_shot_aim_done && m_aim_function != 0 && ++m_shot_aim_wait >= SHOT_AIM_RETRY_TICKS) {
        m_shot_aim_wait = 0;
        hook_shot_aim();
    }

    // Only runs until the aim hook is placed (normally it already is, from on_initialize).
    if(m_aim_hook_done || ++m_aim_retry_ticks < AIM_RETRY_INTERVAL_TICKS) return;
    m_aim_retry_ticks = 0;
    hook_aim();
}

namespace {
    // Target of a direct (rel32) CALL or JMP.
    std::optional<uintptr_t> get_direct_branch_target(const INSTRUX& ix, uintptr_t ip) {
        if(ix.Instruction != ND_INS_CALLNR && ix.Instruction != ND_INS_JMPNR) return std::nullopt;
        if(ix.OperandsCount < 1 || ix.Operands[0].Type != ND_OP_OFFS) return std::nullopt;
        return ip + ix.Length + (intptr_t)ix.Operands[0].Info.RelativeOffset.Rel;
    }

    // __security_check_cookie starts with "cmp rcx, [rip+__security_cookie]".
    bool is_security_cookie_check(uintptr_t fn) {
        const auto ix = utility::decode_one((uint8_t*)fn);
        return ix && ix->Instruction == ND_INS_CMP && ix->OperandsCount >= 2
            && ix->Operands[0].Type == ND_OP_REG && ix->Operands[0].Info.Register.Reg == NDR_RCX
            && ix->Operands[1].Type == ND_OP_MEM && ix->Operands[1].Info.Memory.IsRipRel;
    }

    bool is_function_start(uintptr_t addr) {
        const auto mod = (uintptr_t)utility::get_executable();
        const auto size = utility::get_module_size(utility::get_executable()).value_or(0);
        if(addr <= mod || addr >= mod + size) return false;
        const auto entry = utility::find_function_entry(addr);
        return entry != nullptr && mod + entry->BeginAddress == addr;
    }

    // The C++ function an exec thunk (execFoo) forwards to: the last direct call in the thunk that is not the
    // stack-cookie check. Parameter unpacking (FFrame::Step) always comes before it.
    std::optional<uintptr_t> find_thunk_callee(uintptr_t thunk) {
        // Skip jmp stubs at the entry (incremental-link / hot-patch thunks).
        for(int i = 0; i < 4; ++i) {
            const auto ix = utility::decode_one((uint8_t*)thunk);
            if(!ix) return std::nullopt;
            const auto target = get_direct_branch_target(*ix, thunk);
            if(ix->Instruction != ND_INS_JMPNR || !target) break;
            thunk = *target;
        }

        const auto mod = (uintptr_t)utility::get_executable();
        const auto entry = utility::find_function_entry(thunk);
        const auto end = entry != nullptr ? mod + entry->EndAddress : thunk + 0x200;

        std::optional<uintptr_t> callee{};
        for(auto ip = thunk; ip < end;) {
            const auto ix = utility::decode_one((uint8_t*)ip);
            if(!ix) break;
            if(entry == nullptr && (ix->Instruction == ND_INS_RETN || ix->Instruction == ND_INS_INT3)) break;

            const auto target = get_direct_branch_target(*ix, ip);
            // A jmp that leaves the thunk is a tail call; one that stays inside is just control flow.
            const auto leaves = target && (*target < thunk || *target >= end);
            if(target && (ix->Instruction == ND_INS_CALLNR || leaves) && !is_security_cookie_check(*target)) {
                callee = target;
            }
            ip += ix->Length;
        }
        return callee;
    }

    // Survives exe patches: the game's own reflection data names the exec thunk of PC::GetRawAimTransform, and
    // the thunk calls the function we hook (the native aim-origin getter, also called directly from C++).
    std::optional<uintptr_t> resolve_get_weapon_origin_from_reflection() {
        const auto func = API::get()->find_uobject<API::UFunction>(L"Function /Script/Stalker2.PC.GetRawAimTransform");
        if(!func) return std::nullopt;
        const auto thunk = (uintptr_t)func->get_native_function();
        if(!thunk) return std::nullopt;
        const auto callee = find_thunk_callee(thunk);
        if(!callee || !is_function_start(*callee)) return std::nullopt;
        return callee;
    }

    // Fallback if reflection fails: the function's prologue in each exe it has been seen in, newest first.
    std::optional<uintptr_t> resolve_get_weapon_origin_from_patterns() {
        static const char* const patterns[] = {
            // 2026-10-27 patch
            "41 57 41 56 56 57 53 48 81 EC D0 00 00 00 0F 29 B4 24 C0 00 00 00 48 89 D3 48 8B 05 ? ? ? ? 48 31 E0 48 89 84 24 B8 00 00 00 4C 8B 35",
            // 2026-09-03 (UE 5.5.4 engine upgrade)
            "41 57 41 56 56 57 53 48 81 EC 00 01 00 00 66 44 0F 29 8C 24 F0 00 00 00 66 44 0F 29 84 24 E0 00 00 00 66 0F 29 BC 24 D0 00 00 00 0F 29 B4 24 C0 00 00 00 48 89 D3 48 8B 05 ? ? ? ? 48 31 E0",
            // original
            "48 89 5C 24 18 57 48 81 EC 90 00 00 00 48 8B 05 ? ? ? ? 48 33 C4 48 89 84 24 80 00 00 00 48 8B FA 48 8B D9 48 8D 54",
        };
        for(const auto pattern : patterns) {
            if(const auto addr = utility::scan(utility::get_executable(), pattern)) return addr;
        }
        return std::nullopt;
    }
}

bool Stalker2VR::hook_aim() {
    if(m_aim_hook_done) return true;

    const char* method = "reflection";
    auto target = resolve_get_weapon_origin_from_reflection();
    if(!target) {
        method = "pattern";
        target = resolve_get_weapon_origin_from_patterns();
    }

    if(!target) {
        if(++m_aim_resolve_attempts >= AIM_MAX_RESOLVE_ATTEMPTS) {
            m_aim_hook_done = true;
            PLUGIN_LOG_ONCE_ERROR("Failed to find get_weapon_origin function");
        }
        return false;
    }

    m_aim_hook_done = true;
    m_on_get_weapon_forward_hook_id = API::get()->param()->functions->register_inline_hook((void*)*target, (void*)&on_get_weapon_forward, (void**)&m_original_on_get_weapon_forward);
    if(m_on_get_weapon_forward_hook_id == -1) {
        PLUGIN_LOG_ONCE_ERROR("Failed to hook on_get_weapon_forward");
        return false;
    }
    m_aim_function = *target;
    API::get()->log_info("Hooked get_weapon_origin at exe+0x%llX (found via %s)", (unsigned long long)(*target - (uintptr_t)utility::get_executable()), method);
    return true;
}

void Stalker2VR::hook() {
    hook_aim();
    hook_scatter();
    hand_reach::hook();
}

void Stalker2VR::on_custom_event(const char* event_name, const char* event_data) {
    if(event_name == nullptr || event_data == nullptr) return;
    if(std::strcmp(event_name, "Stalker2.AimedShots") == 0) { // stalker2/aimed_shots.lua
        m_aimed_shots = event_data[0] != '0';
        API::get()->log_info("[aim] Aimed spread and no aim assist: %s", m_aimed_shots ? "on" : "off");
    } else if(std::strcmp(event_name, "Stalker2.Hands") == 0) { // stalker2/hand_interact.lua
        hand_reach::on_hands(event_data);
    }
}

// ---- Aimed shots ----
// A gun held and pointed by hand is aimed. The game knows nothing of that: it aims by a button. Two things are put right, for
// the player's own gun alone (both from optimumbox's STALKER2-UEVR fork):
//   - its spread is the weapon's aimed one, not the one from the hip;
//   - the gamepad's aim assist does not swing the shot onto somebody near the line.
// The shot itself still starts at the muzzle and goes along the bore (on_get_weapon_forward).

SDK::FTransform* Stalker2VR::on_get_shot_aim(void* actor, SDK::FTransform* out_transform, int8_t type) {
    if(g_plugin->m_aimed_shots && actor == (void*)API::get()->get_local_pawn(0)) {
        // As the original without its aim assist: the plain aim.
        return ((get_weapon_forward_t*)g_plugin->m_aim_function)(actor, out_transform, type);
    }
    return g_plugin->m_original_on_get_shot_aim(actor, out_transform, type);
}

// The pawn's virtual function that gives a shot its aim: a short one that calls the plain aim's function (hooked above) and
// then its aim assist component. Found in the player's own pawn, so it needs one.
void Stalker2VR::hook_shot_aim() {
    const auto pawn = API::get()->get_local_pawn(0);
    if(pawn == nullptr) return;
    const auto mod = (uintptr_t)utility::get_executable();
    const auto table = *(uintptr_t**)pawn;
    if(table == m_shot_aim_table) return; // Another kind of pawn (the main menu's), searched already.
    m_shot_aim_table = table;
    uintptr_t found = 0;
    for(int i = 0; i < 700; ++i) {
        const auto fn = table[i];
        if(!is_function_start(fn)) continue; // Shared stubs without unwind data lie between them.
        const auto end = mod + utility::find_function_entry(fn)->EndAddress;
        if(end - fn > 0x100) continue;
        for(auto ip = fn; ip < end;) {
            const auto ix = utility::decode_one((uint8_t*)ip);
            if(!ix) break;
            if(ix->Instruction == ND_INS_CALLNR && get_direct_branch_target(*ix, ip) == m_aim_function) {
                if(found != 0 && found != fn) { // Not the only one: a game patch changed something.
                    m_shot_aim_done = true;
                    API::get()->log_error("[aim] Two functions look like the shot's aim: aim assist left as it is");
                    return;
                }
                found = fn;
            }
            ip += ix->Length;
        }
    }
    if(found == 0) return;
    m_shot_aim_done = true;
    const auto id = API::get()->param()->functions->register_inline_hook((void*)found, (void*)&on_get_shot_aim, (void**)&m_original_on_get_shot_aim);
    if(id == -1) API::get()->log_error("[aim] Failed to hook the shot's aim");
    else API::get()->log_info("[aim] Hooked the shot's aim at exe+0x%llX", (unsigned long long)(found - mod));
}

namespace {
    // In the player's pawn and in its weapon. The pattern below holds the first, the scan in hook_scatter the second.
    constexpr size_t PAWN_WEAPON = 0x650, WEAPON_STATES = 0x250;
    constexpr uint32_t STATE_AIMING = 0x2000;
}

// How far a shot may stray. kind 2: the player's guns.
__m128 Stalker2VR::on_get_scatter(void* actor, int kind, void* state) {
    const auto original = g_plugin->m_original_on_get_scatter;
    if(kind != 2 || !g_plugin->m_aimed_shots || actor == nullptr || actor != (void*)API::get()->get_local_pawn(0)) return original(actor, kind, state);
    const auto weapon = *(uint8_t**)((uint8_t*)actor + PAWN_WEAPON);
    if(weapon == nullptr) return original(actor, kind, state);
    auto& states = *(uint32_t*)(weapon + WEAPON_STATES);
    if((states & STATE_AIMING) != 0) return original(actor, kind, state);
    states |= STATE_AIMING;
    const auto result = original(actor, kind, state);
    states &= ~STATE_AIMING;
    return result;
}

void Stalker2VR::hook_scatter() {
    const auto exe = utility::get_executable();
    const auto fn = utility::scan(exe, "41 57 41 56 41 55 41 54 56 57 55 53 48 81 EC D8 00 00 00 44 0F 29 8C 24 C0 00 00 00 44 0F 29 84 24 B0 00 00 00 0F 29 BC 24 A0 00 00 00 0F 29 B4 24 90 00 00 00 4C 89 C6 48 8B 05 ? ? ? ? 48 31 E0 48 89 84 24 88 00 00 00 89 54 24 3C 48 8B 81 50 06 00 00");
    // mov rcx, [weapon+0x250]; bt ecx, 13: the aiming state where on_get_scatter sets it.
    const auto entry = fn ? utility::find_function_entry(*fn) : nullptr;
    if(entry == nullptr || !utility::scan(*fn, entry->EndAddress - entry->BeginAddress, "48 8B 88 50 02 00 00 0F BA E1 0D")) {
        API::get()->log_error("[aim] The scatter function was not found: shots keep the game's scatter");
        return;
    }
    const auto id = API::get()->param()->functions->register_inline_hook((void*)*fn, (void*)&on_get_scatter, (void**)&m_original_on_get_scatter);
    if(id == -1) API::get()->log_error("[aim] Failed to hook the scatter function");
    else API::get()->log_info("[aim] Hooked the scatter function at exe+0x%llX", (unsigned long long)(*fn - (uintptr_t)exe));
}

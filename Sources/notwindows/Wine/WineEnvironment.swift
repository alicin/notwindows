import Foundation

/// Builds the process environment for a Wine invocation, mirroring what Sikarugir's wrapper launcher exports
/// but driven by per-game settings instead of a wrapper's Info.plist.
enum WineEnvironment {
    static func make(
        engine: Engine,
        runtime: Runtime,
        prefix: URL,
        settings: GameSettings,
        cacheDirectory: URL? = nil,
        extraDLLOverrides: [String] = [],
        measuresFrames: Bool = false,
        base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "SHELL", "__CF_USER_TEXT_ENCODING", "SSH_AUTH_SOCK"] {
            if let value = base[key] { env[key] = value }
        }
        env["LANG"] = base["LANG"] ?? "en_US.UTF-8"

        env["WINEPREFIX"] = prefix.path
        env["CX_ROOT"] = engine.bundle.path
        env["PATH"] = [engine.bin.path, runtime.tools.path, "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        if engine.isWin32Only {
            env["WINEARCH"] = "win32"
        } else {
            env["WINEDLLPATH"] = ["x86_64-windows", "i386-windows", "x86_64-unix"]
                .map { engine.wineLib.appendingPathComponent($0).path }
                .joined(separator: ":")
        }
        env["DYLD_FALLBACK_LIBRARY_PATH"] = [
            engine.lib.path,
            runtime.frameworks.path,
            runtime.gstreamerLibraries.path,
            "/opt/wine/lib", "/usr/lib", "/usr/libexec", "/usr/lib/system",
        ].joined(separator: ":")
        env["GST_PLUGIN_PATH"] = runtime.gstreamerLibraries.appendingPathComponent("gstreamer-1.0").path
        env["VK_DRIVER_FILES"] = runtime.icd(for: settings.vulkanDriver).path

        // Sikarugir's ntdll refuses to spawn child processes without this marker.
        env["SikarugirAppWine11"] = "1"
        env["WINEBOOT_HIDE_DIALOG"] = "1"
        env["WINEDEBUG"] = settings.logLevel.winedebug
        env["WINEMSYNC"] = settings.msync ? "1" : "0"
        env["WINEESYNC"] = settings.esync ? "1" : "0"
        // wine32on64 crashes at startup when Rosetta advertises AVX.
        if settings.advertiseAVX && !engine.isWin32Only { env["ROSETTA_ADVERTISE_AVX"] = "1" }
        env["FEX_X87REDUCEDPRECISION"] = "1"
        env["DOTNET_EnableWriteXorExecute"] = "0"
        env["CX_FWD_COMPAT_GL_CTX"] = "1"
        env["QMLSCENE_DEVICE"] = "softwarecontext"
        env["SDL_JOYSTICK_MFI"] = settings.disableMFiControllers ? "0" : "1"

        env["MTL_HUD_ENABLED"] = settings.metalHUD ? "1" : "0"
        if measuresFrames {
            // FrameLog reads what these write to the game's log.
            env["WINEDEBUG"] = settings.logLevel.winedebug + ",trace+fps"
            env["MTL_HUD_ENABLED"] = "1"
            env["MTL_HUD_LOG_ENABLED"] = "1"
            if !settings.metalHUD {
                env["MTL_HUD_HIDDEN"] = "1"
                // Clear as glass, should a version of macOS not know how to hide it.
                env["MTL_HUD_OPACITY"] = "0"
                env["MTL_HUD_DISABLE_MENU_BAR"] = "1"
            }
        }
        env["MVK_CONFIG_FAST_MATH_ENABLED"] = settings.moltenVKFastMath ? "1" : "0"
        env["MVK_CONFIG_RESUME_LOST_DEVICE"] = "1"

        let d3dmetalExternal = runtime.renderer("d3dmetal").appendingPathComponent("external")
        let libd3dshared = d3dmetalExternal.appendingPathComponent("libd3dshared.dylib").path
        env["CX_APPLEGPTK_LIBD3DSHARED_PATH"] = libd3dshared
        env["CX_APPLEGPT_LIBD3DSHARED_PATH"] = libd3dshared

        func rendererPath(_ name: String) -> String { runtime.renderer(name).appendingPathComponent("wine").path }

        let renderers = renderers(for: settings, engine: engine)

        switch renderers.direct3DBackend {
        case .wined3d:
            break
        case .dxmt:
            env["WINEDLLPATH_DXMT"] = rendererPath("dxmt")
            env["WINEDLLPATH_PREPEND"] = rendererPath("dxmt")
            env["DXMT_ALLOW_CROSS_PROCESS_SWAPCHAIN"] = "1"
            // Without a path DXMT recompiles every shader each launch.
            if let cacheDirectory { env["DXMT_SHADER_CACHE_PATH"] = cacheDirectory.appendingPathComponent("dxmt").path }
        case .dxvk:
            env["WINEDLLPATH_DXVK"] = rendererPath(dxvkRendererName(for: settings))
        case .d3dmetal:
            env["WINEDLLPATH_D3DMETAL"] = rendererPath("d3dmetal")
            env["CX_D3DMETALPATH"] = d3dmetalExternal.path
        }

        if renderers.direct3DBackend == .dxvk || renderers.direct3D9Backend == .d9vk {
            env["DXVK_ASYNC"] = settings.dxvkAsync ? "1" : "0"
            if let hud = settings.dxvkHUD.envValue { env["DXVK_HUD"] = hud }
            if let cacheDirectory {
                env["DXVK_SHADER_CACHE_PATH"] = cacheDirectory.appendingPathComponent("dxvk").path
                // DXVK 1.x/2.x keep a pipeline state cache; 3.x relies on the driver instead.
                env["DXVK_STATE_CACHE_PATH"] = cacheDirectory.appendingPathComponent("dxvk").path
            }
        }
        if settings.frameLimit > 0 {
            if renderers.direct3DBackend == .dxmt { env["DXMT_CONFIG"] = "d3d11.preferredMaxFrameRate=\(settings.frameLimit)" }
            if renderers.direct3DBackend == .d3dmetal { env["D3DM_MAX_FPS"] = String(settings.frameLimit) }
            if renderers.direct3DBackend == .dxvk || renderers.direct3D9Backend == .d9vk {
                // DXVK 3.x replaced the variable that 1.10 and 2.3 read with settings.
                env["DXVK_FRAME_RATE"] = String(settings.frameLimit)
                env["DXVK_CONFIG"] = ["dxvk", "dxgi", "d3d9"].map { "\($0).maxFrameRate = \(settings.frameLimit)" }.joined(separator: "; ")
            }
        }
        if renderers.direct3D9Backend == .d9vk { env["WINEDLLPATH_D9VK"] = rendererPath(d9vkRendererName(for: settings)) }
        if renderers.cncDDraw { env["WINEDLLPATH_CNCD"] = rendererPath("cnc_ddraw") }

        var overrides = extraDLLOverrides
        // winerosetta sits next to the game as a native d3d9.dll.
        if settings.wineRosetta { overrides.append("d3d9=n,b") }
        if settings.skipMono { overrides.append("mscoree=") }
        if settings.skipGecko { overrides.append("mshtml=") }
        overrides += settings.dllOverrides
            .filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { "\($0.name.trimmingCharacters(in: .whitespaces))=\($0.mode.rawValue)" }
        if !overrides.isEmpty { env["WINEDLLOVERRIDES"] = overrides.joined(separator: ";") }

        for variable in settings.environment where !variable.key.trimmingCharacters(in: .whitespaces).isEmpty {
            let key = variable.key.trimmingCharacters(in: .whitespaces)
            // These hold lists of settings; the player's own go last, where they win.
            if ["DXMT_CONFIG", "DXVK_CONFIG"].contains(key), let ours = env[key] {
                env[key] = ours + ";" + variable.value
            } else {
                env[key] = variable.value
            }
        }
        return env
    }

    /// The renderer settings that take effect with `engine`. The WINEDLLPATH_* renderer hooks are Sikarugir's; builds
    /// without them (CrossOver's 32-bit engine, upstream Wine) always draw through WineD3D.
    static func renderers(for settings: GameSettings, engine: Engine) -> GameSettings {
        guard !engine.capabilities.rendererHooks else { return settings }
        var settings = settings
        settings.direct3DBackend = .wined3d
        settings.direct3D9Backend = .wined3d
        settings.cncDDraw = false
        return settings
    }

    /// D9VK 3.x needs Vulkan 1.3, which MoltenVK lacks; the `dxvk` folder carries D9VK 2.3 for that case.
    static func d9vkRendererName(for settings: GameSettings) -> String {
        switch settings.dxvkVersion {
        case .legacy: "dxvk"
        case .modern: "d9vk"
        case .automatic: settings.vulkanDriver == .moltenVK ? "dxvk" : "d9vk"
        }
    }

    static func dxvkRendererName(for settings: GameSettings) -> String {
        switch settings.dxvkVersion {
        case .legacy: "dxvk"
        case .modern: "dxvk3"
        case .automatic: settings.vulkanDriver == .kosmicKrisp ? "dxvk3" : "dxvk"
        }
    }
}

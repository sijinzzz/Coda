import Foundation

// MARK: - 平台注册（本地音乐库 + 115 网盘）
//
// 目标路径（fork 后放置）：
//   Sources/Coda/Core/ExtensionRegistry.swift
//
// 在 App 启动时调用 `ExtensionRegistry.registerAll()`，
// 把两个新平台注册进 PlatformRegistry，UI 自动感知。

@MainActor
public enum ExtensionRegistry {
    private static var registered = false

    public static func registerAll() {
        guard !registered else { return }
        registered = true

        // 本地音乐库
        PlatformRegistry.register(LocalLibraryPlatform())

        // 115 网盘
        PlatformRegistry.register(Cloud115Platform())
    }
}

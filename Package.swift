// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KillSwitch",
    platforms: [.macOS(.v13)],
    targets: [
        .systemLibrary(
            name: "CSQLite",
            path: "Sources/CSQLite"
        ),
        .target(
            name: "TableQueryCore",
            path: "Sources/TableQueryCore"
        ),
        .target(
            name: "DiskCleanupCore",
            dependencies: ["TableQueryCore"],
            path: "Sources/DiskCleanupCore"
        ),
        .target(
            name: "DevCleanupCore",
            dependencies: ["TableQueryCore"],
            path: "Sources/DevCleanupCore"
        ),
        .target(
            name: "KeepAwakeCore",
            path: "Sources/KeepAwakeCore"
        ),
        .target(
            name: "InstallCore",
            path: "Sources/InstallCore"
        ),
        .target(
            name: "SystemMetricsCore",
            dependencies: ["CSQLite", "TableQueryCore"],
            path: "Sources/SystemMetricsCore"
        ),
        .target(
            name: "ScreenTimeCore",
            path: "Sources/ScreenTimeCore"
        ),
        .target(
            name: "SoftwareInventoryCore",
            dependencies: ["CSQLite", "InstallCore"],
            path: "Sources/SoftwareInventoryCore"
        ),
        .target(
            name: "MaintenanceCore",
            dependencies: ["SoftwareInventoryCore"],
            path: "Sources/MaintenanceCore"
        ),
        .target(
            name: "BaselineCore",
            path: "Sources/BaselineCore"
        ),
        .target(
            name: "InferenceCore",
            dependencies: ["DevCleanupCore", "SystemMetricsCore", "TableQueryCore"],
            path: "Sources/InferenceCore"
        ),
        .target(
            name: "StartupCore",
            dependencies: ["InstallCore", "TableQueryCore"],
            path: "Sources/StartupCore"
        ),
        .executableTarget(
            name: "KillSwitch",
            dependencies: [
                "BaselineCore",
                "DiskCleanupCore",
                "DevCleanupCore",
                "InferenceCore",
                "InstallCore",
                "KeepAwakeCore",
                "MaintenanceCore",
                "ScreenTimeCore",
                "SoftwareInventoryCore",
                "StartupCore",
                "SystemMetricsCore",
                "TableQueryCore"
            ],
            path: "Sources/KillSwitch"
        ),
        .executableTarget(
            name: "KillSwitchUpdateHelper",
            dependencies: ["InstallCore"],
            path: "Sources/KillSwitchUpdateHelper"
        ),
        .executableTarget(
            name: "DiskCleanupCoreChecks",
            dependencies: ["DiskCleanupCore", "TableQueryCore"],
            path: "Tests/DiskCleanupCoreChecks"
        ),
        .executableTarget(
            name: "DevCleanupCoreChecks",
            dependencies: ["DevCleanupCore", "TableQueryCore"],
            path: "Tests/DevCleanupCoreChecks"
        ),
        .executableTarget(
            name: "InstallCoreChecks",
            dependencies: ["InstallCore"],
            path: "Tests/InstallCoreChecks"
        ),
        .executableTarget(
            name: "SystemMetricsChecks",
            dependencies: ["CSQLite", "InstallCore", "SystemMetricsCore", "TableQueryCore"],
            path: "Tests/SystemMetricsChecks"
        ),
        .executableTarget(
            name: "ScreenTimeCoreChecks",
            dependencies: ["ScreenTimeCore"],
            path: "Tests/ScreenTimeCoreChecks"
        ),
        .executableTarget(
            name: "MaintenanceCoreChecks",
            dependencies: ["MaintenanceCore", "SoftwareInventoryCore"],
            path: "Tests/MaintenanceCoreChecks"
        ),
        .executableTarget(
            name: "SoftwareInventoryCoreChecks",
            dependencies: ["SoftwareInventoryCore"],
            path: "Tests/SoftwareInventoryCoreChecks"
        ),
        .executableTarget(
            name: "BaselineCoreChecks",
            dependencies: ["BaselineCore"],
            path: "Tests/BaselineCoreChecks"
        ),
        .executableTarget(
            name: "InferenceCoreChecks",
            dependencies: ["InferenceCore", "SystemMetricsCore", "TableQueryCore"],
            path: "Tests/InferenceCoreChecks"
        ),
        .executableTarget(
            name: "StartupCoreChecks",
            dependencies: ["InstallCore", "StartupCore", "TableQueryCore"],
            path: "Tests/StartupCoreChecks"
        )
    ]
)

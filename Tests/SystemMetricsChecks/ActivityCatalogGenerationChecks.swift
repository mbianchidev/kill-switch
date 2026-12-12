import Foundation
import SystemMetricsCore

extension SystemMetricsChecks {
    static func checkCatalogDescriptorGeneration() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func process(_ pid: Int32, _ name: String) -> ActivityProcessDescriptor {
            ActivityProcessDescriptor(
                identity: ActivityProcessIdentity(bootSession: "synthetic-generation-boot", pid: pid, startTime: 100),
                name: name, user: "sample-user"
            )
        }
        let first = process(301, "First worker")
        let second = process(302, "Second worker")
        var catalog = ActivityProcessCatalog()
        let empty = catalog.descriptorGeneration

        catalog.observe([first, second], now: start)
        let added = catalog.descriptorGeneration
        check(added != empty, "catalog generation changes when processes appear")

        catalog.observe([first, second], now: start.addingTimeInterval(6))
        check(catalog.descriptorGeneration == added, "catalog generation is stable for an unchanged sample")

        catalog.observe([process(301, "Renamed worker"), second], now: start.addingTimeInterval(12))
        let renamed = catalog.descriptorGeneration
        check(renamed != added, "catalog generation changes when a process is renamed")

        let exitedAt = start.addingTimeInterval(18)
        let renamedFirst = process(301, "Renamed worker")
        catalog.observe(
            [renamedFirst], inventory: ActivityProcessInventory([301: .present(renamedFirst.id), 302: .absent]),
            now: exitedAt
        )
        check(catalog.descriptorGeneration == renamed, "catalog generation is stable when a process only exits")
        catalog.prune(now: exitedAt.addingTimeInterval(ActivityProcessCatalog.terminatedRetention))
        check(catalog.descriptorGeneration != renamed, "catalog generation changes when records expire")

        let beforeReset = catalog.descriptorGeneration
        catalog.resetKeepingLiveProcesses()
        check(catalog.descriptorGeneration != beforeReset, "catalog generation changes after clearing history")
    }
}

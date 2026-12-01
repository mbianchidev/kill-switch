import CSQLite
import Foundation
import SystemMetricsCore

extension SystemMetricsChecks {
    static func checkThermalSensors() {
        let sensors = ThermalSensorDecoding.normalized([
            ("PMU tdie2", 40), ("PMU tdie10", 41), ("PMU tdie2", 42), ("Unpopulated", 0), ("Broken", .nan),
            ("Absurd", 400), ("  ", 30)
        ])
        check(sensors.map(\.name) == ["PMU tdie2", "PMU tdie2 (2)", "PMU tdie10", "Unnamed sensor"],
              "sensor names sort naturally, duplicates stay distinct, and blank names are labelled")
        check(!sensors.contains { $0.celsius == 0 || $0.celsius > 150 || $0.celsius.isNaN },
              "unpopulated or implausible sensors are omitted rather than shown")
        let snapshot = ThermalSensorSnapshot(date: Date(), sensors: sensors, fans: [], sensorError: nil, fanError: nil)
        check(snapshot.hottest?.celsius == 42 && snapshot.averageCelsius.map { approximately($0, 38.25) } == true,
              "derives the hottest and average sensor")
        check(ThermalSensorSnapshot(date: Date(), sensors: [], fans: [], sensorError: "x", fanError: nil).averageCelsius == nil,
              "no sensors means no invented average")
        check(ThermalSensorDecoding.barFraction(55) == 0.5 && ThermalSensorDecoding.barFraction(500) == 1,
              "temperature bars use a fixed scale and clamp")

        check(ThermalSensorDecoding.fourCharacterCode("F0Ac") == 0x4630_4163
              && ThermalSensorDecoding.fourCharacterString(0x666c_7420) == "flt "
              && ThermalSensorDecoding.fourCharacterCode("TOO LONG") == nil,
              "encodes and decodes four-character SMC codes")
        var float = Float(1693.5).bitPattern
        let floatBytes = withUnsafeBytes(of: &float) { Array($0) }
        check(ThermalSensorDecoding.decodeSMC(type: "flt ", bytes: floatBytes) == 1693.5,
              "decodes Apple silicon little-endian float fan speeds")
        check(ThermalSensorDecoding.decodeSMC(type: "fpe2", bytes: [0x1a, 0x90]) == 1700,
              "decodes Intel fpe2 fan speeds")
        check(ThermalSensorDecoding.decodeSMC(type: "sp78", bytes: [0x2d, 0x80]) == 45.5
              && ThermalSensorDecoding.decodeSMC(type: "sp78", bytes: [0xff, 0x00]) == -1,
              "decodes signed sp78 temperatures")
        check(ThermalSensorDecoding.decodeSMC(type: "ui8 ", bytes: [2]) == 2
              && ThermalSensorDecoding.decodeSMC(type: "ch8*", bytes: [1, 2]) == nil
              && ThermalSensorDecoding.decodeSMC(type: "fpe2", bytes: [1]) == nil,
              "unsupported or short SMC values are unavailable, not guessed")
        let fan = FanReading(index: 0, rpm: 2_450, minimumRPM: 1_200, maximumRPM: 4_900)
        check(fan.name == "Fan 1" && fan.fraction == 0.5, "fan bars are relative to the reported maximum")
        check(FanReading(index: 1, rpm: 1_000, minimumRPM: nil, maximumRPM: nil).fraction == nil
              && ThermalSensorDecoding.validRPM(-1) == nil && ThermalSensorDecoding.validRPM(0) == 0,
              "a fan without a maximum has no invented fraction; a stopped fan is zero")
    }

    static func checkBatteryDetailsAndHistory() {
        let silicon = SystemBatteryDetails.decode([
            "DesignCapacity": 4_382, "AppleRawMaxCapacity": 3_944, "MaxCapacity": 100, "Temperature": 3_055, "Voltage": 12_800
        ])
        check(silicon.healthPercent == 90 && silicon.fullChargeCapacitymAh == 3_944
              && silicon.temperatureCelsius.map { approximately($0, 30.55) } == true,
              "battery health uses the raw full-charge capacity, not Apple silicon's percentage")
        let percentOnly = SystemBatteryDetails.decode(["DesignCapacity": 4_382, "MaxCapacity": 100])
        check(percentOnly.fullChargeCapacitymAh == nil && percentOnly.healthPercent == nil,
              "a percentage MaxCapacity is never treated as milliamp-hours")
        check(SystemBatteryDetails.decode(["DesignCapacity": 1_000, "NominalChargeCapacity": 1_200]).healthPercent == 100,
              "health is capped at 100%")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func sample(_ minutesAgo: Double, _ level: Double, plugged: Bool, temperature: Double? = 30) -> BatterySample {
            BatterySample(date: now.addingTimeInterval(-minutesAgo * 60), level: level, isCharging: plugged,
                          isExternalPower: plugged, temperatureCelsius: temperature)
        }
        // Plugged in from 30% to 100%, then two hours on battery losing 20 points, a 3-hour gap, and a short session.
        let samples = [
            sample(600, 30, plugged: true), sample(540, 60, plugged: true), sample(480, 100, plugged: true),
            sample(420, 100, plugged: false), sample(360, 90, plugged: false), sample(300, 80, plugged: false),
            sample(120, 50, plugged: true), sample(60, 70, plugged: true), sample(0, 70, plugged: true)
        ]
        let history = BatteryHistoryAnalyzer.analyze(samples: samples, screen: [
            ScreenStateSample(date: now.addingTimeInterval(-90 * 60), isOn: true),
            ScreenStateSample(date: now.addingTimeInterval(-30 * 60), isOn: false)
        ], range: .day, now: now)
        check(history.buckets.count == 24, "a day has hourly buckets")
        check(approximately(history.summary.onBatteryHours, 2) && approximately(history.summary.onPowerHours, 5),
              "on-battery and on-power time exclude the logging gap")
        check(history.summary.averageDrainPerHour.map { approximately($0, 10) } == true,
              "drain is charge lost per hour on battery")
        check(history.sessions.count == 2 && history.sessions[0].startLevel == 30 && history.sessions[0].endLevel == 100
              && history.sessions[1].startLevel == 50,
              "a logging gap or unplug ends a charging session")
        check(history.summary.typicalPlugInLevel == 40 && history.summary.lowestLevel == 30,
              "summarizes typical plug-in level and the lowest charge")
        check(Set(history.points.map(\.segment)).count == 2, "a logging gap breaks the charge chart into segments")
        check(history.summary.screenOnHours.map { approximately($0, 1) } == true, "screen-on time follows state changes")
        let nearFull = history.buckets.compactMap(\.nearFullHours).reduce(0, +)
        check(approximately(nearFull, 2), "time near full counts only logged intervals at or above 95%")
        check(history.buckets.first?.nearFullHours == nil, "unlogged periods are unavailable, not zero")
        let noScreen = BatteryHistoryAnalyzer.analyze(samples: samples, screen: nil, range: .week, now: now)
        check(noScreen.buckets.count == 7 && noScreen.summary.screenOnHours == nil && !noScreen.hasScreenData,
              "a week has daily buckets and missing screen data stays unavailable")
        let dense = (0..<5_000).map { sample(Double($0), 50, plugged: true) }
        check(BatteryHistoryAnalyzer.analyze(samples: dense, screen: nil, range: .month, now: now).points.count <= 1_600,
              "dense history is thinned for charting")

        checkPowerLogQuery(now: now)
        check(PowerLogError.accessDenied("/synthetic").needsFullDiskAccess && !PowerLogError.noBatteryTable.needsFullDiskAccess,
              "only a permission failure suggests Full Disk Access")
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).PLSQL").path
        do {
            _ = try PowerLogReader(locations: [missing]).read(since: now)
            check(false, "a missing PowerLog must fail")
        } catch {
            check(error as? PowerLogError == .notFound([missing]), "a missing PowerLog reports where it looked")
        }
    }

    private static func checkPowerLogQuery(now: Date) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SyntheticPowerLog-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
            check(false, "creates a synthetic PowerLog")
            return
        }
        let base = now.timeIntervalSince1970
        let sql = """
            CREATE TABLE PLBatteryAgent_EventBackward_Battery (ID INTEGER PRIMARY KEY, timestamp REAL, Level REAL,
              IsCharging INTEGER, ExternalConnected INTEGER, Temperature INTEGER);
            INSERT INTO PLBatteryAgent_EventBackward_Battery (timestamp, Level, IsCharging, ExternalConnected, Temperature) VALUES
              (\(base - 100_000), 10, 0, 0, 2900), (\(base - 600), 55.5, 1, 1, 3011), (\(base - 300), 56, NULL, 1, NULL);
            CREATE TABLE PLScreenStateAgent_EventForward_ScreenState (ID INTEGER PRIMARY KEY, timestamp REAL, ScreenOn INTEGER);
            INSERT INTO PLScreenStateAgent_EventForward_ScreenState (timestamp, ScreenOn) VALUES
              (\(base - 90_000), 1), (\(base - 50_000), 0), (\(base - 200), 1);
            """
        let created = sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK
        sqlite3_close(database)
        check(created, "writes the synthetic PowerLog")
        do {
            let data = try PowerLogReader.query(databaseAt: url.path, since: now.addingTimeInterval(-3_600), source: "synthetic")
            check(data.samples.map(\.level) == [55.5, 56], "reads only battery samples in range")
            check(data.samples.first?.temperatureCelsius.map { approximately($0, 30.11) } == true
                  && data.samples.last?.isCharging == nil && data.samples.last?.isExternalPower == true,
                  "decodes PowerLog temperature units and keeps missing flags unavailable")
            check(data.screen?.map(\.isOn) == [false, true],
                  "screen state includes the last change before the range")
        } catch {
            check(false, "queries a synthetic PowerLog: \(error.localizedDescription)")
        }
    }

    static func checkProcessorAndKernelDetails() {
        let integers: [String: Int] = [
            "hw.nperflevels": 2, "hw.perflevel0.physicalcpu": 4, "hw.perflevel0.logicalcpu": 4,
            "hw.perflevel0.l1icachesize": 196_608, "hw.perflevel0.l1dcachesize": 131_072, "hw.perflevel0.l2cachesize": 12_582_912,
            "hw.perflevel0.cpusperl2": 4, "hw.perflevel1.physicalcpu": 4, "hw.pagesize": 16_384, "hw.memsize": 17_179_869_184,
            "kern.maxproc": 4_000, "kern.maxfilesperproc": 122_880
        ]
        let strings = ["hw.perflevel0.name": "Performance", "kern.osversion": "99A001", "kern.version": "Synthetic kernel\n"]
        let processor = SystemDetailsParser.processor(integer: { integers[$0] }, string: { strings[$0] })
        check(processor.clusters.map(\.name) == ["Performance", "Efficiency"]
              && processor.clusters[0].l2Cache == 12_582_912 && processor.clusters[1].l2Cache == nil
              && processor.pageSize == 16_384 && processor.l3Cache == nil,
              "reads CPU clusters and caches without inventing missing values")
        let intel = SystemDetailsParser.processor(integer: { ["hw.physicalcpu": 6, "hw.l3cachesize": 12_582_912][$0] }, string: { _ in nil })
        check(intel.clusters.count == 1 && intel.clusters[0].physicalCores == 6 && intel.l3Cache == 12_582_912,
              "Macs without performance levels report one cluster")
        let kernel = SystemDetailsParser.kernel(productVersion: "99.0.0", integer: { integers[$0] }, string: { strings[$0] })
        check(kernel.build == "99A001" && kernel.kernelVersion == "Synthetic kernel" && kernel.maximumProcesses == 4_000
              && kernel.maximumFiles == nil && kernel.maximumFilesPerProcess == 122_880,
              "reads kernel version and limits")
        check(SystemDetailsReader.sysctlInteger("hw.pagesize").map { $0 > 0 } == true
              && SystemDetailsReader.sysctlString("kern.osrelease") != nil
              && SystemDetailsReader.sysctlInteger("synthetic.missing") == nil,
              "reads live sysctls and reports missing ones as unavailable")
        let json = #"""
        {"SPHardwareDataType": [{"chip_type": "Synthetic Chip", "boot_rom_version": "99.1.1", "os_loader_version": "99.1.1",
          "number_processors": "proc 8:4:4"}],
         "SPDisplaysDataType": [{"_name": "Synthetic GPU", "sppci_model": "Synthetic GPU", "sppci_cores": "8"}]}
        """#
        let hardware = try? SystemDetailsParser.parseProfiler(Data(json.utf8))
        check(hardware?.chip == "Synthetic Chip" && hardware?.firmwareVersion == "99.1.1" && hardware?.processorSummary == "proc 8:4:4"
              && hardware?.graphics == ["Synthetic GPU, 8 cores"],
              "parses firmware, chip, core counts, and graphics")
    }
}

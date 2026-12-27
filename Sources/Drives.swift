import CryptoKit
import DiskArbitration
import Foundation
import IOKit

private func property(_ service: io_object_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}

private func entryID(_ service: io_object_t) -> UInt64? {
    var value: UInt64 = 0
    return IORegistryEntryGetRegistryEntryID(service, &value) == KERN_SUCCESS ? value : nil
}

private let bootID: String = {
    var bytes = [CChar](repeating: 0, count: 64)
    var size = bytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else {
        return UUID().uuidString
    }
    return String(cString: bytes)
}()

private func localKey(_ components: [String]) -> String {
    SHA256.hash(data: Data(components.joined(separator: "\u{0}").utf8))
        .map { String(format: "%02x", $0) }.joined()
}

private final class Counter {
    let driver: io_service_t

    init(_ driver: io_service_t) {
        self.driver = driver
        IOObjectRetain(driver)
    }

    deinit { IOObjectRelease(driver) }

    func read() -> UInt64? {
        let stats = property(driver, "Statistics") as? [String: Any]
        return (stats?["Bytes (Write)"] as? NSNumber)?.uint64Value
    }

    // Use this drive's parent, never a global controller or a reusable BSD name.
    func wear() -> WearReading? {
        var device: io_service_t = 0
        guard IORegistryEntryGetParentEntry(driver, kIOServicePlane, &device) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(device) }
        var units: UInt64 = 0
        var warning = false, temperature = false
        let used = readNVMeWear(device, &units, &warning, &temperature)
        return used < 0 ? nil : WearReading(percent: Int(used), units: units, warning: warning,
                                           temperatureWarning: temperature ? true : nil)
    }
}

struct Drive: Identifiable {
    var stableID: String?
    let source: String
    let name: String
    let bsd: String
    let isInternal: Bool
    let read: () -> UInt64?
    var capacityGB: Double?
    var readWear: (() -> WearReading?)?
    var id: String { stableID ?? source }
    var persistent: Bool { stableID != nil }

    static func identifier(uuid: String?, serial: String?) -> String? {
        for value in [uuid, serial] {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            if text.contains(where: { ($0.isLetter || $0.isNumber) && $0 != "0" }) { return text }
        }
        return nil
    }

    // Remember demonstrated collisions even after one of the drives disconnects.
    static func resolve(_ devices: [Drive], conflicts: inout Set<String>) -> [Drive] {
        var seen = Set<String>()
        for drive in devices {
            if let id = drive.stableID, !seen.insert(id).inserted { conflicts.insert(id) }
        }
        return devices.map { device in
            var drive = device
            if let id = drive.stableID, conflicts.contains(id) { drive.stableID = nil }
            return drive
        }
    }

    static func supported(bus: String, location: String, medium: String) -> Bool {
        !bus.isEmpty && !bus.localizedCaseInsensitiveContains("virtual") &&
        !["File", "RAM", "Virtual", "Network"].contains(location) && medium != "Rotational"
    }

}

extension Drive {
    // Enumerating direct whole-media children excludes partitions and APFS volumes.
    private init?(_ driver: io_service_t) {
        var device: io_service_t = 0
        guard IORegistryEntryGetParentEntry(driver, kIOServicePlane, &device) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(device) }
        let info = property(device, "Device Characteristics") as? [String: Any] ?? [:]
        let transport = property(device, "Protocol Characteristics") as? [String: Any] ?? [:]
        let bus = transport["Physical Interconnect"] as? String ?? ""
        let location = transport["Physical Interconnect Location"] as? String ?? ""
        let medium = info["Medium Type"] as? String ?? ""
        guard Drive.supported(bus: bus, location: location, medium: medium) else { return nil }

        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &children) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(children) }
        var media: io_service_t = 0
        while case let child = IOIteratorNext(children), child != 0 {
            if IOObjectConformsTo(child, "IOMedia") != 0,
               property(child, "Whole") as? Bool == true, property(child, "Writable") as? Bool == true {
                media = child
                break
            }
            IOObjectRelease(child)
        }
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        guard let bsd = property(media, "BSD Name") as? String,
              let registry = entryID(media), let instance = entryID(driver) else { return nil }

        let model = (info["Product Name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let capacity = property(media, "Size") as? NSNumber
        let size = capacity?.stringValue ?? ""
        capacityGB = capacity.map { $0.doubleValue / 1_000_000_000 }
        let serial = (info["Serial Number"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stable = Self.identifier(uuid: property(media, "UUID") as? String, serial: serial)
        isInternal = location == "Internal"
        let kind = medium == "Solid State" ? "SSD" : "drive"
        name = isInternal ? "Internal \(kind)" : (model.isEmpty ? "External \(kind)" : model)
        self.bsd = bsd
        source = localKey([bootID, String(instance), String(registry)])
        stableID = stable.map { localKey([model, size, $0]) }
        let counter = Counter(driver)
        read = counter.read
        if property(device, "NVMe SMART Capable") as? Bool == true { readWear = counter.wear }
    }

    static func discover() -> [Drive]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var result: [Drive] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let drive = Drive(service) { result.append(drive) }
        }
        return result.sorted {
            $0.isInternal != $1.isInternal ? $0.isInternal : $0.bsd < $1.bsd
        }
    }
}

// We listen for topology changes, never for file activity.
final class DriveObserver {
    private let session: DASession
    private let changed: () -> Void

    init?(changed: @escaping () -> Void) {
        guard let session = DASessionCreate(nil) else { return nil }
        self.session = session
        self.changed = changed
        let callback: DADiskAppearedCallback = { _, context in
            guard let context else { return }
            Unmanaged<DriveObserver>.fromOpaque(context).takeUnretainedValue().changed()
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let whole = kDADiskDescriptionMatchMediaWhole.takeUnretainedValue()
        DARegisterDiskAppearedCallback(session, whole, callback, context)
        DARegisterDiskDisappearedCallback(session, whole, callback, context)
        DASessionSetDispatchQueue(session, .main)
    }

    deinit { DASessionSetDispatchQueue(session, nil) }
}

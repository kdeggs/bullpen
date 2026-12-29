import Foundation
import IOKit

/// What this Mac is.
public enum Machine {
    public static var cpuCores: Int { ProcessInfo.processInfo.processorCount }

    /// Nil if the driver doesn't say.
    public static let gpuCores: Int? = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, "gpu-core-count" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Int
    }()

    /// Such as "Mac Studio", without the details that follow in parentheses. Nil if macOS doesn't say.
    public static var name: String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        let value = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)
        guard let data = value?.takeRetainedValue() as? Data else { return nil }
        let name = String(decoding: data.prefix { $0 != 0 && $0 != UInt8(ascii: "(") }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// Such as "M4 Max".
    public static var chip: String? {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var text = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &text, &size, nil, 0) == 0 else { return nil }
        return String(decoding: text.prefix { $0 != 0 }, as: UTF8.self).replacing("Apple ", with: "")
    }
}

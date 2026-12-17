// ExternalDisplayDDC.swift —— 用 DDC/CI 读写外接屏的硬件亮度（Apple Silicon）
//
// DisplayServices 只认内置屏。外接屏走 DDC/CI：VCP 0x10（亮度），经 IOAVService 写 I2C（芯片地址 0x37，偏移 0x51）。
// IOAVServiceCreateWithService / ReadI2C / WriteI2C 是 IOKit 的私有导出，MonitorControl、BetterDisplay 都这么用。
//
// 屏和 DDC 通道怎么对上：IOService 平面里每块屏先出现一个 framebuffer 节点（IOMobileFramebufferShim / AppleCLCD2），
// 它的 DisplayAttributes.ProductAttributes 带 LegacyManufacturerID / ProductID / SerialNumber，
// 紧跟着的 Location = External 的 DCPAVServiceProxy 就是这块屏的 DDC 通道。
// 三个值和 CGDisplayVendorNumber / ModelNumber / SerialNumber 对上才算这块屏；对不上的屏不碰，免得调错。
// 实测 ARZOPA 便携屏：7908 / 8544 / 1899106821 三个都对得上，读到亮度 75/100（2026-12-17）。
//
// 一次读写要等显示器回话（约 50 ms），全是 async，不占主线程。屏不支持 DDC 时读不到值，跳过。

import CoreGraphics
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
private func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceReadI2C")
private func IOAVServiceReadI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32,
                                _ buffer: UnsafeMutablePointer<UInt8>, _ size: UInt32) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
private func IOAVServiceWriteI2C(_ service: CFTypeRef, _ chipAddress: UInt32, _ offset: UInt32,
                                 _ buffer: UnsafeMutablePointer<UInt8>, _ size: UInt32) -> IOReturn

/// 外接屏调暗 / 恢复。PowerGuard 盖幕布时调 dim、撤幕布时调 restore；
/// 记下的原亮度只存在这个 actor 里，两次调用按 PowerGuard 排好的顺序跑
actor ExternalDisplayDDC {
    private static let chipAddress: UInt32 = 0x37
    private static let dataAddress: UInt32 = 0x51
    private static let brightnessVCP: UInt8 = 0x10
    /// 写完请求到读回复之间要等显示器处理
    private static let replyDelay: Duration = .milliseconds(50)
    private static let readAttempts = 5

    private var saved: [CGDirectDisplayID: UInt16] = [:]

    /// 把这些屏的亮度调到 0，记下原值。已经记过的屏不重复记（两次 dim 之间没 restore 时不把 0 当原值）
    func dim(_ displays: [CGDirectDisplayID]) async {
        for id in displays where saved[id] == nil {
            guard let service = Self.service(for: id) else {
                NSLog("ExternalDisplayDDC: display %u 找不到对应的 DDC 通道，跳过", id)
                continue
            }
            guard let current = await Self.readBrightness(service) else {
                NSLog("ExternalDisplayDDC: display %u 读不到 DDC 亮度（屏不支持 DDC），跳过", id)
                continue
            }
            saved[id] = current
            let r = Self.writeBrightness(service, 0)
            NSLog("ExternalDisplayDDC: display %u brightness %u -> 0, write=0x%x", id, current, r)
        }
    }

    /// 恢复 dim 记下的亮度
    func restore() async {
        defer { saved.removeAll() }
        for (id, value) in saved {
            guard let service = Self.service(for: id) else {
                NSLog("ExternalDisplayDDC: display %u 恢复时找不到 DDC 通道（拔掉了？）", id)
                continue
            }
            let r = Self.writeBrightness(service, value)
            NSLog("ExternalDisplayDDC: display %u brightness -> %u, write=0x%x", id, value, r)
        }
    }

    // MARK: - 找通道

    private static func service(for display: CGDirectDisplayID) -> CFTypeRef? {
        let vendor = Int(CGDisplayVendorNumber(display))
        let model = Int(CGDisplayModelNumber(display))
        let serial = Int(CGDisplaySerialNumber(display))

        var iterator = io_iterator_t()
        guard IORegistryCreateIterator(kIOMainPortDefault, kIOServicePlane,
                                       IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        // 最近一个 framebuffer 是不是这块屏
        var lastFramebufferMatches = false
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            switch className(entry) {
            case "IOMobileFramebufferShim", "AppleCLCD2":
                guard let attributes = property(entry, "DisplayAttributes") as? [String: Any],
                      let product = attributes["ProductAttributes"] as? [String: Any] else {
                    lastFramebufferMatches = false
                    continue
                }
                lastFramebufferMatches = product["LegacyManufacturerID"] as? Int == vendor
                    && product["ProductID"] as? Int == model
                    && (product["SerialNumber"] as? Int ?? 0) == serial
            case "DCPAVServiceProxy":
                guard lastFramebufferMatches, property(entry, "Location") as? String == "External" else { continue }
                return IOAVServiceCreateWithService(kCFAllocatorDefault, entry)?.takeRetainedValue()
            default:
                continue
            }
        }
        return nil
    }

    private static func className(_ entry: io_registry_entry_t) -> String {
        var name = [CChar](repeating: 0, count: 128)
        IOObjectGetClass(entry, &name)
        return String(cString: name)
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    // MARK: - DDC 报文

    /// 校验和：目的地址 0x6E、源地址 0x51 和每个字节依次异或
    private static func checksum(_ bytes: [UInt8]) -> UInt8 {
        bytes.reduce(0x6E ^ UInt8(dataAddress), ^)
    }

    private static func write(_ service: CFTypeRef, _ payload: [UInt8]) -> IOReturn {
        var packet = payload + [checksum(payload)]
        return IOAVServiceWriteI2C(service, chipAddress, dataAddress, &packet, UInt32(packet.count))
    }

    /// Get VCP Feature 0x10：回复 [6E, 88, 02, 结果, 10, 类型, 最大高, 最大低, 当前高, 当前低, 校验]
    private static func readBrightness(_ service: CFTypeRef) async -> UInt16? {
        for _ in 0..<readAttempts {
            guard write(service, [0x82, 0x01, brightnessVCP]) == kIOReturnSuccess else { continue }
            try? await Task.sleep(for: replyDelay)
            var reply = [UInt8](repeating: 0, count: 12)
            guard IOAVServiceReadI2C(service, chipAddress, dataAddress, &reply, UInt32(reply.count)) == kIOReturnSuccess,
                  reply[2] == 0x02, reply[3] == 0x00, reply[4] == brightnessVCP else { continue }
            return UInt16(reply[8]) << 8 | UInt16(reply[9])
        }
        return nil
    }

    /// Set VCP Feature 0x10
    private static func writeBrightness(_ service: CFTypeRef, _ value: UInt16) -> IOReturn {
        write(service, [0x84, 0x03, brightnessVCP, UInt8(value >> 8), UInt8(value & 0xFF)])
    }
}

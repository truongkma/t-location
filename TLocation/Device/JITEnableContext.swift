//
//  JITEnableContext.swift
//  TLocation
//
//  Created by Stephen on 2026/3/30.
//

import Foundation
import idevice
import Darwin

/// The five stages a tunnel goes through, tagged identically by
/// `JITEnableContext` and by `simulate_location`'s parallel build in
/// `IdeviceFFIBridge`.
///
/// Every one of them can fail with an error the user sees as the same
/// "Connection Error" alert, and without these tags a report of `os error 61` or
/// `code 32 brokenPipe` cannot be placed: refused at the TCP connect, rejected
/// during the RPPairing handshake, and an unparseable pairing file are three
/// different root causes with three different fixes. The tag says which one, and
/// every failing line carries the FFI code and the FFI message verbatim.
///
/// Untranslated, like every other log message in the app — this text is bound
/// for a bug report, not for the user's own reading.
enum TunnelStage {
    static let pairingFile = "tunnel[1/5 pairing-file]"
    static let targetAddress = "tunnel[2/5 target-address]"
    static let connect = "tunnel[3/5 tcp+rppairing]"
    static let rsdHandshake = "tunnel[4/5 rsd-handshake]"
    static let remoteServer = "tunnel[5/5 remote-server]"
}

final class JITEnableContext {
    static let shared = JITEnableContext()

    private struct TunnelHandles {
        var adapter: OpaquePointer?
        var handshake: OpaquePointer?

        mutating func free() {
            if let handshake {
                rsd_handshake_free(handshake)
                self.handshake = nil
            }
            if let adapter {
                adapter_free(adapter)
                self.adapter = nil
            }
        }
    }

    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?

    private let tunnelLock = NSLock()
    private var tunnelConnecting = false
    private var tunnelSemaphore: DispatchSemaphore?
    private var lastTunnelError: NSError?

    var adapterHandle: OpaquePointer? { adapter }
    var handshakeHandle: OpaquePointer? { handshake }

    private init() {
        // The FFI logger is initialised with both sinks disabled.
        //
        // This used to write `idevice_log.txt` into Documents at Debug level,
        // which — with `UIFileSharingEnabled` set — left a permanent, plain-text
        // record of every device interaction sitting in the Files app, readable
        // by anyone holding the phone and captured by every backup. For an app
        // whose users are deliberately hiding where they are, that is the single
        // worst place to keep a log.
        //
        // Nothing is lost by silencing it: every error the app shows in an alert
        // or records through `LogManager` is read from the `IdeviceFfiError`
        // struct the FFI call returns (see `IdeviceBridge.detail`), never from
        // this logger. The two are entirely independent paths.
        //
        // The call is kept rather than dropped so the library's global logger is
        // still initialised exactly once, and a valid non-NULL path is still
        // passed — `idevice.h` documents only "pass a valid file path string",
        // so NULL is not a contract this code should test. The path points at a
        // Caches subdirectory that is never created, so even a build of the
        // library that ignored `Disabled` and opened the file could not put
        // anything in Documents.
        let unusedLogURL = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("idevice-ffi-logging-disabled.log")

        var path = Array(unusedLogURL.path.utf8CString)
        path.withUnsafeMutableBufferPointer { buffer in
            _ = idevice_init_logger(Disabled, Disabled, buffer.baseAddress)
        }
    }

    deinit {
        if let handshake {
            rsd_handshake_free(handshake)
        }
        if let adapter {
            adapter_free(adapter)
        }
    }

    private func makeError(_ message: String, code: Int = -1) -> NSError {
        NSError(
            domain: "TLocation",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    private func nsString(from cString: UnsafePointer<CChar>?, fallback: String) -> String {
        guard let cString, let string = String(validatingUTF8: cString) else {
            return fallback
        }
        return string
    }

    private func error(from ffiError: UnsafeMutablePointer<IdeviceFfiError>?, fallback: String) -> NSError {
        guard let ffiError else {
            return makeError(fallback)
        }
        let message = nsString(from: ffiError.pointee.message, fallback: fallback)
        let error = makeError(message, code: Int(ffiError.pointee.code))
        idevice_error_free(ffiError)
        return error
    }

    private func getPairingFile() throws -> OpaquePointer {
        let pairingFileURL = PairingFileStore.prepareURL()

        guard FileManager.default.fileExists(atPath: pairingFileURL.path) else {
            LogManager.shared.addErrorLog(
                "\(TunnelStage.pairingFile) FAILED (code -17): no pairing file at \(pairingFileURL.path). Import one in Settings."
            )
            throw makeError("Pairing file not found!", code: -17)
        }

        // The size, not the contents: a truncated or empty pairing file reads as
        // a plausible file to the existence check above and fails only inside
        // `rp_pairing_file_read`, and one number here separates the two.
        let attributes = try? FileManager.default.attributesOfItem(atPath: pairingFileURL.path)
        let byteCount = (attributes?[.size] as? NSNumber)?.intValue
        LogManager.shared.addInfoLog(
            "\(TunnelStage.pairingFile) reading \(pairingFileURL.lastPathComponent) (\(byteCount.map(String.init) ?? "unknown") bytes)"
        )

        var pairingFile: OpaquePointer?
        let ffiError = pairingFileURL.path.withCString { path in
            rp_pairing_file_read(path, &pairingFile)
        }

        if let ffiError {
            // `error(from:fallback:)` frees the FFI error, so the code and
            // message are read off the NSError it returns rather than the
            // pointer — same values, and ownership is untouched.
            let parsed = error(from: ffiError, fallback: "Failed to read pairing file!")
            LogManager.shared.addErrorLog(
                "\(TunnelStage.pairingFile) FAILED: rp_pairing_file_read returned code \(parsed.code): \(parsed.localizedDescription). The file is unreadable or not a pairing file — generate a fresh one and import it."
            )
            throw parsed
        }

        guard let pairingFile else {
            LogManager.shared.addErrorLog(
                "\(TunnelStage.pairingFile) FAILED (code -17): rp_pairing_file_read reported success but returned no handle"
            )
            throw makeError("Failed to read pairing file!", code: -17)
        }

        LogManager.shared.addInfoLog("\(TunnelStage.pairingFile) OK: pairing file parsed")

        return pairingFile
    }

    private func createTunnel(hostname: String) throws -> TunnelHandles {
        let pairingFile = try getPairingFile()
        defer { rp_pairing_file_free(pairingFile) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(49152).bigEndian

        let deviceIP = DeviceConnectionContext.targetIPAddress
        let parseResult = deviceIP.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        guard parseResult == 1 else {
            LogManager.shared.addErrorLog(
                "\(TunnelStage.targetAddress) FAILED (code -18): \u{201C}\(deviceIP)\u{201D} is not a valid IPv4 address. Check Target Device IP in Settings (default \(DeviceConnectionContext.defaultTargetIPAddress))."
            )
            throw makeError("Failed to parse target IP address.", code: -18)
        }

        LogManager.shared.addInfoLog(
            "\(TunnelStage.connect) tunnel_create_rppairing to \(deviceIP):49152 as \u{201C}\(hostname)\u{201D}"
        )

        var tunnel = TunnelHandles()
        let ffiError = hostname.withCString { hostname in
            withUnsafePointer(to: &addr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    tunnel_create_rppairing(
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in>.stride),
                        hostname,
                        pairingFile,
                        nil,
                        nil,
                        &tunnel.adapter,
                        &tunnel.handshake
                    )
                }
            }
        }

        if let ffiError {
            let parsed = error(from: ffiError, fallback: "Failed to create tunnel")
            // `tunnel_create_rppairing` is documented in `idevice.h` as
            // "direct TCP → RPPairing (JSON) → tunnel", so one call covers two
            // very different failures and only the message tells them apart.
            // The hint below is what turns a screenshot into a diagnosis.
            LogManager.shared.addErrorLog(
                "\(TunnelStage.connect) FAILED: tunnel_create_rppairing to \(deviceIP):49152 returned code \(parsed.code): \(parsed.localizedDescription). This call does the TCP connect and then the RPPairing handshake — \"connection refused\"/os error 61 means nothing is listening on that address (LocalDevVPN not connected, or the wrong target IP); a broken pipe (os error 32), reset (54) or a pair-verify error means the TCP connect succeeded and the device dropped the pairing handshake, which points at the pairing file or Developer Mode."
            )
            throw parsed
        }

        guard tunnel.adapter != nil, tunnel.handshake != nil else {
            LogManager.shared.addErrorLog(
                "\(TunnelStage.rsdHandshake) FAILED: tunnel_create_rppairing reported success but returned adapter=\(tunnel.adapter == nil ? "null" : "ok") handshake=\(tunnel.handshake == nil ? "null" : "ok")"
            )
            var incompleteTunnel = tunnel
            incompleteTunnel.free()
            throw makeError("Tunnel was created without valid handles")
        }

        LogManager.shared.addInfoLog(
            "\(TunnelStage.rsdHandshake) OK: adapter and RSD handshake established for \(deviceIP):49152"
        )

        return tunnel
    }

    func startTunnel() throws {
        tunnelLock.lock()
        if tunnelConnecting {
            let waitSemaphore = tunnelSemaphore
            tunnelLock.unlock()

            if let waitSemaphore {
                waitSemaphore.wait()
                waitSemaphore.signal()
            }

            if let lastTunnelError {
                LogManager.shared.addWarningLog(
                    "Tunnel start joined an attempt already in flight, which failed with code \(lastTunnelError.code): \(lastTunnelError.localizedDescription). See the tunnel[n/5] line above for the stage."
                )
                throw lastTunnelError
            }
            return
        }

        tunnelConnecting = true
        let completionSemaphore = DispatchSemaphore(value: 0)
        tunnelSemaphore = completionSemaphore
        tunnelLock.unlock()

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        var finalError: NSError?

        defer {
            tunnelLock.lock()
            tunnelConnecting = false
            tunnelSemaphore = nil
            lastTunnelError = finalError
            tunnelLock.unlock()
            completionSemaphore.signal()
        }

        LogManager.shared.addInfoLog(
            "Tunnel start requested for \(DeviceConnectionContext.targetIPAddress):49152"
        )

        do {
            let newTunnel = try createTunnel(hostname: "TLocation")
            newAdapter = newTunnel.adapter
            newHandshake = newTunnel.handshake
        } catch let tunnelError as NSError {
            finalError = tunnelError
            LogManager.shared.addErrorLog(
                "Tunnel start aborted at the tunnel[n/5] stage logged above — code \(tunnelError.code): \(tunnelError.localizedDescription)"
            )
            throw tunnelError
        }

        if let handshake {
            rsd_handshake_free(handshake)
        }
        if let adapter {
            adapter_free(adapter)
        }

        adapter = newAdapter
        handshake = newHandshake
    }

    func ensureTunnel() throws {
        if adapter == nil || handshake == nil {
            try startTunnel()
        }
    }
}

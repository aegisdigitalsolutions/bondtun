// Phone calls never depend on the tunnel, whatever the profile says.
import NetworkExtension

enum CallSafety {
    /// Sets the VPN options that decide whether iOS may hold calls (and the
    /// rest of the phone's traffic) hostage to the tunnel, and returns true
    /// when one of them had to change (a configuration saved by an older build).
    ///
    /// - includeAllNetworks off: with it on, iOS drops everything while the
    ///   VPN isn't connected, and after a tunnel ends it can keep dropping
    ///   until a restart (Apple forums 747737, 756193, 739094).
    /// - enforceRoutes off: it overrides the network each connection asked
    ///   for, and has no exception for the carrier's services.
    /// - excludeCellularServices on: Wi-Fi Calling, SMS, MMS and voicemail
    ///   stay outside. Only read with includeAllNetworks on; set anyway.
    @discardableResult
    static func apply(to p: NEVPNProtocol) -> Bool {
        var changed = false
        if p.includeAllNetworks { p.includeAllNetworks = false; changed = true }
        if p.enforceRoutes { p.enforceRoutes = false; changed = true }
        if #available(iOS 16.4, macOS 13.3, *), !p.excludeCellularServices {
            p.excludeCellularServices = true
            changed = true
        }
        return changed
    }
}

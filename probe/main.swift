import Foundation
import Network
import WiFiAware
for c in -12010 ... -11980 {
    let e = NWError.wifiAware(Int32(c))
    print(c, String(describing: e.wifiAware), "|", (e.wifiAware as? LocalizedError)?.errorDescription ?? "-")
}

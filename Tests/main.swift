import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}
let now = Weather.date("2026-12-23T20:00:00Z")!
func row(_ id: String, _ event: String, _ status: String, _ message: String, _ expires: String) -> [String: Any] {
    ["id": id, "properties": ["event": event, "status": status, "messageType": message, "sent": "2026-12-23T19:30:00Z", "expires": expires]]
}
let future = "2026-12-23T21:00:00Z"
let rows = [
    row("warning", "Tornado Warning", "Actual", "Alert", future),
    row("update", "Tornado Warning", "Actual", "Update", future),
    row("watch", "Tornado Watch", "Actual", "Alert", future),
    row("test", "Tornado Warning", "Test", "Alert", future),
    row("cancel", "Tornado Warning", "Actual", "Cancel", future),
    row("expired", "Tornado Warning", "Actual", "Alert", "2026-12-23T19:59:00Z"),
    row("other", "Severe Thunderstorm Warning", "Actual", "Alert", future)
]
let data = try JSONSerialization.data(withJSONObject: ["features": rows])
let warnings = try Weather.alerts(data: data, now: now)
require(Set(warnings.map(\.id)) == ["warning", "update"], "Warning filtering failed")
let all = try Weather.alerts(data: data, now: now, includeWatch: true)
require(Set(all.map(\.id)) == ["warning","watch","update"], "Watch filtering failed")
require(Weather.interval == 60, "Polling is not one minute")
for ip in ["192.168.1.20", "10.1.2.3", "172.31.1.1"] { require(Hue.isPrivateIP(ip), "Private IP rejected") }
for ip in ["1.1.1.1", "127.0.0.1", "172.32.0.1", "192.168.999.1", "192.168.1.1/path", "192.168.1.1:443"] { require(!Hue.isPrivateIP(ip), "Unsafe IP accepted") }
require(HueTarget(id: "group:4", name: "Room", kind: "Room", reachable: true).path == "groups/4/action", "Group path incorrect")
require(HueTarget(id: "light:3", name: "Lamp", kind: "Light", reachable: true).path == "lights/3/state", "Light path incorrect")
do { _ = try Weather.alerts(data: Data("{}".utf8), now: now); fatalError("Malformed feed was accepted") } catch {}
print("PASS: warning/watch filtering, actual status, expiry, cancellation, 60-second interval, private IPv4 and Hue target paths, malformed feed")

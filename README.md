# StormWatch for macOS

A native menu bar utility that checks the National Weather Service once a minute for tornado warnings and sends supplemental visual alerts to Philips Hue lights over the local network.

**This is not a life-safety system.** Keep Wireless Emergency Alerts and NOAA Weather Radio enabled. Local power, internet, the Mac, the NWS feed, Wi-Fi, bridge, lamps, and the application's own software can fail. A successful API response does not prove a lamp physically flashed.

## Build

Requires macOS 13 or newer, Apple Swift and Xcode Command Line Tools. No dependencies or subscriptions.

```sh
./scripts/test.sh
./scripts/build.sh
```

The build creates a `dist/StormWatch-macOS-<architecture>.zip` archive containing the application for the Mac's architecture. Extract it first. It's locally ad-hoc signed, not notarized. Copy it into Applications on the Mac mini and launch it. On an Intel Mac, build there instead of using an Apple Silicon binary.

## Set up on the Mac mini

1. Keep the Mac powered on, awake, and logged in. The display can sleep.
2. Open the cloud-and-lightning icon in the menu bar. Select **Setup**.
3. Leave the county code as `NCC081` for Guilford County, NC. Optionally add a contact email to identify your requests to the public NWS API.
4. Click **Find** or type the bridge's private IPv4 address from your Hue app/router. Verify it's your actual Hue Bridge.
5. Press the physical link button on the bridge and confirm **Pair bridge**. The application uses HTTPS and pins the bridge's certificate on first pairing. A changed certificate requires explicit re-pairing. The app credential stays in that Mac's Keychain.
6. Choose rooms or individual lights (avoid overlapping selections). Turn on **Turn on lights before blinking** if you want off lights to wake up.
7. On **Status**, check for a successful feed check and connected bridge. Select **Test lights**, tell the household it's a drill, then confirm that all selected lamps physically blink. A successful response is only command acceptance.
8. Enable **Open at login**. If macOS requires approval, allow this app in System Settings → General → Login Items. If registration fails, add the app manually. Test after logging out/restarting. Keep the Mac logged in.

A warning turns selected lights on if configured and sends Hue's built-in extended blink command. It doesn't turn off or restore lights afterward, so evacuation paths stay visible. The exact effect depends on Hue firmware and the lamp. Watches are displayed and logged, but do not activate the lights.

## Monitoring

- NWS JSON endpoint: https://api.weather.gov/alerts/active?zone=NCC081
- One request every 60 seconds while the app runs (no faster retries).
- Only current, unexpired, actual Tornado Warning / Tornado Watch messages are accepted; test and cancellation messages are excluded.
- Warning commands are recorded per NWS alert ID and target in local preferences, surviving app restarts. Warning updates with new NWS IDs can flash again.
- Failed or known-unreachable target deliveries are retried while the warning remains active. Group membership and lamp availability are reported by the bridge, not measured by the app.
- The feed's last known warning is preserved on errors rather than reporting an all-clear. Check the last successful time; data can be stale and the NWS API itself may lag.
- The Hue status is checked each cycle, separately from weather polling, so a slow light command can't block subsequent weather polling.
- Recent activity is visible from the menu. Logs rotate at 1 MB in `~/Library/Application Support/StormWatch/`.
- No credentials, addresses, selected targets, or runtime logs are committed to Git. Preferences and the pairing credential are stored on the Mac.
- If your bridge IP changes, discover and pair again. Built-in discovery uses the official Hue discovery service, with manual IP available.
- This first version supports modern HTTPS-capable Hue Bridges via Hue's local v1 API. Older or newer firmware may behave differently. If the TLS certificate renews, re-pair after checking the bridge identity.

## Verification

Run `./scripts/test.sh` for deterministic fixture tests (warnings, watches, actual/test filtering, cancellation, expiry, malformed responses, target paths, and private-IP validation). A physical test of the bridge and lamps is necessary. This project is not certified emergency-alert equipment.

## References

- NWS Alerts Web Service: https://www.weather.gov/documentation/services-web-alerts
- NWS API: https://www.weather.gov/documentation/services-web-api
- Hue developer program: https://developers.meethue.com/new-hue-api/

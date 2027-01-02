import Foundation

/// Builds the `X-MS-Device-Info` header (from Greenlight player/src/server/index.ts `getDeviceInfo`).
enum DeviceInfo {
  static func header(osName: String, sdk: SDKProfile, width: Int, height: Int) -> String {
    let info: [String: Any] = [
      "appInfo": [
        "env": [
          "clientAppId": "www.xbox.com", "clientAppType": "browser",
          "clientAppVersion": sdk.appVersion, "clientSdkVersion": sdk.sdkVersion,
          "httpEnvironment": "prod", "sdkInstallId": "",
        ]
      ],
      "dev": [
        "hw": ["make": "Microsoft", "model": "unknown", "sdktype": "web"],
        "os": ["name": osName, "ver": "22631.2715", "platform": "desktop"],
        "displayInfo": [
          "dimensions": ["widthInPixels": width, "heightInPixels": height],
          "pixelDensity": ["dpiX": 2, "dpiY": 2],
        ],
        "browser": ["browserName": "chrome", "browserVersion": sdk.browserVersion],
      ],
    ]
    return String(data: HTTP.jsonBody(info), encoding: .utf8)!
  }
}
enum SDKProfile: String, CaseIterable, Identifiable, Codable {
  case greenlight, current
  var id: String { rawValue }
  var label: String {
    self == .greenlight
      ? "Greenlight (app 21.1.98, SDK 8.5.3, Chrome 119)"
      : "Current web (app 26.1.97, SDK 10.3.7, Chrome 140)"
  }
  var appVersion: String { self == .greenlight ? "21.1.98" : "26.1.97" }
  var sdkVersion: String { self == .greenlight ? "8.5.3" : "10.3.7" }
  var browserVersion: String { self == .greenlight ? "119.0" : "140.0.3485.54" }
}

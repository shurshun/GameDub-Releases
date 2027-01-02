import Foundation
import Security

enum XboxAccount {
  typealias Token = MicrosoftAuth.UserToken
  private static let query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "local.gamevoice.bioshock.xbox",
    kSecAttrAccount as String: "microsoft",
  ]
  static func load() throws -> Token? {
    var q = query
    q[kSecReturnData as String] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = value as? Data else {
      throw Failure("Связка ключей недоступна (\(status))")
    }
    return try JSONDecoder().decode(Token.self, from: data)
  }
  static func save(_ token: Token) throws {
    let data = try JSONEncoder().encode(token)
    var q = query
    q[kSecValueData as String] = data
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    var result = SecItemAdd(q as CFDictionary, nil)
    if result == errSecDuplicateItem {
      result = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    }
    guard result == errSecSuccess else {
      throw Failure("Ошибка записи в Связку ключей (\(result))")
    }
  }
  static func clear() throws {
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Failure("Не удалось удалить токен (\(status))")
    }
  }
  @MainActor static func access(code: (String, URL) -> Void) async throws -> Token {
    let token: Token
    if let saved = try load() {
      if saved.isFresh { return saved }
      token = try await MicrosoftAuth.refresh(saved)
    } else {
      let device = try await MicrosoftAuth.startDeviceCode()
      try Task.checkCancellation()
      guard let url = URL(string: device.verification_uri), url.scheme == "https",
        let host = url.host?.lowercased(),
        ["www.microsoft.com", "microsoft.com", "login.microsoftonline.com", "aka.ms"].contains(host)
      else { throw Failure("Неизвестный адрес входа Microsoft") }
      code(device.user_code, url)
      token = try await MicrosoftAuth.pollDeviceCode(device)
    }
    try Task.checkCancellation()
    try save(token)
    return token
  }
  struct Home {
    let base: String
    let ticket: XboxAuth.StreamToken
    let user: String
    let microsoft: Token
    func consoles() async throws -> [XboxConsole] {
      do {
        let list = try await ConsoleAPI.homeServers(baseURL: base, gsToken: ticket.gsToken)
        if !list.isEmpty { return list }
      } catch let e as HTTPError where [403, 404].contains(e.status) {}
      try Task.checkCancellation()
      let web = try await XboxAuth.xstsAuthorize(
        userToken: user, relyingParty: "http://xboxlive.com")
      return try await ConsoleAPI.smartglass(web: web)
    }
  }
  static func home(_ token: Token) async throws -> Home {
    let user = try await XboxAuth.userAuthenticate(msaAccessToken: token.access_token)
    let auth = try await XboxAuth.xstsAuthorize(
      userToken: user.Token, relyingParty: "http://gssv.xboxlive.com/")
    let ticket = try await XboxAuth.streamToken(gssvToken: auth.Token, offering: "xhome")
    guard let base = ticket.defaultRegion?.baseUri, let url = URL(string: base),
      url.scheme == "https", url.host?.hasSuffix(".xboxlive.com") == true
    else {
      throw Failure("Xbox не вернул адрес региона Remote Play")
    }
    return Home(
      base: base.hasSuffix("/") ? String(base.dropLast()) : base,
      ticket: ticket, user: user.Token, microsoft: token)
  }
}

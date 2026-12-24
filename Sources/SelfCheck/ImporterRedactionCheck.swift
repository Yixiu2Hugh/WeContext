import ImporterKit

func checkImporterRedaction(prefix: String, suffix: String) throws {
    let parsed = Redactor().redact(prefix + suffix)
    try check("解析层长输出与多冒号地址", parsed.count == 2 && parsed.text == prefix + " ••••••••host/path ••••••••")
}

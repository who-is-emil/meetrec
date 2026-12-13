// Хранилище записей: ~/Meetings/ГГГГ/ГГГГ-ММ/ГГГГ-ММ-ДД ЧЧ-ММ Название/
// и общий список ~/Meetings/index.md

import Foundation

enum Library {
    static let ru = Locale(identifier: "ru_RU")

    // Часовой пояс для имен папок, списка и журнала: пояс календаря, если он подключен, иначе пояс мака
    static var timeZone: TimeZone = {
        if let id = UserDefaults.standard.string(forKey: "namingTimeZone"), let tz = TimeZone(identifier: id) { return tz }
        return TimeZone.current
    }()

    static func setTimeZone(_ id: String) {
        guard let tz = TimeZone(identifier: id), tz.identifier != timeZone.identifier else { return }
        timeZone = tz
        UserDefaults.standard.set(id, forKey: "namingTimeZone")
    }

    static func fmt(_ pattern: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = ru
        f.timeZone = timeZone
        f.dateFormat = pattern
        return f
    }

    // Начало суток в поясе имен
    static func startOfDay(_ d: Date) -> Date {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c.startOfDay(for: d)
    }

    // Разложить все записи заново по текущим правилам имен (после смены пояса или ручных правок)
    static func normalizeAll(root: String) -> [String] {
        var moved: [String] = []
        let iso = ISO8601DateFormatter()
        for r in allRecordings(root: root) {
            guard let s = r.meta["started"] as? String, let started = iso.date(from: s) else { continue }
            let title = (r.meta["title"] as? String) ?? "Созвон"
            let dest = folderURL(root: root, started: started, title: title, current: r.dir)
            guard dest.standardizedFileURL.path != r.dir.standardizedFileURL.path else { continue }
            do {
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: r.dir, to: dest)
                moved.append("\(r.dir.lastPathComponent) -> \(dest.lastPathComponent)")
            } catch { moved.append("не удалось: \(r.dir.lastPathComponent)") }
        }
        // убрать опустевшие папки месяцев и лет
        let fm = FileManager.default
        for y in (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil)) ?? []
        where y.lastPathComponent.range(of: #"^\d{4}$"#, options: .regularExpression) != nil {
            for m in (try? fm.contentsOfDirectory(at: y, includingPropertiesForKeys: nil)) ?? []
            where ((try? fm.contentsOfDirectory(atPath: m.path)) ?? []).filter({ !$0.hasPrefix(".") }).isEmpty {
                try? fm.removeItem(at: m)
            }
            if ((try? fm.contentsOfDirectory(atPath: y.path)) ?? []).filter({ !$0.hasPrefix(".") }).isEmpty { try? fm.removeItem(at: y) }
        }
        rebuildIndex(root: root)
        return moved
    }

    // Название для имени папки: без символов, которые мешают файловой системе, не длиннее 80 знаков
    static func sanitize(_ title: String) -> String {
        var s = title
        for c in ["/", ":", "\\", "\n", "\r", "\t", "|", "?", "*", "\"", "<", ">"] { s = s.replacingOccurrences(of: c, with: " ") }
        s = s.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if s.count > 80 { s = String(s.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return s.isEmpty ? "Созвон" : s
    }

    static func monthDir(root: String, date: Date) -> URL {
        URL(fileURLWithPath: root)
            .appendingPathComponent(fmt("yyyy").string(from: date))
            .appendingPathComponent(fmt("yyyy-MM").string(from: date))
    }

    // Свободное имя папки для записи. current - текущая папка этой же записи (ее имя не считается занятым).
    static func folderURL(root: String, started: Date, title: String, current: URL? = nil) -> URL {
        let base = fmt("yyyy-MM-dd HH-mm").string(from: started) + " " + sanitize(title)
        let dir = monthDir(root: root, date: started)
        var url = dir.appendingPathComponent(base)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) && url.standardizedFileURL.path != current?.standardizedFileURL.path {
            url = dir.appendingPathComponent("\(base) (\(n))")
            n += 1
        }
        return url
    }

    // Запасное название, когда календарь не помог
    static func fallbackTitle(trigger: String) -> String {
        if trigger.hasPrefix("ru.yandex.desktop.telemost") { return "Созвон в Телемосте" }
        if trigger.hasPrefix("com.google.Chrome") { return "Созвон в Chrome" }
        if trigger.hasPrefix("ru.yandex.desktop.yandex-browser") { return "Созвон в Яндекс Браузере" }
        if trigger.hasPrefix("org.mozilla.firefox") { return "Созвон в Firefox" }
        if trigger.hasPrefix("org.trueconf") { return "Созвон в TrueConf" }
        if trigger.hasPrefix("us.zoom") { return "Созвон в Zoom" }
        if trigger == "командная строка" { return "Запись из командной строки" }
        return "Запись вручную"
    }

    // Все записи: папки ГГГГ/ГГГГ-ММ/*/meta.json
    static func allRecordings(root: String) -> [(dir: URL, meta: [String: Any])] {
        let fm = FileManager.default
        var out: [(URL, [String: Any])] = []
        let rootURL = URL(fileURLWithPath: root)
        for y in (try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)) ?? []
        where y.lastPathComponent.range(of: #"^\d{4}$"#, options: .regularExpression) != nil {
            for m in (try? fm.contentsOfDirectory(at: y, includingPropertiesForKeys: nil)) ?? [] {
                for r in (try? fm.contentsOfDirectory(at: m, includingPropertiesForKeys: nil)) ?? [] {
                    guard let d = try? Data(contentsOf: r.appendingPathComponent("meta.json")),
                          let meta = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                    out.append((r, meta))
                }
            }
        }
        return out
    }

    static func readMeta(_ dir: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("meta.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    static func writeMeta(_ dir: URL, _ meta: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("meta.json"))
        }
    }

    // Переименовать готовую запись: папка и meta.json
    @discardableResult
    static func rename(_ dir: URL, to title: String, source: String, root: String) -> URL? {
        guard var meta = readMeta(dir),
              let s = meta["started"] as? String, let started = ISO8601DateFormatter().date(from: s) else { return nil }
        let dest = folderURL(root: root, started: started, title: title, current: dir)
        do {
            if dest.standardizedFileURL.path != dir.standardizedFileURL.path {
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: dir, to: dest)
            }
        } catch { return nil }
        meta["title"] = title
        meta["titleSource"] = source
        writeMeta(dest, meta)
        rebuildIndex(root: root)
        return dest
    }

    // Общий список записей в Markdown, новые сверху, по месяцам
    static func rebuildIndex(root: String) {
        let iso = ISO8601DateFormatter()
        let items = allRecordings(root: root).compactMap { r -> (Date, URL, [String: Any])? in
            guard let s = r.meta["started"] as? String, let d = iso.date(from: s) else { return nil }
            return (d, r.dir, r.meta)
        }.sorted { $0.0 > $1.0 }

        let monthF = fmt("LLLL yyyy"), dayF = fmt("dd.MM, EE"), timeF = fmt("HH:mm")
        var md = "# Записи встреч\n\n"
        md += "Обновлено \(fmt("dd.MM.yyyy HH:mm").string(from: Date())), всего записей: \(items.count).\n"
        var lastMonth = ""
        let rootPath = URL(fileURLWithPath: root).standardizedFileURL.path
        for (date, dir, meta) in items {
            let month = monthF.string(from: date).capitalized(with: ru)
            if month != lastMonth {
                md += "\n## \(month)\n\n| Дата | Время | Длительность | Встреча | Текст | Откуда название |\n|---|---|---|---|---|---|\n"
                lastMonth = month
            }
            let sec = (meta["recordedSec"] as? Int) ?? (meta["durationSec"] as? Int) ?? 0
            let dur = sec >= 3600 ? "\(sec / 3600) ч \(sec / 60 % 60) мин" : (sec >= 60 ? "\(sec / 60) мин" : "\(sec) с")
            let title = ((meta["title"] as? String) ?? dir.lastPathComponent).replacingOccurrences(of: "|", with: "/")
            let rel = String(dir.standardizedFileURL.path.dropFirst(rootPath.count + 1))
            let link = rel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rel
            let src = (meta["titleSource"] as? String) ?? "-"
            let hasText = FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.md").path)
            let text = hasText ? "[текст](\(link)/transcript.md)"
                : ((meta["transcriptStatus"] as? String) == "failed" ? "ошибка" : "-")
            md += "| \(dayF.string(from: date)) | \(timeF.string(from: date)) | \(dur) | [\(title)](\(link)) | \(text) | \(src) |\n"
        }
        try? md.write(toFile: (root as NSString).appendingPathComponent("index.md"), atomically: true, encoding: .utf8)
    }
}

// MARK: - Номер встречи из открытых вкладок браузера

// Читает адреса вкладок Chrome или Яндекс Браузера через AppleScript и оставляет только номера встреч.
// При первом вызове macOS спрашивает разрешение "Meetrec управляет Google Chrome".
func browserMeetingTokens(trigger: String) -> (tokens: [String], links: [String]) {
    let appID: String
    if trigger.hasPrefix("com.google.Chrome") { appID = "com.google.Chrome" }
    else if trigger.hasPrefix("ru.yandex.desktop.yandex-browser") { appID = "ru.yandex.desktop.yandex-browser" }
    else { return ([], []) }
    let src = """
    tell application id "\(appID)"
        set out to ""
        repeat with w in windows
            repeat with t in tabs of w
                set out to out & (URL of t) & linefeed
            end repeat
        end repeat
        return out
    end tell
    """
    var err: NSDictionary?
    guard let res = NSAppleScript(source: src)?.executeAndReturnError(&err).stringValue else {
        appLog("Адреса вкладок не прочитаны: \(err?["NSAppleScriptErrorMessage"] ?? "нет ответа")")
        return ([], [])
    }
    // Берем только ссылки на созвоны, остальные вкладки не сохраняем
    let links = res.split(separator: "\n").map(String.init).filter {
        $0.contains("telemost") || $0.contains("meet.google.com") || $0.contains("zoom.us")
            || ($0.contains("conf") && $0.contains("/c/"))
    }
    return (meetingTokens(links.joined(separator: " ")), links)
}

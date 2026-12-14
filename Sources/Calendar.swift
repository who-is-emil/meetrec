// Календарь: секретная ссылка iCal из Google Календаря -> список встреч -> поиск встречи по времени и ссылке.
// Ссылка хранится в связке ключей (служба meetrec-ical), календарь кешируется локально.

import Foundation

// MARK: - Событие календаря

struct CalRule {
    var freq = ""
    var interval = 1
    var byDay: [(ord: Int?, wd: Int)] = []   // wd: 0 = понедельник
    var byMonthDay: [Int] = []
    var until: Date?
    var count: Int?
}

struct CalEvent {
    var uid = ""
    var summary = ""
    var start = Date.distantPast
    var end = Date.distantPast
    var allDay = false
    var tz = TimeZone.current
    var rule: CalRule?
    var exdates: [Date] = []
    var recurrenceID: Date?
    var cancelled = false
    var declined = false
    var text = ""            // место, описание, конференция: тут ищем ссылку на встречу
    var attendees: [String] = []
    var source = 0           // 0 - основной календарь, дальше дополнительные
    var calName = ""         // название календаря (X-WR-CALNAME)
}

struct Occurrence {
    let event: CalEvent
    let start: Date
    let end: Date
}

// MARK: - Разбор ICS

enum ICS {
    struct Prop { let name: String; let params: [String: String]; let value: String }

    static func unfold(_ s: String) -> [String] {
        var lines: [String] = []
        for raw in s.components(separatedBy: "\n") {
            let l = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if (l.hasPrefix(" ") || l.hasPrefix("\t")), !lines.isEmpty {
                lines[lines.count - 1] += String(l.dropFirst())
            } else {
                lines.append(l)
            }
        }
        return lines
    }

    static func prop(_ line: String) -> Prop? {
        var inQuotes = false
        var colon: String.Index?
        for i in line.indices {
            let c = line[i]
            if c == "\"" { inQuotes.toggle() } else if c == ":" && !inQuotes { colon = i; break }
        }
        guard let colon else { return nil }
        var parts = line[..<colon].split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { return nil }
        let name = parts.removeFirst().uppercased()
        var params: [String: String] = [:]
        for p in parts {
            if let eq = p.firstIndex(of: "=") {
                params[String(p[..<eq]).uppercased()] =
                    String(p[p.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return Prop(name: name, params: params, value: String(line[line.index(after: colon)...]))
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\,", with: ",")
            .replacingOccurrences(of: "\\;", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static var calendars: [String: Calendar] = [:]
    private static func cal(_ tz: TimeZone) -> Calendar {
        if let c = calendars[tz.identifier] { return c }
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        calendars[tz.identifier] = c
        return c
    }

    // Дата из ICS: 20261207T122000Z, 20261207T122000 (с TZID) или 20261207 (весь день)
    static func date(_ value: String, _ params: [String: String], defaultTZ: TimeZone) -> (date: Date, allDay: Bool, tz: TimeZone)? {
        let v = Array(value.trimmingCharacters(in: .whitespaces))
        func num(_ a: Int, _ b: Int) -> Int? { a >= 0 && b <= v.count ? Int(String(v[a..<b])) : nil }
        guard v.count >= 8, let y = num(0, 4), let mo = num(4, 6), let d = num(6, 8) else { return nil }
        if v.count == 8 || params["VALUE"] == "DATE" {
            let dt = cal(defaultTZ).date(from: DateComponents(year: y, month: mo, day: d))
            return dt.map { ($0, true, defaultTZ) }
        }
        guard v.count >= 15, let h = num(9, 11), let mi = num(11, 13), let s = num(13, 15) else { return nil }
        let utc = v.last == "Z"
        let tz = utc ? TimeZone(identifier: "UTC")! : (params["TZID"].flatMap { TimeZone(identifier: $0) } ?? defaultTZ)
        let dt = cal(tz).date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))
        return dt.map { ($0, false, tz) }
    }

    static let weekdays = ["MO": 0, "TU": 1, "WE": 2, "TH": 3, "FR": 4, "SA": 5, "SU": 6]

    static func rule(_ value: String, _ tz: TimeZone) -> CalRule {
        var r = CalRule()
        for part in value.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { continue }
            switch kv[0].uppercased() {
            case "FREQ": r.freq = kv[1].uppercased()
            case "INTERVAL": r.interval = max(1, Int(kv[1]) ?? 1)
            case "COUNT": r.count = Int(kv[1])
            case "UNTIL":
                if let u = date(kv[1], [:], defaultTZ: tz) { r.until = u.allDay ? u.date.addingTimeInterval(86399) : u.date }
            case "BYMONTHDAY": r.byMonthDay = kv[1].split(separator: ",").compactMap { Int($0) }
            case "BYDAY":
                for item in kv[1].split(separator: ",") {
                    let s = String(item)
                    guard s.count >= 2, let wd = weekdays[String(s.suffix(2)).uppercased()] else { continue }
                    let ordStr = String(s.dropLast(2))
                    r.byDay.append((ordStr.isEmpty ? nil : Int(ordStr), wd))
                }
            default: break
            }
        }
        return r
    }

    // owner: email владельца, чтобы узнать отклоненные встречи. Для общих календарей берется из основного.
    static func parse(_ text: String, source: Int = 0, owner ownerOverride: String? = nil) -> [CalEvent] {
        var events: [CalEvent] = []
        var current: [Prop]?
        var nested = 0              // вложенные блоки внутри события (напоминания)
        var calTZ = TimeZone.current
        var owner = ownerOverride ?? ""
        var calName = ""
        for line in unfold(text) {
            if line == "BEGIN:VEVENT" { current = []; nested = 0; continue }
            if line == "END:VEVENT" {
                if let c = current, var e = build(c, calTZ, owner) {
                    e.source = source
                    e.calName = calName
                    events.append(e)
                }
                current = nil
                continue
            }
            if current != nil {
                if line.hasPrefix("BEGIN:") { nested += 1; continue }
                if line.hasPrefix("END:") { nested -= 1; continue }
                if nested == 0, let p = prop(line) { current!.append(p) }
            } else if let p = prop(line) {
                if p.name == "X-WR-TIMEZONE", let tz = TimeZone(identifier: p.value) { calTZ = tz }
                if p.name == "X-WR-CALNAME" {
                    calName = unescape(p.value)
                    if ownerOverride == nil { owner = p.value.lowercased() }
                }
            }
        }
        return events
    }

    private static func build(_ props: [Prop], _ calTZ: TimeZone, _ owner: String) -> CalEvent? {
        var e = CalEvent()
        e.tz = calTZ
        var start: Date?, end: Date?, ruleValue: String?
        for p in props {
            switch p.name {
            case "UID": e.uid = p.value
            case "SUMMARY": e.summary = unescape(p.value).trimmingCharacters(in: .whitespaces)
            case "DTSTART":
                if let d = date(p.value, p.params, defaultTZ: calTZ) { start = d.date; e.allDay = d.allDay; e.tz = d.tz }
            case "DTEND": end = date(p.value, p.params, defaultTZ: calTZ)?.date
            case "RRULE": ruleValue = p.value
            case "EXDATE":
                for v in p.value.split(separator: ",") {
                    if let d = date(String(v), p.params, defaultTZ: calTZ) { e.exdates.append(d.date) }
                }
            case "RECURRENCE-ID": e.recurrenceID = date(p.value, p.params, defaultTZ: calTZ)?.date
            case "STATUS": e.cancelled = p.value.uppercased() == "CANCELLED"
            case "LOCATION", "DESCRIPTION", "X-GOOGLE-CONFERENCE", "URL": e.text += " " + unescape(p.value)
            case "ATTENDEE":
                let email = p.value.lowercased().replacingOccurrences(of: "mailto:", with: "")
                if !owner.isEmpty && email == owner {
                    if p.params["PARTSTAT"]?.uppercased() == "DECLINED" { e.declined = true }
                } else {
                    e.attendees.append(p.params["CN"] ?? email)
                }
            default: break
            }
        }
        guard let s = start else { return nil }
        e.start = s
        e.end = end ?? s.addingTimeInterval(e.allDay ? 86400 : 3600)
        if let rv = ruleValue { e.rule = rule(rv, e.tz) }
        return e
    }
}

// MARK: - Повторяющиеся встречи

// Номер дня в часовом поясе встречи (дни от 1970-01-01)
func dayIndex(_ d: Date, _ tz: TimeZone) -> Int {
    Int(floor((d.timeIntervalSince1970 + Double(tz.secondsFromGMT(for: d))) / 86400))
}

// 0 = понедельник
func weekday(_ di: Int) -> Int { ((di % 7) + 7 + 3) % 7 }

// День -> год, месяц, число (алгоритм Хиннанта)
func civil(_ di: Int) -> (y: Int, m: Int, d: Int) {
    let z = di + 719468
    let era = (z >= 0 ? z : z - 146096) / 146097
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp < 10 ? mp + 3 : mp - 9
    return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
}

func daysInMonth(_ y: Int, _ m: Int) -> Int {
    [31, (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1]
}

extension CalEvent {
    // Подходит ли день di под правило повторения (без учета UNTIL и COUNT)
    func ruleMatches(_ di: Int) -> Bool {
        guard let r = rule else { return false }
        let s = dayIndex(start, tz)
        if di < s { return false }
        let wd = weekday(di)
        switch r.freq {
        case "DAILY":
            if (di - s) % r.interval != 0 { return false }
            return r.byDay.isEmpty || r.byDay.contains { $0.wd == wd }
        case "WEEKLY":
            let days = r.byDay.isEmpty ? [weekday(s)] : r.byDay.map { $0.wd }
            if !days.contains(wd) { return false }
            let weeks = ((di - weekday(di)) - (s - weekday(s))) / 7
            return weeks % r.interval == 0
        case "MONTHLY":
            let a = civil(di), b = civil(s)
            if ((a.y - b.y) * 12 + (a.m - b.m)) % r.interval != 0 { return false }
            let dim = daysInMonth(a.y, a.m)
            if !r.byMonthDay.isEmpty {
                return r.byMonthDay.contains { $0 > 0 ? $0 == a.d : dim + $0 + 1 == a.d }
            }
            if !r.byDay.isEmpty {
                return r.byDay.contains { bd in
                    guard bd.wd == wd else { return false }
                    guard let ord = bd.ord else { return true }
                    return ord > 0 ? (a.d - 1) / 7 + 1 == ord : (dim - a.d) / 7 + 1 == -ord
                }
            }
            return a.d == b.d
        case "YEARLY":
            let a = civil(di), b = civil(s)
            return (a.y - b.y) % r.interval == 0 && a.m == b.m && a.d == b.d
        default:
            return false
        }
    }

    // Начало повтора в день di: то же местное время, что у первой встречи
    func occurrenceStart(_ di: Int) -> Date {
        let off0 = Double(tz.secondsFromGMT(for: start))
        let local0 = start.timeIntervalSince1970 + off0
        let tod = local0 - floor(local0 / 86400) * 86400
        let local = Double(di) * 86400 + tod
        let guess = Date(timeIntervalSince1970: local - off0)
        return Date(timeIntervalSince1970: local - Double(tz.secondsFromGMT(for: guess)))
    }

    // Повторы, начинающиеся в окне [from, to]
    func occurrenceStarts(from: Date, to: Date) -> [Date] {
        guard let r = rule else { return [] }
        let s = dayIndex(start, tz)
        var result: [Date] = []
        for di in dayIndex(from, tz)...dayIndex(to, tz) where ruleMatches(di) {
            let st = occurrenceStart(di)
            if st < from || st > to { continue }
            if let u = r.until, st > u { continue }
            if let c = r.count {
                // считаем повторы от первой встречи до этого дня
                var n = 0
                for x in s...di where ruleMatches(x) { n += 1 }
                if n > c { continue }
            }
            result.append(st)
        }
        return result
    }

    var hasConferenceLink: Bool {
        let t = text.lowercased()
        return ["telemost", "meet.google", "zoom.us", "trueconf", "/j/", "/c/"].contains { t.contains($0) }
    }
}

// MARK: - Поиск встречи

final class CalendarIndex {
    private let singles: [CalEvent]
    private let masters: [CalEvent]
    private let overridden: [String: [Date]]
    let count: Int

    init(_ events: [CalEvent]) {
        count = events.count
        singles = events.filter { $0.rule == nil || $0.recurrenceID != nil }
        masters = events.filter { $0.rule != nil && $0.recurrenceID == nil }
        var o: [String: [Date]] = [:]
        for e in events { if let rid = e.recurrenceID { o[e.uid, default: []].append(rid) } }
        overridden = o
    }

    // Все встречи (не на весь день, не отмененные, не отклоненные), которые начинаются в окне
    func occurrences(from: Date, to: Date) -> [Occurrence] {
        var out: [Occurrence] = []
        for e in singles where !e.allDay && !e.cancelled && !e.declined && e.start >= from && e.start <= to {
            out.append(Occurrence(event: e, start: e.start, end: e.end))
        }
        for m in masters where !m.allDay && !m.cancelled && !m.declined {
            let dur = m.end.timeIntervalSince(m.start)
            for st in m.occurrenceStarts(from: from, to: to) {
                if m.exdates.contains(where: { abs($0.timeIntervalSince(st)) < 60 }) { continue }
                if overridden[m.uid]?.contains(where: { abs($0.timeIntervalSince(st)) < 60 }) == true { continue }
                out.append(Occurrence(event: m, start: st, end: st.addingTimeInterval(dur)))
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    // Встреча для записи, начатой в момент t. tokens - номера встреч из ссылок в браузере.
    // Основной календарь важнее дополнительных: общие календари не должны перебивать свои встречи.
    func bestMatch(at t: Date, tokens: [String]) -> (occ: Occurrence, how: String)? {
        let around = occurrences(from: t.addingTimeInterval(-12 * 3600), to: t.addingTimeInterval(12 * 3600))
        func dist(_ o: Occurrence) -> Double { abs(o.start.timeIntervalSince(t)) }
        func from(_ o: Occurrence) -> String { o.event.source == 0 ? "" : ", календарь \(o.event.calName)" }

        // 1. По ссылке на встречу: самый точный способ, решает пересекающиеся встречи.
        // Встреча должна идти примерно сейчас (+-30 мин), иначе это старая вкладка.
        if !tokens.isEmpty {
            let byLink = around.filter { o in
                o.start.addingTimeInterval(-30 * 60) <= t && t <= o.end.addingTimeInterval(30 * 60)
                    && tokens.contains { o.event.text.contains($0) }
            }
            if let best = byLink.min(by: { ($0.event.source, dist($0)) < ($1.event.source, dist($1)) }) {
                return (best, "календарь по ссылке" + from(best))
            }
        }

        // 2. По времени: встреча идет сейчас или начнется в ближайшие 15 минут.
        // Если ссылка на созвон из вкладки известна, но ни с одной встречей не совпала, это другой созвон:
        // встречи со своей ссылкой отбрасываем, иначе созвон "до встречи" получит ее название и участников.
        let now = around.filter {
            $0.start.addingTimeInterval(-15 * 60) <= t && t <= $0.end
                && (tokens.isEmpty || !$0.event.hasConferenceLink)
        }
        for src in Set(now.map { $0.event.source }).sorted() {
            let mine = now.filter { $0.event.source == src }
            // со ссылкой на созвон лучше всего, иначе хотя бы с участниками (личные блоки вроде "Обед" отсекаем)
            let withLink = mine.filter { $0.event.hasConferenceLink }
            let withPeople = mine.filter { !$0.event.attendees.isEmpty }
            let pool = !withLink.isEmpty ? withLink : withPeople
            if let best = pool.min(by: { dist($0) < dist($1) }) {
                let many = mine.count > 1 ? ", встреч в это время: \(mine.count)" : ""
                return (best, "календарь по времени" + many + from(best))
            }
        }
        return nil
    }
}

// MARK: - Номера встреч из ссылок

// Телемост: /j/50424407555683, TrueConf: /c/5301691797, Google Meet: meet.google.com/fxz-nmce-osu, Zoom: /j/123...
func meetingTokens(_ text: String) -> [String] {
    let pattern = #"(?:/j/|/c/|meet\.google\.com/)([A-Za-z0-9-]{6,})"#
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let ns = text as NSString
    let found = re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    return Array(Set(found)).sorted()
}

// MARK: - Загрузка календарей

// Календари: основной (meetrec-ical) и дополнительные (meetrec-ical-2, meetrec-ical-3).
// Ссылки лежат в связке ключей, копии календарей в ~/Library/Application Support/Meetrec.
final class CalendarService {
    static let keychainServices = ["meetrec-ical", "meetrec-ical-2", "meetrec-ical-3"]
    private(set) var index: CalendarIndex?
    private(set) var lastUpdate: Date?
    private(set) var lastError: String?
    private(set) var names: [String] = []      // названия подключенных календарей
    private var loading = false

    // Пояс календаря из X-WR-TIMEZONE
    static func calendarTimeZone(_ text: String) -> String? {
        guard let r = text.range(of: #"X-WR-TIMEZONE:[^\r\n]+"#, options: .regularExpression) else { return nil }
        return String(text[r].dropFirst("X-WR-TIMEZONE:".count)).trimmingCharacters(in: .whitespaces)
    }

    static func calendarName(_ text: String) -> String? {
        guard let r = text.range(of: #"X-WR-CALNAME:[^\r\n]+"#, options: .regularExpression) else { return nil }
        return ICS.unescape(String(text[r].dropFirst("X-WR-CALNAME:".count)).trimmingCharacters(in: .whitespaces))
    }

    private static func cacheURL(_ i: Int) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Meetrec")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(i == 0 ? "calendar.ics" : "calendar-\(i + 1).ics")
    }

    // Ссылка из связки ключей. Читаем через /usr/bin/security: он создал запись, поэтому macOS не спрашивает доступ.
    static func icalURL(_ service: String) -> URL? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty else { return nil }
        // webcal:// приводим к https://
        return URL(string: s.hasPrefix("webcal://") ? "https://" + s.dropFirst("webcal://".count) : s)
    }

    // Номера подключенных календарей и их ссылки
    static func configured() -> [(i: Int, url: URL)] {
        keychainServices.enumerated().compactMap { i, svc in icalURL(svc).map { (i, $0) } }
    }

    var connected: Bool { CalendarService.icalURL(CalendarService.keychainServices[0]) != nil }

    // Сохранить ссылку в связку ключей. Через "security -i" ссылка идет во входной поток,
    // а не в аргументы, поэтому не видна в списке процессов.
    static func saveURL(_ link: String, service: String) -> Bool {
        let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: "/:%#?&=@"))
        guard link.unicodeScalars.allSatisfy({ allowed.contains($0) }), !link.contains("\"") else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["-i"]
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let cmd = "add-generic-password -U -a \"\(NSUserName())\" -s \(service) -w \"\(link)\"\n"
        input.fileHandleForWriting.write(cmd.data(using: .utf8)!)
        try? input.fileHandleForWriting.close()
        p.waitUntilExit()
        return icalURL(service) != nil
    }

    func reset() { index = nil; names = []; lastUpdate = nil; lastError = nil }

    // Убрать все ссылки и копии календарей
    static func disconnectAll() {
        for svc in keychainServices {
            run("/usr/bin/security", ["delete-generic-password", "-s", svc])
        }
        for i in 0..<keychainServices.count { try? FileManager.default.removeItem(at: cacheURL(i)) }
    }

    // Проверить ссылку: скачивается ли по ней календарь
    static func check(_ link: String) -> String? {
        guard let url = URL(string: link.hasPrefix("webcal://") ? "https://" + link.dropFirst("webcal://".count) : link),
              url.scheme?.hasPrefix("http") == true else { return "это не ссылка" }
        let sem = DispatchSemaphore(value: 0)
        var err: String? = "нет ответа"
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 30)) { data, resp, e in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let data, code == 200, String(data: data.prefix(2000), encoding: .utf8)?.contains("BEGIN:VCALENDAR") == true { err = nil }
            else { err = e?.localizedDescription ?? "ответ \(code), по ссылке не календарь" }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 35)
        return err
    }

    // Собрать общий список встреч из текстов календарей (индекс 0 - основной)
    private static func build(_ texts: [Int: String]) -> (CalendarIndex, String?, [String]) {
        let primary = texts[0]
        let ownerName = primary.flatMap { calendarName($0) }?.lowercased()
        let owner = (ownerName?.contains("@") == true) ? ownerName : nil
        var events: [CalEvent] = []
        var names: [String] = []
        for i in texts.keys.sorted() {
            guard let t = texts[i] else { continue }
            events += ICS.parse(t, source: i, owner: owner)
            names.append(calendarName(t) ?? "календарь \(i + 1)")
        }
        return (CalendarIndex(events), primary.flatMap { calendarTimeZone($0) }, names)
    }

    private static func cachedText(_ i: Int) -> String? {
        (try? Data(contentsOf: cacheURL(i))).flatMap { String(data: $0, encoding: .utf8) }
    }

    func loadCache() {
        var texts: [Int: String] = [:]
        for (i, _) in CalendarService.configured() { if let t = CalendarService.cachedText(i) { texts[i] = t } }
        guard !texts.isEmpty else { return }
        let (idx, tz, names) = CalendarService.build(texts)
        index = idx
        self.names = names
        if let tz { Library.setTimeZone(tz) }
        lastUpdate = (try? FileManager.default.attributesOfItem(atPath: CalendarService.cacheURL(0).path))?[.modificationDate] as? Date
    }

    // Скачать все календари. Если какой-то не скачался, берется его прошлая копия.
    private static func download() -> (texts: [Int: String], errors: [String]) {
        var texts: [Int: String] = [:]
        var errors: [String] = []
        for (i, url) in configured() {
            let sem = DispatchSemaphore(value: 0)
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            req.setValue("Meetrec", forHTTPHeaderField: "User-Agent")
            var got: String?
            var err = ""
            URLSession.shared.dataTask(with: req) { data, resp, e in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if let data, code == 200, let text = String(data: data, encoding: .utf8), text.contains("BEGIN:VCALENDAR") {
                    got = text
                    try? data.write(to: cacheURL(i))
                } else {
                    err = e.map { $0.localizedDescription } ?? "ответ \(code)"
                }
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 40)
            if let g = got { texts[i] = g }
            else {
                errors.append("календарь \(i + 1): \(err.isEmpty ? "нет ответа" : err)")
                if let c = cachedText(i) { texts[i] = c }
            }
        }
        return (texts, errors)
    }

    // В фоне, completion на главном потоке
    func refresh(completion: (() -> Void)? = nil) {
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .utility).async {
            let (texts, errors) = CalendarService.download()
            let built = texts.isEmpty ? nil : CalendarService.build(texts)
            DispatchQueue.main.async {
                self.loading = false
                if let (idx, tz, names) = built {
                    self.index = idx
                    self.names = names
                    if let tz { Library.setTimeZone(tz) }
                    self.lastUpdate = Date()
                }
                self.lastError = errors.isEmpty ? (texts.isEmpty ? "ссылки на календари не найдены" : nil)
                                                : errors.joined(separator: "; ")
                completion?()
            }
        }
    }

    // Синхронно, для командного режима
    func refreshSync() {
        let (texts, errors) = CalendarService.download()
        if !texts.isEmpty {
            let (idx, tz, names) = CalendarService.build(texts)
            index = idx
            self.names = names
            if let tz { Library.setTimeZone(tz) }
            lastUpdate = Date()
        }
        lastError = errors.isEmpty ? (texts.isEmpty ? "ссылки на календари не найдены" : nil) : errors.joined(separator: "; ")
    }
}

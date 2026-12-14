// Расшифровка записи локально: whisper.cpp (Whisper large-v3-turbo) + отсечение тишины Silero.
// Дорожки me и others расшифровываются отдельно, потом сливаются по времени в transcript.md.

import Foundation

enum Transcriber {
    static let whisperCLI = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    static let modelsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Meetrec/models")
    static let model = modelsDir.appendingPathComponent("ggml-large-v3-turbo.bin")
    static let vadModel = modelsDir.appendingPathComponent("ggml-silero-v6.2.0.bin")
    static let modelName = "Whisper large-v3-turbo"

    // Подсказка с пунктуацией. Whisper продолжает в стиле предыдущего текста: если начало вышло
    // без точек и запятых, дальше вся дорожка идет сплошным потоком. Подсказка задает стиль с первой фразы.
    // Но с ней Whisper реже ставит метки времени, фразы растягиваются на минуту и больше и перекрывают
    // реплики собеседника. Поэтому подсказка только для повтора, когда без нее текст вышел без пунктуации.
    // Слов, которые могут прозвучать в созвоне (приветствий и т.п.), в ней нет, чтобы Whisper их не дописывал.
    static let prompt = "Это запись рабочего созвона. Текст разбит на предложения, с запятыми и точками."

    static var available: Bool {
        whisperCLI != nil && ffmpegPath() != nil
            && FileManager.default.fileExists(atPath: model.path) && FileManager.default.fileExists(atPath: vadModel.path)
    }

    struct Seg { var start: Double; var end: Double; var text: String; let who: String }

    // Фразы, которые Whisper выдумывает на тишине и шуме (наследие субтитров в обучающих данных)
    static let junk = try! NSRegularExpression(pattern:
        #"(?i)(субтитр|dimatorzok|продолжение следует|спасибо за просмотр|подписывайтесь|редактор субтитров|корректор|ставьте лайк)"#)

    static func isJunk(_ s: String) -> Bool {
        junk.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    // Одна дорожка -> фразы с временем
    static func transcribeTrack(_ audio: URL, who: String, offset: Double, tmp: URL) -> [Seg]? {
        guard let cli = whisperCLI, let ff = ffmpegPath() else { return nil }
        let wav = tmp.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        guard run(ff, ["-y", "-loglevel", "error", "-i", audio.path, "-ac", "1", "-ar", "16000", wav.path]).ok else { return nil }

        guard var segs = whisper(cli, wav, prompt: nil, who: who, offset: offset) else { return nil }
        if lacksPunctuation(segs), let again = whisper(cli, wav, prompt: prompt, who: who, offset: offset) {
            appLog("Дорожка \(who) вышла без пунктуации, расшифрована повторно с подсказкой")
            segs = again
        }
        return segs
    }

    // Текст без пунктуации: больше половины фраз кончаются буквой или цифрой. В обычной расшифровке таких единицы.
    static func lacksPunctuation(_ segs: [Seg]) -> Bool {
        guard segs.count >= 3 else { return false }
        let bare = segs.filter { $0.text.last.map { $0.isLetter || $0.isNumber } ?? false }.count
        return Double(bare) / Double(segs.count) > 0.5
    }

    // Один прогон whisper-cli по wav -> фразы с временем
    static func whisper(_ cli: String, _ wav: URL, prompt: String?, who: String, offset: Double) -> [Seg]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["-m", model.path, "--vad", "-vm", vadModel.path, "-l", "ru"]
            + (prompt.map { ["--prompt", $0] } ?? []) + ["-np", "-f", wav.path]
        p.qualityOfService = .utility
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }

        // [00:00:03.480 --> 00:00:06.520]   текст
        let re = try! NSRegularExpression(pattern: #"^\[(\d+):(\d+):(\d+)\.(\d+) --> (\d+):(\d+):(\d+)\.(\d+)\]\s*(.*)$"#)
        var segs: [Seg] = []
        for line in text.split(separator: "\n").map(String.init) {
            let ns = line as NSString
            guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            func n(_ i: Int) -> Double { Double(ns.substring(with: m.range(at: i))) ?? 0 }
            let s = n(1) * 3600 + n(2) * 60 + n(3) + n(4) / 1000
            let e = n(5) * 3600 + n(6) * 60 + n(7) + n(8) / 1000
            let t = ns.substring(with: m.range(at: 9)).trimmingCharacters(in: .whitespaces)
            if t.isEmpty || isJunk(t) { continue }
            segs.append(Seg(start: s + offset, end: e + offset, text: t, who: who))
        }
        return segs
    }

    static func words(_ s: String) -> Set<String> {
        Set(s.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { $0.count > 1 })
    }

    // Эхо: собеседники из динамиков попадают в микрофон. Фразу "Я" выкидываем,
    // если в то же время у собеседников звучат почти те же слова.
    static func dropEcho(_ me: [Seg], _ others: [Seg]) -> (kept: [Seg], dropped: Int) {
        var kept: [Seg] = []
        var dropped = 0
        for s in me {
            let w = words(s.text)
            let near = others.filter { $0.start <= s.end + 1.5 && $0.end >= s.start - 1.5 }
            let ow = near.reduce(into: Set<String>()) { $0.formUnion(words($1.text)) }
            let common = w.intersection(ow).count
            if !w.isEmpty && Double(common) / Double(w.count) >= 0.6 { dropped += 1 } else { kept.append(s) }
        }
        return (kept, dropped)
    }

    static func stamp(_ sec: Double) -> String {
        let t = max(0, Int(sec))
        return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
    }

    // Расшифровать папку записи. Возвращает текст ошибки или nil при успехе.
    static func transcribe(dir: URL, root: String) -> String? {
        guard available else { return "нет whisper-cli, ffmpeg или моделей в \(modelsDir.path)" }
        guard var meta = Library.readMeta(dir) else { return "нет meta.json" }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let started = Date()

        let me = dir.appendingPathComponent("me.m4a"), others = dir.appendingPathComponent("others.m4a")
        let mixURL = dir.appendingPathComponent("mix.m4a")
        let fm = FileManager.default
        var segs: [Seg] = []
        var echo = 0
        if fm.fileExists(atPath: me.path) || fm.fileExists(atPath: others.path) {
            let meDelay = Double(meta["meDelayMs"] as? Int ?? 0) / 1000
            let othersDelay = Double(meta["othersDelayMs"] as? Int ?? 0) / 1000
            var mine: [Seg] = [], theirs: [Seg] = []
            if fm.fileExists(atPath: others.path) {
                guard let s = transcribeTrack(others, who: "Собеседники", offset: othersDelay, tmp: tmp) else { return "не расшифровалась дорожка others" }
                theirs = s
            }
            if fm.fileExists(atPath: me.path) {
                guard let s = transcribeTrack(me, who: "Я", offset: meDelay, tmp: tmp) else { return "не расшифровалась дорожка me" }
                mine = s
            }
            let d = dropEcho(mine, theirs)
            echo = d.dropped
            segs = d.kept + theirs
        } else if fm.fileExists(atPath: mixURL.path) {
            guard let s = transcribeTrack(mixURL, who: "", offset: 0, tmp: tmp) else { return "не расшифровался mix" }
            segs = s
        } else {
            return "в папке нет звука"
        }
        segs.sort { $0.start < $1.start }

        // Подряд идущие фразы одного говорящего с паузой меньше 1,5 с склеиваем в одну реплику
        var merged: [Seg] = []
        for s in segs {
            if var last = merged.last, last.who == s.who, !s.who.isEmpty, s.start - last.end < 1.5 {
                last.text += " " + s.text
                last.end = s.end
                merged[merged.count - 1] = last
            } else {
                merged.append(s)
            }
        }

        // Шапка
        let iso = ISO8601DateFormatter()
        let title = (meta["title"] as? String) ?? dir.lastPathComponent
        var md = "# \(title)\n\n"
        if let s = meta["started"] as? String, let st = iso.date(from: s) {
            let sec = Double((meta["recordedSec"] as? Int) ?? 0)
            md += Library.fmt("dd.MM.yyyy, HH:mm").string(from: st) + "-" + Library.fmt("HH:mm").string(from: st.addingTimeInterval(sec))
        }
        if let cal = meta["calendar"] as? [String: Any], let people = cal["attendees"] as? [String], !people.isEmpty {
            md += "  \nУчастники по календарю: " + people.joined(separator: ", ")
        }
        md += "  \nРасшифровка: \(modelName), локально. Возможны ошибки в именах и терминах.\n\n"
        for s in merged {
            md += "[\(stamp(s.start))] " + (s.who.isEmpty ? "" : "\(s.who): ") + s.text + "\n\n"
        }
        do { try md.write(to: dir.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8) }
        catch { return "не записался transcript.md: \(error)" }

        meta["transcriptStatus"] = "done"
        meta["transcriptModel"] = modelName
        meta["transcriptSec"] = Int(Date().timeIntervalSince(started))
        meta["transcriptEchoDropped"] = echo
        meta["transcribedAt"] = iso.string(from: Date())
        Library.writeMeta(dir, meta)
        Library.rebuildIndex(root: root)
        return nil
    }

    // Записи, которые ждут расшифровки: нет transcript.md и прошлый раз не упало
    static func pending(root: String) -> [URL] {
        let iso = ISO8601DateFormatter()
        return Library.allRecordings(root: root)
            .filter { !FileManager.default.fileExists(atPath: $0.dir.appendingPathComponent("transcript.md").path)
                && ($0.meta["transcriptStatus"] as? String) != "failed" }
            .sorted { (iso.date(from: $0.meta["started"] as? String ?? "") ?? .distantPast)
                    > (iso.date(from: $1.meta["started"] as? String ?? "") ?? .distantPast) }
            .map { $0.dir }
    }

    static func markFailed(_ dir: URL, _ reason: String) {
        guard var meta = Library.readMeta(dir) else { return }
        meta["transcriptStatus"] = "failed"
        meta["transcriptError"] = reason
        Library.writeMeta(dir, meta)
    }
}

// MARK: - Импорт готовой записи (например, файла Телемоста из Загрузок)

enum Importer {
    // Время начала из имени файла Телемоста "Запись встречи 10.12.2026 15_48_57.webm" (по часам мака),
    // иначе дата создания файла
    static func startDate(_ file: URL) -> Date {
        let name = file.deletingPathExtension().lastPathComponent
        if let r = name.range(of: #"\d{2}\.\d{2}\.\d{4} \d{2}_\d{2}_\d{2}"#, options: .regularExpression) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            f.dateFormat = "dd.MM.yyyy HH_mm_ss"
            if let d = f.date(from: String(name[r])) { return d }
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        return (attrs?[.creationDate] as? Date) ?? Date()
    }

    static func importFile(_ file: URL, title forcedTitle: String?, calendar: CalendarService, root: String) -> (URL?, String) {
        guard let ff = ffmpegPath() else { return (nil, "нужен ffmpeg") }
        let started = startDate(file)
        var title = forcedTitle ?? "Импорт: " + file.deletingPathExtension().lastPathComponent
        var source = forcedTitle == nil ? "имя файла" : "вручную"
        var calInfo: [String: Any]?
        let iso = ISO8601DateFormatter()
        if forcedTitle == nil, let m = calendar.index?.bestMatch(at: started, tokens: []) {
            title = m.occ.event.summary
            source = m.how
            calInfo = ["summary": m.occ.event.summary, "start": iso.string(from: m.occ.start),
                       "end": iso.string(from: m.occ.end), "attendees": m.occ.event.attendees]
        }
        let dir = Library.folderURL(root: root, started: started, title: title)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { return (nil, "не создалась папка: \(error)") }
        let mixURL = dir.appendingPathComponent("mix.m4a")
        guard run(ff, ["-y", "-loglevel", "error", "-i", file.path, "-vn", "-ac", "1", "-c:a", "aac", "-b:a", "48k", mixURL.path]).ok else {
            try? FileManager.default.removeItem(at: dir)
            return (nil, "не удалось достать звук из файла")
        }
        let dur = run(ffmpegPath()!.replacingOccurrences(of: "ffmpeg", with: "ffprobe"),
                      ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", mixURL.path], captureStdout: true).out
        let sec = Int(Double(dur.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0)
        var meta: [String: Any] = [
            "title": title, "titleSource": source,
            "started": iso.string(from: started), "ended": iso.string(from: started.addingTimeInterval(Double(sec))),
            "recordedSec": sec, "auto": false, "trigger": "импорт", "importedFrom": file.lastPathComponent,
            "files": ["mix.m4a"],
        ]
        if let c = calInfo { meta["calendar"] = c }
        Library.writeMeta(dir, meta)
        Library.rebuildIndex(root: root)
        return (dir, "\(title) (\(source))")
    }
}

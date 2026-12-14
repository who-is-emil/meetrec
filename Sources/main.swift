// meetrec: тихая запись созвонов в две дорожки без ИИ.
// Дорожка "me" - микрофон, дорожка "others" - звук, который играют программы созвона.
// Звук программ снимается через process tap Core Audio, участники созвона о записи не узнают.
//
// Без аргументов (или через open) запускается значок в строке меню с автозаписью.
// С аргументами работает как командная утилита: list, record, stop.

import Foundation
import CoreAudio
import AVFoundation
import AppKit
import Darwin

// MARK: - Общие мелочи

struct Fail: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

let meetingsRoot = (NSHomeDirectory() as NSString).appendingPathComponent("Meetings")
let pidFile = (meetingsRoot as NSString).appendingPathComponent(".meetrec.pid")
let appLogPath = (meetingsRoot as NSString).appendingPathComponent("meetrec.log")

// Общий журнал программы: события автозаписи, ошибки
func appLog(_ s: String) {
    let line = "\(Library.fmt("yyyy-MM-dd HH:mm:ss").string(from: Date()))  \(s)\n"
    print(line, terminator: "")
    fflush(stdout)
    try? FileManager.default.createDirectory(atPath: meetingsRoot, withIntermediateDirectories: true)
    if let h = FileHandle(forWritingAtPath: appLogPath) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(toFile: appLogPath, atomically: true, encoding: .utf8)
    }
}

// Программы созвонов. Ключ - короткое имя, значение - bundle ID.
// Вспомогательные процессы (например com.google.Chrome.helper) ловятся по префиксу.
struct AppPreset { let key: String; let title: String; let ids: [String] }
let presets: [AppPreset] = [
    AppPreset(key: "telemost", title: "Телемост (приложение)", ids: ["ru.yandex.desktop.telemost"]),
    AppPreset(key: "chrome", title: "Chrome", ids: ["com.google.Chrome"]),
    AppPreset(key: "yabrowser", title: "Яндекс Браузер", ids: ["ru.yandex.desktop.yandex-browser"]),
    AppPreset(key: "firefox", title: "Firefox", ids: ["org.mozilla.firefox"]),
    AppPreset(key: "trueconf", title: "TrueConf", ids: ["org.trueconf.client"]),
    AppPreset(key: "zoom", title: "Zoom", ids: ["us.zoom.xos"]),
]

func expandApps(_ keys: [String]) -> [String] {
    keys.flatMap { k in presets.first { $0.key == k }?.ids ?? [k] }
}

func matches(_ bundleID: String, _ prefixes: [String]) -> Bool {
    !bundleID.isEmpty && prefixes.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
}

// Флаг, который читают потоки звука
final class AtomicFlag {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

// MARK: - Чтение свойств Core Audio

func addr(_ sel: AudioObjectPropertySelector,
          _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func readValue<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ initial: T) -> T? {
    var a = addr(sel)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let err = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
    return err == noErr ? value : nil
}

func readString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = addr(sel)
    var cf: Unmanaged<CFString>? = nil
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let err = withUnsafeMutablePointer(to: &cf) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
    guard err == noErr, let s = cf?.takeRetainedValue() else { return nil }
    return s as String
}

func readIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
    var a = addr(sel)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

let systemObject = AudioObjectID(kAudioObjectSystemObject)

func defaultDevice(input: Bool) -> AudioObjectID? {
    let sel = input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
    guard let dev = readValue(systemObject, sel, AudioObjectID(0)), dev != 0 else { return nil }
    return dev
}

func deviceName(_ dev: AudioObjectID?) -> String {
    guard let dev else { return "нет" }
    return readString(dev, kAudioObjectPropertyName) ?? "без имени"
}

func procName(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 256)
    proc_name(pid, &buf, UInt32(buf.count))
    return String(cString: buf)
}

struct AudioProc {
    let id: AudioObjectID
    let pid: pid_t
    let bundleID: String
    let name: String
    let input: Bool
    let output: Bool
}

func audioProcesses() -> [AudioProc] {
    readIDs(systemObject, kAudioHardwarePropertyProcessObjectList).map { id in
        let pid = readValue(id, kAudioProcessPropertyPID, pid_t(0)) ?? 0
        return AudioProc(
            id: id,
            pid: pid,
            bundleID: readString(id, kAudioProcessPropertyBundleID) ?? "",
            name: procName(pid),
            input: (readValue(id, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0,
            output: (readValue(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) ?? 0) != 0
        )
    }
}

// MARK: - Уровень сигнала, чтобы видеть, что дорожка не пустая

final class Level {
    private let lock = NSLock()
    private var peak: Float = 0
    private var everHeard = false

    func feed(_ buf: AVAudioPCMBuffer) {
        guard let ch = buf.floatChannelData else { return }
        var m: Float = 0
        for c in 0..<Int(buf.format.channelCount) {
            let p = ch[c]
            for i in 0..<Int(buf.frameLength) { m = max(m, abs(p[i])) }
        }
        lock.lock(); peak = max(peak, m); if m > 0.001 { everHeard = true }; lock.unlock()
    }

    // Пик за прошедший интервал в дБ и сброс
    func take() -> String {
        lock.lock(); let p = peak; peak = 0; lock.unlock()
        return p < 0.00001 ? "тишина" : String(format: "%4.0f дБ", 20 * log10(p))
    }

    var heard: Bool { lock.lock(); defer { lock.unlock() }; return everHeard }
}

// Файл пишется в CAF 16 бит: он переживает аварийное завершение, в m4a сжимается после остановки
func makeFile(_ url: URL, _ fmt: AVAudioFormat) throws -> AVAudioFile {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: fmt.sampleRate,
        AVNumberOfChannelsKey: fmt.channelCount,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]
    return try AVAudioFile(forWriting: url, settings: settings,
                           commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
}

// MARK: - Микрофон

final class MicTrack {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    let level = Level()
    let paused = AtomicFlag()
    var onLog: (String) -> Void = { _ in }
    private(set) var firstHostTime: UInt64 = 0
    private(set) var format: AVAudioFormat?

    func start(to url: URL) throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.channelCount > 0, fmt.sampleRate > 0 else { throw Fail("микрофон не найден") }
        format = fmt
        file = try makeFile(url, fmt)
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [unowned self] buf, time in
            if self.paused.value { return }
            if self.firstHostTime == 0 && time.isHostTimeValid { self.firstHostTime = time.hostTime }
            self.level.feed(buf)
            do { try self.file?.write(from: buf) } catch { self.onLog("ошибка записи микрофона: \(error)") }
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil
    }
}

// MARK: - Звук программ созвона (process tap)

final class SystemTrack {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private let ioQueue = DispatchQueue(label: "meetrec.tap", qos: .userInteractive)
    let level = Level()
    let paused = AtomicFlag()
    var onLog: (String) -> Void = { _ in }
    private(set) var firstHostTime: UInt64 = 0
    private(set) var format: AVAudioFormat?

    // bundleIDs == nil: весь звук мака. Иначе только перечисленные программы.
    func start(bundleIDs: [String]?, to url: URL) throws {
        var desc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        if let ids = bundleIDs {
            var byBundle = false
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                // macOS 26+: перехват по bundle ID; если программа созвона перезапустится, он подхватит ее снова
                desc = CATapDescription(monoMixdownOfProcesses: [])
                desc.bundleIDs = ids
                desc.isProcessRestoreEnabled = true
                byBundle = true
            }
            #endif
            if !byBundle {
                // macOS 14-15: перехват по процессам, которые сейчас подключены к звуку
                let objs = audioProcesses().filter { matches($0.bundleID, ids) }.map { $0.id }
                desc = CATapDescription(monoMixdownOfProcesses: objs)
            }
        }
        desc.name = "meetrec"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr else { throw Fail("не удалось создать перехват звука, код \(err)") }
        tapID = tap

        guard var asbd = readValue(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()),
              let fmt = AVAudioFormat(streamDescription: &asbd) else { throw Fail("не удалось прочитать формат перехвата") }
        format = fmt

        guard let out = defaultDevice(input: false), let outUID = readString(out, kAudioDevicePropertyDeviceUID)
        else { throw Fail("не найдено устройство вывода звука") }

        // Скрытое агрегатное устройство: часы берет у текущего выхода, вход у перехвата
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "meetrec",
            kAudioAggregateDeviceUIDKey: "meetrec-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &agg)
        guard err == noErr else { throw Fail("не удалось создать агрегатное устройство, код \(err)") }
        aggID = agg

        file = try makeFile(url, fmt)

        err = AudioDeviceCreateIOProcIDWithBlock(&ioProc, agg, ioQueue) { [unowned self] _, inInput, inInputTime, _, _ in
            if self.paused.value { return }
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: inInput, deallocator: nil) else { return }
            if self.firstHostTime == 0 { self.firstHostTime = inInputTime.pointee.mHostTime }
            self.level.feed(buf)
            do { try self.file?.write(from: buf) } catch { self.onLog("ошибка записи звука созвона: \(error)") }
        }
        guard err == noErr else { throw Fail("не удалось подключиться к перехвату, код \(err)") }

        err = AudioDeviceStart(agg, ioProc)
        guard err == noErr else { throw Fail("не удалось запустить перехват, код \(err)") }
    }

    func stop() {
        if aggID != kAudioObjectUnknown {
            AudioDeviceStop(aggID, ioProc)
            if let p = ioProc { AudioDeviceDestroyIOProcID(aggID, p) }
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        ioQueue.sync {}  // дождаться последнего буфера
        file = nil       // закрыть файл
    }
}

// MARK: - Права на микрофон

func ensureMicPermission() -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
        return true
    case .notDetermined:
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        AVCaptureDevice.requestAccess(for: .audio) { ok = $0; sem.signal() }
        _ = sem.wait(timeout: .now() + 120)
        return ok
    default:
        return false
    }
}

// MARK: - Пост-обработка: сжатие и общий микс

@discardableResult
func run(_ path: String, _ args: [String], captureStderr: Bool = false, captureStdout: Bool = false) -> (ok: Bool, err: String, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let errPipe = Pipe(), outPipe = Pipe()
    p.standardError = captureStderr ? errPipe : FileHandle.nullDevice
    p.standardOutput = captureStdout ? outPipe : FileHandle.nullDevice
    do { try p.run() } catch { return (false, "\(error)", "") }
    let out = captureStdout ? outPipe.fileHandleForReading.readDataToEndOfFile() : Data()
    let err = captureStderr ? errPipe.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    return (p.terminationStatus == 0, String(data: err, encoding: .utf8) ?? "", String(data: out, encoding: .utf8) ?? "")
}

func ffmpegPath() -> String? {
    ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
}

// caf -> m4a (AAC 48 кбит/с, около 21 МБ в час). trim - оставить только первые N секунд.
func compress(_ caf: URL, trim: Double? = nil) -> URL? {
    let m4a = caf.deletingPathExtension().appendingPathExtension("m4a")
    var ok: Bool
    if let t = trim, let ff = ffmpegPath() {
        ok = run(ff, ["-y", "-loglevel", "error", "-i", caf.path, "-t", String(format: "%.2f", t),
                      "-c:a", "aac", "-b:a", "48k", m4a.path]).ok
    } else {
        ok = run("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac", "-b", "48000", caf.path, m4a.path]).ok
    }
    guard ok else { return nil }
    try? FileManager.default.removeItem(at: caf)
    return m4a
}

func hostToMs(_ t: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(t)) / 1_000_000 }

// Пиковая громкость файла в дБ (через volumedetect)
func peakDB(_ url: URL) -> Double? {
    guard let ff = ffmpegPath() else { return nil }
    let r = run(ff, ["-hide_banner", "-i", url.path, "-af", "volumedetect", "-f", "null", "-"], captureStderr: true)
    guard let line = r.err.split(separator: "\n").first(where: { $0.contains("max_volume") }),
          let v = line.split(separator: ":").last?.replacingOccurrences(of: "dB", with: "")
            .trimmingCharacters(in: .whitespaces) else { return nil }
    return Double(v)
}

// Общий микс для прослушивания. Дорожки выравниваются по времени и по громкости
// (каждая поднимается так, чтобы пик был около -3 дБ, но не больше чем на 20 дБ).
func mix(me: URL, meDelay: Double, others: URL, othersDelay: Double, to out: URL) -> Bool {
    guard let ff = ffmpegPath() else { return false }
    func gain(_ u: URL) -> Double { min(20, max(0, -3 - (peakDB(u) ?? -3))) }
    let gMe = gain(me), gOthers = gain(others)
    let filter = "[0:a]aresample=48000,pan=mono|c0=c0,volume=\(String(format: "%.1f", gMe))dB,adelay=\(Int(meDelay))[a];"
        + "[1:a]aresample=48000,volume=\(String(format: "%.1f", gOthers))dB,adelay=\(Int(othersDelay))[b];"
        + "[a][b]amix=inputs=2:duration=longest:normalize=0,alimiter=limit=0.95[m]"
    return run(ff, ["-y", "-loglevel", "error", "-i", me.path, "-i", others.path,
                    "-filter_complex", filter, "-map", "[m]", "-c:a", "aac", "-b:a", "64k", out.path]).ok
}

// MARK: - Сеанс записи: папка, две дорожки, пауза, сохранение

final class Session {
    private(set) var dir: URL
    let root: String
    let started = Date()
    let isAuto: Bool
    let trigger: String
    let bundleIDs: [String]?
    // Название встречи: из календаря, вручную или запасное. Папка переименовывается после сохранения.
    var title: String
    var titleSource = "по программе"
    var calendarInfo: [String: Any]?
    var links: [String] = []
    var tokens: [String] = []   // номера встреч из вкладок на момент старта
    let mic = MicTrack()
    let sys = SystemTrack()
    private(set) var micOn = false
    private(set) var sysOn = false
    private(set) var isPaused = false
    private var pausedAt: Date?
    private var pausedTotal: TimeInterval = 0
    private var logHandle: FileHandle?

    init(root: String, bundleIDs: [String]?, isAuto: Bool, trigger: String) throws {
        self.root = root
        self.bundleIDs = bundleIDs
        self.isAuto = isAuto
        self.trigger = trigger
        title = Library.fallbackTitle(trigger: trigger)
        dir = Library.folderURL(root: root, started: started, title: title)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let logURL = dir.appendingPathComponent("log.txt")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        logHandle = try? FileHandle(forWritingTo: logURL)
        mic.onLog = { [weak self] in self?.log($0) }
        sys.onLog = { [weak self] in self?.log($0) }

        log("Папка: \(dir.path)")
        log("Запуск: \(isAuto ? "автоматически" : "вручную"), повод: \(trigger)")
        log("Микрофон: \(deviceName(defaultDevice(input: true)))")
        log("Выход: \(deviceName(defaultDevice(input: false)))")
        log("Слушаю: \(bundleIDs?.joined(separator: ", ") ?? "весь звук мака")")

        if ensureMicPermission() {
            do { try mic.start(to: dir.appendingPathComponent("me.caf")); micOn = true }
            catch { log("Микрофон не пишется: \(error)") }
        } else {
            log("Нет доступа к микрофону: Настройки -> Конфиденциальность и безопасность -> Микрофон -> Meetrec")
        }
        do { try sys.start(bundleIDs: bundleIDs, to: dir.appendingPathComponent("others.caf")); sysOn = true }
        catch { log("Звук созвона не пишется: \(error)") }

        guard micOn || sysOn else {
            try? FileManager.default.removeItem(at: dir)
            throw Fail("не пишется ни одна дорожка")
        }
    }

    func log(_ s: String) {
        print(s); fflush(stdout)
        if let d = (s + "\n").data(using: .utf8) { logHandle?.write(d) }
    }

    // Сколько секунд реально записано (без пауз)
    var recorded: TimeInterval {
        let now = Date()
        return now.timeIntervalSince(started) - pausedTotal - (pausedAt.map { now.timeIntervalSince($0) } ?? 0)
    }

    func levels() -> String {
        let t = Int(recorded)
        return String(format: "%02d:%02d  я: %@   они: %@%@", t / 60, t % 60, mic.level.take(), sys.level.take(),
                      isPaused ? "   (пауза)" : "")
    }

    func setPaused(_ p: Bool) {
        guard p != isPaused else { return }
        isPaused = p
        mic.paused.value = p
        sys.paused.value = p
        if p { pausedAt = Date(); log("Пауза") }
        else { if let a = pausedAt { pausedTotal += Date().timeIntervalSince(a) }; pausedAt = nil; log("Продолжаю") }
    }

    // Остановить запись. discard - удалить папку целиком. trimTo - обрезать хвост (секунд записи).
    // Сжатие и микс идут в фоне, completion вызывается на главном потоке.
    func finish(discard: Bool, trimTo: Double? = nil, reason: String, onMain: Bool = true,
                completion: @escaping (URL?) -> Void) {
        let done: (URL?) -> Void = { u in if onMain { DispatchQueue.main.async { completion(u) } } else { completion(u) } }
        let total = recorded
        if micOn { mic.stop() }
        if sysOn { sys.stop() }
        let ended = Date()
        log("Остановлено (\(reason)), записано \(Int(total)) с")

        DispatchQueue.global(qos: .utility).async { [self] in
            if discard {
                try? FileManager.default.removeItem(at: dir)
                done(nil)
                return
            }
            if sysOn && !sys.level.heard {
                log("ВНИМАНИЕ: дорожка others пустая. Либо созвон молчал, либо программа созвона не в списке,")
                log("либо нет разрешения: Настройки -> Конфиденциальность и безопасность -> Запись экрана и системного звука -> Meetrec")
            }
            if micOn && !mic.level.heard { log("ВНИМАНИЕ: дорожка me пустая, проверь, тот ли микрофон выбран") }

            let meM4a = micOn ? compress(dir.appendingPathComponent("me.caf"), trim: trimTo) : nil
            let othersM4a = sysOn ? compress(dir.appendingPathComponent("others.caf"), trim: trimTo) : nil

            // Сдвиг дорожек друг относительно друга
            let starts = [mic.firstHostTime, sys.firstHostTime].filter { $0 > 0 }
            let t0 = starts.min() ?? 0
            let meDelay = mic.firstHostTime > 0 ? hostToMs(mic.firstHostTime) - hostToMs(t0) : 0
            let othersDelay = sys.firstHostTime > 0 ? hostToMs(sys.firstHostTime) - hostToMs(t0) : 0

            var mixed = false
            if let a = meM4a, let b = othersM4a {
                mixed = mix(me: a, meDelay: meDelay, others: b, othersDelay: othersDelay,
                            to: dir.appendingPathComponent("mix.m4a"))
                if !mixed { log("Общий микс не собран (нужен ffmpeg)") }
            }

            let iso = ISO8601DateFormatter()
            var meta: [String: Any] = [
                "title": title,
                "titleSource": titleSource,
                "meetingLinks": links,
                "started": iso.string(from: started),
                "ended": iso.string(from: ended),
                "recordedSec": Int(trimTo.map { min($0, total) } ?? total),
                "auto": isAuto,
                "trigger": trigger,
                "stopReason": reason,
                "micDevice": deviceName(defaultDevice(input: true)),
                "outputDevice": deviceName(defaultDevice(input: false)),
                "apps": bundleIDs ?? ["all"],
                "meSampleRate": mic.format?.sampleRate ?? 0,
                "othersSampleRate": sys.format?.sampleRate ?? 0,
                "meDelayMs": Int(meDelay),
                "othersDelayMs": Int(othersDelay),
                "files": [meM4a?.lastPathComponent, othersM4a?.lastPathComponent, mixed ? "mix.m4a" : nil].compactMap { $0 },
            ]
            if let c = calendarInfo { meta["calendar"] = c }
            Library.writeMeta(dir, meta)

            // Папка получает окончательное название
            let dest = Library.folderURL(root: root, started: started, title: title, current: dir)
            if dest.standardizedFileURL.path != dir.standardizedFileURL.path {
                do { try FileManager.default.moveItem(at: dir, to: dest); dir = dest }
                catch { log("Не удалось переименовать папку: \(error)") }
            }
            Library.rebuildIndex(root: root)
            log("Готово: \(dir.path)")
            done(dir)
        }
    }
}

// MARK: - Настройки (UserDefaults)

final class Settings {
    private let d = UserDefaults.standard

    init() {
        d.register(defaults: [
            "autoEnabled": true,
            "apps": ["telemost", "chrome", "yabrowser", "firefox", "trueconf", "zoom"],
            "allAudio": false,
            "startDelay": 10.0,
            "stopDelay": 30.0,
            "minDuration": 60.0,
            "autoTranscribe": true,
        ])
    }

    var autoEnabled: Bool { get { d.bool(forKey: "autoEnabled") } set { d.set(newValue, forKey: "autoEnabled") } }
    var apps: [String] { get { d.stringArray(forKey: "apps") ?? [] } set { d.set(newValue, forKey: "apps") } }
    var allAudio: Bool { get { d.bool(forKey: "allAudio") } set { d.set(newValue, forKey: "allAudio") } }
    // сколько секунд микрофон должен быть занят, чтобы началась автозапись
    var startDelay: Double { get { d.double(forKey: "startDelay") } set { d.set(newValue, forKey: "startDelay") } }
    // сколько секунд микрофон должен быть свободен, чтобы автозапись остановилась
    var stopDelay: Double { get { d.double(forKey: "stopDelay") } set { d.set(newValue, forKey: "stopDelay") } }
    // автозаписи короче этого удаляются
    var minDuration: Double { d.double(forKey: "minDuration") }

    // расшифровывать записи сами после сохранения
    var autoTranscribe: Bool { get { d.bool(forKey: "autoTranscribe") } set { d.set(newValue, forKey: "autoTranscribe") } }

    var watchedIDs: [String] { expandApps(apps) }
}

// MARK: - Запуск при входе в систему (LaunchAgent)

enum LoginItem {
    static let label = "local.meetrec"
    static var plistURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static var enabled: Bool { FileManager.default.fileExists(atPath: plistURL.path) }

    static func set(_ on: Bool) {
        if on {
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", "-g", "-a", Bundle.main.bundlePath],
                "RunAtLoad": true,
            ]
            try? FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            (plist as NSDictionary).write(to: plistURL, atomically: true)
        } else {
            try? FileManager.default.removeItem(at: plistURL)
        }
    }
}

// MARK: - Значок в строке меню

final class MenuApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings()
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var session: Session?
    private var saving = false
    private var pollTimer: Timer?
    private var levelTimer: Timer?

    // Состояние наблюдения за созвоном
    private var micBusySince: Date?
    private var micFreeSince: Date?
    private var suppressUntilMicFree = false   // "не записывать этот созвон"
    private var lastTrigger = ""

    // Календарь и последняя сохраненная запись
    private let calendar = CalendarService()
    private var calTimer: Timer?
    private var lastSaved: URL?
    private var transcribing: URL?
    private var transcribeTimer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        appLog("Meetrec запущен, автозапись \(settings.autoEnabled ? "включена" : "выключена")")
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }

        // Календарь: сначала из кеша, потом свежий, дальше раз в 10 минут
        calendar.loadCache()
        refreshCalendar()
        calTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in self?.refreshCalendar() }

        // Расшифровка: при запуске и раз в 5 минут проверяем, не ждет ли что-то
        transcribeTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.pumpTranscription() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.pumpTranscription() }
    }

    // Взять следующую запись без расшифровки. Только когда нет созвона, по одной за раз.
    private func pumpTranscription(force: URL? = nil) {
        guard transcribing == nil, session == nil, !saving else { return }
        guard Transcriber.available else {
            if force != nil { appLog("Расшифровка недоступна: нет whisper-cli, ffmpeg или моделей") }
            return
        }
        let next: URL?
        if let f = force { next = f }
        else if settings.autoTranscribe { next = Transcriber.pending(root: meetingsRoot).first }
        else { next = nil }
        guard let dir = next else { return }
        transcribing = dir
        appLog("Расшифровываю: \(dir.lastPathComponent)")
        updateIcon()
        DispatchQueue.global(qos: .utility).async {
            let t0 = Date()
            let err = Transcriber.transcribe(dir: dir, root: meetingsRoot)
            if let e = err { Transcriber.markFailed(dir, e) }
            DispatchQueue.main.async {
                self.transcribing = nil
                if let e = err { appLog("Расшифровка не удалась (\(dir.lastPathComponent)): \(e)") }
                else { appLog("Расшифровано за \(Int(Date().timeIntervalSince(t0))) с: \(dir.lastPathComponent)") }
                self.updateIcon()
                self.pumpTranscription()
            }
        }
    }

    @objc private func toggleAutoTranscribe() {
        settings.autoTranscribe.toggle()
        appLog("Автоматическая расшифровка \(settings.autoTranscribe ? "включена" : "выключена")")
        if settings.autoTranscribe { pumpTranscription() }
    }

    @objc private func transcribeLast() {
        guard let d = newestRecording() else { return }
        pumpTranscription(force: d)
    }

    @objc private func openLastTranscript() {
        guard let d = newestRecording() else { return }
        let t = d.appendingPathComponent("transcript.md")
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: t.path) ? t : d)
    }

    private func refreshCalendar() {
        guard calendar.connected else { return }
        calendar.refresh { [weak self] in
            guard let self else { return }
            if let e = self.calendar.lastError { appLog("Календарь не обновлен: \(e)") }
            else { appLog("Календарь обновлен (\(self.calendar.names.joined(separator: ", "))), событий: \(self.calendar.index?.count ?? 0)") }
        }
    }

    // Название записи: номер встречи из вкладки браузера + поиск в календаре
    private func resolveTitle(_ s: Session) {
        var trigger = s.trigger
        if !s.isAuto, !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty {
            trigger = "com.google.Chrome"
        }
        let found = browserMeetingTokens(trigger: trigger)
        s.links = found.links
        s.tokens = found.tokens
        if let idx = calendar.index, let m = idx.bestMatch(at: s.started, tokens: found.tokens) {
            let iso = ISO8601DateFormatter()
            if !m.occ.event.summary.isEmpty { s.title = m.occ.event.summary }
            s.titleSource = m.how
            s.calendarInfo = [
                "summary": m.occ.event.summary,
                "start": iso.string(from: m.occ.start),
                "end": iso.string(from: m.occ.end),
                "attendees": m.occ.event.attendees,
            ]
        } else if calendar.index == nil {
            s.titleSource = "по программе, календарь не подключен"
        } else if !found.tokens.isEmpty {
            s.titleSource = "по программе, созвона нет в календаре"
        }
        s.log("Название: \(s.title) (\(s.titleSource))")
        appLog("Название записи: \(s.title) (\(s.titleSource))")
    }

    func applicationWillTerminate(_ n: Notification) {
        // При выходе сохраняем текущую запись синхронно, насколько успеем
        if let s = session {
            let sem = DispatchSemaphore(value: 0)
            s.finish(discard: false, reason: "выход из программы", onMain: false) { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 30)
        }
    }

    // MARK: наблюдение

    private func poll() {
        let now = Date()
        let watched = settings.watchedIDs
        let me = getpid()  // собственную запись за созвон не считаем
        let procs = audioProcesses().filter { $0.pid != me && matches($0.bundleID, watched) }
        let micUsers = procs.filter { $0.input }

        if micUsers.isEmpty {
            if let b = micBusySince { appLog("Микрофон свободен, был занят \(Int(now.timeIntervalSince(b))) с") }
            micBusySince = nil
            if micFreeSince == nil { micFreeSince = now }
            if suppressUntilMicFree { suppressUntilMicFree = false; appLog("Микрофон освобожден, автозапись снова ждет созвон") }
        } else {
            if micBusySince == nil {
                micBusySince = now
                appLog("Микрофон занят: \(micUsers.map { $0.bundleID }.joined(separator: ", "))")
                // Микрофон снова занят, пока идет запись: если во вкладке открылся другой созвон, это новая встреча.
                // Текущую запись сохраняем до момента выхода, новая начнется обычным автостартом.
                if let s = session, s.isAuto, let freeSince = micFreeSince, isOtherCall(s, trigger: micUsers[0].bundleID) {
                    appLog("Во вкладке другой созвон, сохраняю текущую запись")
                    let keep = max(0, s.recorded - now.timeIntervalSince(freeSince) + 3)
                    stopSession(reason: "начался другой созвон", trimTo: s.isPaused ? nil : keep)
                }
            }
            micFreeSince = nil
            lastTrigger = micUsers[0].bundleID
        }

        // Автостарт
        if session == nil, !saving, settings.autoEnabled, !suppressUntilMicFree,
           let since = micBusySince, now.timeIntervalSince(since) >= settings.startDelay {
            // в перехват берем и программы из списка, и все их процессы, которые сейчас со звуком
            let ids = Array(Set(watched + procs.map { $0.bundleID })).sorted()
            startSession(auto: true, trigger: lastTrigger, ids: ids)
        }

        // Автостоп
        if let s = session, s.isAuto {
            // Конец созвона определяем только по микрофону: при выходе со встречи программа его отпускает,
            // а звук браузер держит открытым и после выхода (вкладки, уведомления), по нему конец не поймать.
            // Выключенный в созвоне микрофон не отпускается, запись из-за этого не прервется.
            let micFree = micFreeSince.map { now.timeIntervalSince($0) } ?? 0
            if micFree >= settings.stopDelay {
                // Ожидание после выхода из созвона отрезаем, оставляем 3 с запаса
                let keep = max(0, s.recorded - micFree + 3)
                stopSession(reason: "созвон закончился", trimTo: s.isPaused ? nil : keep)
            }
        }
        updateIcon()
    }

    // Другой созвон: во вкладках браузера есть номер встречи, которого не было на старте записи.
    // Старые вкладки, открытые еще до записи, на это не влияют. Для десктопных программ номеров нет, тогда false.
    private func isOtherCall(_ s: Session, trigger: String) -> Bool {
        let now = browserMeetingTokens(trigger: trigger).tokens
        return now.contains { !s.tokens.contains($0) }
    }

    // MARK: действия

    private func startSession(auto: Bool, trigger: String, ids: [String]?) {
        let bundleIDs = settings.allAudio ? nil : ids
        do {
            let s = try Session(root: meetingsRoot, bundleIDs: bundleIDs, isAuto: auto, trigger: trigger)
            session = s
            appLog("Запись началась (\(auto ? "авто" : "вручную"), \(trigger))")
            resolveTitle(s)
            levelTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak s] _ in
                if let s { s.log(s.levels()) }
            }
        } catch {
            appLog("Не удалось начать запись: \(error)")
        }
        updateIcon()
    }

    private func stopSession(reason: String, discard: Bool = false, trimTo: Double? = nil) {
        guard let s = session else { return }
        levelTimer?.invalidate(); levelTimer = nil
        session = nil
        saving = true
        let tooShort = s.isAuto && (trimTo ?? s.recorded) < settings.minDuration
        if tooShort { appLog("Запись короче \(Int(settings.minDuration)) с, удаляю") }
        s.finish(discard: discard || tooShort, trimTo: trimTo, reason: reason) { [weak self] dir in
            self?.saving = false
            if let dir { self?.lastSaved = dir }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.pumpTranscription() }
            appLog(dir.map { "Сохранено: \($0.lastPathComponent)" } ?? "Запись удалена")
            self?.updateIcon()
        }
        updateIcon()
    }

    @objc private func toggleAuto() {
        settings.autoEnabled.toggle()
        appLog("Автозапись \(settings.autoEnabled ? "включена" : "выключена")")
        updateIcon()
    }

    @objc private func manualStart() {
        // ручную запись берем по всем программам из списка (или весь звук, если так настроено)
        startSession(auto: false, trigger: "вручную", ids: settings.watchedIDs)
    }

    @objc private func manualStop() {
        if session?.isAuto == true { suppressUntilMicFree = true }  // чтобы тут же не началась заново
        stopSession(reason: "остановлено вручную")
    }

    @objc private func togglePause() {
        guard let s = session else { return }
        s.setPaused(!s.isPaused)
        updateIcon()
    }

    @objc private func skipThisCall() {
        suppressUntilMicFree = true
        stopSession(reason: "не записывать этот созвон", discard: true)
    }

    @objc private func openFolder() {
        try? FileManager.default.createDirectory(atPath: meetingsRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: meetingsRoot))
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: appLogPath))
    }

    @objc private func openIndex() {
        Library.rebuildIndex(root: meetingsRoot)
        NSWorkspace.shared.open(URL(fileURLWithPath: (meetingsRoot as NSString).appendingPathComponent("index.md")))
    }

    @objc private func refreshCalendarNow() { refreshCalendar() }

    // Подключить календарь: окно со ссылкой "Секретный адрес в формате iCal"
    @objc private func connectCalendar(_ sender: NSMenuItem) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = sender.tag == 0 ? "Подключить Google Календарь" : "Добавить календарь"
        a.informativeText = """
        В Google Календаре: Настройки -> свой календарь слева -> "Интеграция календаря" -> \
        "Секретный адрес в формате iCal". Скопируй ссылку и вставь сюда.

        Ссылка хранится в связке ключей этого мака. Календарь нужен только для названий записей.
        """
        a.addButton(withTitle: "Подключить")
        a.addButton(withTitle: "Отмена")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        f.placeholderString = "https://calendar.google.com/calendar/ical/.../basic.ics"
        a.accessoryView = f
        a.window.initialFirstResponder = f
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let link = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let svc = CalendarService.keychainServices[min(sender.tag, CalendarService.keychainServices.count - 1)]
        let result: String?
        if let e = CalendarService.check(link) { result = "Не подключен: \(e)" }
        else if !CalendarService.saveURL(link, service: svc) { result = "Не удалось сохранить ссылку в связку ключей" }
        else { result = nil }
        let done = NSAlert()
        done.messageText = result ?? "Календарь подключен"
        done.informativeText = result == nil ? "Названия встреч будут браться из календаря." : "Проверь ссылку и попробуй еще раз."
        done.runModal()
        if result == nil { appLog("Календарь подключен (\(svc))"); refreshCalendar() }
    }

    @objc private func disconnectCalendars() {
        CalendarService.disconnectAll()
        calendar.reset()
        appLog("Календари отключены")
    }

    // Окно с полем ввода для названия
    private func askTitle(_ current: String) -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Название записи"
        a.addButton(withTitle: "Сохранить")
        a.addButton(withTitle: "Отмена")
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        f.stringValue = current
        a.accessoryView = f
        a.window.initialFirstResponder = f
        let ok = a.runModal() == .alertFirstButtonReturn
        let v = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return ok && !v.isEmpty ? v : nil
    }

    // Последняя сохраненная запись: из памяти или самая новая в папке
    private func newestRecording() -> URL? {
        if let d = lastSaved, FileManager.default.fileExists(atPath: d.path) { return d }
        let iso = ISO8601DateFormatter()
        return Library.allRecordings(root: meetingsRoot)
            .max { (iso.date(from: $0.meta["started"] as? String ?? "") ?? .distantPast)
                 < (iso.date(from: $1.meta["started"] as? String ?? "") ?? .distantPast) }?.dir
    }

    @objc private func renameCurrent() {
        guard let s = session, let t = askTitle(s.title) else { return }
        s.title = t
        s.titleSource = "вручную"
        s.log("Название изменено вручную: \(t)")
    }

    @objc private func renameLast() {
        guard let d = newestRecording(), let meta = Library.readMeta(d),
              let t = askTitle(meta["title"] as? String ?? d.lastPathComponent) else { return }
        if let nd = Library.rename(d, to: t, source: "вручную", root: meetingsRoot) {
            lastSaved = nd
            appLog("Переименовано: \(nd.lastPathComponent)")
        } else {
            appLog("Не удалось переименовать \(d.lastPathComponent)")
        }
    }

    @objc private func toggleApp(_ item: NSMenuItem) {
        guard let key = item.representedObject as? String else { return }
        var a = settings.apps
        if a.contains(key) { a.removeAll { $0 == key } } else { a.append(key) }
        settings.apps = a
    }

    @objc private func toggleAllAudio() { settings.allAudio.toggle() }

    @objc private func setStartDelay(_ item: NSMenuItem) { settings.startDelay = Double(item.tag) }

    @objc private func setStopDelay(_ item: NSMenuItem) { settings.stopDelay = Double(item.tag) }

    @objc private func toggleLogin() { LoginItem.set(!LoginItem.enabled) }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: меню и значок

    private func updateIcon() {
        let name: String
        if saving && session == nil { name = "arrow.down.circle" }
        else if session == nil && transcribing != nil { name = "text.bubble" }
        else if let s = session { name = s.isPaused ? "pause.circle" : "circle.fill" }
        else if settings.autoEnabled { name = "mic" }
        else { name = "mic.slash" }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Meetrec")
        img?.isTemplate = true  // одноцветный, как системные значки
        statusItem.button?.image = img
    }

    private func item(_ title: String, _ action: Selector?, key: String = "", on: Bool = false, enabled: Bool = true) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        i.state = on ? .on : .off
        i.isEnabled = enabled
        return i
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false

        // Строка состояния
        let status: String
        if let s = session {
            let t = Int(s.recorded)
            let time = t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                                 : String(format: "%02d:%02d", t / 60, t % 60)
            status = (s.isPaused ? "Пауза, " : "Идет запись, ") + time + (s.isAuto ? " (авто)" : "")
        } else if saving {
            status = "Сохраняю запись..."
        } else if let t = transcribing {
            status = "Расшифровываю: " + String(((Library.readMeta(t)?["title"] as? String) ?? t.lastPathComponent).prefix(40))
        } else if suppressUntilMicFree {
            status = "Этот созвон не записывается"
        } else {
            status = settings.autoEnabled ? "Жду созвон" : "Автозапись выключена"
        }
        menu.addItem(item(status, nil, enabled: false))
        menu.addItem(.separator())

        if let s = session {
            menu.addItem(item(String(s.title.prefix(50)), nil, enabled: false))
            menu.addItem(.separator())
            menu.addItem(item(s.isPaused ? "Продолжить" : "Пауза", #selector(togglePause)))
            menu.addItem(item("Остановить и сохранить", #selector(manualStop)))
            menu.addItem(item("Остановить и удалить", #selector(skipThisCall)))
            menu.addItem(item("Назвать запись...", #selector(renameCurrent)))
        } else {
            menu.addItem(item("Начать запись сейчас", #selector(manualStart), enabled: !saving))
            if !saving, let last = newestRecording() {
                let name = (Library.readMeta(last)?["title"] as? String) ?? last.lastPathComponent
                menu.addItem(item("Переименовать последнюю: \(name.prefix(40))...", #selector(renameLast)))
                if FileManager.default.fileExists(atPath: last.appendingPathComponent("transcript.md").path) {
                    menu.addItem(item("Открыть расшифровку последней", #selector(openLastTranscript)))
                } else {
                    menu.addItem(item("Расшифровать последнюю", #selector(transcribeLast), enabled: transcribing == nil))
                }
            }
        }
        menu.addItem(.separator())
        menu.addItem(item("Автозапись созвонов", #selector(toggleAuto), on: settings.autoEnabled))
        menu.addItem(item("Расшифровывать после записи", #selector(toggleAutoTranscribe), on: settings.autoTranscribe))
        menu.addItem(item("Открыть папку записей", #selector(openFolder)))
        menu.addItem(item("Открыть список записей", #selector(openIndex)))

        // Настройки
        let settingsMenu = NSMenu()
        settingsMenu.autoenablesItems = false
        settingsMenu.addItem(item("Программы созвона:", nil, enabled: false))
        for p in presets {
            let i = item("    " + p.title, #selector(toggleApp(_:)), on: settings.apps.contains(p.key))
            i.representedObject = p.key
            settingsMenu.addItem(i)
        }
        settingsMenu.addItem(item("Писать весь звук мака, а не только созвон", #selector(toggleAllAudio), on: settings.allAudio))
        settingsMenu.addItem(.separator())
        settingsMenu.addItem(item("Начинать запись через:", nil, enabled: false))
        for sec in [5, 10, 30] {
            let i = item("    \(sec) с после начала созвона", #selector(setStartDelay(_:)), on: Int(settings.startDelay) == sec)
            i.tag = sec
            settingsMenu.addItem(i)
        }
        settingsMenu.addItem(item("Останавливать через:", nil, enabled: false))
        for sec in [15, 30, 60] {
            let title = sec < 60 ? "\(sec) с" : "\(sec / 60) мин"
            let i = item("    " + title + " после конца созвона", #selector(setStopDelay(_:)), on: Int(settings.stopDelay) == sec)
            i.tag = sec
            settingsMenu.addItem(i)
        }
        settingsMenu.addItem(.separator())
        if !Transcriber.available {
            settingsMenu.addItem(item("Расшифровка не установлена: запусти install.sh", nil, enabled: false))
            settingsMenu.addItem(.separator())
        }
        if calendar.connected {
            let tf = Library.fmt("HH:mm")
            var line = "Календарь: " + (calendar.lastUpdate.map { "обновлен в \(tf.string(from: $0))" } ?? "еще не загружен")
            if calendar.names.count > 1 { line += ", календарей: \(calendar.names.count)" }
            if let e = calendar.lastError { line += ", ошибка: \(e.prefix(40))" }
            settingsMenu.addItem(item(line, nil, enabled: false))
            if let idx = calendar.index {
                let start = Library.startOfDay(Date())
                let n = idx.occurrences(from: start, to: start.addingTimeInterval(86400)).count
                settingsMenu.addItem(item("    встреч сегодня: \(n)", nil, enabled: false))
            }
            settingsMenu.addItem(item("Обновить календарь", #selector(refreshCalendarNow)))
            let n = CalendarService.configured().count
            if n < CalendarService.keychainServices.count {
                let add = item("Добавить еще календарь...", #selector(connectCalendar(_:)))
                add.tag = n
                settingsMenu.addItem(add)
            }
            settingsMenu.addItem(item("Отключить календари", #selector(disconnectCalendars)))
        } else {
            let c = item("Подключить Google Календарь...", #selector(connectCalendar(_:)))
            c.tag = 0
            settingsMenu.addItem(c)
        }
        settingsMenu.addItem(.separator())
        settingsMenu.addItem(item("Запускать при входе в систему", #selector(toggleLogin), on: LoginItem.enabled))
        settingsMenu.addItem(item("Открыть журнал", #selector(openLog)))
        let settingsItem = item("Настройки", nil)
        settingsItem.submenu = settingsMenu
        menu.addItem(settingsItem)

        menu.addItem(.separator())
        menu.addItem(item("Выйти из Meetrec", #selector(quit), key: "q"))
    }
}

// MARK: - Командный режим

func cmdList() {
    print("Устройство ввода: \(deviceName(defaultDevice(input: true)))")
    print("Устройство вывода: \(deviceName(defaultDevice(input: false)))")
    print("")
    print("Программы, подключенные к звуку (мик = держит микрофон, звук = играет звук):")
    let procs = audioProcesses().sorted { ($0.input ? 0 : 1, $0.output ? 0 : 1) < ($1.input ? 0 : 1, $1.output ? 0 : 1) }
    for p in procs {
        let flags = (p.input ? "мик " : "    ") + (p.output ? "звук" : "    ")
        let bid = p.bundleID.isEmpty ? "-" : p.bundleID
        print(String(format: "  %@  %6d  %@  (%@)", flags, p.pid, bid, p.name))
    }
}

func option(_ args: [String], _ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

// Глобальные ссылки, чтобы источники сигналов и таймеры не освободились
var keepAlive: [AnyObject] = []

func cmdRecord(_ args: [String]) {
    var bundleIDs: [String]? = nil
    if let apps = option(args, "--apps"), apps != "all" {
        bundleIDs = expandApps(apps.split(separator: ",").map(String.init))
    }
    let seconds = option(args, "--seconds").flatMap(Double.init)
    let root = option(args, "--out") ?? meetingsRoot

    let s: Session
    do { s = try Session(root: root, bundleIDs: bundleIDs, isAuto: false, trigger: "командная строка") }
    catch { print("Не удалось начать запись: \(error)"); exit(1) }
    try? String(getpid()).write(toFile: pidFile, atomically: true, encoding: .utf8)
    s.log("Запись идет. Остановить: meetrec stop или Ctrl+C")

    let ticker = DispatchSource.makeTimerSource(queue: .main)
    ticker.schedule(deadline: .now() + 5, repeating: 5)
    ticker.setEventHandler { s.log(s.levels()) }
    ticker.resume()
    keepAlive.append(ticker)

    var finished = false
    func finish() {
        if finished { return }
        finished = true
        ticker.cancel()
        s.finish(discard: false, reason: "команда stop") { _ in
            try? FileManager.default.removeItem(atPath: pidFile)
            exit(0)
        }
    }
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { finish() }
        src.resume()
        keepAlive.append(src)
    }
    if let sec = seconds { DispatchQueue.main.asyncAfter(deadline: .now() + sec) { finish() } }
    keepAlive.append(s)
    dispatchMain()
}

func cmdStop() {
    guard let s = try? String(contentsOfFile: pidFile, encoding: .utf8),
          let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)) else {
        print("Запись из командной строки не идет")
        return
    }
    if kill(pid, SIGINT) == 0 { print("Останавливаю запись (pid \(pid))") }
    else { print("Процесс \(pid) не найден, убираю метку"); try? FileManager.default.removeItem(atPath: pidFile) }
}

// Проверка календаря: встречи дня и поиск встречи на заданное время
func cmdCalendar(_ args: [String]) {
    let cal = CalendarService()
    cal.loadCache()
    cal.refreshSync()
    if let e = cal.lastError { print("Свежий календарь не загружен (\(e)), беру кеш") }
    guard let idx = cal.index else { print("Календаря нет"); return }
    print("Календари: \(cal.names.joined(separator: ", ")), событий: \(idx.count)")
    let dayF = Library.fmt("yyyy-MM-dd"), atF = Library.fmt("yyyy-MM-dd HH:mm"), tf = Library.fmt("HH:mm")
    let day = args.first.flatMap { dayF.date(from: $0) } ?? Library.startOfDay(Date())
    print("Встречи \(dayF.string(from: day)):")
    for o in idx.occurrences(from: day, to: day.addingTimeInterval(86400 - 1)) {
        let link = o.event.hasConferenceLink ? "ссылка" : "без ссылки"
        let src = o.event.source == 0 ? "" : ", из \(o.event.calName)"
        print("  \(tf.string(from: o.start))-\(tf.string(from: o.end))  \(o.event.summary)  [\(link), участников: \(o.event.attendees.count)\(src)]")
    }
    if let at = option(args, "--at").flatMap({ atF.date(from: $0) }) {
        let tokens = option(args, "--link").map { meetingTokens($0) } ?? []
        if let m = idx.bestMatch(at: at, tokens: tokens) { print("Запись в \(atF.string(from: at)) -> \(m.occ.event.summary) (\(m.how))") }
        else { print("Запись в \(atF.string(from: at)) -> встреча не найдена") }
    }
}

// Расшифровать папку записи
func cmdTranscribe(_ args: [String]) {
    guard let path = args.first else { print("Укажи папку записи"); return }
    let dir = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    let t0 = Date()
    if let e = Transcriber.transcribe(dir: dir, root: meetingsRoot) { print("Не удалось: \(e)"); exit(1) }
    let echo = Library.readMeta(dir)?["transcriptEchoDropped"] as? Int ?? 0
    print("Готово за \(Int(Date().timeIntervalSince(t0))) с: \(dir.appendingPathComponent("transcript.md").path)")
    if echo > 0 { print("Убрано фраз-эха из микрофона: \(echo)") }
}

// Импорт готовой записи (например, из Загрузок) и расшифровка
func cmdImport(_ args: [String]) {
    let files = args.filter { !$0.hasPrefix("--") && $0 != option(args, "--title") }
    guard !files.isEmpty else { print("Укажи файл"); return }
    let cal = CalendarService()
    cal.loadCache()
    if cal.connected { cal.refreshSync() }
    for f in files {
        let url = URL(fileURLWithPath: (f as NSString).expandingTildeInPath)
        let (dir, info) = Importer.importFile(url, title: option(args, "--title"), calendar: cal, root: meetingsRoot)
        guard let dir else { print("\(url.lastPathComponent): \(info)"); continue }
        print("\(url.lastPathComponent) -> \(dir.lastPathComponent)  [\(info)]")
        if !args.contains("--no-transcribe") {
            let t0 = Date()
            if let e = Transcriber.transcribe(dir: dir, root: meetingsRoot) { print("  расшифровка не удалась: \(e)") }
            else { print("  расшифровано за \(Int(Date().timeIntervalSince(t0))) с") }
        }
    }
}

// Перенос старых записей из корня ~/Meetings в папки по годам и месяцам
func cmdMigrate() {
    let cal = CalendarService()
    cal.loadCache()
    if cal.connected { cal.refreshSync() }
    let fm = FileManager.default
    let iso = ISO8601DateFormatter()
    for item in ((try? fm.contentsOfDirectory(atPath: meetingsRoot)) ?? []).sorted()
    where item.range(of: #"^\d{4}-\d{2}-\d{2} \d{2}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
        let dir = URL(fileURLWithPath: meetingsRoot).appendingPathComponent(item)
        guard var meta = Library.readMeta(dir), let s = meta["started"] as? String, let started = iso.date(from: s) else {
            print("Пропускаю \(item): нет meta.json"); continue
        }
        var title = Library.fallbackTitle(trigger: meta["trigger"] as? String ?? "")
        var source = "по программе"
        if let m = cal.index?.bestMatch(at: started, tokens: []) { title = m.occ.event.summary; source = m.how }
        if meta["recordedSec"] == nil, let d = meta["durationSec"] { meta["recordedSec"] = d }
        meta["title"] = title
        meta["titleSource"] = source
        Library.writeMeta(dir, meta)
        let dest = Library.folderURL(root: meetingsRoot, started: started, title: title)
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: dir, to: dest)
            print("\(item) -> \(dest.path.replacingOccurrences(of: meetingsRoot + "/", with: ""))")
        } catch { print("Не удалось перенести \(item): \(error)") }
    }
    for line in Library.normalizeAll(root: meetingsRoot) { print(line) }
    print("Часовой пояс имен: \(Library.timeZone.identifier)")
    print("Список записей: \(meetingsRoot)/index.md")
}

func help() {
    print("""
    meetrec - тихая запись созвонов в две дорожки

      без аргументов                       значок в строке меню с автозаписью
      meetrec list                         какие программы сейчас работают со звуком
      meetrec record [--apps СПИСОК] [--seconds N] [--out ПАПКА]
                                           ручная запись; --apps all (по умолчанию) или через запятую:
                                           \(presets.map { $0.key }.joined(separator: ", ")) или bundle ID
      meetrec stop                         остановить ручную запись
      meetrec calendar [ГГГГ-ММ-ДД] [--at "ГГГГ-ММ-ДД ЧЧ:ММ"] [--link ССЫЛКА]
                                           встречи дня из календаря и проверка поиска встречи
      meetrec migrate                      разложить старые записи по годам и месяцам
      meetrec transcribe ПАПКА             расшифровать запись
      meetrec import ФАЙЛ... [--title Т] [--no-transcribe]
                                           завести готовую запись (например, из Телемоста) и расшифровать
    """)
}

// MARK: - Точка входа

let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn") }
switch args.first ?? "" {
case "": // режим значка
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = MenuApp()
    app.delegate = delegate
    // Если программу закрывают сигналом (pkill, пересборка), выходим штатно и сохраняем запись
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { NSApp.terminate(nil) }
        src.resume()
        keepAlive.append(src)
    }
    app.run()
case "list": cmdList()
case "record": cmdRecord(Array(args.dropFirst()))
case "stop": cmdStop()
case "calendar": cmdCalendar(Array(args.dropFirst()))
case "migrate": cmdMigrate()
case "transcribe": cmdTranscribe(Array(args.dropFirst()))
case "import": cmdImport(Array(args.dropFirst()))
default: help()
}

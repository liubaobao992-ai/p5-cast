import AVFoundation
import QuartzCore

struct RadioCaption: Equatable {
    let role: String
    let text: String
    let expires: Double

    init?(_ cue: [String: Any], now: Double) {
        guard cue["source_kind"] as? String == "police",
              let translation = cue["translated_text"] as? String,
              let deadline = cue["valid_until_us"] as? Double else { return nil }
        text = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        expires = deadline / 1_000_000
        guard !text.isEmpty, expires > now else { return nil }
        switch cue["speaker_role"] as? String {
        case "dispatcher", "dispatch", "central_dispatch": role = "调度中心"
        case "officer": role = "警员"
        case "air_dispatch": role = "空中支援"
        case "military": role = "军方"
        case "air_unit": role = "空中单位"
        default: role = "警频"
        }
    }
}

/// One process and one audio-only session per activation. Closing this session
/// never renegotiates the video format or changes the monitor's volume.
final class PoliceRadio: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    enum Event {
        case listening(String)
        case silent
        case captions([RadioCaption])
        case failed(String)
    }

    private static let control = DispatchQueue(label: "p5cast.radio.control", qos: .userInitiated)
    private let samples = DispatchQueue(label: "p5cast.radio.samples", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let process = Process()
    private let input = Pipe()
    private var observers = [NSObjectProtocol]()
    private var stopped = false // control queue
    private var lastSample = 0.0
    private var quietFrames = 0 // samples queue only
    private var checkedSignal = false
    private let sampleLock = NSLock()
    private let notify: (PoliceRadio, Event) -> Void

    init(notify: @escaping (PoliceRadio, Event) -> Void) {
        self.notify = notify
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { [weak self] in
            if let self { self.notify(self, event) }
        }
    }

    func start(videoName: String, audioID: String?) {
        Self.control.async { [self] in
            let devices = CaptureSource.audioDevices
            let matches = devices.filter { device in
                if let audioID { return device.uniqueID == audioID }
                return device.localizedName == videoName
            }
            guard matches.count == 1, let device = matches.first else {
                emit(.failed("未找到对应音频，请在「采集卡 → 声音监听」选择游戏音频"))
                return
            }
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let root = support.appendingPathComponent("P5 Cast/PoliceRadio", isDirectory: true)
            let python = root.appendingPathComponent("runtime/bin/python3")
            let manifest = root.appendingPathComponent("resources.json")
            guard FileManager.default.isExecutableFile(atPath: python.path),
                  FileManager.default.isReadableFile(atPath: manifest.path) else {
                emit(.failed("未找到警频字幕库，请检查 P5 Cast 的 PoliceRadio 目录"))
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Self.control.async { [weak self] in
                    guard let self, !self.stopped else { return }
                    guard granted else {
                        self.emit(.failed("请在「系统设置 → 隐私与安全性 → 麦克风」允许 P5 Cast 读取采集卡音频"))
                        return
                    }
                    self.launch(python: python, manifest: manifest, device: device)
                }
            }
        }
    }

    private func launch(python: URL, manifest: URL, device: AVCaptureDevice) {
        let replies = Pipe()
        process.executableURL = python
        process.arguments = ["-IBu", "-m", "gamesub", "--resources", manifest.path,
                             "--language", "zh-Hans", "veyra-worker"]
        process.currentDirectoryURL = manifest.deletingLastPathComponent()
        process.environment = ["GAMESUB_OBS_PORT": "0", "GAMESUB_GROUPED_COMPAT": "1",
                               "OPENBLAS_NUM_THREADS": "1", "VECLIB_MAXIMUM_THREADS": "1"]
        process.standardInput = input
        process.standardOutput = replies
        process.standardError = FileHandle.standardError
        do {
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw VideoError("无法建立警频音频管道")
            }
            try process.run()
            let config = Data(#"{"protocol":2,"sample_rate":48000,"channels":2,"channel_mask":3,"sample_format":"f32le"}"#.utf8)
            try write(kind: 1, time: 0, payload: config)
        } catch {
            emit(.failed("警频识别启动失败，请检查 PoliceRadio 运行环境"))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            read(replies.fileHandleForReading, device: device)
        }
        Self.control.asyncAfter(deadline: .now() + 45) { [weak self] in
            guard let self, !self.stopped, !self.session.isRunning else { return }
            self.emit(.failed("警频库加载超时，请重新开启字幕"))
        }
    }

    private func read(_ handle: FileHandle, device: AVCaptureDevice) {
        var pending = Data()
        var ready = false
        while true {
            let data = autoreleasepool { handle.availableData }
            guard !data.isEmpty else { break }
            pending.append(data)
            while let end = pending.firstIndex(of: 10) {
                let line = pending[..<end]
                pending.removeSubrange(...end)
                // Credits arrive for every PCM block. The OS pipe and the
                // serial capture delegate already provide backpressure.
                if line.starts(with: #"{"event":"credit","#.utf8) { continue }
                let json = autoreleasepool { try? JSONSerialization.jsonObject(with: line) }
                guard let message = json as? [String: Any] else { continue }
                switch message["event"] as? String {
                case "resource_status" where !ready && message["loaded"] as? Int == 1:
                    ready = true
                    Self.control.async { [self] in beginAudio(device) }
                case "caption":
                    let cues = message["channels"] as? [[String: Any]] ?? []
                    let now = CACurrentMediaTime()
                    emit(.captions(cues.prefix(3).compactMap { RadioCaption($0, now: now) }))
                case "resource_error", "error":
                    emit(.failed("警频库读取失败，请检查 PoliceRadio 资源文件"))
                    return
                default: break
                }
            }
            if pending.count > 1_048_576 { break }
        }
        emit(.failed("警频识别已中断，请重新开启字幕"))
    }

    private func beginAudio(_ device: AVCaptureDevice) {
        guard !stopped else { return }
        guard let source = try? AVCaptureDeviceInput(device: device), session.canAddInput(source) else {
            emit(.failed("无法读取 \(device.localizedName) 的音频"))
            return
        }
        session.addInput(source)
        guard session.canAddOutput(output) else {
            emit(.failed("无法连接采集卡音频输出"))
            return
        }
        session.addOutput(output)
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        output.setSampleBufferDelegate(self, queue: samples)
        let center = NotificationCenter.default
        for (name, object) in [(AVCaptureSession.runtimeErrorNotification, session as AnyObject),
                               (AVCaptureDevice.wasDisconnectedNotification, device as AnyObject)] {
            observers.append(center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                self?.emit(.failed("警频音频中断，请检查采集卡后重新开启字幕"))
            })
        }
        session.startRunning()
        monitorInput()
    }

    private func monitorInput() {
        Self.control.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !self.stopped else { return }
            if CACurrentMediaTime() - self.sampleLock.withLock({ self.lastSample }) > 4 {
                self.emit(.failed("没有收到警频音频，请检查采集卡音频输入"))
            } else {
                self.monitorInput()
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let format = sample.formatDescription?.audioStreamBasicDescription,
              format.mSampleRate == 48_000, format.mChannelsPerFrame == 2, format.mBytesPerFrame == 8,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let buffer = sample.dataBuffer, sample.numSamples > 0,
              buffer.dataLength == sample.numSamples * 8 else {
            emit(.failed("警频识别需要 48 kHz 双声道浮点音频"))
            return
        }
        let now = CACurrentMediaTime()
        let first = sampleLock.withLock {
            let first = lastSample == 0
            lastSample = now
            return first
        }
        if first {
            let source = connection.inputPorts.first?.input as? AVCaptureDeviceInput
            emit(.listening(source?.device.localizedName ?? "采集卡"))
        }
        let stamp = session.synchronizationClock?.convertTime(sample.presentationTimeStamp, to: CMClockGetHostTimeClock()).seconds
        let start = stamp.flatMap { $0.isFinite ? $0 : nil } ?? (now - Double(sample.numSamples) / 48_000)
        do {
            let data = try buffer.dataBytes()
            // Below the library's -65 dBFS silence threshold, the VS009M1
            // still delivers noise peaks near -76 dBFS. Keep speech tails.
            // A timestamp gap resets the upstream matcher on the next sound.
            let silent = data.withUnsafeBytes { bytes in
                bytes.bindMemory(to: Float.self).allSatisfy { abs($0) < 0.0005 }
            }
            quietFrames = silent ? quietFrames + sample.numSamples : 0
            if !checkedSignal {
                if quietFrames >= 6 * 48_000 { emit(.silent) }
                checkedSignal = !silent || quietFrames >= 6 * 48_000
            }
            if quietFrames > 3 * 48_000 { return }
            for offset in stride(from: 0, to: data.count, by: 16_384) {
                let pcm = data[offset..<min(offset + 16_384, data.count)]
                try write(kind: 3, time: start + Double(offset / 8) / 48_000, payload: pcm)
            }
        } catch {
            emit(.failed("警频音频传输中断，请重新开启字幕"))
        }
    }

    // GameSub VASR v2. The worker uses Python time.monotonic (mach_absolute_time).
    // Write only from the dedicated audio delegate queue after configuration.
    private func write(kind: UInt32, time: Double, payload: Data) throws {
        var packet = Data(capacity: 32 + payload.count)
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { packet.append(contentsOf: $0) }
        }
        append(UInt32(0x52534156))
        append(kind)
        append(UInt64(1)) // A new worker is created for each capture epoch.
        append(Int64(time * 1_000_000))
        append(UInt32(payload.count))
        append(UInt32(0))
        packet.append(payload)
        try input.fileHandleForWriting.write(contentsOf: packet)
    }

    func stop() {
        Self.control.async { [self] in
            stopped = true
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            if process.isRunning { process.terminate() }
            output.setSampleBufferDelegate(nil, queue: nil)
            if session.isRunning { session.stopRunning() }
            samples.async { [input] in try? input.fileHandleForWriting.close() }
        }
    }
}


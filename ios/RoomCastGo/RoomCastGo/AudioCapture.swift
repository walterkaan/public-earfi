import AVFoundation
import AudioToolbox
import Foundation
import QuartzCore
import os

/// One render-callback slice. Filled on the realtime thread, read on the capture queue.
private struct CaptureStamp {
    var entered: UInt64 = 0
    var spent: UInt64 = 0
    var sinceReturn: UInt64 = 0
    var host: UInt64 = 0
    var sample: Double = 0
    var frames: Int = 0
}

/// os_unfair_lock for the render thread. NSLock can park that thread behind the encoder.
private final class UnfairLock {
    private var unfair = os_unfair_lock()

    func lock() { os_unfair_lock_lock(&unfair) }
    func unlock() { os_unfair_lock_unlock(&unfair) }
}

/// Microphone to 20 ms Opus packets. The system picks the input: built-in mic,
/// wired headset, USB-C, or a Bluetooth headset in call mode.
final class AudioCapture {
    var onPacket: ((Data) -> Void)?
    var onLevel: ((Float) -> Void)?
    /// True while the incoming audio is hitting the ceiling (held ~1 s).
    var onClip: ((Bool) -> Void)?
    private var clipUntil = Date.distantPast
    private var clipShown = false
    var onInput: ((String) -> Void)?
    /// Hardware channel label, then the channel count the port reports.
    var onHardware: ((String, Int) -> Void)?
    var onInterrupted: ((Bool) -> Void)?
    var onUSB: ((Bool) -> Void)?
    var onInputGain: ((Bool) -> Void)?
    var onProfile: ((String) -> Void)?
    var onCaptureFailure: ((String) -> Void)?

    static var routeIsUSB: Bool {
        let session = AVAudioSession.sharedInstance()
        if let port = session.currentRoute.inputs.first, isLine(port) { return true }
        return session.availableInputs?.contains(where: isLine) ?? false
    }

    /// Line-level USB and RCA cards, not the built-in mic. These must not
    /// run through voice processing or a full-scale input gain.
    static func isLine(_ port: AVAudioSessionPortDescription) -> Bool {
        if port.portType == .usbAudio || port.portType == .lineIn { return true }
        let name = port.portName.lowercased()
        return name.contains("usb") || name.contains("rca") || name.contains("line in") || name.contains("line-in")
    }

    private let log = Logger(subsystem: "channel.roomcast.go", category: "audio")
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var encoder: OpusEncoderBox?
    private var pending: [Float] = []
    private var frame = [Float](repeating: 0, count: OpusEncoderBox.frameSamples * 2)
    private var channels = 1
    /// Channels handed to Opus. 2 when stereo widen is turning a mono music input into a stereo packet.
    private var encodeChannels = 1
    /// Main thread. Preference, including while USB is unplugged.
    private var musicPreferred = false
    /// Main thread. Music is on only for a USB input.
    private var musicActive = false
    /// Main thread. Applied only for mono music. Default on.
    private var stereoWiden = true
    private var widener = StereoWidener()
    private var wide = [Float](repeating: 0, count: OpusEncoderBox.frameSamples * 2)
    private var routeMonitor: NSObjectProtocol?
    private var lastLevelAt = Date.distantPast
    private var running = false
    /// Idle level meter. Never set together with `running`.
    private var previewing = false
    private var previewTap = false
    private var observers: [NSObjectProtocol] = []
    private let mixLock = NSLock()
    private var gain: Float = 1
    /// Line trim applied before Volume boost when the hardware gain isn't settable.
    private var inputTrim: Float = 0.5
    private var hardwareGainSettable = false
    private var clipHotSince: Date?
    private var sendSilence = false
    private var useLeveler = false
    private var musicMix = false
    /// Main thread only. True after voice-processing AGC was turned off.
    private var hardwareLeveler = false
    /// Main thread only. Voice processing is on for the built-in mic.
    private var voiceProcessing = false
    /// Silence for the voice-processing output bus. Nil unless that bus is on.
    private var silenceNode: AVAudioSourceNode?
    private var levelerGain: Float = 1
    private var levelerWasOn = false
    /// Every session and engine mutation. Never the main thread, and never the
    /// realtime render thread. Capture slices are copied there and encoded here.
    private static let queueKey = DispatchSpecificKey<UInt8>()
    private let audioQueue: DispatchQueue = {
        let queue = DispatchQueue(label: "channel.roomcast.go.audio", qos: .userInteractive)
        queue.setSpecific(key: AudioCapture.queueKey, value: 1)
        return queue
    }()
    /// Encode, convert, and the drift measurement. Separate from `audioQueue`
    /// so a route rebuild can wait for the in-flight slice without deadlocking.
    private let captureQueue = DispatchQueue(label: "channel.roomcast.go.capture", qos: .userInteractive)
    private var pendingRebuild: DispatchWorkItem?
    private var rebuilding = false
    private var rebuildAgain = false
    private var suppressRoute = false
    private var failedRebuilds = 0
    private var mismatchPosted = false
    private var rebuildForce = false
    private var clearInterruption = false
    private var pullScratch: AVAudioPCMBuffer?
    private var convertOut: AVAudioPCMBuffer?
    /// Render-callback capture. The installTap path coalesces a 20 ms IO cycle into 100 ms.
    private var sinkNode: AVAudioSinkNode?
    private var captureSlots: [AVAudioPCMBuffer] = []
    private var slotStamps: [CaptureStamp] = []
    private var slotWrite = 0
    private var slotRead = 0
    private var slotFilled = 0
    private var slotOverruns = 0
    private let slotLock = UnfairLock()
    private var captureWake = DispatchSemaphore(value: 0)
    private var captureQuiesced = DispatchSemaphore(value: 0)
    private var captureWorkerOn = false
    /// `CACurrentMediaTime` of the last render callback. The lock screen can
    /// leave `AVAudioEngine.isRunning` true while the sink is no longer pulled.
    private var lastCallbackAt = 0.0
    private var silenceWatch: DispatchSourceTimer?
    private var legacyTap = false
    private var captureIsSink = false
    #if DEBUG
    /// Realtime thread only. mach time when the previous callback returned.
    private var lastCallbackReturn: UInt64 = 0
    private var clockHave = false
    private var clockOrigin: UInt64 = 0
    private var clockFrames = 0
    private var clockHostOrigin: UInt64 = 0
    private var clockSampleOrigin = 0.0
    private var clockLast: UInt64 = 0
    private var clockPpm = 0.0
    private var clockHostPpm = 0.0
    private var clockLateMs = 0.0
    private var clockCostUs = 0.0
    private var timebase = mach_timebase_info_data_t(numer: 0, denom: 0)
    #endif
    private let paceQueue = DispatchQueue(label: "channel.roomcast.go.pace")
    private let paceLock = NSLock()
    private var outbound: [Data] = []
    private var sendScheduled = false
    private var paceStopped = false
    private var framesIn = 0
    private var framesOut = 0
    private var framesQueued = 0
    private var framesDiscarded = 0
    private var packetsSent = 0
    private var packetsDropped = 0
    private var lastReport = Date.distantPast
    #if DEBUG
    /// Latest two-second capture summary. Debug builds only.
    var onCaptureDebug: ((String) -> Void)?
    private var dbgCallbacks = 0
    private var dbgInFrames = 0
    private var dbgMinFrames = 0
    private var dbgMaxFrames = 0
    private var dbgOpus = 0
    private var dbgMaxQueue = 0
    private var dbgHaveStamp = false
    private var dbgLastMach: UInt64 = 0
    private var dbgLastHost: UInt64 = 0
    private var dbgWall = 0.0
    private var dbgHostWall = 0.0
    private var dbgHostSpans = 0
    private var dbgCostSum = 0.0
    private var dbgIdleSum = 0.0
    private var dbgIdleSpans = 0
    private var dbgLateSum = 0.0
    private var dbgLateSpans = 0
    private var dbgLastSample = 0.0
    private var dbgSampleSum = 0.0
    private var dbgSampleSpans = 0
    private var dbgDiscardBase = 0
    private var dbgSessionHz = 0.0
    private var dbgIO = 0.0
    private var dbgNodeInHz = 0.0
    private var dbgNodeOutHz = 0.0
    private var dbgTapHz = 0.0
    private var dbgConvInHz = 0.0
    private var dbgConvOutHz = 0.0
    private var dbgPath = "tap"
    #endif

    /// Lists inputs and prefers a USB or other external port over the built-in mic.
    /// Safe to call before Start. Does not start the audio engine.
    /// When microphone permission is already granted, the session is activated
    /// so `currentRoute` and `availableInputs` include a USB interface that was
    /// plugged in before launch. Session changes run on `audioQueue`.
    func startMonitoringRoutes() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.prepareRouteForReading()
            self.reportInput()
            guard self.routeMonitor == nil else { return }
            self.routeMonitor = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: AVAudioSession.sharedInstance(),
                queue: nil
            ) { [weak self] note in
                self?.ingestRouteChange(note)
            }
        }
    }

    /// Level meter for the current input. Requires microphone permission already
    /// granted: starting the input node is what would otherwise show the system prompt.
    /// No-op while a broadcast is running.
    func startPreview() {
        audioQueue.async { [weak self] in
            self?.startPreviewOnQueue()
        }
    }

    /// Stops the idle meter and releases the session so the orange mic dot goes away.
    func stopPreview() {
        audioQueue.async { [weak self] in
            self?.stopPreviewOnQueue(deactivate: true)
        }
    }

    func refreshRoute() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            if !self.running {
                self.prepareRouteForReading()
            }
            self.reportInput()
        }
    }

    func setStereoWiden(_ on: Bool) {
        audioQueue.async { [weak self] in
            guard let self, self.stereoWiden != on else { return }
            self.stereoWiden = on
            guard self.running else { return }
            self.enqueueRebuild(force: true)
        }
    }

    /// Music is remembered, and applied only while the input is USB.
    /// A change while running rebuilds capture on the audio queue. The WebRTC sessions stay up.
    func setMusicPreferred(_ preferred: Bool) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.musicPreferred = preferred
            let active = preferred && Self.routeIsUSB
            let changed = active != self.musicActive
            self.musicActive = active
            if changed, self.running {
                self.enqueueRebuild(force: true)
            }
        }
    }

    /// Line level, 0...1. When the route can set `inputGain`, that is used.
    /// Otherwise the value attenuates the samples before Volume boost.
    func setInputLevel(_ value: Float) {
        let trimmed = min(1, max(0, value))
        audioQueue.async { [weak self] in
            guard let self else { return }
            let session = AVAudioSession.sharedInstance()
            let settable = session.isInputGainSettable && Self.routeIsUSB
            self.mixLock.lock()
            self.inputTrim = trimmed
            self.hardwareGainSettable = settable
            self.mixLock.unlock()
            if settable {
                try? session.setInputGain(trimmed)
            }
            DispatchQueue.main.async { [weak self] in self?.onInputGain?(settable) }
        }
    }

    /// Volume boost and mute. Line inputs are not levelled: unity is 0 dB.
    /// Call from the main thread; the values are read on the capture queue.
    func setMix(gain: Float, muted: Bool) {
        let clamped: Float = musicActive ? min(2, max(0, gain)) : min(3, max(0.5, gain))
        let wantLeveler = !musicActive && voiceProcessing && clamped > 1.001
        if wantLeveler != hardwareLeveler {
            if wantLeveler {
                hardwareLeveler = setHardwareAGC(false)
            } else {
                _ = setHardwareAGC(true)
                hardwareLeveler = false
            }
        }
        mixLock.lock()
        self.gain = clamped
        self.sendSilence = muted
        self.useLeveler = hardwareLeveler && wantLeveler
        self.musicMix = musicActive
        mixLock.unlock()
    }

    func start() throws {
        try runOnAudioQueue {
            try self.startOnQueue()
        }
    }

    private func startOnQueue() throws {
        if running { return }
        if isPreviewing() {
            stopPreviewOnQueue(deactivate: false)
        }
        do {
            // Voice keeps `.default` plus voice processing on the built-in mic.
            // Music uses `.measurement` so USB audio is not gained or denoised.
            // The session is active before the audio unit starts.
            try configureSession()
            observeSession()
            try installTap()
            do {
                try startEngine()
            } catch {
                guard captureIsSink else { throw error }
                #if DEBUG
                log.error("sink capture did not start, using the tap: \(error.localizedDescription, privacy: .public)")
                #endif
                removeLiveCapture()
                try installLegacyTap()
                startCaptureWorker()
                try startEngine()
            }
            reapplyBoost()
            mixLock.lock()
            running = true
            mixLock.unlock()
            paceLock.lock()
            paceStopped = false
            paceLock.unlock()
            reportInput()
            noteEngineStarted()
            startSilenceWatch()
            #if DEBUG
            log.info("capture started")
            #endif
        } catch {
            tearDownOnQueue()
            throw error
        }
    }

    /// One retry covers the voice-processing unit stopping itself when its
    /// format changes during the first start. Give up if it still will not run.
    private func startEngine() throws {
        do {
            try engine.start()
            if engine.isRunning { return }
        } catch {
            try installTap()
            try engine.start()
            if engine.isRunning { return }
            throw error
        }
        try installTap()
        try engine.start()
        if !engine.isRunning {
            throw CaptureError(message: "The microphone did not start. Tap Start again.")
        }
    }

    func stop() {
        audioQueue.sync { [weak self] in
            guard let self else { return }
            guard self.running || self.encoder != nil else { return }
            self.tearDownOnQueue()
            #if DEBUG
            self.log.info("capture stopped")
            #endif
        }
    }

    private func tearDownOnQueue() {
        stopSilenceWatch()
        pendingRebuild?.cancel()
        pendingRebuild = nil
        rebuildAgain = false
        mixLock.lock()
        running = false
        mixLock.unlock()
        paceLock.lock()
        outbound.removeAll()
        sendScheduled = false
        paceStopped = true
        paceLock.unlock()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        engine.stop()
        removeLiveCapture()
        detachSilence()
        voiceProcessing = false
        hardwareLeveler = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        converter = nil
        targetFormat = nil
        encoder = nil
        pending.removeAll(keepingCapacity: true)
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        let line = Self.routeIsUSB
        musicActive = musicPreferred && line
        // Line cards clip if the voice processor or AGC is left on. Measurement
        // mode leaves the samples alone. The built-in mic keeps .default.
        // Hands-free Bluetooth forces an 8/16 kHz voice clock and will resample
        // a 48 kHz USB input onto it. Measurement mode on a line input leaves
        // that clock out. A Bluetooth mic still gets it when the input is not USB.
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if !line {
            options.insert(.allowBluetoothHFP)
        }
        try session.setCategory(
            .playAndRecord,
            mode: line ? .measurement : .default,
            options: options
        )
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)
        applyPreferredInput()
        // The preferred duration is a hint. Ask again once the route is chosen
        // so a USB card is not left on the 100 ms period it started with.
        if session.ioBufferDuration > 0.025 {
            try? session.setPreferredIOBufferDuration(0.02)
        }
        if session.sampleRate == 0 {
            try session.setPreferredSampleRate(48_000)
            try session.setActive(true)
        }
        guard session.sampleRate > 0 else {
            throw CaptureError(message: "The microphone has no audio format yet. Plug it in and tap Start again.")
        }
        let settable = session.isInputGainSettable
        mixLock.lock()
        hardwareGainSettable = settable && line
        let trim = inputTrim
        mixLock.unlock()
        if line, settable {
            try? session.setInputGain(trim)
        }
        DispatchQueue.main.async { [weak self] in self?.onInputGain?(settable && line) }
    }

    private func installTap() throws {
        let input = engine.inputNode
        let session = AVAudioSession.sharedInstance()
        detachSilence()
        // Decide the profile now the session is active and the route is real.
        musicActive = musicPreferred && Self.routeIsUSB
        let builtIn = !musicActive && session.currentRoute.inputs.contains { $0.portType == .builtInMic }
        // Voice processing helps the built-in mic and fights a headset or a desk mic.
        // USB and Music leave the voice-processing unit off, which is the path
        // that does not log `auou/vpio/appl, render err: -1`.
        if builtIn {
            try installVoiceGraph(on: input)
        } else {
            try? input.setVoiceProcessingEnabled(false)
            try? engine.outputNode.setVoiceProcessingEnabled(false)
            voiceProcessing = false
            hardwareLeveler = false
            if musicActive, session.maximumInputNumberOfChannels >= 2 {
                try? session.setPreferredInputNumberOfChannels(2)
            }
            engine.prepare()
        }

        // Tap the node's own format (int16, int32, float, interleaved or not).
        // A later converter turns that into float32 at 48 kHz. Reinterpreting
        // the bytes ourselves is what squares off a hot line input.
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            throw CaptureError(message: "The microphone has no audio format yet. Plug it in and tap Start again.")
        }
        logRouteFormat("tap")
        let sourceChannels = hardware.channelCount
        let captureChannels: AVAudioChannelCount = (musicActive && sourceChannels >= 2) ? 2 : 1
        channels = Int(captureChannels)
        let widen = musicActive && channels < 2 && stereoWiden
        encodeChannels = widen ? 2 : channels
        widener.reset()
        encoder = try OpusEncoderBox(music: musicActive, channels: encodeChannels)
        let profile = Self.profileLabel(music: musicActive, stereo: encodeChannels >= 2)
        DispatchQueue.main.async { [weak self] in self?.onProfile?(profile) }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: sourceChannels,
            interleaved: false
        ), let converter = AVAudioConverter(from: hardware, to: target) else {
            throw CaptureError(message: "Could not convert the input to 48 kHz.")
        }
        converter.primeMethod = .none
        self.converter = converter
        self.targetFormat = target
        pullScratch = AVAudioPCMBuffer(pcmFormat: hardware, frameCapacity: 16_384)
        convertOut = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 16_384)
        pending.removeAll(keepingCapacity: true)
        // Drops the previous render source before installing another. The engine
        // is stopped first so the realtime thread is not inside the copy.
        removeLiveCapture()
        let rendered = input.outputFormat(forBus: 0)
        if rendered.sampleRate > 0, rendered.channelCount > 0, attachSink(input: input, format: rendered) {
            if rendered.sampleRate != hardware.sampleRate || rendered.channelCount != hardware.channelCount {
                guard let retarget = AVAudioConverter(from: rendered, to: target) else {
                    removeLiveCapture()
                    try installLegacyTap()
                engine.prepare()
                keepOutputAlive()
                startCaptureWorker()
                return
                }
                retarget.primeMethod = .none
                self.converter = retarget
                pullScratch = AVAudioPCMBuffer(pcmFormat: rendered, frameCapacity: 16_384)
            }
            captureIsSink = true
            #if DEBUG
            rememberCaptureRates(session: session, node: input, tap: rendered)
            dbgPath = "sink"
            #endif
        } else {
            try installLegacyTap()
        }
        engine.prepare()
        keepOutputAlive()
        startCaptureWorker()
    }

    /// An input-only graph stops being pulled when the screen locks, and
    /// `isRunning` can stay true. A silent output keeps the IO unit inside the
    /// background-audio session. Volume stays at zero so the speaker is quiet.
    private func keepOutputAlive() {
        if voiceProcessing {
            engine.mainMixerNode.outputVolume = 0
            return
        }
        let format = engine.outputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        connectSilence(format: format)
    }

    /// The built-in mic's voice-processing unit renders an output bus for the
    /// echo canceller. With no render callback that bus returns -1
    /// (`auou/vpio/appl, render err: -1`) and the capture drops out until the
    /// format settles. A silence source returns `noErr` at the format read
    /// after the session is active. The mixer stays at zero so the reference
    /// is silence and the speaker stays quiet.
    private func installVoiceGraph(on input: AVAudioInputNode) throws {
        do {
            try input.setVoiceProcessingEnabled(true)
        } catch {
            voiceProcessing = false
            hardwareLeveler = false
            log.error("voice processing stayed off: \(error.localizedDescription, privacy: .public)")
            engine.prepare()
            return
        }
        try? engine.outputNode.setVoiceProcessingEnabled(true)
        voiceProcessing = true
        engine.prepare()
        let outputFormat = engine.outputNode.inputFormat(forBus: 0)
        guard outputFormat.sampleRate > 0, outputFormat.channelCount > 0 else {
            voiceProcessing = false
            hardwareLeveler = false
            try? input.setVoiceProcessingEnabled(false)
            try? engine.outputNode.setVoiceProcessingEnabled(false)
            throw CaptureError(message: "The microphone has no audio format yet. Plug it in and tap Start again.")
        }
        connectSilence(format: outputFormat)
        engine.prepare()
    }

    private func connectSilence(format: AVAudioFormat) {
        detachSilence()
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                var bytes = Int(buffer.mDataByteSize)
                if bytes == 0 {
                    let channels = Int(max(buffer.mNumberChannels, 1))
                    bytes = Int(frameCount) * channels * MemoryLayout<Float>.size
                }
                if bytes > 0 {
                    memset(data, 0, bytes)
                }
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        silenceNode = source
    }

    private func detachSilence() {
        if let silenceNode {
            engine.disconnectNodeOutput(silenceNode)
            if engine.attachedNodes.contains(silenceNode) {
                engine.detach(silenceNode)
            }
            self.silenceNode = nil
        }
        engine.disconnectNodeOutput(engine.mainMixerNode)
        engine.mainMixerNode.outputVolume = 1
    }

    /// Pulls the input at the audio unit's own slice. `installTap` ignores the
    /// requested size and delivers 100 ms even when the session IO buffer is 20 ms.
    /// The block only copies. Opus runs on `captureQueue`, because encoding here
    /// held the render thread past the 20 ms slice and the next pull arrived late.
    private func attachSink(input: AVAudioInputNode, format: AVAudioFormat) -> Bool {
        captureSlots = (0..<8).compactMap { _ in AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) }
        guard captureSlots.count == 8 else { return false }
        slotStamps = Array(repeating: CaptureStamp(), count: captureSlots.count)
        let sink = AVAudioSinkNode { [weak self] time, frameCount, audioBufferList -> OSStatus in
            self?.ingestSink(frameCount: frameCount, list: audioBufferList, time: time)
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        sinkNode = sink
        return true
    }

    private func ingestSink(frameCount: AVAudioFrameCount, list: UnsafePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>) {
        guard frameCount > 0 else { return }
        noteCallbackArrived()
        #if DEBUG
        let entered = mach_absolute_time()
        let sinceReturn = lastCallbackReturn == 0 ? 0 : entered &- lastCallbackReturn
        let (host, sample) = captureTimes(time.pointee.mFlags, host: time.pointee.mHostTime, sample: time.pointee.mSampleTime)
        #else
        let entered: UInt64 = 0
        let sinceReturn: UInt64 = 0
        let host: UInt64 = 0
        let sample = 0.0
        #endif
        guard let (index, dst) = beginSlot() else {
            #if DEBUG
            lastCallbackReturn = mach_absolute_time()
            #endif
            return
        }
        let src = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let out = UnsafeMutableAudioBufferListPointer(dst.mutableAudioBufferList)
        let bytesPerFrame = max(1, Int(dst.format.streamDescription.pointee.mBytesPerFrame))
        let cap = Int(frameCount) * bytesPerFrame
        let buffers = min(src.count, out.count)
        for bufferIndex in 0..<buffers {
            guard let from = src[bufferIndex].mData, let to = out[bufferIndex].mData else { continue }
            var bytes = Int(src[bufferIndex].mDataByteSize)
            if bytes == 0 { bytes = cap }
            bytes = min(bytes, cap)
            let dstCap = Int(out[bufferIndex].mDataByteSize)
            if dstCap > 0 { bytes = min(bytes, dstCap) }
            guard bytes > 0 else { continue }
            memcpy(to, from, bytes)
        }
        dst.frameLength = frameCount
        #if DEBUG
        let spent = mach_absolute_time() &- entered
        #else
        let spent: UInt64 = 0
        #endif
        commitSlot(index, stamp: CaptureStamp(
            entered: entered,
            spent: spent,
            sinceReturn: sinceReturn,
            host: host,
            sample: sample,
            frames: Int(frameCount)
        ))
        #if DEBUG
        lastCallbackReturn = mach_absolute_time()
        #endif
    }

    private func installLegacyTap() throws {
        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            throw CaptureError(message: "The microphone has no audio format yet. Plug it in and tap Start again.")
        }
        if hardware.sampleRate != converter?.inputFormat.sampleRate
            || hardware.channelCount != converter?.inputFormat.channelCount {
            guard let target = targetFormat, let retarget = AVAudioConverter(from: hardware, to: target) else {
                throw CaptureError(message: "Could not convert the input to 48 kHz.")
            }
            retarget.primeMethod = .none
            converter = retarget
            pullScratch = AVAudioPCMBuffer(pcmFormat: hardware, frameCapacity: 16_384)
        }
        if captureSlots.isEmpty {
            captureSlots = (0..<8).compactMap { _ in AVAudioPCMBuffer(pcmFormat: hardware, frameCapacity: 8_192) }
            slotStamps = Array(repeating: CaptureStamp(), count: captureSlots.count)
        }
        let bufferSize = sliceFrames(format: hardware, unit: input.audioUnit)
        input.installTap(onBus: 0, bufferSize: bufferSize, format: hardware) { [weak self] buffer, time in
            guard let self, buffer.frameLength > 0 else { return }
            self.noteCallbackArrived()
            #if DEBUG
            let entered = mach_absolute_time()
            let sinceReturn = self.lastCallbackReturn == 0 ? 0 : entered &- self.lastCallbackReturn
            let host = time.isHostTimeValid ? time.hostTime : 0
            let sample = time.isSampleTimeValid ? Double(time.sampleTime) : 0
            #else
            let entered: UInt64 = 0
            let sinceReturn: UInt64 = 0
            let host: UInt64 = 0
            let sample = 0.0
            #endif
            guard let (index, dst) = self.beginSlot() else {
                #if DEBUG
                self.lastCallbackReturn = mach_absolute_time()
                #endif
                return
            }
            self.copyBuffer(buffer, into: dst)
            #if DEBUG
            let spent = mach_absolute_time() &- entered
            #else
            let spent: UInt64 = 0
            #endif
            self.commitSlot(index, stamp: CaptureStamp(
                entered: entered,
                spent: spent,
                sinceReturn: sinceReturn,
                host: host,
                sample: sample,
                frames: Int(buffer.frameLength)
            ))
            #if DEBUG
            self.lastCallbackReturn = mach_absolute_time()
            #endif
        }
        legacyTap = true
        captureIsSink = false
        #if DEBUG
        rememberCaptureRates(session: AVAudioSession.sharedInstance(), node: input, tap: hardware)
        dbgPath = "tap"
        #endif
    }

    private func removeLiveCapture() {
        if engine.isRunning {
            engine.stop()
        }
        stopCaptureWorker()
        if legacyTap {
            engine.inputNode.removeTap(onBus: 0)
            legacyTap = false
        }
        if let sinkNode {
            engine.disconnectNodeInput(sinkNode)
            if engine.attachedNodes.contains(sinkNode) {
                engine.detach(sinkNode)
            }
            self.sinkNode = nil
        }
        slotLock.lock()
        captureSlots = []
        slotStamps = []
        slotWrite = 0
        slotRead = 0
        slotFilled = 0
        slotOverruns = 0
        slotLock.unlock()
        captureIsSink = false
        #if DEBUG
        lastCallbackReturn = 0
        clockHave = false
        dbgHaveStamp = false
        #endif
    }

    /// A slot the realtime thread may fill. The buffer reference is taken under
    /// the lock so the slot array is not touched from two threads. The worker
    /// does not read this slot until `commitSlot` publishes it.
    private func beginSlot() -> (Int, AVAudioPCMBuffer)? {
        slotLock.lock()
        defer { slotLock.unlock() }
        guard captureWorkerOn, !captureSlots.isEmpty else { return nil }
        if slotFilled >= captureSlots.count {
            slotOverruns += 1
            return nil
        }
        return (slotWrite, captureSlots[slotWrite])
    }

    private func commitSlot(_ index: Int, stamp: CaptureStamp) {
        slotLock.lock()
        if captureSlots.isEmpty || index >= slotStamps.count {
            slotLock.unlock()
            return
        }
        slotStamps[index] = stamp
        slotWrite = (index + 1) % captureSlots.count
        slotFilled += 1
        slotLock.unlock()
        captureWake.signal()
    }

    /// The render thread only stores a time. The watchdog reads it.
    private func noteCallbackArrived() {
        slotLock.lock()
        lastCallbackAt = CACurrentMediaTime()
        slotLock.unlock()
    }

    private func noteEngineStarted() {
        slotLock.lock()
        lastCallbackAt = CACurrentMediaTime()
        slotLock.unlock()
    }

    private func callbacksStalled(for seconds: Double) -> Bool {
        slotLock.lock()
        let last = lastCallbackAt
        slotLock.unlock()
        if last <= 0 { return true }
        return CACurrentMediaTime() - last > seconds
    }

    private func startSilenceWatch() {
        stopSilenceWatch()
        let timer = DispatchSource.makeTimerSource(queue: audioQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            self?.resumeIfSilent()
        }
        silenceWatch = timer
        timer.resume()
    }

    private func stopSilenceWatch() {
        silenceWatch?.cancel()
        silenceWatch = nil
    }

    /// Session stays active across the lock screen. Background audio keeps the
    /// process, and the Go server with it, only while this session is running.
    func keepSessionActive() {
        audioQueue.async { [weak self] in
            guard let self, self.running else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    /// Same rebuild a USB unplug uses, when the sink has stopped or the engine
    /// has stopped. Safe to call from the main thread or `audioQueue`.
    func resumeIfSilent() {
        let work = { [weak self] in
            guard let self, self.running, !self.rebuilding else { return }
            let dead = !self.engine.isRunning
            let stalled = self.callbacksStalled(for: 1)
            guard dead || stalled else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            self.enqueueRebuild(force: true)
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            work()
        } else {
            audioQueue.async(execute: work)
        }
    }

    private func startCaptureWorker() {
        slotLock.lock()
        if captureWorkerOn {
            slotLock.unlock()
            return
        }
        captureWake = DispatchSemaphore(value: 0)
        captureQuiesced = DispatchSemaphore(value: 0)
        captureWorkerOn = true
        slotLock.unlock()
        captureQueue.async { [weak self] in
            self?.captureWorker()
        }
    }

    /// Blocks until the worker has left `consume`. Call only from `audioQueue`,
    /// and only after the render callback has stopped.
    private func stopCaptureWorker() {
        slotLock.lock()
        let running = captureWorkerOn
        captureWorkerOn = false
        slotLock.unlock()
        guard running else { return }
        captureWake.signal()
        captureQuiesced.wait()
    }

    private func captureWorker() {
        while true {
            captureWake.wait()
            slotLock.lock()
            if !captureWorkerOn {
                slotLock.unlock()
                captureQuiesced.signal()
                return
            }
            if slotFilled == 0 || captureSlots.isEmpty {
                slotLock.unlock()
                continue
            }
            let index = slotRead
            let buffer = captureSlots[index]
            let stamp = index < slotStamps.count ? slotStamps[index] : CaptureStamp()
            slotLock.unlock()
            #if DEBUG
            observeClock(stamp)
            #endif
            consume(buffer, stamp: stamp)
            slotLock.lock()
            if !captureSlots.isEmpty {
                slotRead = (slotRead + 1) % captureSlots.count
                if slotFilled > 0 { slotFilled -= 1 }
            }
            slotLock.unlock()
        }
    }

    private func copyBuffer(_ buffer: AVAudioPCMBuffer, into dst: AVAudioPCMBuffer) {
        let src = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let out = UnsafeMutableAudioBufferListPointer(dst.mutableAudioBufferList)
        let bytesPerFrame = max(1, Int(dst.format.streamDescription.pointee.mBytesPerFrame))
        let cap = Int(min(buffer.frameLength, dst.frameCapacity)) * bytesPerFrame
        let buffers = min(src.count, out.count)
        for index in 0..<buffers {
            guard let from = src[index].mData, let to = out[index].mData else { continue }
            let bytes = min(Int(src[index].mDataByteSize), cap)
            guard bytes > 0 else { continue }
            memcpy(to, from, bytes)
        }
        dst.frameLength = min(buffer.frameLength, dst.frameCapacity)
    }

    #if DEBUG
    /// `mFlags` is `AudioTimeStampFlags` in the Swift overlay and `UInt32` in the C struct.
    /// Both overloads exist so either import compiles.
    private func captureTimes(_ flags: AudioTimeStampFlags, host: UInt64, sample: Double) -> (UInt64, Double) {
        (
            flags.contains(.hostTimeValid) ? host : 0,
            flags.contains(.sampleTimeValid) ? sample : 0
        )
    }

    private func captureTimes(_ flags: UInt32, host: UInt64, sample: Double) -> (UInt64, Double) {
        captureTimes(AudioTimeStampFlags(rawValue: flags), host: host, sample: sample)
    }

    private func machSeconds(_ ticks: UInt64) -> Double {
        if timebase.denom == 0 { mach_timebase_info(&timebase) }
        return Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    /// Delivered frames against mach time and against `mHostTime`. Measurement
    /// only. Release builds do not resample.
    private func observeClock(_ stamp: CaptureStamp) {
        let now = stamp.entered
        if !clockHave {
            clockHave = true
            clockOrigin = now
            clockFrames = 0
            clockHostOrigin = stamp.host
            clockSampleOrigin = stamp.sample
            clockLast = now
            return
        }
        clockFrames += stamp.frames
        let wall = machSeconds(now &- clockOrigin)
        if wall >= 10, clockFrames > 0 {
            let hz = Double(clockFrames) / wall
            clockPpm = (hz - 48_000) / 48_000 * 1_000_000
            if stamp.host > clockHostOrigin {
                let hostWall = machSeconds(stamp.host &- clockHostOrigin)
                if hostWall > 1 {
                    let hostHz = Double(clockFrames) / hostWall
                    clockHostPpm = (hostHz - 48_000) / 48_000 * 1_000_000
                }
            }
            clockOrigin = now
            clockFrames = 0
            clockHostOrigin = stamp.host
            clockSampleOrigin = stamp.sample
        }
        clockLast = now
        if stamp.host > 0, now >= stamp.host {
            let late = machSeconds(now &- stamp.host) * 1000
            clockLateMs += (late - clockLateMs) * 0.05
        }
        if stamp.spent > 0 {
            let cost = machSeconds(stamp.spent) * 1_000_000
            clockCostUs += (cost - clockCostUs) * 0.05
        }
    }
    #endif

    /// About 20 ms, one Opus frame. Asking for `ioBufferDuration` made a USB
    /// card's 100 ms period the tap size, so five frames left in one clump.
    /// The callback still reports whatever the device actually rendered.
    private func sliceFrames(format: AVAudioFormat, unit: AudioUnit?) -> AVAudioFrameCount {
        let rate = format.sampleRate > 0 ? format.sampleRate : 48_000
        var frames = AVAudioFrameCount((rate * 0.02).rounded())
        if frames < 256 { frames = 256 }
        guard let unit else { return frames }
        var maxFrames: UInt32 = 0
        var propSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            &propSize
        )
        if status == noErr, maxFrames >= 256 {
            frames = min(frames, AVAudioFrameCount(maxFrames))
        }
        return frames
    }

    private func consume(_ buffer: AVAudioPCMBuffer, stamp: CaptureStamp) {
        mixLock.lock()
        let live = running
        mixLock.unlock()
        guard live, let converter, let targetFormat else { return }
        let incoming = Int(buffer.frameLength)
        guard incoming > 0 else { return }
        framesIn += incoming
        if abs(buffer.format.sampleRate - converter.inputFormat.sampleRate) > 1
            || buffer.format.channelCount != converter.inputFormat.channelCount {
            framesDiscarded += incoming
            noteFormatMismatch()
            return
        }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let needed = AVAudioFrameCount(ceil(Double(incoming) * ratio)) + 256
        if convertOut == nil || (convertOut?.frameCapacity ?? 0) < needed {
            convertOut = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(needed, 8_192))
        }
        guard let output = convertOut else {
            framesDiscarded += incoming
            return
        }
        var offset: AVAudioFrameCount = 0
        var spins = 0
        while offset < buffer.frameLength && spins < 8 {
            spins += 1
            let before = offset
            output.frameLength = 0
            var convError: NSError?
            converter.convert(to: output, error: &convError) { requested, status in
                if offset >= buffer.frameLength {
                    status.pointee = .noDataNow
                    return nil
                }
                let want = AVAudioFrameCount(max(0, requested))
                if want == 0 {
                    status.pointee = .noDataNow
                    return nil
                }
                let give = min(want, buffer.frameLength - offset)
                guard self.copyIntoScratch(buffer, offset: offset, count: give) else {
                    status.pointee = .noDataNow
                    return nil
                }
                offset += give
                status.pointee = .haveData
                return self.pullScratch
            }
            if convError != nil {
                framesDiscarded += Int(buffer.frameLength - offset)
                break
            }
            let produced = Int(output.frameLength)
            if produced == 0 {
                if offset == before { break }
                continue
            }
            framesOut += produced
            appendConverted(output)
        }
        if offset < buffer.frameLength {
            framesDiscarded += Int(buffer.frameLength - offset)
        }
        #if DEBUG
        noteCaptureTick(frames: incoming, rate: buffer.format.sampleRate, stamp: stamp)
        #else
        _ = stamp
        #endif
        maybeLogStats()
    }

    /// The converter asks for a specific frame count. Give it only that many
    /// and keep the rest for the next pull, so a 44.1 kHz buffer is not truncated.
    private func copyIntoScratch(_ buffer: AVAudioPCMBuffer, offset: AVAudioFrameCount, count: AVAudioFrameCount) -> Bool {
        guard count > 0 else { return false }
        if pullScratch == nil || (pullScratch?.frameCapacity ?? 0) < count || pullScratch?.format != buffer.format {
            pullScratch = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: max(count, 16_384))
        }
        guard let scratch = pullScratch else { return false }
        if buffer.format.commonFormat == .pcmFormatFloat32, !buffer.format.isInterleaved,
           let src = buffer.floatChannelData, let dst = scratch.floatChannelData {
            let channelCount = min(Int(buffer.format.channelCount), Int(scratch.format.channelCount))
            let samples = Int(count)
            let start = Int(offset)
            guard channelCount > 0, samples > 0 else { return false }
            for channel in 0..<channelCount {
                dst[channel].update(from: src[channel] + start, count: samples)
            }
            scratch.frameLength = count
            return true
        }
        let srcList = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(scratch.mutableAudioBufferList)
        guard !srcList.isEmpty, srcList.count == dstList.count else { return false }
        let asbd = buffer.format.streamDescription.pointee
        if buffer.format.isInterleaved {
            let bytesPerFrame = Int(asbd.mBytesPerFrame)
            guard bytesPerFrame > 0, let srcData = srcList[0].mData, let dstData = dstList[0].mData else { return false }
            memcpy(dstData, srcData.advanced(by: Int(offset) * bytesPerFrame), Int(count) * bytesPerFrame)
        } else {
            let bytesPerSample = max(1, Int(asbd.mBitsPerChannel / 8))
            for index in 0..<srcList.count {
                guard let srcData = srcList[index].mData, let dstData = dstList[index].mData else { return false }
                memcpy(dstData, srcData.advanced(by: Int(offset) * bytesPerSample), Int(count) * bytesPerSample)
            }
        }
        scratch.frameLength = count
        return true
    }

    private func appendConverted(_ output: AVAudioPCMBuffer) {
        guard let src = output.floatChannelData else { return }
        let count = Int(output.frameLength)
        let srcCh = Int(output.format.channelCount)
        guard count > 0, srcCh > 0 else { return }
        let frameCount = OpusEncoderBox.frameSamples
        if channels >= 2 {
            let leftCount = max(1, (srcCh + 1) / 2)
            let rightCount = max(1, srcCh / 2)
            for index in 0..<count {
                var left: Float = 0
                var right: Float = 0
                if srcCh == 1 {
                    left = src[0][index]
                    right = left
                } else {
                    for channel in 0..<leftCount { left += src[channel][index] }
                    left /= Float(leftCount)
                    for channel in leftCount..<srcCh { right += src[channel][index] }
                    right /= Float(max(1, rightCount))
                }
                pending.append(left)
                pending.append(right)
            }
            if pending.count > 96_000 {
                let overflow = pending.count - 96_000
                pending.removeFirst(overflow)
                framesDiscarded += overflow / 2
            }
            let pair = frameCount * 2
            while pending.count >= pair {
                for index in 0..<pair {
                    frame[index] = pending[index]
                }
                pending.removeFirst(pair)
                publish(sampleCount: pair)
            }
        } else {
            let scale = 1 / Float(srcCh)
            for index in 0..<count {
                var sum: Float = 0
                for channel in 0..<srcCh { sum += src[channel][index] }
                pending.append(sum * scale)
            }
            if pending.count > 48_000 {
                let overflow = pending.count - 48_000
                pending.removeFirst(overflow)
                framesDiscarded += overflow
            }
            while pending.count >= frameCount {
                for index in 0..<frameCount {
                    frame[index] = pending[index]
                }
                pending.removeFirst(frameCount)
                publish(sampleCount: frameCount)
            }
        }
    }

    private func publish(sampleCount: Int) {
        mixLock.lock()
        let gain = self.gain
        let sendSilence = self.sendSilence
        let leveler = self.useLeveler && sampleCount == OpusEncoderBox.frameSamples
        let music = self.musicMix
        let trim: Float = (music && !hardwareGainSettable) ? inputTrim : 1
        mixLock.unlock()

        if leveler {
            var energy: Float = 0
            for index in 0..<sampleCount {
                let sample = frame[index]
                energy += sample * sample
            }
            let rms = sqrt(energy / Float(sampleCount))
            let target = min(0.34, 0.11 * gain)
            let wanted = min(28, target / max(rms, 0.004))
            if levelerWasOn {
                levelerGain += (wanted - levelerGain) * 0.35
            } else {
                levelerGain = wanted
            }
            levelerWasOn = true
        } else {
            levelerWasOn = false
            levelerGain = 1
        }

        var heardSum: Float = 0
        var hot = 0
        for index in 0..<sampleCount {
            let sample = frame[index]
            if abs(sample) >= 0.99 { hot += 1 }
            let driven = sample * trim * (leveler ? levelerGain : gain)
            let heard = Self.limit(driven)
            heardSum += heard * heard
            frame[index] = sendSilence ? 0 : heard
        }
        let rms = sqrt(heardSum / Float(max(sampleCount, 1)))
        let db = 20 * log10(max(rms, 1e-8))
        let level = min(1, max(0, (db + 60) / 60))
        let now = Date()
        if hot > 0 {
            if clipHotSince == nil { clipHotSince = now }
            if let clipHotSince, now.timeIntervalSince(clipHotSince) > 0.5 {
                clipUntil = now.addingTimeInterval(0.5)
            }
        } else {
            clipHotSince = nil
        }
        if now.timeIntervalSince(lastLevelAt) >= 0.04 {
            lastLevelAt = now
            let shown = level
            let clipping = now < clipUntil
            let clipChanged = clipping != clipShown
            if clipChanged { clipShown = clipping }
            DispatchQueue.main.async { [weak self] in
                self?.onLevel?(shown)
                if clipChanged { self?.onClip?(clipping) }
            }
        }
        guard let encoder else { return }
        let packet: Data?
        if encodeChannels >= 2 && channels < 2 && !sendSilence {
            widener.expand(frame, count: sampleCount, into: &wide)
            for index in 0..<(sampleCount * 2) {
                wide[index] = Self.limit(wide[index])
            }
            packet = wide.withUnsafeBufferPointer { buffer -> Data? in
                guard let base = buffer.baseAddress else { return nil }
                return encoder.encode(base)
            }
        } else if encodeChannels >= 2 && sendSilence {
            for index in wide.indices { wide[index] = 0 }
            packet = wide.withUnsafeBufferPointer { buffer -> Data? in
                guard let base = buffer.baseAddress else { return nil }
                return encoder.encode(base)
            }
        } else {
            packet = frame.withUnsafeBufferPointer { buffer -> Data? in
                guard let base = buffer.baseAddress else { return nil }
                return encoder.encode(base)
            }
        }
        guard let packet else { return }
        framesQueued += OpusEncoderBox.frameSamples
        handoff(packet)
    }

    /// Soft ceiling just under full scale. Linear below −1 dB so a normal
    /// line level is not coloured, and a hot sample cannot square off.
    private static func limit(_ sample: Float) -> Float {
        let capped = min(8, max(-8, sample))
        let magnitude = abs(capped)
        if magnitude <= 0.89 { return capped }
        let sign: Float = capped < 0 ? -1 : 1
        let extra = 0.09 * (1 - exp(-(magnitude - 0.89) * 8))
        return sign * (0.89 + extra)
    }

    /// Send each 20 ms packet as soon as it is encoded. A timer that emits one
    /// packet per tick runs slow and the drop-oldest cap then throws audio away.
    /// The serial queue keeps order. Packets are dropped only if more than a
    /// second is already waiting.
    private func handoff(_ packet: Data) {
        paceLock.lock()
        outbound.append(packet)
        #if DEBUG
        dbgOpus += 1
        if outbound.count > dbgMaxQueue { dbgMaxQueue = outbound.count }
        #endif
        let overflow = outbound.count - 50
        if overflow > 0 {
            outbound.removeFirst(overflow)
            packetsDropped += overflow
        }
        let kick = !sendScheduled && !paceStopped
        if kick { sendScheduled = true }
        paceLock.unlock()
        guard kick else { return }
        paceQueue.async { [weak self] in
            self?.drainOutbound()
        }
    }

    private func drainOutbound() {
        while true {
            paceLock.lock()
            if paceStopped || outbound.isEmpty {
                outbound.removeAll(keepingCapacity: true)
                sendScheduled = false
                paceLock.unlock()
                return
            }
            let packet = outbound.removeFirst()
            packetsSent += 1
            paceLock.unlock()
            onPacket?(packet)
        }
    }

    #if DEBUG
    private func rememberCaptureRates(session: AVAudioSession, node: AVAudioInputNode, tap: AVAudioFormat) {
        dbgSessionHz = session.sampleRate
        dbgIO = session.ioBufferDuration
        dbgNodeInHz = node.inputFormat(forBus: 0).sampleRate
        dbgNodeOutHz = node.outputFormat(forBus: 0).sampleRate
        dbgTapHz = tap.sampleRate
        dbgConvInHz = converter?.inputFormat.sampleRate ?? tap.sampleRate
        dbgConvOutHz = converter?.outputFormat.sampleRate ?? 48_000
        dbgHaveStamp = false
    }

    /// Rates use the gaps between callbacks. Counting the callback that opens
    /// the window as well as the one that closes it turned a steady 10 Hz of
    /// 100 ms buffers into a reported 10.5 Hz and 52.5 Opus frames per second.
    /// `wall` is mach time between callback entries. `host` is `mHostTime` between
    /// the same entries. wall > host means the callback was delivered late.
    /// host > 20 ms with wall ≈ host means the HAL clock itself is slow.
    /// `cost` is how long our copy held the render thread. `ppm` / `hostppm`
    /// are the last completed 10 s window (0 until the first one finishes).
    private func noteCaptureTick(frames: Int, rate: Double, stamp: CaptureStamp) {
        if !dbgHaveStamp || dbgLastMach == 0 {
            dbgHaveStamp = true
            dbgLastMach = stamp.entered
            dbgLastHost = stamp.host
            dbgLastSample = stamp.sample
            dbgMinFrames = frames
            dbgMaxFrames = frames
            dbgInFrames = 0
            dbgCallbacks = 0
            dbgWall = 0
            dbgHostWall = 0
            dbgHostSpans = 0
            dbgCostSum = 0
            dbgIdleSum = 0
            dbgIdleSpans = 0
            dbgLateSum = 0
            dbgLateSpans = 0
            dbgSampleSum = 0
            dbgSampleSpans = 0
            dbgDiscardBase = framesDiscarded
            paceLock.lock()
            dbgOpus = 0
            dbgMaxQueue = 0
            paceLock.unlock()
            return
        }
        let gap = machSeconds(stamp.entered &- dbgLastMach)
        dbgLastMach = stamp.entered
        if stamp.host > 0, dbgLastHost > 0, stamp.host > dbgLastHost {
            dbgHostWall += machSeconds(stamp.host &- dbgLastHost)
            dbgHostSpans += 1
        }
        dbgLastHost = stamp.host
        if stamp.sample > dbgLastSample {
            dbgSampleSum += stamp.sample - dbgLastSample
            dbgSampleSpans += 1
        }
        dbgLastSample = stamp.sample
        dbgCostSum += machSeconds(stamp.spent)
        if stamp.sinceReturn > 0 {
            dbgIdleSum += machSeconds(stamp.sinceReturn)
            dbgIdleSpans += 1
        }
        if stamp.host > 0, stamp.entered >= stamp.host {
            dbgLateSum += machSeconds(stamp.entered &- stamp.host)
            dbgLateSpans += 1
        }
        dbgWall += gap
        dbgCallbacks += 1
        dbgInFrames += frames
        if frames < dbgMinFrames { dbgMinFrames = frames }
        if frames > dbgMaxFrames { dbgMaxFrames = frames }
        guard dbgWall >= 2, dbgCallbacks > 0 else { return }
        paceLock.lock()
        let opus = dbgOpus
        let maxQueue = dbgMaxQueue
        dbgOpus = 0
        dbgMaxQueue = 0
        paceLock.unlock()
        slotLock.lock()
        let over = slotOverruns
        slotOverruns = 0
        slotLock.unlock()
        let callbacks = dbgCallbacks
        let incoming = dbgInFrames
        let minFrames = dbgMinFrames
        let maxFrames = dbgMaxFrames
        let wall = dbgWall
        let hostMs = dbgHostSpans > 0 ? dbgHostWall / Double(dbgHostSpans) * 1000 : 0
        let costUs = dbgCostSum / Double(callbacks) * 1_000_000
        let idleMs = dbgIdleSpans > 0 ? dbgIdleSum / Double(dbgIdleSpans) * 1000 : 0
        let lateMs = dbgLateSpans > 0 ? dbgLateSum / Double(dbgLateSpans) * 1000 : clockLateMs
        let sampleDelta = dbgSampleSpans > 0 ? dbgSampleSum / Double(dbgSampleSpans) : 0
        let discarded = framesDiscarded - dbgDiscardBase
        let pendingCount = pending.count
        dbgCallbacks = 0
        dbgInFrames = 0
        dbgWall = 0
        dbgHostWall = 0
        dbgHostSpans = 0
        dbgCostSum = 0
        dbgIdleSum = 0
        dbgIdleSpans = 0
        dbgLateSum = 0
        dbgLateSpans = 0
        dbgSampleSum = 0
        dbgSampleSpans = 0
        dbgMinFrames = frames
        dbgMaxFrames = frames
        dbgDiscardBase = framesDiscarded
        let hz = rate > 0 ? rate : 48_000
        let audioMin = Double(minFrames) / hz * 1000
        let audioMax = Double(maxFrames) / hz * 1000
        let wallMs = wall / Double(callbacks) * 1000
        let line = String(
            format: "opus/s %.1f  cb/s %.1f  audio %.1f–%.1f ms  fr %d–%d  wall %.1f ms  host %.1f ms  ppm %.0f  hostppm %.0f  dsmp %.0f  late %.2f  idle %.1f  cost %.0fus  ratio 1  over %d  q %d  src %@  disc %d  pend %d | sess %.0f  io %.0f ms  in %.0f  out %.0f  tap %.0f  conv %.0f>%.0f",
            Double(opus) / wall,
            Double(callbacks) / wall,
            audioMin,
            audioMax,
            minFrames,
            maxFrames,
            wallMs,
            hostMs,
            clockPpm,
            clockHostPpm,
            sampleDelta,
            lateMs,
            idleMs,
            costUs,
            over,
            maxQueue,
            dbgPath,
            discarded,
            pendingCount,
            dbgSessionHz,
            dbgIO * 1000,
            dbgNodeInHz,
            dbgNodeOutHz,
            dbgTapHz,
            dbgConvInHz,
            dbgConvOutHz
        )
        _ = incoming
        log.info("\(line, privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            self?.onCaptureDebug?(line)
        }
    }
    #endif

    private func maybeLogStats() {
        #if DEBUG
        let now = Date()
        guard now.timeIntervalSince(lastReport) >= 5 else { return }
        lastReport = now
        paceLock.lock()
        let sent = packetsSent
        let dropped = packetsDropped
        paceLock.unlock()
        log.info("RoomCast audio in=\(self.framesIn, privacy: .public) converted=\(self.framesOut, privacy: .public) queued=\(self.framesQueued, privacy: .public) discarded=\(self.framesDiscarded, privacy: .public) sent=\(sent, privacy: .public) droppedPkts=\(dropped, privacy: .public)")
        #else
        _ = lastReport
        #endif
    }

    private func observeSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] note in
            self?.audioQueue.async { self?.handleInterruption(note) }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            self?.enqueueRebuild(force: true)
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.audioQueue.async {
                guard let self, self.running, !self.rebuilding, !self.suppressRoute else { return }
                // A lock often reconfigures the graph and leaves isRunning true
                // with no sink callbacks. A healthy graph still delivers every 20 ms.
                if self.engine.isRunning, !self.callbacksStalled(for: 0.5) { return }
                self.enqueueRebuild(force: true)
            }
        })
    }

    /// Coalesce plug and unplug bursts, then rebuild off the main thread.
    /// `force` is a real route or interruption. A configuration ping can no-op
    /// when the hardware rate already matches the converter.
    private func enqueueRebuild(force: Bool = false) {
        let schedule = { [weak self] in
            guard let self, self.running else { return }
            if force { self.rebuildForce = true }
            if self.rebuilding {
                self.rebuildAgain = true
                return
            }
            self.pendingRebuild?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.performRebuild()
            }
            self.pendingRebuild = work
            self.audioQueue.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            schedule()
        } else {
            audioQueue.async(execute: schedule)
        }
    }

    private func noteFormatMismatch() {
        if mismatchPosted { return }
        mismatchPosted = true
        audioQueue.async { [weak self] in
            guard let self else { return }
            self.mismatchPosted = false
            self.enqueueRebuild(force: true)
        }
    }

    private func graphMatchesInput() -> Bool {
        guard let converter else { return false }
        let node = engine.inputNode
        let hardware = captureIsSink ? node.outputFormat(forBus: 0) : node.inputFormat(forBus: 0)
        // A zero rate means the format is not readable from this thread.
        // Tearing the engine down on that guess is what made the audio click.
        if hardware.sampleRate <= 0 || hardware.channelCount <= 0 {
            return true
        }
        return hardware.sampleRate == converter.inputFormat.sampleRate
            && hardware.channelCount == converter.inputFormat.channelCount
    }

    private func handleInterruption(_ note: Notification) {
        guard running else { return }
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            #if DEBUG
            log.info("audio interrupted")
            #endif
            DispatchQueue.main.async { [weak self] in self?.onInterrupted?(true) }
        case .ended:
            let optionRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionRaw)
            #if DEBUG
            log.info("interruption ended, should resume \(options.contains(.shouldResume), privacy: .public)")
            #endif
            // Resume a broadcast even when iOS omits shouldResume. The lock
            // screen and some phone-call endings do that, then leave the sink dead.
            clearInterruption = true
            try? AVAudioSession.sharedInstance().setActive(true)
            enqueueRebuild(force: true)
        @unknown default:
            break
        }
    }

    private func ingestRouteChange(_ note: Notification) {
        let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
        let reason = AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown
        audioQueue.async { [weak self] in
            guard let self else { return }
            if self.suppressRoute { return }
            if self.running {
                self.applyPreferredInput()
            } else {
                self.prepareRouteForReading()
            }
            self.reportInput()
            self.logRouteFormat("change \(reason.rawValue)")
            if self.isPreviewing() && !self.running {
                switch reason {
                case .newDeviceAvailable, .oldDeviceUnavailable, .override:
                    self.rebuildPreviewOnQueue()
                default:
                    break
                }
                return
            }
            guard self.running else { return }
            switch reason {
            case .newDeviceAvailable, .oldDeviceUnavailable, .override,
                 .categoryChange, .wakeFromSleep, .routeConfigurationChange,
                 .noSuitableRouteForCategory:
                #if DEBUG
                self.log.info("route changed: \(String(describing: reason), privacy: .public)")
                #endif
                self.musicActive = self.musicPreferred && Self.routeIsUSB
                self.enqueueRebuild(force: true)
            default:
                break
            }
        }
    }

    /// Stop, drop the tap, reset, then install against the hardware rate that exists now.
    private func performRebuild() {
        guard running else { return }
        if rebuilding {
            rebuildAgain = true
            return
        }
        let force = rebuildForce
        rebuildForce = false
        if !force, engine.isRunning, graphMatchesInput() {
            return
        }
        rebuilding = true
        suppressRoute = true
        defer {
            suppressRoute = false
            rebuilding = false
            if rebuildAgain {
                rebuildAgain = false
                enqueueRebuild()
            }
        }
        engine.stop()
        removeLiveCapture()
        detachSilence()
        engine.reset()
        do {
            musicActive = musicPreferred && Self.routeIsUSB
            try configureSession()
            try installTap()
            try startEngine()
            self.noteEngineStarted()
            failedRebuilds = 0
            reapplyBoost()
            reportInput()
            if clearInterruption {
                clearInterruption = false
                DispatchQueue.main.async { [weak self] in self?.onInterrupted?(false) }
            }
        } catch {
            failedRebuilds += 1
            log.error("route restart failed: \(error.localizedDescription, privacy: .public)")
            if failedRebuilds < 3 {
                enqueueRebuild(force: true)
                return
            }
            failedRebuilds = 0
            mixLock.lock()
            running = false
            mixLock.unlock()
            let message = error.localizedDescription
            DispatchQueue.main.async { [weak self] in
                self?.onCaptureFailure?(message)
            }
        }
    }

    private func runOnAudioQueue(_ body: () throws -> Void) throws {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            try body()
        } else {
            try audioQueue.sync(execute: body)
        }
    }

    /// `kAUVoiceIOProperty_VoiceProcessingEnableAGC` is 2107. Turning it off
    /// leaves echo control on. Returns whether the property took.
    private func setHardwareAGC(_ enabled: Bool) -> Bool {
        // Disabled: on iPhone 15 / iOS 26 setting 2107 on the running voice-processing
        // unit silenced the mic entirely (no meter, no audio). Keep Apple's AGC on and
        // boost above 1x in software with the soft clipper instead.
        return false
    }

    private func setHardwareAGCUnused(_ enabled: Bool) -> Bool {
        guard voiceProcessing, let unit = engine.inputNode.audioUnit else { return false }
        var value: UInt32 = enabled ? 1 : 0
        let status = AudioUnitSetProperty(
            unit,
            AudioUnitPropertyID(2107),
            kAudioUnitScope_Global,
            0,
            &value,
            UInt32(MemoryLayout<UInt32>.size)
        )
        if status != noErr {
            log.error("could not set voice-processing AGC (\(status))")
            return false
        }
        return true
    }

    private func reapplyBoost() {
        mixLock.lock()
        let gain = self.gain
        let muted = self.sendSilence
        mixLock.unlock()
        hardwareLeveler = false
        setMix(gain: gain, muted: muted)
    }

    private func isPreviewing() -> Bool {
        mixLock.lock()
        defer { mixLock.unlock() }
        return previewing
    }

    private func startPreviewOnQueue() {
        if running || isPreviewing() { return }
        guard AVAudioApplication.shared.recordPermission == .granted else { return }
        do {
            try configureSession()
            try installPreviewTap()
            try engine.start()
            mixLock.lock()
            previewing = true
            mixLock.unlock()
            reportInput()
        } catch {
            stopPreviewOnQueue(deactivate: true)
            #if DEBUG
            log.error("preview did not start: \(error.localizedDescription, privacy: .public)")
            #endif
        }
    }

    private func stopPreviewOnQueue(deactivate: Bool) {
        mixLock.lock()
        previewing = false
        mixLock.unlock()
        if previewTap {
            engine.inputNode.removeTap(onBus: 0)
            previewTap = false
        }
        if !running {
            engine.stop()
            engine.reset()
            converter = nil
            targetFormat = nil
        }
        if deactivate && !running {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            prepareRouteForReading()
        }
    }

    private func rebuildPreviewOnQueue() {
        guard isPreviewing(), !running else { return }
        stopPreviewOnQueue(deactivate: false)
        startPreviewOnQueue()
    }

    /// RMS of whatever format the hardware tap delivered, without encoding.
    private func installPreviewTap() throws {
        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(false)
        voiceProcessing = false
        engine.prepare()
        let hardware = input.inputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            throw CaptureError(message: "The microphone has no audio format yet.")
        }
        if previewTap {
            input.removeTap(onBus: 0)
            previewTap = false
        }
        let bufferSize = sliceFrames(format: hardware, unit: input.audioUnit)
        input.installTap(onBus: 0, bufferSize: bufferSize, format: hardware) { [weak self] buffer, _ in
            self?.notePreviewLevel(buffer)
        }
        previewTap = true
        engine.prepare()
    }

    private func notePreviewLevel(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        var energy: Float = 0
        var counted = 0
        var hot = 0
        let channelCount = max(1, Int(buffer.format.channelCount))
        func take(_ sample: Float) {
            if abs(sample) >= 0.99 { hot += 1 }
            energy += sample * sample
            counted += 1
        }
        if let data = buffer.floatChannelData {
            for channel in 0..<channelCount {
                let samples = data[channel]
                for index in 0..<frames { take(samples[index]) }
            }
        } else if let data = buffer.int16ChannelData {
            for channel in 0..<channelCount {
                let samples = data[channel]
                for index in 0..<frames { take(Float(samples[index]) / 32768) }
            }
        } else if let data = buffer.int32ChannelData {
            let scale = Float(1.0 / 2147483648.0)
            for channel in 0..<channelCount {
                let samples = data[channel]
                for index in 0..<frames { take(Float(samples[index]) * scale) }
            }
        } else {
            let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                for entry in list {
                    guard let raw = entry.mData else { continue }
                    let samples = raw.assumingMemoryBound(to: Float.self)
                    let count = Int(entry.mDataByteSize) / MemoryLayout<Float>.size
                    for index in 0..<count { take(samples[index]) }
                }
            case .pcmFormatInt16:
                for entry in list {
                    guard let raw = entry.mData else { continue }
                    let samples = raw.assumingMemoryBound(to: Int16.self)
                    let count = Int(entry.mDataByteSize) / MemoryLayout<Int16>.size
                    for index in 0..<count { take(Float(samples[index]) / 32768) }
                }
            case .pcmFormatInt32:
                let scale = Float(1.0 / 2147483648.0)
                for entry in list {
                    guard let raw = entry.mData else { continue }
                    let samples = raw.assumingMemoryBound(to: Int32.self)
                    let count = Int(entry.mDataByteSize) / MemoryLayout<Int32>.size
                    for index in 0..<count { take(Float(samples[index]) * scale) }
                }
            default:
                return
            }
        }
        guard counted > 0 else { return }
        mixLock.lock()
        let active = previewing && !running
        mixLock.unlock()
        guard active else { return }
        let rms = sqrt(energy / Float(counted))
        let db = 20 * log10(max(rms, 1e-8))
        let level = min(1, max(0, (db + 60) / 60))
        let now = Date()
        guard now.timeIntervalSince(lastLevelAt) >= 0.04 else { return }
        lastLevelAt = now
        let clipping = hot > 0
        let clipChanged = clipping != clipShown
        if clipChanged { clipShown = clipping }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mixLock.lock()
            let still = self.previewing && !self.running
            self.mixLock.unlock()
            guard still else { return }
            self.onLevel?(level)
            if clipChanged { self.onClip?(clipping) }
        }
    }

    private func ensureCategory() {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord {
            try? session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker]
            )
        }
    }

    /// Makes the current input readable without starting `AVAudioEngine`.
    /// `setActive` is what fills `availableInputs` for a USB interface that is
    /// already plugged in. It is skipped until the user has already granted
    /// microphone permission, so idle reading does not present the prompt.
    private func prepareRouteForReading() {
        let session = AVAudioSession.sharedInstance()
        ensureCategory()
        let granted = AVAudioApplication.shared.recordPermission == .granted
        if granted {
            try? session.setActive(true)
        }
        applyPreferredInput()
        if granted {
            try? session.setActive(true)
        }
    }

    /// USB and wired inputs win over the built-in mic. The choice is stored
    /// with `setPreferredInput` so the next session activation uses it.
    private func applyPreferredInput() {
        let session = AVAudioSession.sharedInstance()
        guard let best = Self.bestInput(session.availableInputs) else { return }
        if session.preferredInput?.uid != best.uid {
            try? session.setPreferredInput(best)
        }
    }

    /// Idle and live labels both come from this read.
    private struct InputSnapshot {
        var name: String
        var label: String
        var channels: Int
        var usb: Bool
        var gainSettable: Bool
    }

    private static func inputSnapshot(_ session: AVAudioSession = .sharedInstance()) -> InputSnapshot {
        let preferred = bestInput(session.availableInputs)
        let current = session.currentRoute.inputs.first
        let port: AVAudioSessionPortDescription?
        if let preferred, isExternal(preferred) {
            port = preferred
        } else {
            port = current ?? preferred
        }
        let trimmed = port?.portName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? "iPhone mic" : trimmed
        let count = hardwareChannels(port: port, session: session)
        let usb = routeIsUSB
        return InputSnapshot(
            name: name,
            label: channelLabel(channels: count, port: port),
            channels: count,
            usb: usb,
            gainSettable: usb && session.isInputGainSettable
        )
    }

    private func reportInput() {
        let snap = Self.inputSnapshot()
        #if DEBUG
        log.info("input \(snap.name, privacy: .public)")
        #endif
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onInput?(snap.name)
            self.onHardware?(snap.label, snap.channels)
            self.onUSB?(snap.usb)
            self.onInputGain?(snap.gainSettable)
        }
    }

    /// One line Walter can paste after plugging a card in.
    /// The engine's input node is only read while capture is running. Touching
    /// it while idle builds the input unit and can prompt for the microphone.
    private func logRouteFormat(_ reason: String) {
        #if DEBUG
        let session = AVAudioSession.sharedInstance()
        let port = session.currentRoute.inputs.first
        guard running else {
            log.info("route \(reason, privacy: .public) port=\(port?.portType.rawValue ?? "-", privacy: .public) name=\(port?.portName ?? "-", privacy: .public) portCh=\(port?.channels?.count ?? 0) idle=true")
            return
        }
        let format = engine.inputNode.inputFormat(forBus: 0)
        let bits = format.streamDescription.pointee.mBitsPerChannel
        let kind: String
        switch format.commonFormat {
        case .pcmFormatFloat32: kind = "float32"
        case .pcmFormatFloat64: kind = "float64"
        case .pcmFormatInt16: kind = "int16"
        case .pcmFormatInt32: kind = "int32"
        default: kind = "other"
        }
        log.info("route \(reason, privacy: .public) port=\(port?.portType.rawValue ?? "-", privacy: .public) name=\(port?.portName ?? "-", privacy: .public) portCh=\(port?.channels?.count ?? 0) sessionRate=\(session.sampleRate, privacy: .public) hwRate=\(format.sampleRate, privacy: .public) format=\(kind, privacy: .public) interleaved=\(format.isInterleaved, privacy: .public) ch=\(format.channelCount, privacy: .public) bits=\(bits, privacy: .public) gainSettable=\(session.isInputGainSettable, privacy: .public)")
        #else
        _ = reason
        #endif
    }

    private static func bestInput(_ inputs: [AVAudioSessionPortDescription]?) -> AVAudioSessionPortDescription? {
        inputs?.min { rank($0) < rank($1) }
    }

    private static func rank(_ port: AVAudioSessionPortDescription) -> Int {
        switch port.portType {
        case .usbAudio:
            return 0
        case .lineIn:
            return 1
        case .headsetMic:
            return 2
        case .builtInMic:
            return 50
        default:
            if port.portName.localizedCaseInsensitiveContains("usb") { return 0 }
            return 10
        }
    }

    private static func isExternal(_ port: AVAudioSessionPortDescription?) -> Bool {
        guard let port else { return false }
        return port.portType != .builtInMic
    }

    /// Built-in ports list several mic positions. Those are not a stereo pair.
    /// A USB or line input's channel list is the hardware width.
    private static func hardwareChannels(port: AVAudioSessionPortDescription?, session: AVAudioSession) -> Int {
        if port?.portType == .builtInMic { return 1 }
        if let listed = port?.channels?.count, listed > 0 { return listed }
        if session.maximumInputNumberOfChannels > 0 { return session.maximumInputNumberOfChannels }
        return 1
    }

    private static func channelLabel(channels: Int, port: AVAudioSessionPortDescription?) -> String {
        let kind = (port == nil || port?.portType == .builtInMic) ? "iPhone mic" : "sound card"
        return channels >= 2 ? "Stereo (\(kind))" : "Mono (\(kind))"
    }

    private static func profileLabel(music: Bool, stereo: Bool) -> String {
        if !music { return "Voice" }
        if stereo { return "Stereo music" }
        return "Music"
    }
}

/// Mono-compatible widener. The mid is the dry sample, undelayed. A high-passed
/// copy is delayed ~12 ms and added to the left and subtracted from the right,
/// so (left + right) / 2 is the original with no comb filter. The delay is only
/// on that side signal, so the packet clock stays on the existing 20 ms frame.
private struct StereoWidener {
    static let delaySamples = 12 * 48
    private var line = [Float](repeating: 0, count: delaySamples)
    private var cursor = 0
    private var previous: Float = 0
    private var highpass: Float = 0
    /// One-pole highpass near 200 Hz at 48 kHz. Bass stays in the center.
    private let pole: Float = 0.974

    mutating func reset() {
        line = [Float](repeating: 0, count: Self.delaySamples)
        cursor = 0
        previous = 0
        highpass = 0
    }

    mutating func expand(_ mono: [Float], count: Int, into stereo: inout [Float]) {
        let mid: Float = 0.85
        let sideGain: Float = 0.4
        let n = min(count, mono.count)
        if stereo.count < n * 2 { return }
        for index in 0..<n {
            let sample = mono[index]
            let filtered = pole * (highpass + sample - previous)
            previous = sample
            highpass = filtered
            let delayed = line[cursor]
            line[cursor] = filtered
            cursor += 1
            if cursor == Self.delaySamples { cursor = 0 }
            let side = delayed * sideGain
            stereo[index * 2] = mid * sample + side
            stereo[index * 2 + 1] = mid * sample - side
        }
    }
}

struct CaptureError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

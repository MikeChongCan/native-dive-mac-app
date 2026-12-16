import AVFoundation
import SkydiveCore
import Speech

// AVAudioEngine delivers tap buffers serially. Only that callback uses the converter.
private final class Resampler: @unchecked Sendable {
  let converter: AVAudioConverter
  let stream: AsyncStream<AnalyzerInput>.Continuation
  init(_ converter: AVAudioConverter, _ stream: AsyncStream<AnalyzerInput>.Continuation) {
    self.converter = converter
    self.stream = stream
  }
  func feed(_ input: AVAudioPCMBuffer) {
    let output = converter.outputFormat
    let count = ceil(Double(input.frameLength) * output.sampleRate / input.format.sampleRate) + 128
    guard let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(count))
    else { return }
    let source = Supply(input)
    var error: NSError?
    let status = converter.convert(to: buffer, error: &error) { _, state in source.next(state) }
    if status == .error {
      stream.finish()
    } else if buffer.frameLength > 0 {
      stream.yield(AnalyzerInput(buffer: buffer))
    }
  }
  private final class Supply: @unchecked Sendable {
    var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func next(_ state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
      defer { buffer = nil }
      state.pointee = buffer == nil ? .noDataNow : .haveData
      return buffer
    }
  }
}

@MainActor final class Voice {
  let engine = AVAudioEngine()
  var sink: AsyncStream<AnalyzerInput>.Continuation?
  var analyzer: SpeechAnalyzer?
  var results: Task<Void, Error>?
  static func module(_ language: String) async throws -> SpeechTranscriber {
    guard
      let locale = await SpeechTranscriber.supportedLocale(
        equivalentTo: Locale(identifier: language))
    else { throw Failure.unavailable }
    return SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
  }
  static func install(_ language: String) async throws {
    let module = try await module(language)
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
      try await request.downloadAndInstall()
    }
  }
  func start(_ language: String, partial: @escaping @MainActor (String) -> Void) async throws {
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
      SFSpeechRecognizer.authorizationStatus() == .authorized
    else { throw Failure.unavailable }
    let transcriber = try await Self.module(language)
    guard await AssetInventory.status(forModules: [transcriber]) == .installed,
      let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
    else { throw Failure.unavailable }
    try Task.checkCancellation()
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    self.analyzer = analyzer
    let node = engine.inputNode
    let input = node.outputFormat(forBus: 0)
    guard input.sampleRate > 0, input.channelCount > 0,
      let converter = AVAudioConverter(from: input, to: format)
    else { throw Failure.unavailable }
    let (sequence, sink) = AsyncStream.makeStream(of: AnalyzerInput.self)
    let resampler = Resampler(converter, sink)
    self.sink = sink
    node.installTap(onBus: 0, bufferSize: 2048, format: input) { @Sendable buffer, _ in
      resampler.feed(buffer)
    }
    results = Task {
      var final = ""
      for try await result in transcriber.results {
        try Task.checkCancellation()
        let value = String(result.text.characters)
        partial(final + value)
        if result.isFinal { final += value }
      }
    }
    try await analyzer.start(inputSequence: sequence)
    try Task.checkCancellation()
    try engine.start()
  }
  func finish(cancel: Bool) async throws {
    if let sink {
      engine.stop()
      engine.inputNode.removeTap(onBus: 0)
      sink.finish()
      self.sink = nil
    }
    if cancel {
      results?.cancel()
      await analyzer?.cancelAndFinishNow()
    } else {
      try await analyzer?.finalizeAndFinishThroughEndOfInput()
      try await results?.value
    }
  }
}

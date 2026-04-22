/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

import MWDATCamera
import MWDATCore
import SwiftUI
import AVFoundation
import UIKit

enum StreamingStatus {
  case streaming
  case waiting
  case stopped
}

@MainActor
class StreamSessionViewModel: ObservableObject {
  @Published var currentVideoFrame: UIImage?
  @Published var hasReceivedFirstFrame: Bool = false
  @Published var streamingStatus: StreamingStatus = .stopped
  @Published var showError: Bool = false
  @Published var errorMessage: String = ""
  @Published var hasActiveDevice: Bool = false

  // 录像相关
  @Published var isRecording: Bool = false
  @Published var recordingDuration: TimeInterval = 0
  @Published var lastSavedVideoURL: URL?

  var isStreaming: Bool {
    streamingStatus != .stopped
  }

  // Photo capture properties
  @Published var capturedPhoto: UIImage?
  @Published var showPhotoPreview: Bool = false

  private var streamSession: StreamSession
  private var stateListenerToken: AnyListenerToken?
  private var videoFrameListenerToken: AnyListenerToken?
  private var errorListenerToken: AnyListenerToken?
  private var photoDataListenerToken: AnyListenerToken?
  private let wearables: WearablesInterface
  private let deviceSelector: AutoDeviceSelector
  private var deviceMonitorTask: Task<Void, Never>?

  // 录像组件
  private var videoWriter: AVAssetWriter?
  private var videoWriterInput: AVAssetWriterInput?
  private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var recordingStartTime: CMTime?
  private var frameCount: Int64 = 0
  private var recordingTimer: Timer?

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self.deviceSelector = AutoDeviceSelector(wearables: wearables)
    // 开启后台音频 session，防止切后台时 app 被暂停
    do {
      try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: .mixWithOthers)
      try AVAudioSession.sharedInstance().setActive(true)
    } catch {
      print("⚠️ 后台音频 session 设置失败: \(error)")
    }
    let config = StreamSessionConfig(
      videoCodec: VideoCodec.raw,
      resolution: StreamingResolution.high,
      frameRate: 24)
    streamSession = StreamSession(streamSessionConfig: config, deviceSelector: deviceSelector)

    deviceMonitorTask = Task { @MainActor in
      for await device in deviceSelector.activeDeviceStream() {
        self.hasActiveDevice = device != nil
      }
    }

    stateListenerToken = streamSession.statePublisher.listen { [weak self] state in
      Task { @MainActor [weak self] in
        self?.updateStatusFromState(state)
      }
    }

    videoFrameListenerToken = streamSession.videoFramePublisher.listen { [weak self] videoFrame in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let image = videoFrame.makeUIImage() {
          self.currentVideoFrame = image
          if !self.hasReceivedFirstFrame {
            self.hasReceivedFirstFrame = true
          }
          // 如果正在录像，把这帧写入文件
          if self.isRecording {
            self.writeFrame(image: image)
          }
        }
      }
    }

    errorListenerToken = streamSession.errorPublisher.listen { [weak self] error in
      Task { @MainActor [weak self] in
        guard let self else { return }
        let newErrorMessage = formatStreamingError(error)
        if newErrorMessage != self.errorMessage {
          showError(newErrorMessage)
        }
      }
    }

    updateStatusFromState(streamSession.state)

    photoDataListenerToken = streamSession.photoDataPublisher.listen { [weak self] photoData in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let uiImage = UIImage(data: photoData.data) {
          self.capturedPhoto = uiImage
          self.showPhotoPreview = true
        }
      }
    }
  }

  // MARK: - 录像功能

  private var currentRecordingURL: URL?

  func startRecording() {
    guard !isRecording else { return }

    currentRecordingURL = getNewVideoURL()
    // writer 在第一帧到来时才初始化，这样可以获取真实尺寸

    isRecording = true
    frameCount = 0
    recordingStartTime = nil
    recordingDuration = 0

    // 计时器，每秒更新录像时长
    recordingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.recordingDuration += 1
      }
    }
  }

  func stopRecording() {
    guard isRecording else { return }
    isRecording = false
    recordingTimer?.invalidate()
    recordingTimer = nil

    videoWriterInput?.markAsFinished()
    videoWriter?.finishWriting { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if let url = self.videoWriter?.outputURL {
          self.lastSavedVideoURL = url
          // 保存到相册
          UISaveVideoAtPathToSavedPhotosAlbum(url.path, nil, nil, nil)
          print("✅ 视频已保存: \(url)")
        }
        self.videoWriter = nil
        self.videoWriterInput = nil
        self.pixelBufferAdaptor = nil
        self.recordingDuration = 0
      }
    }
  }

  private func getNewVideoURL() -> URL {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMdd_HHmmss"
    let filename = "glasses_\(formatter.string(from: Date())).mp4"
    let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    return documentsURL.appendingPathComponent(filename)
  }

  private func setupVideoWriter(outputURL: URL, width: Int, height: Int) {
    do {
      videoWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

      let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height
      ]

      videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
      videoWriterInput?.expectsMediaDataInRealTime = true

      let sourceAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height
      ]

      pixelBufferAdaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: videoWriterInput!,
        sourcePixelBufferAttributes: sourceAttributes
      )

      if let input = videoWriterInput, videoWriter!.canAdd(input) {
        videoWriter!.add(input)
      }

      videoWriter?.startWriting()
      videoWriter?.startSession(atSourceTime: .zero)
    } catch {
      print("❌ 录像初始化失败: \(error)")
    }
  }

  private func writeFrame(image: UIImage) {
    // 第一帧时用实际尺寸初始化 writer
    if videoWriter == nil {
      guard let url = currentRecordingURL else { return }
      setupVideoWriter(outputURL: url, width: 720, height: 1280)
    }

    guard let input = videoWriterInput,
          input.isReadyForMoreMediaData,
          let adaptor = pixelBufferAdaptor,
          let pixelBuffer = image.toPixelBuffer(
            width: 720,
            height: 1280
          ) else { return }

    let frameTime = CMTime(value: frameCount, timescale: 24)
    if recordingStartTime == nil {
      recordingStartTime = frameTime
    }

    adaptor.append(pixelBuffer, withPresentationTime: frameTime)
    frameCount += 1
  }

  // MARK: - 录像时长格式化

  var recordingDurationString: String {
    let minutes = Int(recordingDuration) / 60
    let seconds = Int(recordingDuration) % 60
    return String(format: "%02d:%02d", minutes, seconds)
  }

  // MARK: - 原有功能

  func handleStartStreaming() async {
    let permission = Permission.camera
    do {
      let status = try await wearables.checkPermissionStatus(permission)
      if status == .granted {
        await startSession()
        return
      }
      let requestStatus = try await wearables.requestPermission(permission)
      if requestStatus == .granted {
        await startSession()
        return
      }
      showError("Permission denied")
    } catch {
      showError("Permission error: \(error.description)")
    }
  }

  func startSession() async {
    await streamSession.start()
  }

  func stopSession() async {
    if isRecording { stopRecording() }
    await streamSession.stop()
  }

  private func showError(_ message: String) {
    errorMessage = message
    showError = true
  }

  func dismissError() {
    showError = false
    errorMessage = ""
  }

  func capturePhoto() {
    streamSession.capturePhoto(format: .jpeg)
  }

  func dismissPhotoPreview() {
    showPhotoPreview = false
    capturedPhoto = nil
  }

  private func updateStatusFromState(_ state: StreamSessionState) {
    switch state {
    case .stopped:
      currentVideoFrame = nil
      streamingStatus = .stopped
    case .waitingForDevice, .starting, .stopping, .paused:
      streamingStatus = .waiting
    case .streaming:
      streamingStatus = .streaming
    }
  }

  private func formatStreamingError(_ error: StreamSessionError) -> String {
    switch error {
    case .internalError:
      return "An internal error occurred. Please try again."
    case .deviceNotFound:
      return "Device not found. Please ensure your device is connected."
    case .deviceNotConnected:
      return "Device not connected. Please check your connection and try again."
    case .timeout:
      return "The operation timed out. Please try again."
    case .videoStreamingError:
      return "Video streaming failed. Please try again."
    case .permissionDenied:
      return "Camera permission denied. Please grant permission in Settings."
    case .hingesClosed:
      return "The hinges on the glasses were closed. Please open the hinges and try again."
    case .thermalCritical:
      return "Device is overheating. Streaming has been paused to protect the device."
    @unknown default:
      return "An unknown streaming error occurred."
    }
  }
}

// MARK: - UIImage 转 CVPixelBuffer 扩展
extension UIImage {
  func toPixelBuffer(width: Int? = nil, height: Int? = nil) -> CVPixelBuffer? {
    let width = width ?? 720
    let height = height ?? 1280
    let attrs: [String: Any] = [
      kCVPixelBufferCGImageCompatibilityKey as String: true,
      kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
    ]
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                     kCVPixelFormatType_32ARGB, attrs as CFDictionary, &pixelBuffer)
    guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

    CVPixelBufferLockBaseAddress(buffer, [])
    let pixelData = CVPixelBufferGetBaseAddress(buffer)
    let rgbColorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(data: pixelData, width: width, height: height,
                                   bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                   space: rgbColorSpace,
                                   bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1.0, y: -1.0)
    UIGraphicsPushContext(context)
    draw(in: CGRect(x: 0, y: 0, width: width, height: height))
    UIGraphicsPopContext()
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
  }
}

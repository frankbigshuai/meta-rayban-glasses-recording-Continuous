/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

import MWDATCore
import SwiftUI

struct StreamView: View {
  @ObservedObject var viewModel: StreamSessionViewModel
  @ObservedObject var wearablesVM: WearablesViewModel

  var body: some View {
    ZStack {
      Color.black.edgesIgnoringSafeArea(.all)

      if let videoFrame = viewModel.currentVideoFrame, viewModel.hasReceivedFirstFrame {
        GeometryReader { geometry in
          Image(uiImage: videoFrame)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .edgesIgnoringSafeArea(.all)
      } else {
        ProgressView()
          .scaleEffect(1.5)
          .foregroundColor(.white)
      }

      // 录像计时器显示（左上角）
      if viewModel.isRecording {
        VStack {
          HStack {
            HStack(spacing: 6) {
              Circle()
                .fill(Color.red)
                .frame(width: 10, height: 10)
              Text(viewModel.recordingDurationString)
                .foregroundColor(.white)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.6))
            .cornerRadius(20)
            Spacer()
          }
          Spacer()
        }
        .padding(.top, 60)
        .padding(.leading, 20)
      }

      // 底部控制栏
      VStack {
        Spacer()
        ControlsView(viewModel: viewModel)
      }
      .padding(.all, 24)
    }
    .onDisappear {
      Task {
        if viewModel.streamingStatus != .stopped {
          await viewModel.stopSession()
        }
      }
    }
    .sheet(isPresented: $viewModel.showPhotoPreview) {
      if let photo = viewModel.capturedPhoto {
        PhotoPreviewView(
          photo: photo,
          onDismiss: { viewModel.dismissPhotoPreview() }
        )
      }
    }
  }
}

struct ControlsView: View {
  @ObservedObject var viewModel: StreamSessionViewModel

  var body: some View {
    HStack(spacing: 12) {
      // 停止 streaming
      CustomButton(
        title: "Stop",
        style: .destructive,
        isDisabled: false
      ) {
        Task {
          await viewModel.stopSession()
        }
      }

      // 拍照按钮
      CircleButton(icon: "camera.fill", text: nil) {
        viewModel.capturePhoto()
      }
      .accessibilityIdentifier("capture_photo_button")

      // 录像按钮（红色圆点=录像中，白色=未录像）
      CircleButton(
        icon: viewModel.isRecording ? "stop.fill" : "record.circle",
        text: nil
      ) {
        if viewModel.isRecording {
          viewModel.stopRecording()
        } else {
          viewModel.startRecording()
        }
      }
      .foregroundColor(viewModel.isRecording ? .red : .white)
      .accessibilityIdentifier("record_button")
    }
  }
}

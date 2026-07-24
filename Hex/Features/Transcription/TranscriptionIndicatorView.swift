//
//  TranscriptionIndicatorView.swift
//  Hex
//
//  Created by Kit Langton on 1/25/25.
//  Restyled for xWhisper: a thin bar that is flush with the display notch and shows a
//  black-and-white scrolling waveform that reacts to the user's voice while recording.
//

import AppKit
import Combine
import Inject
import SwiftUI

// MARK: - Notch geometry

/// Measures the built-in display's notch so the bar can sit flush with it.
enum ScreenNotch {
  /// (width, height) of the notch on the main screen, or nil if there is no notch.
  static var current: (width: CGFloat, height: CGFloat)? {
    guard let screen = NSScreen.main else { return nil }
    let top = screen.safeAreaInsets.top
    guard top > 0 else { return nil }
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
      let width = screen.frame.width - left.width - right.width
      if width > 0 { return (width, top) }
    }
    return nil
  }
}

// MARK: - Indicator

struct TranscriptionIndicatorView: View {
  @ObserveInjection var inject

  enum Status {
    case hidden
    case optionKeyPressed
    case recording
    case transcribing
    case structuring
    case prewarming
  }

  var status: Status
  var meter: Meter

  private let waveColor: Color = .white
  private let barExtension: CGFloat = 20 // visible height below the notch (thin)
  private let fallbackWidth: CGFloat = 180

  private var notch: (width: CGFloat, height: CGFloat)? { ScreenNotch.current }
  private var barWidth: CGFloat { notch?.width ?? fallbackWidth }
  private var topInset: CGFloat { notch?.height ?? 24 }

  private var isActive: Bool {
    switch status {
    case .recording, .transcribing, .structuring, .prewarming: return true
    case .hidden, .optionKeyPressed: return false
    }
  }

  /// Post-recording states with no live audio — show an indeterminate "working" animation
  /// (transcribing the audio, then sending it to Gemini) instead of the mic-driven waveform.
  private var isProcessing: Bool {
    switch status {
    case .transcribing, .structuring, .prewarming: return true
    case .recording, .hidden, .optionKeyPressed: return false
    }
  }

  /// Highly responsive 0...1 level: louder of average/peak power, noise floor removed, compressive
  /// curve so even quiet speech clearly moves the waveform (and silence stays flat).
  private var waveLevel: Double {
    let amplitude = max(meter.averagePower, meter.peakPower * 0.85)
    let aboveFloor = max(0, amplitude - 0.015)
    return min(1, pow(aboveFloor, 0.5) * 3.0)
  }

  var body: some View {
    ZStack(alignment: .top) {
      // Black bar: starts at the very top (behind/merging with the notch) and extends below it,
      // so it reads as an extension of the notch. Flat top, rounded bottom.
      UnevenRoundedRectangle(cornerRadii: .init(bottomLeading: 10, bottomTrailing: 10), style: .continuous)
        .fill(Color.black)
        .frame(width: barWidth, height: topInset + barExtension)

      if isActive {
        Group {
          if isProcessing {
            ProcessingWaveform(color: waveColor)
          } else {
            ScrollingWaveform(level: waveLevel, color: waveColor)
          }
        }
        .frame(width: barWidth * 0.7, height: barExtension - 6)
        .padding(.top, topInset + 3)
      }
    }
    .frame(width: barWidth, height: topInset + barExtension)
    .frame(maxWidth: .infinity, alignment: .top)
    .opacity(isActive ? 1 : 0)
    .animation(.easeInOut(duration: 0.2), value: isActive)
    .enableInjection()
  }
}

/// A black-and-white waveform that streams left → right: each tick a new amplitude sample enters on
/// the left and the older samples scroll right. Bar heights track the current audio `level`.
struct ScrollingWaveform: View {
  var level: Double
  var color: Color
  var barCount: Int = 36

  @State private var samples: [Double] = []
  @State private var timer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

  var body: some View {
    GeometryReader { geo in
      let slot = geo.size.width / CGFloat(barCount)
      let bar = max(1, slot * 0.34)
      HStack(spacing: max(1, slot - bar)) {
        ForEach(0 ..< barCount, id: \.self) { index in
          let value = index < samples.count ? samples[index] : 0
          Capsule()
            .fill(color)
            .frame(width: bar, height: max(1.5, CGFloat(value) * geo.size.height))
        }
      }
      .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
    }
    .onAppear {
      if samples.count != barCount { samples = Array(repeating: 0, count: barCount) }
    }
    .onReceive(timer) { _ in
      samples.insert(level, at: 0) // newest on the left → streams left to right
      if samples.count > barCount { samples.removeLast() }
    }
    .animation(.linear(duration: 0.05), value: samples)
  }
}

/// An indeterminate "processing" waveform: thin bars ripple in a smooth traveling wave while the
/// audio is being transcribed and the transcript is sent to Gemini (no live mic input in these
/// phases), so the notch keeps showing activity right up until the text is pasted.
struct ProcessingWaveform: View {
  var color: Color
  var barCount: Int = 36

  var body: some View {
    TimelineView(.animation) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      GeometryReader { geo in
        let slot = geo.size.width / CGFloat(barCount)
        let bar = max(1, slot * 0.34)
        HStack(spacing: max(1, slot - bar)) {
          ForEach(0 ..< barCount, id: \.self) { index in
            // Traveling sine wave: each bar is a little behind its left neighbor.
            let phase = t * 3.2 - Double(index) * 0.38
            let value = 0.14 + 0.42 * (0.5 + 0.5 * sin(phase))
            Capsule()
              .fill(color)
              .frame(width: bar, height: max(1.5, CGFloat(value) * geo.size.height))
          }
        }
        .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
      }
    }
  }
}

#Preview("xWhisper") {
  VStack(spacing: 40) {
    TranscriptionIndicatorView(status: .recording, meter: .init(averagePower: 0.5, peakPower: 0.6))
    TranscriptionIndicatorView(status: .structuring, meter: .init(averagePower: 0, peakPower: 0))
    TranscriptionIndicatorView(status: .hidden, meter: .init(averagePower: 0, peakPower: 0))
  }
  .frame(width: 700, height: 400)
  .background(Color.gray.opacity(0.4))
}

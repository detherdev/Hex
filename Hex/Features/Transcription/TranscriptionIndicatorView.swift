//
//  TranscriptionIndicatorView.swift
//  Hex
//
//  Created by Kit Langton on 1/25/25.
//  Restyled for xWhisper: a thin bar that is flush with the display notch. It shows a
//  black-and-white scrolling waveform (with a live timer) while recording, and a flowing
//  Google-AI-Mode-style gradient glow while the transcript is being processed by Gemini.
//

import AppKit
import Combine
import HexCore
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
  /// When recording, drives the live seconds.hundredths timer in the bar.
  var recordingStartTime: Date? = nil
  /// Live transcript from a streaming model. Empty when the model can't stream or nothing has
  /// been decoded yet, in which case the waveform is shown instead.
  var liveText: String = ""
  var displayMode: NotchDisplayMode = .waveform

  private let waveColor: Color = .white
  private let barExtension: CGFloat = 20 // visible height below the notch (thin)
  private let fallbackWidth: CGFloat = 180
  private let pillCornerRadius: CGFloat = 10

  private var notch: (width: CGFloat, height: CGFloat)? { ScreenNotch.current }
  private var barWidth: CGFloat { notch?.width ?? fallbackWidth }
  private var topInset: CGFloat { notch?.height ?? 24 }

  private var isActive: Bool {
    switch status {
    case .recording, .transcribing, .structuring, .prewarming: return true
    case .hidden, .optionKeyPressed: return false
    }
  }

  /// Highly responsive 0...1 level: louder of average/peak power, noise floor removed, compressive
  /// curve so even quiet speech clearly moves the waveform (and silence stays flat).
  private var waveLevel: Double {
    let amplitude = max(meter.averagePower, meter.peakPower * 0.85)
    let aboveFloor = max(0, amplitude - 0.015)
    return min(1, pow(aboveFloor, 0.5) * 3.0)
  }

  /// Live text only replaces the waveform once there is something to show, so the bar never
  /// sits empty while the first chunk is still decoding.
  private var showsLiveText: Bool {
    displayMode == .liveText && !liveText.isEmpty
  }

  private var pillShape: UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      cornerRadii: .init(bottomLeading: pillCornerRadius, bottomTrailing: pillCornerRadius),
      style: .continuous
    )
  }

  var body: some View {
    ZStack(alignment: .top) {
      // Black bar: starts at the very top (behind/merging with the notch) and extends below it,
      // so it reads as an extension of the notch. Flat top, rounded bottom.
      pillShape
        .fill(Color.black)
        .frame(width: barWidth, height: topInset + barExtension)
        .overlay {
          if status == .structuring {
            GeminiProcessingGlow(cornerRadius: pillCornerRadius)
          }
        }

      if isActive {
        activeContent
          .frame(width: barWidth * 0.86, height: barExtension - 8)
          .padding(.top, topInset + 4)
      }
    }
    .frame(width: barWidth, height: topInset + barExtension)
    .frame(maxWidth: .infinity, alignment: .top)
    .opacity(isActive ? 1 : 0)
    .animation(.easeInOut(duration: 0.2), value: isActive)
    .enableInjection()
  }

  @ViewBuilder
  private var activeContent: some View {
    switch status {
    case .recording:
      HStack(spacing: 5) {
        RecordingTimerLabel(startDate: recordingStartTime, color: waveColor)
        if showsLiveText {
          // Head truncation keeps the newest words in view as the transcript grows past the
          // width of the notch.
          Text(liveText)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(waveColor)
            .lineLimit(1)
            .truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .animation(.easeOut(duration: 0.15), value: liveText)
        } else {
          ScrollingWaveform(level: waveLevel, color: waveColor)
        }
      }
    case .transcribing, .prewarming:
      // Local processing (transcribing the audio) — a subtle indeterminate ripple.
      ProcessingWaveform(color: waveColor)
    case .structuring:
      // Cloud processing (Gemini) — the rotating gradient glow around the pill is the indicator,
      // so keep the interior clear.
      Color.clear
    case .hidden, .optionKeyPressed:
      EmptyView()
    }
  }
}

/// Live "seconds.hundredths" timer shown at the left of the bar while recording.
struct RecordingTimerLabel: View {
  var startDate: Date?
  var color: Color

  var body: some View {
    TimelineView(.animation) { timeline in
      let elapsed = max(0, startDate.map { timeline.date.timeIntervalSince($0) } ?? 0)
      Text(String(format: "%.2f", elapsed))
        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(color.opacity(0.9))
        .fixedSize()
    }
  }
}

/// A black-and-white waveform that streams left → right: each tick a new amplitude sample enters on
/// the left and the older samples scroll right. Bar heights track the current audio `level`.
struct ScrollingWaveform: View {
  var level: Double
  var color: Color
  var barCount: Int = 36
  /// Keeps the bars a little shorter than the slot so there is vertical padding in the thin bar.
  private let heightScale: CGFloat = 0.82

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
            .frame(width: bar, height: max(1.5, CGFloat(value) * geo.size.height * heightScale))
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
/// audio is being transcribed locally.
struct ProcessingWaveform: View {
  var color: Color
  var barCount: Int = 36
  private let heightScale: CGFloat = 0.82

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
              .frame(width: bar, height: max(1.5, CGFloat(value) * geo.size.height * heightScale))
          }
        }
        .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
      }
    }
  }
}

/// Google-AI-Mode-style "the cloud is thinking" indicator: a flowing multicolour Gemini gradient
/// (blue → indigo → purple → magenta → cyan) that rotates around the notch pill with a soft neon
/// glow, shown while the transcript is being processed by Gemini.
struct GeminiProcessingGlow: View {
  var cornerRadius: CGFloat = 10

  private let colors: [Color] = [
    Color(red: 0.26, green: 0.52, blue: 0.96), // Google blue
    Color(red: 0.40, green: 0.40, blue: 1.00), // indigo
    Color(red: 0.66, green: 0.34, blue: 0.98), // purple
    Color(red: 0.98, green: 0.35, blue: 0.72), // magenta / pink
    Color(red: 0.20, green: 0.80, blue: 0.95), // cyan / teal
    Color(red: 0.26, green: 0.52, blue: 0.96), // loop back to blue
  ]

  private var shape: UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      cornerRadii: .init(bottomLeading: cornerRadius, bottomTrailing: cornerRadius),
      style: .continuous
    )
  }

  var body: some View {
    TimelineView(.animation) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      let angle = Angle.degrees((t * 130).truncatingRemainder(dividingBy: 360))
      let gradient = AngularGradient(gradient: Gradient(colors: colors), center: .center, angle: angle)
      ZStack {
        // Inner colored wash so the pill feels lit from within.
        shape.fill(gradient).opacity(0.16).blur(radius: 5)
        // Soft neon glow around the border.
        shape.stroke(gradient, lineWidth: 3).blur(radius: 3.5).opacity(0.9)
        // Crisp flowing border.
        shape.stroke(gradient, lineWidth: 1.5)
      }
    }
  }
}

#Preview("xWhisper") {
  VStack(spacing: 40) {
    TranscriptionIndicatorView(
      status: .recording,
      meter: .init(averagePower: 0.5, peakPower: 0.6),
      recordingStartTime: Date().addingTimeInterval(-3.42)
    )
    TranscriptionIndicatorView(status: .transcribing, meter: .init(averagePower: 0, peakPower: 0))
    TranscriptionIndicatorView(status: .structuring, meter: .init(averagePower: 0, peakPower: 0))
  }
  .frame(width: 700, height: 400)
  .background(Color.gray.opacity(0.4))
}

//
//  TranscriptionIndicatorView.swift
//  Hex
//
//  Created by Kit Langton on 1/25/25.
//  Restyled for xwhisper: dark top-center pill with a minimal soundwave.
//

import AppKit
import Inject
import SwiftUI

/// A minimal, dark "pill" that drops from the top-center of the screen while
/// recording / transcribing. During recording it shows a live soundwave driven
/// by the audio meter; while transcribing it shows an indeterminate shimmer.
struct TranscriptionIndicatorView: View {
  @ObserveInjection var inject

  enum Status {
    case hidden
    case optionKeyPressed
    case recording
    case transcribing
    case prewarming
  }

  var status: Status
  var meter: Meter

  // MARK: - Style knobs (single place to tweak the look)
  let pillColor: Color = .black
  let pillStrokeColor: Color = .white.opacity(0.15)
  let waveColor: Color = .white

  private let pillHeight: CGFloat = 28
  private let collapsedWidth: CGFloat = 22
  private let expandedWidth: CGFloat = 92

  var isHidden: Bool { status == .hidden }

  private var pillWidth: CGFloat {
    switch status {
    case .hidden, .optionKeyPressed: return collapsedWidth
    case .recording, .transcribing, .prewarming: return expandedWidth
    }
  }

  /// Normalized 0...1 amplitude from the audio meter.
  private var level: Double {
    min(1, meter.averagePower * 3)
  }

  var body: some View {
    ZStack {
      Capsule()
        .fill(pillColor)
        .overlay(
          Capsule().strokeBorder(pillStrokeColor, lineWidth: 1)
        )
        .overlay { pillContent }
        .frame(width: pillWidth, height: pillHeight)
        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        .opacity(status == .hidden ? 0 : 1)
        .scaleEffect(status == .hidden ? 0.6 : 1, anchor: .top)
        .blur(radius: status == .hidden ? 4 : 0)
        .animation(.bouncy(duration: 0.3), value: status)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: pillWidth)

      // Show tooltip when prewarming
      if status == .prewarming {
        Text("Model prewarming…")
          .font(.system(size: 12, weight: .medium))
          .foregroundColor(.white)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(
            RoundedRectangle(cornerRadius: 4)
              .fill(Color.black.opacity(0.8))
          )
          .offset(y: pillHeight / 2 + 16)
          .transition(.opacity)
          .zIndex(2)
      }
    }
    .enableInjection()
  }

  @ViewBuilder
  private var pillContent: some View {
    switch status {
    case .hidden:
      EmptyView()
    case .optionKeyPressed:
      Circle()
        .fill(waveColor.opacity(0.6))
        .frame(width: 5, height: 5)
    case .recording:
      SoundWaveBars(level: level, mode: .reactive, color: waveColor)
        .padding(.horizontal, 12)
    case .transcribing, .prewarming:
      SoundWaveBars(level: 0, mode: .indeterminate, color: waveColor.opacity(0.85))
        .padding(.horizontal, 12)
    }
  }
}

/// A tiny equalizer of vertical bars. In `.reactive` mode the bar heights track
/// the audio `level`; in `.indeterminate` mode they sweep on their own (used
/// while transcribing, when there is no live audio). Motion is driven by a
/// `TimelineView` so the bars animate continuously without external state.
struct SoundWaveBars: View {
  enum Mode { case reactive, indeterminate }

  var level: Double
  var mode: Mode
  var color: Color
  var barCount: Int = 7

  private let barWidth: CGFloat = 3
  private let spacing: CGFloat = 3
  private let minHeight: CGFloat = 4
  private let maxHeight: CGFloat = 18

  var body: some View {
    TimelineView(.animation) { timeline in
      let t = timeline.date.timeIntervalSinceReferenceDate
      HStack(spacing: spacing) {
        ForEach(0 ..< barCount, id: \.self) { index in
          Capsule()
            .fill(color)
            .frame(width: barWidth, height: barHeight(index: index, time: t))
        }
      }
    }
  }

  private func barHeight(index: Int, time t: Double) -> CGFloat {
    // Center bars are taller than the edges, like the reference waveform.
    let center = Double(barCount - 1) / 2
    let distanceFromCenter = abs(Double(index) - center) / max(center, 1)
    let shape = 1 - 0.5 * distanceFromCenter // 1.0 at center → 0.5 at edges
    let wobble = (sin(t * 7 + Double(index) * 0.9) + 1) / 2 // 0...1

    let normalized: Double
    switch mode {
    case .reactive:
      let dynamic = level * (0.35 + 0.65 * wobble)
      let idleBaseline = 0.06
      normalized = max(idleBaseline, dynamic) * shape
    case .indeterminate:
      normalized = (0.3 + 0.5 * wobble) * shape
    }

    return minHeight + (maxHeight - minHeight) * CGFloat(min(1, normalized))
  }
}

#Preview("HEX") {
  VStack(spacing: 16) {
    TranscriptionIndicatorView(status: .hidden, meter: .init(averagePower: 0, peakPower: 0))
    TranscriptionIndicatorView(status: .optionKeyPressed, meter: .init(averagePower: 0, peakPower: 0))
    TranscriptionIndicatorView(status: .recording, meter: .init(averagePower: 0.5, peakPower: 0.5))
    TranscriptionIndicatorView(status: .transcribing, meter: .init(averagePower: 0, peakPower: 0))
    TranscriptionIndicatorView(status: .prewarming, meter: .init(averagePower: 0, peakPower: 0))
  }
  .padding(60)
  .background(Color.gray.opacity(0.3))
}

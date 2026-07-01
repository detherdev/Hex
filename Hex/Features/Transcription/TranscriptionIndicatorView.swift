//
//  TranscriptionIndicatorView.swift
//  Hex
//
//  Created by Kit Langton on 1/25/25.
//  Restyled for xwhisper: a native-feeling widget that extends from the display notch,
//  showing a live soundwave and (Tier C) streaming transcript while speaking.
//

import AppKit
import Inject
import SwiftUI

// MARK: - Notch geometry

/// Measures the built-in display's notch so the widget can match its width/height.
enum ScreenNotch {
  /// (width, height) of the notch on the main screen, or nil if there is no notch.
  static var current: (width: CGFloat, height: CGFloat)? {
    guard let screen = NSScreen.main else { return nil }
    let top = screen.safeAreaInsets.top
    guard top > 0 else { return nil } // notchless display
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
      let width = screen.frame.width - left.width - right.width
      if width > 0 { return (width, top) }
    }
    return nil
  }
}

/// A rounded "capsule hanging from the notch" shape: the top edge spans the given rect with small
/// concave flares at the top corners (so it blends into the notch / menu bar), straight sides, and
/// convex rounded bottom corners.
struct NotchShape: Shape {
  var topCornerRadius: CGFloat = 10
  var bottomCornerRadius: CGFloat = 20

  func path(in rect: CGRect) -> Path {
    var path = Path()
    let top = topCornerRadius
    let bottom = min(bottomCornerRadius, rect.height / 2)

    // Top-left concave flare
    path.move(to: CGPoint(x: rect.minX - top, y: rect.minY))
    path.addQuadCurve(
      to: CGPoint(x: rect.minX, y: rect.minY + top),
      control: CGPoint(x: rect.minX, y: rect.minY)
    )
    // Left side down
    path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - bottom))
    // Bottom-left convex corner
    path.addQuadCurve(
      to: CGPoint(x: rect.minX + bottom, y: rect.maxY),
      control: CGPoint(x: rect.minX, y: rect.maxY)
    )
    // Bottom edge
    path.addLine(to: CGPoint(x: rect.maxX - bottom, y: rect.maxY))
    // Bottom-right convex corner
    path.addQuadCurve(
      to: CGPoint(x: rect.maxX, y: rect.maxY - bottom),
      control: CGPoint(x: rect.maxX, y: rect.maxY)
    )
    // Right side up
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + top))
    // Top-right concave flare
    path.addQuadCurve(
      to: CGPoint(x: rect.maxX + top, y: rect.minY),
      control: CGPoint(x: rect.maxX, y: rect.minY)
    )
    path.closeSubpath()
    return path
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
    case prewarming
  }

  var status: Status
  var meter: Meter
  /// Tier C live streaming text (shown while recording).
  var confirmedText: String = ""
  var hypothesisText: String = ""
  /// The finished transcript (shown briefly after release).
  var finalText: String = ""

  // Style knobs
  let widgetColor: Color = .black
  let waveColor: Color = .white

  private let collapsedHeight: CGFloat = 34
  private let baseWidth: CGFloat = 190 // fallback notch-ish width on notchless displays

  private var notch: (width: CGFloat, height: CGFloat)? { ScreenNotch.current }
  private var topWidth: CGFloat { notch?.width ?? baseWidth }
  /// Push below the notch/menu bar so the widget "hangs" from it.
  private var topInset: CGFloat { notch?.height ?? 26 }

  private var isActive: Bool {
    switch status {
    case .recording, .transcribing, .prewarming: return true
    case .hidden, .optionKeyPressed: return false
    }
  }

  /// Highly responsive 0...1 level for the soundwave: takes the louder of average/peak power,
  /// subtracts a small noise floor (so silence stays flat), and applies a compressive curve so
  /// even quiet speech visibly moves the bars.
  private var waveLevel: Double {
    let amplitude = max(meter.averagePower, meter.peakPower * 0.85)
    let aboveFloor = max(0, amplitude - 0.015)
    return min(1, pow(aboveFloor, 0.5) * 3.0)
  }

  /// Live streaming text takes priority while it exists; otherwise the final transcript.
  private var hasText: Bool {
    !confirmedText.isEmpty || !hypothesisText.isEmpty || !finalText.isEmpty
  }

  private var isVisible: Bool { status != .hidden || hasText }

  /// The widget widens to fit text, up to a max.
  private var contentWidth: CGFloat {
    hasText ? max(topWidth, 420) : topWidth
  }

  var body: some View {
    VStack(spacing: 0) {
      Spacer().frame(height: topInset)

      VStack(spacing: 8) {
        // Soundwave row
        if isActive {
          SoundWaveBars(
            level: waveLevel,
            mode: status == .recording ? .reactive : .indeterminate,
            color: waveColor
          )
          .frame(height: 24)
        }

        // Streaming / final transcript
        if hasText {
          transcriptText
            .frame(maxWidth: contentWidth - 32, alignment: .center)
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 12)
      .frame(minWidth: topWidth)
      .background(
        NotchShape(topCornerRadius: 10, bottomCornerRadius: 20)
          .fill(widgetColor)
          .overlay(
            NotchShape(topCornerRadius: 10, bottomCornerRadius: 20)
              .stroke(.white.opacity(0.08), lineWidth: 1)
          )
          .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
      )
      .fixedSize()
      .opacity(isVisible ? 1 : 0)
      .scaleEffect(isVisible ? 1 : 0.9, anchor: .top)
      .animation(.spring(response: 0.32, dampingFraction: 0.82), value: isVisible)
      .animation(.spring(response: 0.32, dampingFraction: 0.82), value: hasText)
    }
    .frame(maxWidth: .infinity, alignment: .center)
    .enableInjection()
  }

  @ViewBuilder
  private var transcriptText: some View {
    if !confirmedText.isEmpty || !hypothesisText.isEmpty {
      // Confirmed text solid, hypothesis (in-progress) dimmed.
      (
        Text(confirmedText)
          .foregroundColor(.white)
          + Text(confirmedText.isEmpty ? "" : " ")
          + Text(hypothesisText)
          .foregroundColor(.white.opacity(0.45))
      )
      .font(.system(size: 14, weight: .medium))
      .multilineTextAlignment(.center)
      .lineLimit(4)
    } else {
      Text(finalText)
        .font(.system(size: 14, weight: .medium))
        .foregroundColor(.white)
        .multilineTextAlignment(.center)
        .lineLimit(6)
    }
  }
}

/// A tiny equalizer of vertical bars. In `.reactive` mode the bar heights track the audio `level`;
/// in `.indeterminate` mode they sweep on their own (used while transcribing). Motion is driven by a
/// `TimelineView` so the bars animate continuously without external state.
struct SoundWaveBars: View {
  enum Mode { case reactive, indeterminate }

  var level: Double
  var mode: Mode
  var color: Color
  var barCount: Int = 9

  private let barWidth: CGFloat = 3
  private let spacing: CGFloat = 3
  private let minHeight: CGFloat = 3
  private let maxHeight: CGFloat = 24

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
    let center = Double(barCount - 1) / 2
    let distanceFromCenter = abs(Double(index) - center) / max(center, 1)
    let shape = 1 - 0.35 * distanceFromCenter // fuller across the width
    let wobble = (sin(t * 9 + Double(index) * 0.9) + 1) / 2

    let normalized: Double
    switch mode {
    case .reactive:
      // Mostly level-driven so the bars visibly track your voice; a little wobble keeps it alive.
      let dynamic = level * (0.7 + 0.3 * wobble)
      normalized = max(0.04, dynamic) * shape
    case .indeterminate:
      normalized = (0.3 + 0.5 * wobble) * shape
    }
    return minHeight + (maxHeight - minHeight) * CGFloat(min(1, normalized))
  }
}

#Preview("HEX") {
  VStack(spacing: 16) {
    TranscriptionIndicatorView(status: .recording, meter: .init(averagePower: 0.5, peakPower: 0.5))
    TranscriptionIndicatorView(
      status: .recording,
      meter: .init(averagePower: 0.6, peakPower: 0.6),
      confirmedText: "The quick brown fox",
      hypothesisText: "jumps over"
    )
    TranscriptionIndicatorView(status: .transcribing, meter: .init(averagePower: 0, peakPower: 0))
    TranscriptionIndicatorView(status: .hidden, meter: .init(averagePower: 0, peakPower: 0), finalText: "Final transcript here.")
  }
  .frame(width: 700, height: 500)
  .background(Color.gray.opacity(0.4))
}

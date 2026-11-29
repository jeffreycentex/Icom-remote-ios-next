// SPDX-License-Identifier: GPL-3.0-or-later
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct RadioActivityWidgetBundle: WidgetBundle {
    var body: some Widget {
        RadioActivityWidget()
    }
}

struct RadioActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RadioActivityAttributes.self) { context in
            LockScreenBannerView(context: context)
                .widgetURL(URL(string: "icomremote://session"))
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.radioName)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        StatusBadge(status: context.state.status)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RecordingControlView(context: context, compact: true)
                }
                DynamicIslandExpandedRegion(.center) {
                    if context.isStale {
                        Text("Updates paused — open Icom Remote")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    } else {
                        VStack(spacing: 2) {
                            Text("\(context.state.frequencyKHz) kHz")
                                .font(.headline.monospacedDigit())
                                .lineLimit(1)
                            Text(context.state.modeSummary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        if context.state.isRecording, let start = context.state.recordingStartDate {
                            Label {
                                Text(start, style: .timer)
                                    .font(.caption.monospacedDigit())
                            } icon: {
                                Image(systemName: "record.circle.fill")
                                    .foregroundStyle(.red)
                            }
                        } else {
                            Text(context.isStale ? "Reconnect or bring app to foreground" : "Standby")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(statusColor(context.state.status))
                        .frame(width: 8, height: 8)
                    Text(context.isStale ? "Paused" : context.state.frequencyKHz)
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                }
            } compactTrailing: {
                if context.state.isRecording, let start = context.state.recordingStartDate {
                    HStack(spacing: 3) {
                        Image(systemName: "record.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.red)
                        Text(start, style: .timer)
                            .font(.caption2.monospacedDigit())
                            .frame(maxWidth: 44)
                    }
                } else {
                    Text(context.state.status.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(statusColor(context.state.status))
                }
            } minimal: {
                ZStack {
                    if context.state.isRecording {
                        Image(systemName: "record.circle.fill")
                            .foregroundStyle(.red)
                    } else {
                        Circle()
                            .fill(statusColor(context.state.status))
                            .frame(width: 10, height: 10)
                    }
                }
            }
            .widgetURL(URL(string: "icomremote://session"))
            .keylineTint(statusColor(context.state.status))
        }
    }
}

private struct LockScreenBannerView: View {
    let context: ActivityViewContext<RadioActivityAttributes>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(context.attributes.radioName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.8))
                StatusBadge(status: context.state.status)
                Spacer()
                if context.state.isRecording, let start = context.state.recordingStartDate {
                    HStack(spacing: 4) {
                        Image(systemName: "record.circle.fill")
                            .foregroundStyle(.red)
                        Text(start, style: .timer)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
            }

            if context.isStale {
                HStack(spacing: 6) {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.orange)
                    Text("Updates paused — open Icom Remote")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.orange)
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(context.state.frequencyKHz) kHz")
                            .font(.title2.monospacedDigit().weight(.bold))
                            .foregroundStyle(.white)
                        Text(context.state.modeSummary)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    Spacer()
                    RecordingControlView(context: context, compact: false)
                }
            }
        }
        .padding(14)
    }
}

private struct RecordingControlView: View {
    let context: ActivityViewContext<RadioActivityAttributes>
    let compact: Bool

    var body: some View {
        if context.state.isRecording {
            Button(intent: StopRadioRecordingIntent(sessionID: context.attributes.sessionID)) {
                Label(compact ? "Stop" : "Stop Rec", systemImage: "stop.circle.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        } else if context.state.canRecord && !context.isStale {
            Button(intent: StartRadioRecordingIntent(sessionID: context.attributes.sessionID)) {
                Label(compact ? "Rec" : "Record", systemImage: "record.circle")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
        }
    }
}

private struct StatusBadge: View {
    let status: RadioActivityAttributes.ContentState.ActivityStatus

    var body: some View {
        Text(status.label)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(statusColor(status).opacity(0.24), in: Capsule())
            .foregroundStyle(statusColor(status))
    }
}

private func statusColor(_ status: RadioActivityAttributes.ContentState.ActivityStatus) -> Color {
    switch status {
    case .receiving: .green
    case .transmitting: .red
    case .tuning: .orange
    case .txUncertain: .yellow
    }
}
